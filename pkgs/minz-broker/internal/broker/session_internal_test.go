package broker

import (
	"encoding/hex"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

func (c *browser) callback(state, code string) *httptest.ResponseRecorder {
	return c.get("/auth/callback?" + url.Values{"state": {state}, "code": {code}}.Encode())
}

func (f *fixture) mustNotSignIn(c *browser, w *httptest.ResponseRecorder) {
	f.t.Helper()
	if w.Code != http.StatusForbidden || c.cookies[sessionCookie] != "" {
		f.t.Fatalf("callback: %d, cookies %v", w.Code, c.cookies)
	}
	if n := f.count("SELECT count(*) FROM sessions"); n != 0 {
		f.t.Fatalf("%d sessions", n)
	}
}

func TestLoginRequest(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	w := c.get("/auth/login?return=/enroll")
	q := must(url.Parse(w.Header().Get("Location"))).Query()
	for key, want := range map[string]string{
		"code_challenge_method": "S256", "response_type": "code", "client_id": testClient, "redirect_uri": callback, "scope": "openid profile",
	} {
		if q.Get(key) != want {
			t.Errorf("%s is %q", key, q.Get(key))
		}
	}
	cookie := w.Result().Cookies()[0]
	if cookie.Name != "__Host-broker-login" || !cookie.Secure || !cookie.HttpOnly || cookie.Path != "/" ||
		cookie.Domain != "" ||
		cookie.SameSite != http.SameSiteLaxMode ||
		cookie.MaxAge != 600 {
		t.Fatalf("login cookie: %+v", cookie)
	}
	state, code := f.idp.authorize(w.Header().Get("Location"))
	w = c.callback(state, code)
	if w.Header().Get("Location") != "/enroll" {
		t.Fatalf("returned to %q", w.Header().Get("Location"))
	}
	var found *http.Cookie
	for _, cookie := range w.Result().Cookies() {
		if cookie.Name == sessionCookie {
			found = cookie
		}
	}
	if found == nil || !found.Secure || !found.HttpOnly || found.Path != "/" || found.Domain != "" ||
		found.SameSite != http.SameSiteLaxMode {
		t.Fatalf("session cookie: %+v", found)
	}
	if _, kept := c.cookies[loginCookie]; kept {
		t.Fatal("the login cookie is still there")
	}
}

func TestReturnPathStaysHere(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	for _, back := range []string{"https://evil.example/", "//evil.example", "/\\evil.example", "/auth/login", "/r/x", "/enroll\n"} {
		c := f.browser()
		w := c.get("/auth/login?" + url.Values{"return": {back}}.Encode())
		state, code := f.idp.authorize(w.Header().Get("Location"))
		if got := c.callback(state, code).Header().Get("Location"); got != "/" {
			t.Errorf("%q led to %q", back, got)
		}
	}
}

func TestCallbackReplayed(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	w := c.get("/auth/login")
	login := c.cookies[loginCookie]
	state, code := f.idp.authorize(w.Header().Get("Location"))
	if w = c.callback(state, code); w.Code != http.StatusSeeOther {
		t.Fatalf("%d", w.Code)
	}
	again := f.browser()
	again.cookies[loginCookie] = login
	w = again.callback(state, code)
	if w.Code != http.StatusForbidden || again.cookies[sessionCookie] != "" {
		t.Fatalf("replay: %d", w.Code)
	}
	if n := f.idp.exchanges.Load(); n != 1 {
		t.Fatalf("%d code exchanges", n)
	}
	if n := f.count("SELECT count(*) FROM sessions"); n != 1 {
		t.Fatalf("%d sessions", n)
	}
}

func TestCallbackWithAnotherBrowsersState(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	attacker, victim := f.browser(), f.browser()
	w := attacker.get("/auth/login")
	victim.get("/auth/login")
	state, code := f.idp.authorize(w.Header().Get("Location"))
	f.mustNotSignIn(victim, victim.callback(state, code))
	if f.idp.exchanges.Load() != 0 {
		t.Fatal("the code was exchanged")
	}
	if w = attacker.callback(state, code); w.Code != http.StatusSeeOther {
		t.Fatalf("the other browser used up the state: %d", w.Code)
	}
}

func TestCallbackWithoutLoginCookie(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	state, code := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
	other := f.browser()
	f.mustNotSignIn(other, other.callback(state, code))
	if f.idp.exchanges.Load() != 0 {
		t.Fatal("the code was exchanged")
	}
}

func TestCallbackTooLate(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	state, code := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
	f.advance(loginLifetime)
	f.mustNotSignIn(c, c.callback(state, code))
}

func TestCallbackAfterRestart(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	state, code := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
	f.restart()
	f.mustNotSignIn(c, c.callback(state, code))
}

func TestCallbackWithProviderError(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	state, _ := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
	f.mustNotSignIn(c, c.get("/auth/callback?error=access_denied&state="+state))
	if f.idp.exchanges.Load() != 0 {
		t.Fatal("an exchange without a code")
	}
}

func TestSessionIDChangesAtLogin(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	planted := b64(randomBytes(32))
	c.cookies[sessionCookie] = planted
	c.login()
	first := c.cookies[sessionCookie]
	if first == planted {
		t.Fatal("a planted ID became a session")
	}
	c.login()
	second := c.cookies[sessionCookie]
	if second == first {
		t.Fatal("the ID did not change")
	}
	if n := f.count("SELECT count(*) FROM sessions"); n != 1 {
		t.Fatalf("%d sessions", n)
	}
	for _, old := range []string{planted, first} {
		stale := f.browser()
		stale.cookies[sessionCookie] = old
		if w := stale.get("/"); w.Code != http.StatusSeeOther {
			t.Fatalf("an old ID still works: %d", w.Code)
		}
	}
	if n := f.count("SELECT count(*) FROM sessions WHERE id_hash = ?", must(json.Marshal(second))); n != 0 {
		t.Fatal("the ID is stored unhashed")
	}
}

func TestTokenClaims(t *testing.T) {
	t.Parallel()
	for name, change := range map[string]func(map[string]any){
		"issuer":            func(m map[string]any) { m["iss"] = "https://evil.example/" },
		"audience":          func(m map[string]any) { m["aud"] = "forgejo" },
		"azp":               func(m map[string]any) { m["azp"] = "forgejo" },
		"audiences, no azp": func(m map[string]any) { m["aud"] = []string{testClient, "forgejo"} },
		"expiry":            func(m map[string]any) { m["exp"] = time.Now().Add(-time.Minute).Unix() },
		"nonce":             func(m map[string]any) { m["nonce"] = "x" },
		"no nonce":          func(m map[string]any) { delete(m, "nonce") },
		"subject":           func(m map[string]any) { m["sub"] = "somebody" },
		"group":             func(m map[string]any) { m["groups"] = []string{"users"} },
		"no groups":         func(m map[string]any) { delete(m, "groups") },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			f.idp.change = change
			c := f.browser()
			state, code := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
			f.mustNotSignIn(c, c.callback(state, code))
			if f.idp.exchanges.Load() != 1 || f.idp.badRequest.Load() != 0 {
				t.Fatal("refused before the token was checked")
			}
		})
	}
	t.Run("azp is this client", func(t *testing.T) {
		t.Parallel()
		f := newFixture(t, nil)
		f.idp.change = func(m map[string]any) { m["azp"], m["aud"] = testClient, []string{testClient, "other"} }
		f.browser().login()
	})
}

