package broker

import (
	"context"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

func (f *fixture) mustState(id, want string) {
	f.t.Helper()
	if got := f.state(id); got != want {
		f.t.Fatalf("request is %s, want %s\n%s", got, want, f.logs.String())
	}
}

func (f *fixture) mustRefuse(code int, body string, layer string) {
	f.t.Helper()
	if code != http.StatusForbidden {
		f.t.Fatalf("status %d: %s", code, body)
	}
	if got := f.lastDetail(eventPasskeyFailed); !strings.Contains(got, layer) {
		f.t.Fatalf("refused by %q, want %q", got, layer)
	}
}

func TestApproveRunsOnce(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	var runs atomic.Int64
	f.replaceNoop(func(_ context.Context, r request) error {
		runs.Add(1)
		if got := f.state(r.id); got != "executed/running" {
			t.Errorf("the side effect ran in state %s", got)
		}
		return nil
	})
	c := f.browser().login()
	id := c.create("testing")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	if o.PublicKey.UserVerification != "required" || o.PublicKey.RPID != Host ||
		len(o.PublicKey.AllowCredentials) != 2 {
		t.Fatalf("options: %+v", o)
	}
	w := c.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
	if w.Code != http.StatusOK {
		t.Fatalf("approve: %d %s\n%s", w.Code, w.Body, f.logs.String())
	}
	f.mustState(id, "executed/ok")
	if runs.Load() != 1 {
		t.Fatalf("ran %d times", runs.Load())
	}
	e := f.events(eventRequestApproved)
	if len(e) != 1 || e[0]["credential_label"] != "phone" || e[0]["request_id"] != id {
		t.Fatalf("log: %v", e)
	}
	if body := c.get(path).Body.String(); !strings.Contains(body, "approved with phone") {
		t.Fatal("the page does not name the passkey")
	}
}

func TestActionFailureIsFinal(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		err  error
		want string
	}{
		"reason":  {fmt.Errorf("token=hunter2: %w", actionError("the target refused")), "the target refused"},
		"timeout": {fmt.Errorf("token=hunter2: %w", context.DeadlineExceeded), "the action timed out"},
		"other":   {errors.New("token=hunter2"), "the action failed with *errors.errorString, its text is withheld"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			f.replaceNoop(func(context.Context, request) error { return c.err })
			b := f.browser().login()
			id := b.create("")
			if err := b.approval(id, f.phone).run(); err != nil {
				t.Fatal(err)
			}
			f.mustState(id, "executed/failed")
			if got := f.lastDetail(eventRequestFinished); got != c.want {
				t.Fatalf("detail is %q, want %q", got, c.want)
			}
			if n := f.count("SELECT count(*) FROM audit WHERE event LIKE '%' || ? || '%'", c.want); n != 1 {
				t.Fatalf("%d audit rows hold the reason", n)
			}
			leaked := f.count("SELECT count(*) FROM audit WHERE event LIKE '%hunter2%'")
			if leaked != 0 || strings.Contains(f.logs.String(), "hunter2") {
				t.Fatal("the raw error text was recorded")
			}
		})
	}
}

func (f *fixture) replaceNoop(run func(context.Context, request) error) {
	noop := f.b.actions["noop"]
	noop.run = run
	f.b.actions["noop"] = noop
}

func rehash(f *fixture, id string) {
	f.t.Helper()
	err := f.b.store.tx(f.t.Context(), func(ctx context.Context, tx *txn) error {
		r, err := tx.request(ctx, id)
		if err != nil {
			return err
		}
		digest, err := r.computeDigest()
		if err != nil {
			return err
		}
		return tx.one(ctx, "UPDATE requests SET digest = ? WHERE id = ?", digest, id)
	})
	if err != nil {
		f.t.Fatal(err)
	}
}

type alteration struct {
	statement  string
	consistent bool
}

func (a alteration) apply(f *fixture, id string) {
	f.t.Helper()
	f.exec(a.statement, id)
	if a.consistent {
		rehash(f, id)
	}
}

