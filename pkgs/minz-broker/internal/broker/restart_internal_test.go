package broker

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func nullString(s string) sql.NullString { return sql.NullString{String: s, Valid: true} }

func decode(t *testing.T, w *httptest.ResponseRecorder, into any) {
	t.Helper()
	if w.Code != http.StatusOK {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	if err := json.Unmarshal(w.Body.Bytes(), into); err != nil {
		t.Fatal(err)
	}
}

func (f *fixture) mustBeClean() {
	f.t.Helper()
	for _, query := range []string{
		"SELECT count(*) FROM sessions",
		"SELECT count(*) FROM ceremonies",
		"SELECT count(*) FROM oidc_transactions",
		"SELECT count(*) FROM requests WHERE state IN ('pending','approved')",
	} {
		if n := f.count(query); n != 0 {
			f.t.Fatalf("%s is %d", query, n)
		}
	}
}

func TestRestartBetweenOptionsAndApproval(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	made := f.phone.assert(o.PublicKey.Challenge, twist{})
	f.restart()
	f.mustBeClean()
	if w := c.finish(path+"/approve", o, made); w.Code != http.StatusUnauthorized {
		t.Fatalf("old session: %d %s", w.Code, w.Body)
	}
	again := f.browser().login()
	w := again.finish(path+"/approve", o, made)
	f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
	f.mustState(id, "expired")
	if n := f.count("SELECT count(*) FROM generations"); n != 2 {
		t.Fatalf("%d generations", n)
	}
}

func copyState(t *testing.T, from, to string) {
	t.Helper()
	if err := os.CopyFS(to, os.DirFS(from)); err != nil {
		t.Fatal(err)
	}
}

func TestSnapshotRestore(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	made := f.phone.assert(o.PublicKey.Challenge, twist{})
	f.browser().get("/auth/login")
	snapshot := t.TempDir()
	copyState(t, f.config.StateDir, snapshot)
	if w := c.finish(path+"/approve", o, made); w.Code != http.StatusOK {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	if err := f.b.Close(); err != nil {
		t.Fatal(err)
	}

	raw, err := sql.Open("sqlite", "file:"+filepath.Join(snapshot, databaseFile))
	if err != nil {
		t.Fatal(err)
	}
	var open int
	err = raw.QueryRow(`SELECT (SELECT count(*) FROM requests WHERE state = 'pending') + (SELECT count(*) FROM sessions)
		+ (SELECT count(*) FROM ceremonies) + (SELECT count(*) FROM oidc_transactions)`).Scan(&open)
	raw.Close()
	if err != nil || open != 4 {
		t.Fatalf("the snapshot holds %d open rows, want 4: %v", open, err)
	}

	f.config.StateDir = snapshot
	f.start()
	f.mustBeClean()
	f.mustState(id, "expired")
	if w := c.finish(path+"/approve", o, made); w.Code != http.StatusUnauthorized {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	w := f.browser().login().finish(path+"/approve", o, made)
	f.mustRefuse(w.Code, w.Body.String(), errCeremony.Error())
	f.mustState(id, "expired")
}

func TestReturnedRowsDoNotBringTheChallengeBack(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	made := f.phone.assert(o.PublicKey.Challenge, twist{})
	var session, nonce, digest []byte
	var expires int64
	if err := f.b.store.db.QueryRow("SELECT session_id_hash, ceremony_nonce, subject_digest, expires_at FROM ceremonies").
		Scan(&session, &nonce, &digest, &expires); err != nil {
		t.Fatal(err)
	}
	f.restart()
	now := f.now().Unix()
	generation := f.b.store.generationHash
	c.csrf = f.b.store.csrf(session)
	f.exec(
		"INSERT INTO sessions VALUES (?, ?, ?, ?, ?, ?)",
		session,
		testSubject,
		hash([]byte(c.csrf)),
		generation,
		now,
		now,
	)
	f.exec("UPDATE requests SET state = 'pending' WHERE id = ?", id)
	f.exec(
		"INSERT INTO ceremonies VALUES (?, ?, ?, 'approve', ?, ?, ?, ?, ?)",
		o.Ceremony,
		session,
		testSubject,
		id,
		digest,
		nonce,
		generation,
		expires,
	)
	w := c.finish(path+"/approve", o, made)
	f.mustRefuse(w.Code, w.Body.String(), "challenge")
	f.mustState(id, "pending")
}

func (f *fixture) age(table string) {
	f.t.Helper()
	other := hash([]byte("another process"))
	f.exec("INSERT INTO generations (generation_hash, started_at) VALUES (?, 1)", other)
	f.exec("UPDATE "+table+" SET generation_hash = ?", other)
}

func TestRowsOfAnotherGenerationAreRefused(t *testing.T) {
	t.Parallel()
	t.Run("session", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		f.age("sessions")
		if w := c.get("/"); w.Code != http.StatusSeeOther {
			t.Fatalf("status %d", w.Code)
		}
	})
	t.Run("sign-in", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser()
		state, code := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
		f.age("oidc_transactions")
		f.mustNotSignIn(c, c.callback(state, code))
		if f.idp.exchanges.Load() != 0 {
			t.Fatal("the code was exchanged")
		}
	})
	t.Run("ceremony", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		c := f.browser().login()
		id := c.create("")
		path := "/r/" + id
		o := c.offer(path, c.shownDigest(path))
		f.age("ceremonies")
		w := c.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
		f.mustRefuse(w.Code, w.Body.String(), "other generation")
		f.mustState(id, "pending")
	})
}