func TestCodeFromAnotherLogin(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c, other := f.browser(), f.browser()
	state, _ := f.idp.authorize(c.get("/auth/login").Header().Get("Location"))
	_, code := f.idp.authorize(other.get("/auth/login").Header().Get("Location"))
	f.mustNotSignIn(c, c.callback(state, code))
	if f.idp.badRequest.Load() != 1 {
		t.Fatal("PKCE did not stop it")
	}
}

func TestSessionLifetime(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	f.advance(sessionIdle - 10*time.Second)
	if w := c.get("/"); w.Code != http.StatusOK {
		t.Fatalf("before the idle limit: %d", w.Code)
	}
	f.advance(sessionIdle)
	if w := c.get("/"); w.Code != http.StatusSeeOther {
		t.Fatalf("after the idle limit: %d", w.Code)
	}
	c.login()
	for range 5 {
		f.advance(10 * time.Minute)
		if w := c.get("/"); w.Code != http.StatusOK {
			t.Fatalf("active session: %d", w.Code)
		}
	}
	f.advance(10 * time.Minute)
	if w := c.get("/"); w.Code != http.StatusSeeOther {
		t.Fatalf("after an hour: %d", w.Code)
	}
}

func TestLogout(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	token := c.cookies[sessionCookie]
	if w := c.form("/auth/logout", nil); w.Code != http.StatusOK {
		t.Fatalf("%d", w.Code)
	}
	c.cookies[sessionCookie] = token
	if w := c.get("/"); w.Code != http.StatusSeeOther {
		t.Fatalf("the session survived: %d", w.Code)
	}
}