func alterations() map[string]alteration {
	statements := map[string]string{
		"params":         `UPDATE requests SET params = replace(params, '"action_version":1', '"action_version":2') WHERE id = ?`,
		"params, extra":  `UPDATE requests SET params = '{"a":1,' || substr(params, 2) WHERE id = ?`,
		"params, double": `UPDATE requests SET params = '{"action_version":1,' || substr(params, 2) WHERE id = ?`,
		"target_hosts":   `UPDATE requests SET target_hosts = '["minz-unifi-0"]' WHERE id = ?`,
		"expires_at":     `UPDATE requests SET expires_at = expires_at + 60 WHERE id = ?`,
		"review":         `UPDATE requests SET review = replace(review, 'nothing', 'little') WHERE id = ?`,
		"reason":         `UPDATE requests SET reason = 'something else' WHERE id = ?`,
		"nonce":          `UPDATE requests SET nonce = zeroblob(32) WHERE id = ?`,
	}
	out := map[string]alteration{}
	for name, statement := range statements {
		out[name] = alteration{statement, false}
		if name != "params, double" {
			out[name+" with a matching digest"] = alteration{statement, true}
		}
	}
	return out
}

func (f *fixture) mustHaveNoCeremony() {
	f.t.Helper()
	if n := f.count("SELECT count(*) FROM ceremonies"); n != 0 {
		f.t.Fatalf("%d ceremonies", n)
	}
}

func TestAlteredAfterThePage(t *testing.T) {
	t.Parallel()
	for name, change := range alterations() {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			c := f.browser().login()
			id := c.create("why")
			path := "/r/" + id
			shown := c.shownDigest(path)
			change.apply(f, id)
			w := c.json(path+"/options", map[string]string{"digest": shown})
			if w.Code != http.StatusForbidden && w.Code != http.StatusConflict {
				t.Fatalf("options: %d %s", w.Code, w.Body)
			}
			f.mustState(id, "pending")
			f.mustHaveNoCeremony()
		})
	}
}

func TestAlteredAfterTheOptions(t *testing.T) {
	t.Parallel()
	for name, change := range alterations() {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			c := f.browser().login()
			id := c.create("why")
			path := "/r/" + id
			o := c.offer(path, c.shownDigest(path))
			change.apply(f, id)
			w := c.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
			f.mustRefuse(w.Code, w.Body.String(), errAltered.Error())
			f.mustState(id, "pending")
			f.mustHaveNoCeremony()
		})
	}
}

func TestAlteredAfterApprovalDoesNotRun(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	f.exec("UPDATE requests SET state = 'approved', target_hosts = '[\"minz-pki-0\"]' WHERE id = ?", id)
	if err := f.b.execute(t.Context(), id); !errors.Is(err, errAltered) {
		t.Fatalf("got %v", err)
	}
	f.mustState(id, "approved")
	rehash(f, id)
	if err := f.b.execute(t.Context(), id); !errors.Is(err, errDenied) {
		t.Fatalf("got %v", err)
	}
	f.mustState(id, "approved")
	if len(f.events(eventExecutionRefused)) != 2 {
		t.Fatal("the refusals are not logged")
	}
}

