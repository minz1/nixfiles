package browser

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/authenticator"
	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

const (
	testCSRF      = "a+b"
	testID        = "req_1"
	testChallenge = "Y2hhbGxlbmdl"
)

type fakeBroker struct {
	t      *testing.T
	server *httptest.Server
	key    authenticator.Passkey
	digest string
	noPage bool
}

func newFakeBroker(t *testing.T) *fakeBroker {
	t.Helper()
	key, err := fixtures.Passkey("phone")
	if err != nil {
		t.Fatal(err)
	}
	f := &fakeBroker{t: t, key: key, digest: strings.Repeat("ab", 32)}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /{$}", f.home)
	mux.HandleFunc("GET /login", func(w http.ResponseWriter, r *http.Request) {
		http.SetCookie(w, &http.Cookie{Name: "__Host-test", Value: "1", Path: "/", Secure: true, HttpOnly: true})
		http.Redirect(w, r, "/", http.StatusSeeOther)
	})
	mux.HandleFunc("GET /r/{id}", func(w http.ResponseWriter, _ *http.Request) {
		fmt.Fprintf(w, "<dt>Digest</dt><dd><code>%s</code></dd>", f.digest)
	})
	mux.HandleFunc("POST /requests/noop", f.form("/r/"+testID))
	mux.HandleFunc("POST /r/{id}/deny", f.form("/r/"+testID))
	mux.HandleFunc("POST /agents/{id}/freeze", f.form("/"))
	mux.HandleFunc("POST /r/{id}/options", f.options)
	mux.HandleFunc("POST /r/{id}/approve", f.approve)
	f.server = httptest.NewTLSServer(mux)
	t.Cleanup(f.server.Close)
	return f
}

func (f *fakeBroker) home(w http.ResponseWriter, r *http.Request) {
	if f.noPage {
		fmt.Fprint(w, "<p>hello</p>")
		return
	}
	if _, err := r.Cookie("__Host-test"); err != nil {
		http.Redirect(w, r, "/login", http.StatusSeeOther)
		return
	}
	fmt.Fprint(w, `<meta name="csrf" content="a&#43;b">`)
}

func (f *fakeBroker) guarded(r *http.Request, csrf string) bool {
	return r.Header.Get("Origin") == f.server.URL && r.Header.Get("Sec-Fetch-Site") == "same-origin" &&
		csrf == testCSRF
}

func (f *fakeBroker) form(next string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		if !f.guarded(r, r.PostFormValue("csrf")) || r.PathValue("id") == "gone" {
			w.WriteHeader(http.StatusForbidden)
			fmt.Fprint(w, "<section>\n        <p>it isn&#39;t yours</p>\n</section>")
			return
		}
		http.Redirect(w, r, next, http.StatusSeeOther)
	}
}

func (f *fakeBroker) options(w http.ResponseWriter, r *http.Request) {
	var body map[string]string
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		f.t.Error(err)
	}
	if !f.guarded(r, r.Header.Get("X-Csrf-Token")) || body["digest"] != f.digest {
		w.WriteHeader(http.StatusConflict)
		fmt.Fprint(w, `{"error":"stale"}`)
		return
	}
	fmt.Fprintf(w, `{"ceremony":"cer_1","public_key":{"challenge":%q,"rpId":"127.0.0.1","userVerification":"required",
		"allowCredentials":[{"id":%q,"type":"public-key"}]}}`, testChallenge, base64.RawURLEncoding.EncodeToString(f.key.ID))
}