func TestSessionWithoutPasskey(t *testing.T) {
	t.Parallel()
	f := newFixture(t, func(c *Config) { c.Passkeys = []PasskeyConfig{} })
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	page := c.get(path)
	if page.Code != http.StatusOK || strings.Contains(page.Body.String(), "data-finish") {
		t.Fatalf("page: %d", page.Code)
	}
	var digest []byte
	if err := f.b.store.db.QueryRow("SELECT digest FROM requests WHERE id = ?", id).Scan(&digest); err != nil {
		t.Fatal(err)
	}
	body := map[string]string{"digest": hex.EncodeToString(digest)}
	if w := c.json(path+"/options", body); w.Code != http.StatusConflict {
		t.Fatalf("approve options: %d %s", w.Code, w.Body)
	}
	fake := offer{Ceremony: newID("cer_")}
	if w := c.finish(
		path+"/approve",
		fake,
		f.phone.assert(b64(randomBytes(32)), twist{}),
	); w.Code != http.StatusForbidden {
		t.Fatalf("approve: %d", w.Code)
	}
	f.mustState(id, "pending")
	if w := c.form(path+"/deny", nil); w.Code != http.StatusSeeOther {
		t.Fatalf("deny: %d", w.Code)
	}
	f.mustState(id, "denied")

	id = c.create("")
	if w := c.form("/agents/owner/freeze", nil); w.Code != http.StatusSeeOther {
		t.Fatalf("freeze: %d", w.Code)
	}
	f.mustState(id, "frozen")
	if w := c.json("/agents/owner/unfreeze/options", body); w.Code != http.StatusConflict {
		t.Fatalf("unfreeze options: %d", w.Code)
	}
	if w := c.finish(
		"/agents/owner/unfreeze",
		fake,
		f.phone.assert(b64(randomBytes(32)), twist{}),
	); w.Code != http.StatusForbidden {
		t.Fatalf("unfreeze: %d", w.Code)
	}
	if n := f.count("SELECT count(*) FROM agents WHERE frozen_at IS NOT NULL"); n != 1 {
		t.Fatal("the agent is not frozen")
	}
}

func (c *browser) enrol(k *softKey, label string, tw twist) *httptest.ResponseRecorder {
	c.f.t.Helper()
	var o offer
	decode(c.f.t, c.json("/enroll/options", map[string]string{}), &o)
	made := k.register(o.PublicKey.Challenge, tw)
	return c.json("/enroll", map[string]any{"ceremony": o.Ceremony, "label": label, "credential": map[string]any{
		"id":    made.ID,
		"rawId": made.RawID,
		"type":  made.Type,
		"response": map[string]any{
			"clientDataJSON":    made.Response.ClientDataJSON,
			"attestationObject": made.Response.AttestationObject,
		},
	}})
}