func TestAssertionChecks(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		twist twist
		layer string
	}{
		"UV clear":              {twist{flags: func(b byte) byte { return b &^ 0x04 }}, "user verification"},
		"UP clear":              {twist{flags: func(b byte) byte { return b &^ 0x01 }}, "user presence"},
		"other origin":          {twist{clientData: func(m map[string]any) { m["origin"] = "https://auth.minz1.com" }}, "wrong origin"},
		"origin in capitals":    {twist{clientData: func(m map[string]any) { m["origin"] = "https://BROKER.minz1.com" }}, "wrong origin"},
		"origin with port":      {twist{clientData: func(m map[string]any) { m["origin"] = Origin + ":443" }}, "wrong origin"},
		"origin with slash":     {twist{clientData: func(m map[string]any) { m["origin"] = Origin + "/" }}, "wrong origin"},
		"no origin":             {twist{clientData: func(m map[string]any) { delete(m, "origin") }}, "wrong origin"},
		"cross-origin":          {twist{clientData: func(m map[string]any) { m["crossOrigin"] = true }}, "cross-origin"},
		"top origin":            {twist{clientData: func(m map[string]any) { m["topOrigin"] = Origin }}, "embedded"},
		"create type":           {twist{clientData: func(m map[string]any) { m["type"] = "webauthn.create" }}, "ceremony type"},
		"other challenge":       {twist{clientData: func(m map[string]any) { m["challenge"] = b64(randomBytes(32)) }}, "challenge"},
		"duplicate client data": {twist{rawClient: func(b []byte) []byte { return append([]byte(`{"origin":"https://evil",`), b[1:]...) }}, "duplicate key"},
		"other relying party":   {twist{rpID: "minz1.com"}, "other relying party"},
		"broken signature":      {twist{signature: func(b []byte) []byte { b[len(b)-1] ^= 1; return b }}, "signature"},
		"unpinned credential":   {twist{id: randomBytes(20)}, "not pinned"},
		"BE differs":            {twist{flags: func(b byte) byte { return b &^ 0x18 }}, "Backup Eligible"},
		"BS without BE":         {twist{flags: func(b byte) byte { return b &^ 0x08 }}, "ackup"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			b := f.browser().login()
			id := b.create("")
			path := "/r/" + id
			o := b.offer(path, b.shownDigest(path))
			w := b.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, c.twist))
			f.mustRefuse(w.Code, w.Body.String(), c.layer)
			f.mustState(id, "pending")
			w = b.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
			f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
			f.mustState(id, "pending")
		})
	}
}

func TestUnpinnedKeyWithItsOwnID(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	stranger := newSoftKey("stranger", true)
	w := c.finish(path+"/approve", o, stranger.assert(o.PublicKey.Challenge, twist{}))
	f.mustRefuse(w.Code, w.Body.String(), "not pinned")

	o = c.offer(path, c.shownDigest(path))
	w = c.finish(path+"/approve", o, stranger.assert(o.PublicKey.Challenge, twist{id: f.phone.id}))
	f.mustRefuse(w.Code, w.Body.String(), "signature")
	f.mustState(id, "pending")
}