func (f *fakeBroker) approve(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Ceremony   string                  `json:"ceremony"`
		Credential authenticator.Assertion `json:"credential"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		f.t.Error(err)
	}
	b64 := base64.RawURLEncoding
	client, clientErr := b64.DecodeString(body.Credential.Response.ClientDataJSON)
	data, dataErr := b64.DecodeString(body.Credential.Response.AuthenticatorData)
	signature, signatureErr := b64.DecodeString(body.Credential.Response.Signature)
	if err := errors.Join(clientErr, dataErr, signatureErr); err != nil {
		f.t.Error(err)
	}
	clientHash := sha256.Sum256(client)
	digest := sha256.Sum256(slices.Concat(data, clientHash[:]))
	if body.Ceremony != "cer_1" || !ecdsa.VerifyASN1(&f.key.Key.PublicKey, digest[:], signature) {
		w.WriteHeader(http.StatusForbidden)
		fmt.Fprint(w, `{"error":"the passkey response was refused"}`)
		return
	}
	fmt.Fprint(w, `{"status":"ok"}`)
}

func (f *fakeBroker) browser() *Browser {
	f.t.Helper()
	roots := x509.NewCertPool()
	roots.AddCert(f.server.Certificate())
	b, err := New(Config{Origin: f.server.URL, Roots: roots, Now: func() time.Time { return time.Unix(1, 0) }})
	if err != nil {
		f.t.Fatal(err)
	}
	return b
}

func (f *fakeBroker) signedIn() *Browser {
	f.t.Helper()
	b := f.browser()
	if r, err := b.SignIn(f.t.Context()); err != nil || r.Refused() {
		f.t.Fatalf("sign-in: %+v %v", r, err)
	}
	return b
}

func TestOwnerActions(t *testing.T) {
	t.Parallel()
	f := newFakeBroker(t)
	b := f.signedIn()
	made, madeErr := b.Create(t.Context(), "why")
	approved, approveErr := b.Approve(t.Context(), Approval{ID: testID, Passkey: f.key})
	denied, denyErr := b.Deny(t.Context(), testID)
	frozen, freezeErr := b.Freeze(t.Context(), "owner")
	if err := errors.Join(madeErr, approveErr, denyErr, freezeErr); err != nil {
		t.Fatal(err)
	}
	ok := func(id string) Result { return Result{ID: id, Status: http.StatusOK} }
	if made != ok(testID) || approved != ok(testID) || denied != ok(testID) || frozen != ok("owner") {
		t.Errorf("made %+v, approved %+v, denied %+v, frozen %+v", made, approved, denied, frozen)
	}
}

func TestRefusals(t *testing.T) {
	t.Parallel()
	f := newFakeBroker(t)
	b := f.signedIn()
	bad, badErr := b.Approve(t.Context(), Approval{ID: testID, Passkey: f.key, Tamper: authenticator.TamperSignature})
	gone, goneErr := b.Deny(t.Context(), "gone")
	b.csrf = "wrong"
	stale, staleErr := b.Approve(t.Context(), Approval{ID: testID, Passkey: f.key})
	if err := errors.Join(badErr, goneErr, staleErr); err != nil {
		t.Fatal(err)
	}
	if bad != (Result{ID: testID, Status: http.StatusForbidden, Error: "the passkey response was refused"}) {
		t.Errorf("bad signature: %+v", bad)
	}
	if gone != (Result{ID: "gone", Status: http.StatusForbidden, Error: "it isn't yours"}) {
		t.Errorf("unknown request: %+v", gone)
	}
	if stale != (Result{ID: testID, Status: http.StatusConflict, Error: "stale"}) {
		t.Errorf("wrong CSRF value: %+v", stale)
	}
}

func TestUnexpectedPages(t *testing.T) {
	t.Parallel()
	f := newFakeBroker(t)
	f.noPage = true
	if _, err := f.browser().SignIn(t.Context()); !errors.Is(err, errPage) {
		t.Errorf("no CSRF value: %v", err)
	}
	g := newFakeBroker(t)
	b := g.signedIn()
	g.digest = "none"
	if _, err := b.Approve(t.Context(), Approval{ID: testID, Passkey: g.key}); !errors.Is(err, errPage) {
		t.Errorf("no digest: %v", err)
	}
}