func TestEnrolmentOnlyPrints(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	fresh := newSoftKey("new key", true)
	var reply struct {
		Entry PasskeyConfig `json:"entry"`
	}
	decode(t, c.enrol(fresh, "new key", twist{}), &reply)
	if reply.Entry != fresh.entry() {
		t.Fatalf("got %+v, want %+v", reply.Entry, fresh.entry())
	}
	if n := f.count("SELECT count(*) FROM passkey_counters"); n != 2 {
		t.Fatalf("%d counters", n)
	}
	id := c.create("")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	w := c.finish(path+"/approve", o, fresh.assert(o.PublicKey.Challenge, twist{}))
	f.mustRefuse(w.Code, w.Body.String(), "not pinned")

	f.config.Passkeys = append(f.config.Passkeys, reply.Entry)
	f.restart()
	c.login()
	if err := c.approval(c.create(""), fresh).run(); err != nil {
		t.Fatalf("after pinning: %v", err)
	}
}

func TestEnrolmentChecks(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	for name, tw := range map[string]twist{
		"UV clear":      {flags: func(b byte) byte { return b &^ 0x04 }},
		"other origin":  {clientData: func(m map[string]any) { m["origin"] = "https://minz1.com" }},
		"other type":    {clientData: func(m map[string]any) { m["type"] = "webauthn.get" }},
		"challenge":     {clientData: func(m map[string]any) { m["challenge"] = b64(randomBytes(32)) }},
		"relying party": {rpID: "minz1.com"},
	} {
		if w := c.enrol(newSoftKey("x", true), "x", tw); w.Code != http.StatusForbidden {
			t.Errorf("%s: %d %s", name, w.Code, w.Body)
		}
	}
	for _, label := range []string{"", strings.Repeat("a", 65), "a\"\u00e9", "a\nb"} {
		if w := c.enrol(newSoftKey("x", true), label, twist{}); w.Code != http.StatusForbidden {
			t.Errorf("label %q: %d", label, w.Code)
		}
	}
	if n := f.count("SELECT count(*) FROM ceremonies"); n != 0 {
		t.Fatalf("%d ceremonies left", n)
	}
}

func TestPostGuards(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	digest := c.shownDigest(path)
	form, body := url.Values{"csrf": {c.csrf}}.Encode(), `{"digest":"`+digest+`"}`
	targets := map[string][2]string{
		"/requests/noop":                 {"application/x-www-form-urlencoded", form},
		path + "/deny":                   {"application/x-www-form-urlencoded", form},
		"/agents/owner/freeze":           {"application/x-www-form-urlencoded", form},
		"/auth/logout":                   {"application/x-www-form-urlencoded", form},
		path + "/options":                {"application/json", body},
		path + "/approve":                {"application/json", body},
		"/agents/owner/unfreeze":         {"application/json", body},
		"/agents/owner/unfreeze/options": {"application/json", body},
		"/enroll":                        {"application/json", body},
		"/enroll/options":                {"application/json", "{}"},
	}
	changes := map[string]struct {
		change func(*http.Request)
		code   int
	}{
		"no Origin":   {func(r *http.Request) { r.Header.Del("Origin") }, http.StatusForbidden},
		"null Origin": {func(r *http.Request) { r.Header.Set("Origin", "null") }, http.StatusForbidden},
		"other Origin": {
			func(r *http.Request) { r.Header.Set("Origin", "https://auth.minz1.com") },
			http.StatusForbidden,
		},
		"no Fetch-Site": {func(r *http.Request) { r.Header.Del("Sec-Fetch-Site") }, http.StatusForbidden},
		"same-site": {
			func(r *http.Request) { r.Header.Set("Sec-Fetch-Site", "same-site") },
			http.StatusForbidden,
		},
		"other media type": {
			func(r *http.Request) { r.Header.Set("Content-Type", "text/plain") },
			http.StatusUnsupportedMediaType,
		},
		"no session": {func(r *http.Request) { r.Header.Del("Cookie") }, http.StatusUnauthorized},
	}
	for target, kind := range targets {
		for name, change := range changes {
			r := c.request(target, kind[0], kind[1])
			r.Header.Set("X-Csrf-Token", c.csrf)
			r.Host = Host
			r.AddCookie(&http.Cookie{Name: sessionCookie, Value: c.cookies[sessionCookie]})
			change.change(r)
			w := httptest.NewRecorder()
			f.b.uiHandler().ServeHTTP(w, r)
			if w.Code != change.code {
				t.Errorf("%s with %s: %d", target, name, w.Code)
			}
		}
		for name, csrf := range map[string]string{"no CSRF": "", "wrong CSRF": b64(randomBytes(32))} {
			good := c.csrf
			c.csrf = csrf
			var w *httptest.ResponseRecorder
			if kind[0] == "application/json" {
				w = c.raw(target, kind[1])
			} else {
				w = c.form(target, nil)
			}
			c.csrf = good
			if w.Code != http.StatusForbidden || !strings.Contains(w.Body.String(), "CSRF") {
				t.Errorf("%s with %s: %d", target, name, w.Code)
			}
		}
	}
	f.mustState(id, "pending")
	other := f.browser().login()
	c.csrf = other.csrf
	if w := c.form(path+"/deny", nil); w.Code != http.StatusForbidden {
		t.Fatalf("another session's CSRF value: %d", w.Code)
	}
}