func TestUserHandleMustMatch(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	made := f.phone.assert(o.PublicKey.Challenge, twist{})
	made.Response.UserHandle = b64([]byte("somebody"))
	w := c.finish(path+"/approve", o, made)
	f.mustRefuse(w.Code, w.Body.String(), "User handle")

	o = c.offer(path, c.shownDigest(path))
	made = f.phone.assert(o.PublicKey.Challenge, twist{})
	made.Response.UserHandle = b64(f.b.passkeys.handle)
	w = c.finish(path+"/approve", o, made)
	if w.Code != http.StatusOK {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
}

func TestSignatureCounter(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	try := func(count uint32) (string, int) {
		id := c.create("")
		path := "/r/" + id
		o := c.offer(path, c.shownDigest(path))
		f.yubi.count = count
		w := c.finish(path+"/approve", o, f.yubi.assert(o.PublicKey.Challenge, twist{}))
		return id, w.Code
	}
	if id, code := try(10); code != http.StatusOK || f.state(id) != "executed/ok" {
		t.Fatalf("first use: %d", code)
	}
	for _, count := range []uint32{10, 9, 0} {
		id, code := try(count)
		if code != http.StatusForbidden || f.state(id) != "pending" {
			t.Fatalf("counter %d: status %d, %s", count, code, f.state(id))
		}
		if got := f.lastDetail(eventPasskeyFailed); got != errCounter.Error() {
			t.Fatalf("counter %d: refused by %q", count, got)
		}
		if n := f.count("SELECT sign_count FROM passkey_counters WHERE credential_id = ?", b64(f.yubi.id)); n != 10 {
			t.Fatalf("stored counter is %d", n)
		}
		c.form("/r/"+id+"/deny", nil)
	}
	if _, code := try(11); code != http.StatusOK {
		t.Fatalf("increased counter: %d", code)
	}
}

func TestWrongSubjectAndReplay(t *testing.T) {
	t.Parallel()
	t.Run("another request", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		f.exec("INSERT INTO agents (id) VALUES ('other')")
		c := f.browser().login()
		first := c.create("")
		made, err := f.b.createRequest(t.Context(), "other", "noop", "", "test")
		if err != nil {
			t.Fatal(err)
		}
		a := c.offer("/r/"+first, c.shownDigest("/r/"+first))
		b := c.offer("/r/"+made.id, c.shownDigest("/r/"+made.id))
		w := c.finish("/r/"+made.id+"/approve", b, f.phone.assert(a.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "challenge")
		w = c.finish("/r/"+made.id+"/approve", a, f.phone.assert(a.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "other subject")
		f.mustState(first, "pending")
		f.mustState(made.id, "pending")
	})
	t.Run("unfreeze against approve", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		f.exec("INSERT INTO agents (id, frozen_at, freeze_id) VALUES ('other', 1, 'frz_x')")
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		approve := c.offer(path, c.shownDigest(path))
		digest := must(agent{id: "other", freezeID: nullString("frz_x")}.digest())
		unfreeze := c.offer("/agents/other/unfreeze", hex.EncodeToString(digest))

		w := c.finish(path+"/approve", unfreeze, f.phone.assert(unfreeze.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "other subject")
		w = c.finish("/agents/other/unfreeze", approve, f.phone.assert(approve.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "other subject")

		approve = c.offer(path, c.shownDigest(path))
		unfreeze = c.offer("/agents/other/unfreeze", hex.EncodeToString(digest))
		w = c.finish(path+"/approve", approve, f.phone.assert(unfreeze.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "challenge")
		f.mustState(id, "pending")
		if n := f.count("SELECT count(*) FROM agents WHERE id = 'other' AND frozen_at IS NOT NULL"); n != 1 {
			t.Fatal("the agent was unfrozen")
		}
	})
	t.Run("registration against approve", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		var o offer
		decode(t, c.json("/enroll/options", map[string]string{}), &o)
		w := c.finish("/r/"+id+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "other subject")
		f.mustState(id, "pending")
	})
	t.Run("replayed", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		o := c.offer(path, c.shownDigest(path))
		made := f.phone.assert(o.PublicKey.Challenge, twist{})
		if w := c.finish(path+"/approve", o, made); w.Code != http.StatusOK {
			t.Fatalf("%d %s", w.Code, w.Body)
		}
		w := c.finish(path+"/approve", o, made)
		f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
		if n := len(f.events(eventRequestExecuted)); n != 1 {
			t.Fatalf("executed %d times", n)
		}
	})
	t.Run("replaced", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		old := c.offer(path, c.shownDigest(path))
		fresh := c.offer(path, c.shownDigest(path))
		if n := f.count("SELECT count(*) FROM ceremonies"); n != 1 {
			t.Fatalf("%d ceremonies", n)
		}
		w := c.finish(path+"/approve", old, f.phone.assert(old.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
		f.mustState(id, "pending")
		w = c.finish(path+"/approve", fresh, f.phone.assert(fresh.PublicKey.Challenge, twist{}))
		if w.Code != http.StatusOK {
			t.Fatalf("%d %s", w.Code, w.Body)
		}
	})
	t.Run("expired ceremony", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		o := c.offer(path, c.shownDigest(path))
		f.advance(ceremonyLifetime + time.Second)
		w := c.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "expired")
		f.mustState(id, "pending")
	})
	t.Run("expired request", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		f.advance(requestLifetime - time.Minute)
		o := c.offer(path, c.shownDigest(path))
		f.advance(time.Minute)
		w := c.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
		f.mustState(id, "expired")
	})
	t.Run("another session", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c, other := f.browser().login(), f.browser().login()
		id := c.create("")
		path := "/r/" + id
		o := c.offer(path, c.shownDigest(path))
		made := f.phone.assert(o.PublicKey.Challenge, twist{})
		w := other.finish(path+"/approve", o, made)
		f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
		theirs := other.offer(path, other.shownDigest(path))
		w = other.finish(path+"/approve", theirs, made)
		f.mustRefuse(w.Code, w.Body.String(), "challenge")
		f.mustState(id, "pending")
		w = c.finish(path+"/approve", o, made)
		if w.Code != http.StatusOK {
			t.Fatalf("own session: %d %s", w.Code, w.Body)
		}
	})
	t.Run("after a new freeze", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		c.form("/agents/owner/freeze", nil)
		o := c.offer("/agents/owner/unfreeze", c.shownDigest("/"))
		if w := c.unfreeze(f.yubi); w.Code != http.StatusOK {
			t.Fatalf("%d %s", w.Code, w.Body)
		}
		c.form("/agents/owner/freeze", nil)
		w := c.finish("/agents/owner/unfreeze", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
	})
}

