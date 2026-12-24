package idp

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"errors"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

const (
	testIssuer   = "https://auth.example/application/o/broker/"
	testRedirect = "https://broker.example/auth/callback"
	testVerifier = "verifier"
)

func testConfig(t *testing.T) Config {
	t.Helper()
	key, err := fixtures.SigningKey()
	if err != nil {
		t.Fatal(err)
	}
	return Config{
		Issuer: testIssuer, ClientID: "broker", ClientSecret: "secret", RedirectURI: testRedirect,
		Subject: "owner", Groups: []string{"approvers"}, Key: key,
		Now: func() time.Time { return time.Unix(1000, 0) },
	}
}

func testServer(t *testing.T) *Server {
	t.Helper()
	s, err := New(testConfig(t))
	if err != nil {
		t.Fatal(err)
	}
	return s
}

func do(s *Server, r *http.Request) *httptest.ResponseRecorder {
	w := httptest.NewRecorder()
	s.Handler().ServeHTTP(w, r)
	return w
}

func query() url.Values {
	sum := sha256.Sum256([]byte(testVerifier))
	return url.Values{
		"client_id": {"broker"}, "redirect_uri": {testRedirect}, "response_type": {"code"},
		"scope": {"openid profile"}, "state": {"s"}, "nonce": {"n"}, "code_challenge_method": {"S256"},
		"code_challenge": {base64.RawURLEncoding.EncodeToString(sum[:])},
	}
}

func authorize(s *Server, q url.Values) *httptest.ResponseRecorder {
	return do(s, httptest.NewRequest(http.MethodGet, testIssuer+"authorize?"+q.Encode(), http.NoBody))
}

func code(t *testing.T, s *Server) string {
	t.Helper()
	w := authorize(s, query())
	back, err := url.Parse(w.Header().Get("Location"))
	if err != nil {
		t.Fatal(err)
	}
	if w.Code != http.StatusFound || back.Query().Get("state") != "s" {
		t.Fatalf("authorize: %d %s", w.Code, back)
	}
	return back.Query().Get("code")
}

func exchange(s *Server, secret, given, verifier string) *httptest.ResponseRecorder {
	form := url.Values{
		"grant_type": {"authorization_code"}, "code": {given}, "code_verifier": {verifier},
		"redirect_uri": {testRedirect},
	}
	r := httptest.NewRequest(http.MethodPost, testIssuer+"token", strings.NewReader(form.Encode()))
	r.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	r.SetBasicAuth("broker", secret)
	return do(s, r)
}

func claims(t *testing.T, s *Server, w *httptest.ResponseRecorder) map[string]any {
	t.Helper()
	var reply struct {
		Token string `json:"id_token"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &reply); err != nil {
		t.Fatal(err)
	}
	parts := strings.Split(reply.Token, ".")
	if len(parts) != 3 {
		t.Fatalf("token %q", reply.Token)
	}
	raw, rawErr := base64.RawURLEncoding.DecodeString(parts[2])
	body, bodyErr := base64.RawURLEncoding.DecodeString(parts[1])
	if err := errors.Join(rawErr, bodyErr); err != nil {
		t.Fatal(err)
	}
	der, err := asn1.Marshal(struct{ R, S *big.Int }{
		new(big.Int).SetBytes(raw[:scalarBytes]), new(big.Int).SetBytes(raw[scalarBytes:]),
	})
	if err != nil {
		t.Fatal(err)
	}
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if !ecdsa.VerifyASN1(&s.config.Key.PublicKey, digest[:], der) {
		t.Error("the signature is wrong")
	}
	var out map[string]any
	if err = json.Unmarshal(body, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func TestSignIn(t *testing.T) {
	t.Parallel()
	s := testServer(t)
	given := code(t, s)
	got := claims(t, s, exchange(s, "secret", given, testVerifier))
	if got["iss"] != testIssuer || got["sub"] != "owner" || got["nonce"] != "n" || got["exp"] != float64(1300) {
		t.Errorf("claims %v", got)
	}
	if w := exchange(s, "secret", given, testVerifier); w.Code != http.StatusBadRequest {
		t.Errorf("a used code answered %d", w.Code)
	}
}

func TestRefusedExchange(t *testing.T) {
	t.Parallel()
	s := testServer(t)
	if w := exchange(s, "wrong", code(t, s), testVerifier); w.Code != http.StatusUnauthorized {
		t.Errorf("wrong secret: %d", w.Code)
	}
	if w := exchange(s, "secret", code(t, s), "other"); w.Code != http.StatusBadRequest {
		t.Errorf("wrong verifier: %d", w.Code)
	}
}

func TestRefusedAuthorization(t *testing.T) {
	t.Parallel()
	s := testServer(t)
	for name := range query() {
		q := query()
		q.Set(name, "")
		if w := authorize(s, q); w.Code != http.StatusBadRequest {
			t.Errorf("without %s: %d", name, w.Code)
		}
	}
}

func TestNextToken(t *testing.T) {
	t.Parallel()
	s := testServer(t)
	put := func(body string) int {
		return do(s, httptest.NewRequest(http.MethodPut, "/lab/next-token", strings.NewReader(body))).Code
	}
	if got := put(`{"set":{"nonce":"other"},"drop":["groups"]}`); got != http.StatusNoContent {
		t.Fatalf("got %d", got)
	}
	changed := claims(t, s, exchange(s, "secret", code(t, s), testVerifier))
	if _, present := changed["groups"]; present || changed["nonce"] != "other" {
		t.Errorf("changed claims %v", changed)
	}
	if normal := claims(t, s, exchange(s, "secret", code(t, s), testVerifier)); normal["nonce"] != "n" {
		t.Errorf("the change lasted: %v", normal)
	}
	if got := put(`{"unknown":1}`); got != http.StatusBadRequest {
		t.Errorf("unknown field: %d", got)
	}
}

func TestDiscovery(t *testing.T) {
	t.Parallel()
	s := testServer(t)
	w := do(s, httptest.NewRequest(http.MethodGet, testIssuer+".well-known/openid-configuration", http.NoBody))
	var found map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &found); err != nil {
		t.Fatal(err)
	}
	if found["issuer"] != testIssuer || found["jwks_uri"] != testIssuer+"jwks" {
		t.Errorf("discovery %v", found)
	}
	w = do(s, httptest.NewRequest(http.MethodGet, testIssuer+"jwks", http.NoBody))
	if !strings.Contains(w.Body.String(), s.jwk.X) || strings.Contains(w.Body.String(), `"d"`) {
		t.Errorf("keys %s", w.Body)
	}
}

func TestBadConfig(t *testing.T) {
	t.Parallel()
	for name, change := range map[string]func(*Config){
		"plain HTTP":  func(c *Config) { c.Issuer = "http://auth.example/" },
		"no slash":    func(c *Config) { c.Issuer = "https://auth.example/x" },
		"no secret":   func(c *Config) { c.ClientSecret = "" },
		"no subject":  func(c *Config) { c.Subject = "" },
		"no redirect": func(c *Config) { c.RedirectURI = "" },
	} {
		c := testConfig(t)
		change(&c)
		if _, err := New(c); !errors.Is(err, errConfig) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