func TestStrictBodies(t *testing.T) {
	t.Parallel()
	var file struct {
		Accept []struct {
			Name      string `json:"name"`
			Input     string `json:"input"`
			Canonical string `json:"canonical"`
		} `json:"accept"`
		Reject []struct {
			Name  string `json:"name"`
			Input string `json:"input"`
			Error string `json:"error"`
		} `json:"reject"`
		RejectHex []struct {
			Name  string `json:"name"`
			Input string `json:"input"`
			Error string `json:"error"`
		} `json:"reject_hex"`
	}
	if err := canon.Unmarshal(must(os.ReadFile("../canon/testdata/vectors.json")), &file); err != nil {
		t.Fatal(err)
	}
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	path := "/r/" + id
	digest := c.shownDigest(path)
	refused := func(name, body, want string) {
		t.Helper()
		for _, target := range []string{path + "/options", path + "/approve", "/enroll", "/enroll/options", "/agents/owner/unfreeze"} {
			w := c.raw(target, body)
			if w.Code != http.StatusBadRequest || !strings.Contains(w.Body.String(), want) {
				t.Errorf("%s at %s: %d %s", name, target, w.Code, w.Body)
			}
		}
	}
	for _, v := range file.Reject {
		refused(v.Name, v.Input, v.Error)
	}
	for name, v := range map[string]struct{ body, want string }{
		"unknown field":  {`{"digest":"` + digest + `","ceremony":"x","label":"x","credential":{},"extra":1}`, "field"},
		"duplicate":      {`{"digest":"` + digest + `","digest":"` + digest + `"}`, "duplicate key"},
		"trailing data":  {`{"digest":"` + digest + `"} {}`, "trailing data"},
		"nested unknown": {`{"ceremony":"x","credential":{"id":"x","rawId":"x","type":"x","response":{},"more":true}}`, "field"},
	} {
		refused(name, v.body, v.want)
	}
	if n := f.count("SELECT count(*) FROM ceremonies"); n != 0 {
		t.Fatalf("%d ceremonies", n)
	}
	for _, target := range []string{path + "/options", path + "/approve", "/enroll"} {
		if w := c.raw(
			target,
			`{"digest":"`+strings.Repeat("a", 17<<10)+`"}`,
		); w.Code != http.StatusRequestEntityTooLarge {
			t.Errorf("17 KiB at %s: %d", target, w.Code)
		}
	}
}