type contestant struct {
	name string
	run  func() error
}

func race(contestants ...contestant) []error {
	errs := make([]error, len(contestants))
	start := make(chan struct{})
	var wg sync.WaitGroup
	for i, c := range contestants {
		wg.Go(func() {
			<-start
			errs[i] = c.run()
		})
	}
	close(start)
	wg.Wait()
	return errs
}

func (c *browser) approval(id string, k *softKey) contestant {
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	made := k.assert(o.PublicKey.Challenge, twist{})
	return contestant{"approve", func() error {
		if w := c.finish(path+"/approve", o, made); w.Code != http.StatusOK {
			return errors.New(w.Body.String())
		}
		return nil
	}}
}

func terminalEvents(f *fixture, id string) (int, int) {
	count := func(name eventName) int {
		n := 0
		for _, e := range f.events(name) {
			if e["request_id"] == id {
				n++
			}
		}
		return n
	}
	ended := count(eventRequestDenied) + count(eventRequestExpired) + count(eventRequestFrozen)
	return count(eventRequestApproved), ended + count(eventRequestFinished)
}

func TestTwoApprovalsAtOnce(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	var runs atomic.Int64
	f.replaceNoop(func(context.Context, request) error { runs.Add(1); return nil })
	a, b := f.browser().login(), f.browser().login()
	for i := range 25 {
		id := a.create("")
		first := a.approval(id, f.phone)
		contestants := []contestant{first, b.approval(id, f.yubi)}
		if i%2 == 0 {
			contestants = append(contestants, first)
		}
		wins := 0
		for _, err := range race(contestants...) {
			if err == nil {
				wins++
			}
		}
		f.yubi.count++
		approved, closed := terminalEvents(f, id)
		if wins != 1 || approved != 1 || closed != 1 || f.state(id) != "executed/ok" || runs.Load() != int64(i+1) {
			t.Fatalf("round %d: %d wins, %d approvals, %d ends, %s, %d runs",
				i, wins, approved, closed, f.state(id), runs.Load())
		}
	}
}

type rival struct {
	run   func(f *fixture, id string) error
	after func(f *fixture, c *browser)
	state string
}

func (o rival) race(f *fixture, c *browser, first bool) {
	f.t.Helper()
	id := c.create("")
	contestants := []contestant{c.approval(id, f.phone), {"rival", func() error { return o.run(f, id) }}}
	if first {
		contestants[0], contestants[1] = contestants[1], contestants[0]
	}
	race(contestants...)
	state := f.state(id)
	approved, closed := terminalEvents(f, id)
	won := state == "executed/ok" && approved == 1
	if closed != 1 || (!won && state != o.state) {
		f.t.Fatalf("%s, %d approvals, %d ends", state, approved, closed)
	}
	if n := len(f.events(eventInternalError)); n != 0 {
		f.t.Fatalf("%d internal errors: %s", n, f.lastDetail(eventInternalError))
	}
	o.after(f, c)
}