func TestSessionWithAnotherCSRFHashIsRefused(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	f.exec("UPDATE sessions SET csrf_hash = zeroblob(32)")
	if w := c.get("/"); w.Code != http.StatusSeeOther {
		t.Fatalf("status %d", w.Code)
	}
}

func TestRunningBecomesUnknown(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	f.exec("UPDATE requests SET state = 'executed', outcome = 'running' WHERE id = ?", id)
	f.restart()
	f.mustState(id, "executed/unknown")
	if n := len(f.events(eventRequestFinished)); n != 0 {
		t.Fatal("the action ran again")
	}
}

func TestCountersAndFreezeSurviveRestart(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	if err := c.approval(c.create(""), f.yubi).run(); err != nil {
		t.Fatal(err)
	}
	c.form("/agents/owner/freeze", nil)
	f.restart()
	if n := f.count("SELECT sign_count FROM passkey_counters WHERE credential_id = ?", b64(f.yubi.id)); n != 10 {
		t.Fatalf("counter is %d", n)
	}
	if n := f.count("SELECT count(*) FROM agents WHERE frozen_at IS NOT NULL"); n != 1 {
		t.Fatal("the restart ended the freeze")
	}
}

func TestAuditChain(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	if err := c.approval(c.create(""), f.phone).run(); err != nil {
		t.Fatal(err)
	}
	c.form("/r/"+c.create("")+"/deny", nil)
	f.restart()
	rows, err := f.b.store.db.Query("SELECT seq, at, event, prev_hash, hash FROM audit ORDER BY seq")
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	previous := make([]byte, 32)
	var last []byte
	want := int64(0)
	for rows.Next() {
		var seq, at int64
		var body string
		var prev, chain []byte
		if err = rows.Scan(&seq, &at, &body, &prev, &chain); err != nil {
			t.Fatal(err)
		}
		want++
		if seq != want || !bytes.Equal(prev, previous) || !bytes.Equal(chain, must(auditHash(seq, at, body, prev))) {
			t.Fatalf("break at row %d", seq)
		}
		previous, last = chain, chain
	}
	if err = rows.Err(); err != nil {
		t.Fatal(err)
	}
	if want < 8 {
		t.Fatalf("only %d rows", want)
	}
	started := f.events(eventStarted)
	if len(started) != 2 || started[1]["chain"] != hex.EncodeToString(last) ||
		started[0]["chain"] == started[1]["chain"] {
		t.Fatalf("start-up events: %v", started)
	}
}

func TestNewerSchemaIsRefused(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	f.exec("PRAGMA user_version = 2")
	if err := f.b.Close(); err != nil {
		t.Fatal(err)
	}
	_, err := New(f.t.Context(), f.config, "test", NewEventLog(f.logs, f.now), f.now)
	if err == nil || !strings.Contains(err.Error(), "schema version") {
		t.Fatalf("got %v", err)
	}
	raw, err := sql.Open("sqlite", "file:"+filepath.Join(f.config.StateDir, databaseFile))
	if err != nil {
		t.Fatal(err)
	}
	if _, err = raw.Exec("PRAGMA user_version = 1"); err != nil {
		t.Fatal(err)
	}
	raw.Close()
	f.start()
}

func TestFailedTransactionLogsNothing(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	before := f.count("SELECT count(*) FROM audit")
	err := f.b.store.tx(t.Context(), func(ctx context.Context, tx *txn) error {
		if err := tx.audit(ctx, event{name: "ghost"}); err != nil {
			return err
		}
		return errRowCount
	})
	if !errors.Is(err, errRowCount) || f.count("SELECT count(*) FROM audit") != before || len(f.events("ghost")) != 0 {
		t.Fatalf("a rolled back event is visible: %v", err)
	}
}