func TestPagesNeedASession(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	w := c.get("/r/req_00000000000000000000000000")
	location := w.Header().Get("Location")
	if w.Code != http.StatusSeeOther || location != "/auth/login?return=%2Fr%2Freq_00000000000000000000000000" {
		t.Fatalf("%d %s", w.Code, location)
	}
	for _, path := range []string{"/", "/enroll"} {
		if w = c.get(path); w.Code != http.StatusSeeOther {
			t.Fatalf("%s without a session: %d", path, w.Code)
		}
	}
	w = c.get("/healthz")
	if w.Code != http.StatusOK || w.Body.String() != "test\n" {
		t.Fatalf("healthz: %d %q", w.Code, w.Body)
	}
}

func TestReasonIsEscaped(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	body := c.get("/r/" + c.create(`<script>alert(1)</script>"'`)).Body.String()
	for _, want := range []string{"Written by the requester", "&lt;script&gt;"} {
		if !strings.Contains(body, want) {
			t.Errorf("the page lacks %q", want)
		}
	}
	if strings.Contains(body, "<script>alert") {
		t.Fatal("the reason is not escaped")
	}
}

func TestResponseHeaders(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	page := f.browser().login().get("/")
	for name, want := range map[string]string{
		"Strict-Transport-Security":    "max-age=63072000",
		"X-Content-Type-Options":       "nosniff",
		"X-Frame-Options":              "DENY",
		"Referrer-Policy":              "same-origin",
		"Cross-Origin-Opener-Policy":   "same-origin",
		"Cross-Origin-Resource-Policy": "same-origin",
		"Cache-Control":                "no-store",
	} {
		if got := page.Header().Get(name); got != want {
			t.Errorf("%s: %q", name, got)
		}
	}
	policy := page.Header().Get("Content-Security-Policy")
	if !strings.HasPrefix(policy, "default-src 'none'") || !strings.Contains(policy, "frame-ancestors 'none'") {
		t.Errorf("policy: %s", policy)
	}
	for _, bad := range []string{"unsafe", "http"} {
		if strings.Contains(policy, bad) {
			t.Errorf("the policy contains %q", bad)
		}
	}
}

func TestPagesHoldNoInlineCode(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	for _, path := range []string{"/", "/r/" + c.create(""), "/enroll"} {
		body := c.get(path).Body.String()
		for _, bad := range []string{"style=", "onclick=", "https://", "http://", "<style"} {
			if strings.Contains(body, bad) {
				t.Errorf("%s contains %q", path, bad)
			}
		}
	}
}

func TestStaticFiles(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	for path, kind := range map[string]string{
		"/static/app.js":  "text/javascript; charset=utf-8",
		"/static/app.css": "text/css; charset=utf-8",
	} {
		w := f.browser().get(path)
		if w.Code != http.StatusOK || w.Header().Get("Content-Type") != kind || w.Body.Len() == 0 {
			t.Errorf("%s: %d %s", path, w.Code, w.Header().Get("Content-Type"))
		}
	}
}

func TestUnknownPaths(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser().login()
	id := c.create("")
	for _, path := range []string{
		"/v1/actions", "/v1/requests", "/v1/requests/" + id, "/v1/manifests/x", "/recovery/resume",
		"/r/" + id + "/diff", "/static/", "/static/ui.html", "/r/req_00000000000000000000000000",
	} {
		if w := c.get(path); w.Code != http.StatusNotFound {
			t.Errorf("%s: %d", path, w.Code)
		}
	}
}

func TestUnknownHosts(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	for _, host := range []string{"evil.example", "10.10.0.16", "broker.minz1.com.evil.example", ""} {
		r := httptest.NewRequest(http.MethodGet, "/healthz", nil)
		r.Host = host
		w := httptest.NewRecorder()
		f.b.uiHandler().ServeHTTP(w, r)
		if w.Code != http.StatusMisdirectedRequest {
			t.Errorf("host %q: %d", host, w.Code)
		}
	}
}