func TestApproveAgainst(t *testing.T) {
	t.Parallel()
	for name, other := range map[string]rival{
		"deny": {
			run: func(f *fixture, id string) error {
				_, err := f.b.deny(f.t.Context(), id, "test")
				return err
			},
			after: func(*fixture, *browser) {},
			state: "denied",
		},
		"freeze": {
			run:   func(f *fixture, _ string) error { return f.b.freeze(f.t.Context(), ownerID, "test") },
			after: func(f *fixture, _ *browser) { f.exec("UPDATE agents SET frozen_at = NULL, freeze_id = NULL") },
			state: "frozen",
		},
		"expiry": {
			run: func(f *fixture, _ string) error {
				f.advance(requestLifetime + time.Second)
				return f.b.sweep(f.t.Context())
			},
			after: func(_ *fixture, c *browser) { c.login() },
			state: "expired",
		},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			c := f.browser().login()
			for i := range 25 {
				other.race(f, c, i%2 == 0)
			}
		})
	}
}

func TestDecidedRequestsStayDecided(t *testing.T) {
	t.Parallel()
	for state, finish := range map[string]func(*fixture, *browser, string) error{
		"denied": func(_ *fixture, c *browser, id string) error {
			c.form("/r/"+id+"/deny", nil)
			return nil
		},
		"expired": func(f *fixture, _ *browser, _ string) error {
			f.advance(requestLifetime)
			return f.b.sweep(f.t.Context())
		},
		"frozen": func(f *fixture, c *browser, _ string) error {
			c.form("/agents/owner/freeze", nil)
			if w := c.unfreeze(f.phone); w.Code != http.StatusOK {
				return fmt.Errorf("unfreeze: %d %s", w.Code, w.Body)
			}
			return nil
		},
		"executed/ok": func(f *fixture, c *browser, id string) error { return c.approval(id, f.phone).run() },
	} {
		t.Run(state, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			c := f.browser().login()
			id := c.create("")
			path := "/r/" + id
			shown := c.shownDigest(path)
			if err := finish(f, c, id); err != nil {
				t.Fatal(err)
			}
			f.mustState(id, state)
			if w := c.json(path+"/options", map[string]string{"digest": shown}); w.Code != http.StatusConflict {
				t.Fatalf("options: %d", w.Code)
			}
			if w := c.form(path+"/deny", nil); w.Code != http.StatusConflict {
				t.Fatalf("deny: %d", w.Code)
			}
			c.form("/agents/owner/freeze", nil)
			f.advance(time.Hour)
			if err := f.b.sweep(t.Context()); err != nil {
				t.Fatal(err)
			}
			f.mustState(id, state)
		})
	}
}

func TestFrozenRequester(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	c.form("/agents/owner/freeze", nil)
	before := f.count("SELECT count(*) FROM audit")
	if w := c.form("/agents/owner/freeze", nil); w.Code != http.StatusSeeOther {
		t.Fatalf("second freeze: %d", w.Code)
	}
	if f.count("SELECT count(*) FROM audit") != before {
		t.Fatal("a second freeze changed something")
	}
	if w := c.form("/requests/noop", nil); w.Code != http.StatusConflict {
		t.Fatalf("create while frozen: %d", w.Code)
	}
	if w := c.unfreeze(f.phone); w.Code != http.StatusOK {
		t.Fatalf("unfreeze: %d %s", w.Code, w.Body)
	}
	c.create("")
	if w := c.form("/agents/nobody/freeze", nil); w.Code != http.StatusNotFound {
		t.Fatalf("unknown agent: %d", w.Code)
	}
}

func TestCreateLimits(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	for name, reason := range map[string]string{
		"too long":      strings.Repeat("a", maxReason+1),
		"line break":    "a\nb",
		"control":       "a\x1b[31m",
		"direction":     "a\u202eb",
		"invalid UTF-8": "a\xff",
	} {
		if w := c.form("/requests/noop", url.Values{"reason": {reason}}); w.Code != http.StatusBadRequest {
			t.Errorf("%s: %d", name, w.Code)
		}
	}
	id := c.create(strings.Repeat("é", maxReason))
	if w := c.form("/requests/noop", nil); w.Code != http.StatusConflict {
		t.Fatalf("second open request: %d", w.Code)
	}
	f.advance(requestLifetime)
	c.create("the first one has expired")
	f.mustState(id, "expired")
}

