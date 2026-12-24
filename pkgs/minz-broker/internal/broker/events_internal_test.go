package broker

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

var errDisk = errors.New("no space left on device")

type brokenWriter struct {
	out   strings.Builder
	fails []int
}

func (w *brokenWriter) Write(p []byte) (int, error) {
	if len(w.fails) == 0 {
		return w.out.Write(p)
	}
	kept := w.fails[0]
	w.fails = w.fails[1:]
	w.out.Write(p[:kept])
	return kept, errDisk
}

func (w *brokenWriter) lines(t *testing.T) []map[string]any {
	t.Helper()
	var out []map[string]any
	for line := range strings.Lines(w.out.String()) {
		var fields map[string]any
		if json.Unmarshal([]byte(line), &fields) == nil {
			delete(fields, "time")
			out = append(out, fields)
		}
	}
	return out
}

func TestLogFailuresAreReported(t *testing.T) {
	t.Parallel()
	first := event{name: eventRequestApproved, requestID: "req_x"}
	second := event{name: eventHeartbeat}
	lost := func(name eventName, detail string) map[string]any {
		return map[string]any{"event": string(eventLogFailed), "failed_event": string(name), "detail": detail}
	}
	for name, c := range map[string]struct {
		fails []int
		want  []map[string]any
	}{
		"one write": {[]int{0}, []map[string]any{
			lost(first.name, "1 lost: "+errDisk.Error()), {"event": "heartbeat"},
		}},
		"until the next event": {[]int{0, 0}, []map[string]any{
			lost(first.name, "1 lost: "+errDisk.Error()), {"event": "heartbeat"},
		}},
		"both events": {[]int{0, 0, 0, 0}, []map[string]any{
			lost(second.name, "2 lost: "+errDisk.Error()),
		}},
		"half a line": {[]int{5}, []map[string]any{
			lost(first.name, "1 lost: "+errDisk.Error()), {"event": "heartbeat"},
		}},
		"half a line, then nothing": {[]int{5, 0}, []map[string]any{
			lost(first.name, "1 lost: "+errDisk.Error()), {"event": "heartbeat"},
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			w := &brokenWriter{fails: c.fails}
			log := NewEventLog(w, time.Now)
			log.emit(first, nil)
			log.emit(second, nil)
			got, want := must(json.Marshal(w.lines(t))), must(json.Marshal(c.want))
			if string(got) != string(want) {
				t.Fatalf("got %s, want %s", got, want)
			}
			if log.lost.count != 0 || log.torn {
				t.Fatalf("still pending: %+v, torn %t", log.lost, log.torn)
			}
		})
	}
}

func TestSessionEventsAreLogged(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	if n := len(f.events(eventSessionCreated)); n != 1 {
		t.Fatalf("%d session_created events", n)
	}
	c.callback("x", "y")
	if got := f.lastDetail(eventLoginFailed); !strings.Contains(got, errSignIn.Error()) {
		t.Fatalf("login_failed: %q", got)
	}
	c.csrf = "wrong"
	c.form("/auth/logout", nil)
	if got := f.lastDetail(eventHTTPRefused); got != "/auth/logout: wrong CSRF value" {
		t.Fatalf("http_refused: %q", got)
	}
	if n := len(f.events(eventSessionEnded)); n != 0 {
		t.Fatal("a refused sign-out ended the session")
	}
	c.get("/")
	c.form("/auth/logout", nil)
	if e := f.events(eventSessionEnded); len(e) != 1 || e[0]["chain"] == nil || e[0]["source"] == nil {
		t.Fatalf("session_ended: %v", e)
	}
}

func TestPasskeyEventsAreLogged(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	c.enrol(newSoftKey("x", true), "spare", twist{})
	if e := f.events(eventPasskeyPrinted); len(e) != 1 || e[0]["credential_label"] != "spare" {
		t.Fatalf("passkey_printed: %v", e)
	}
	c.form("/agents/owner/freeze", nil)
	if e := f.events(eventAgentFrozen); len(e) != 1 || e[0]["requester"] != ownerID {
		t.Fatalf("agent_frozen: %v", e)
	}
	c.unfreeze(f.phone)
	e := f.events(eventAgentUnfrozen)
	if len(e) != 1 || e[0]["credential_label"] != "phone" || e[0]["requester"] != ownerID {
		t.Fatalf("agent_unfrozen: %v", e)
	}
}

func TestInternalErrorsStayInTheLog(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	f.exec("ALTER TABLE agents RENAME TO agents_gone")
	w := c.get("/")
	if w.Code != http.StatusInternalServerError || !strings.Contains(w.Body.String(), internalError) ||
		strings.Contains(w.Body.String(), "agents") {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	if got := f.lastDetail(eventInternalError); !strings.Contains(got, "GET /: ") || !strings.Contains(got, "agents") {
		t.Fatalf("internal_error: %q", got)
	}
	w = httptest.NewRecorder()
	f.b.render(w, http.StatusOK, "no such page", pageData{})
	if w.Code != http.StatusInternalServerError || !strings.Contains(f.lastDetail(eventInternalError), "no such page") {
		t.Fatalf("%d, %s", w.Code, f.lastDetail(eventInternalError))
	}
	w = httptest.NewRecorder()
	f.b.writeJSON(w, http.StatusOK, func() {})
	if w.Code != http.StatusInternalServerError || !strings.Contains(f.lastDetail(eventInternalError), "json") {
		t.Fatalf("%d, %s", w.Code, f.lastDetail(eventInternalError))
	}
}

func TestStartUpEvents(t *testing.T) {
	t.Parallel()
	f := &fixture{t: t, logs: newSyncBuffer()}
	out := NewEventLog(f.logs, time.Now)
	out.Fatal(errDisk)
	out.APIUnserved()
	if got := f.lastDetail(eventStartFailed); got != errDisk.Error() {
		t.Fatalf("start_failed: %q", got)
	}
	if len(f.events(eventAPIListenerClosed)) != 1 {
		t.Fatal("api_listener_closed is missing")
	}
}

func TestRestartIsAudited(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	c.form("/r/"+id+"/deny", nil)
	id = c.create("")
	f.restart()
	for _, c := range []struct {
		name eventName
		want int
	}{
		{eventStarted, 2},
		{eventCertificateLoaded, 2},
		{eventRequestCreated, 2},
		{eventRequestDenied, 1},
		{eventRequestExpired, 1},
	} {
		if n := len(f.events(c.name)); n != c.want {
			t.Errorf("%d %s events, want %d", n, c.name, c.want)
		}
	}
	if e := f.events(eventRequestExpired); e[0]["request_id"] != id || e[0]["detail"] != "restart" {
		t.Fatalf("request_expired: %v", e)
	}
}