func TestCeiling(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	never := []string{"minz-attic-0", "minz-authentik-0", "minz-broker-0", "minz-home-nix-0", "minz-pki-0"}
	if !slices.Equal(DeniedHosts(), never) {
		t.Fatalf("the ceiling is %v, want %v", DeniedHosts(), never)
	}
	for _, host := range never {
		f.b.actions["bad"] = action{version: 1, targets: []string{"minz-unifi-0", host}}
		if _, err := f.b.createRequest(t.Context(), ownerID, "bad", "", "test"); !errors.Is(err, errDenied) {
			t.Fatalf("%s: %v", host, err)
		}
	}
	if n := f.count("SELECT count(*) FROM requests"); n != 0 {
		t.Fatalf("%d requests", n)
	}
	if n := len(f.events(eventDeniedTier)); n != len(DeniedHosts()) {
		t.Fatalf("%d log lines", n)
	}
	f.b.actions["good"] = action{version: 1, targets: []string{"minz-unifi-0"}}
	if _, err := f.b.createRequest(t.Context(), ownerID, "good", "", "test"); err != nil {
		t.Fatal(err)
	}
}

func TestDigestVector(t *testing.T) {
	t.Parallel()
	r := request{
		id:        "req_00000000000000000000000000",
		requester: ownerID,
		action:    "noop",
		params:    `{"action_version":1,"review_digest":"00"}`,
		targets:   `[]`,
		nonce:     make([]byte, 32),
		expires:   1800000000,
	}
	const payload = `{"action":"noop","canonical_params":{"action_version":1,"review_digest":"00"},"expires_at":1800000000,` +
		`"request_id":"req_00000000000000000000000000","requester_id":"owner",` +
		`"single_use_nonce":"0000000000000000000000000000000000000000000000000000000000000000","target_hosts":[]}`
	if got, want := must(
		r.computeDigest(),
	), hash(
		[]byte("minz1.com/broker/v1/request\x00"+payload),
	); hex.EncodeToString(
		got,
	) != hex.EncodeToString(
		want,
	) {
		t.Fatalf("got %x, want %x", got, want)
	}
	c := ceremony{decision: decisionApprove, digest: []byte{1}, nonce: []byte{2}, expires: 5}
	s := &store{generation: []byte{3}}
	want := hash(
		[]byte(
			"minz1.com/broker/v1/approve\x00" + `{"ceremony_nonce":"02","expires_at":5,"generation":"03","session_id_hash":"04","subject_digest":"01"}`,
		),
	)
	if got := must(s.challenge(c, session{idHash: []byte{4}})); hex.EncodeToString(got) != hex.EncodeToString(want) {
		t.Fatalf("got %x, want %x", got, want)
	}
	if _, err := canon.ParseCanonical([]byte(payload)); err != nil {
		t.Fatal(err)
	}
}

func TestRefusedApprovalLeavesTheCounterAlone(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	approval := c.approval(id, f.yubi)
	f.exec("UPDATE agents SET frozen_at = 1, freeze_id = 'frz_x' WHERE id = 'owner'")
	if approval.run() == nil {
		t.Fatal("approved for a frozen agent")
	}
	f.mustState(id, "pending")
	if n := f.count("SELECT sign_count FROM passkey_counters WHERE credential_id = ?", b64(f.yubi.id)); n != 0 {
		t.Fatalf("the counter moved to %d", n)
	}
	if n := f.count("SELECT count(*) FROM ceremonies"); n != 0 {
		t.Fatalf("%d ceremonies", n)
	}
	if len(f.events(eventRequestApproved)) != 0 || len(f.events(eventPasskeyFailed)) != 1 {
		t.Fatal("the log does not match")
	}
}
