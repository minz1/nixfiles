package broker

import (
	"bytes"
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"encoding/pem"
	"io"
	"maps"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"crypto/x509/pkix"

	"github.com/coreos/go-oidc/v3/oidc/oidctest"
	"github.com/fxamacker/cbor/v2"
	_ "modernc.org/sqlite"
)

const (
	testSubject = "owner-sub"
	testGroup   = "broker-approvers"
	testClient  = "broker"
	testSecret  = "client-secret"
	ntfySecret  = "ntfy-password"
	issuerOrg   = "Let's Encrypt"
)

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

func reply(w http.ResponseWriter, body any) {
	w.Header().Set("Content-Type", mediaJSON)
	w.Write(must(json.Marshal(body)))
}

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

type syncBuffer struct {
	mu      sync.Mutex
	buf     bytes.Buffer
	changed chan struct{}
	onLine  func(string)
}

func newSyncBuffer() *syncBuffer { return &syncBuffer{changed: make(chan struct{})} }

func (s *syncBuffer) Write(p []byte) (int, error) {
	s.mu.Lock()
	n, err := s.buf.Write(p)
	close(s.changed)
	s.changed = make(chan struct{})
	hook := s.onLine
	s.mu.Unlock()
	if hook != nil {
		hook(string(p))
	}
	return n, err
}

func (s *syncBuffer) next() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

func (s *syncBuffer) watch(hook func(string)) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.onLine = hook
}

func (s *syncBuffer) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.buf.String()
}

type authority struct {
	cert *x509.Certificate
	key  *ecdsa.PrivateKey
}

func newAuthority(org string) authority {
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{Organization: []string{org}, CommonName: org + " test"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(1000 * time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	der := must(x509.CreateCertificate(rand.Reader, template, template, key.Public(), key))
	return authority{must(x509.ParseCertificate(der)), key}
}

func (a authority) pem() []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: a.cert.Raw})
}

func (a authority) issue(change func(*x509.Certificate)) issued {
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	template := &x509.Certificate{
		SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: Host}, DNSNames: []string{Host},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(100 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	if change != nil {
		change(template)
	}
	der := must(x509.CreateCertificate(rand.Reader, template, a.cert, key.Public(), a.key))
	return issued{
		cert: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}),
		key:  pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: must(x509.MarshalPKCS8PrivateKey(key))}),
	}
}

type grant struct {
	nonce, challenge string
}

type fakeIDP struct {
	key        crypto.Signer
	alg        string
	server     *httptest.Server
	mu         sync.Mutex
	grants     map[string]grant
	change     func(map[string]any)
	exchanges  atomic.Int64
	now        func() time.Time
	badRequest atomic.Int64
}

func newFakeIDP(t *testing.T, now func() time.Time) *fakeIDP {
	t.Helper()
	p := &fakeIDP{
		key:    must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader)),
		alg:    "ES256",
		grants: map[string]grant{},
		now:    now,
	}
	keys := &oidctest.Server{
		PublicKeys: []oidctest.PublicKey{{PublicKey: p.key.Public(), KeyID: "k", Algorithm: p.alg}},
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /app/.well-known/openid-configuration", func(w http.ResponseWriter, _ *http.Request) {
		reply(w, map[string]any{
			"issuer":                                p.issuer(),
			"authorization_endpoint":                p.server.URL + "/authorize",
			"token_endpoint":                        p.server.URL + "/token",
			"jwks_uri":                              p.server.URL + "/keys",
			"id_token_signing_alg_values_supported": []string{"RS256", "HS256"},
		})
	})
	mux.Handle("GET /keys", keys)
	mux.HandleFunc("POST /token", p.token)
	p.server = httptest.NewTLSServer(mux)
	t.Cleanup(p.server.Close)
	keys.SetIssuer(p.server.URL)
	return p
}

func (p *fakeIDP) issuer() string { return p.server.URL + "/app/" }

func (p *fakeIDP) token(w http.ResponseWriter, r *http.Request) {
	p.exchanges.Add(1)
	id, secret, _ := r.BasicAuth()
	p.mu.Lock()
	g, ok := p.grants[r.PostFormValue("code")]
	delete(p.grants, r.PostFormValue("code"))
	change := p.change
	p.mu.Unlock()
	sum := sha256.Sum256([]byte(r.PostFormValue("code_verifier")))
	if !ok || id != testClient || secret != testSecret || b64(sum[:]) != g.challenge ||
		r.PostFormValue("redirect_uri") != callback {
		p.badRequest.Add(1)
		http.Error(w, `{"error":"invalid_grant"}`, http.StatusBadRequest)
		return
	}
	claims := map[string]any{
		"iss":    p.issuer(),
		"aud":    testClient,
		"sub":    testSubject,
		"nonce":  g.nonce,
		"groups": []string{"users", testGroup},
		"iat":    p.now().Unix(),
		"exp":    p.now().Add(5 * time.Minute).Unix(),
	}
	if change != nil {
		change(claims)
	}
	w.Header().Set("Content-Type", "application/json")
	reply(w, map[string]any{
		"access_token": "a", "token_type": "Bearer", "expires_in": 300,
		"id_token": oidctest.SignIDToken(p.key, "k", p.alg, string(must(json.Marshal(claims)))),
	})
}

func (p *fakeIDP) authorize(location string) (string, string) {
	q := must(url.Parse(location)).Query()
	code := b64(randomBytes(16))
	p.mu.Lock()
	defer p.mu.Unlock()
	p.grants[code] = grant{q.Get("nonce"), q.Get("code_challenge")}
	return q.Get("state"), code
}

type fakeNtfy struct {
	server   *httptest.Server
	code     atomic.Int64
	received chan string
}

func newFakeNtfy(t *testing.T) *fakeNtfy {
	t.Helper()
	n := &fakeNtfy{received: make(chan string, 64)}
	n.code.Store(http.StatusOK)
	n.server = httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		user, password, _ := r.BasicAuth()
		body, _ := io.ReadAll(r.Body)
		code := int(n.code.Load())
		if user != "broker" || password != ntfySecret {
			code = http.StatusForbidden
		}
		w.WriteHeader(code)
		n.received <- string(body)
	}))
	t.Cleanup(n.server.Close)
	return n
}

type softKey struct {
	key    *ecdsa.PrivateKey
	id     []byte
	label  string
	synced bool
	count  uint32
}

func newSoftKey(label string, synced bool) *softKey {
	return &softKey{
		key:    must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader)),
		id:     randomBytes(20),
		label:  label,
		synced: synced,
	}
}

func (k *softKey) cose() []byte {
	point := must(k.key.PublicKey.Bytes())
	return must(
		must(
			cbor.CTAP2EncOptions().EncMode(),
		).Marshal(map[int]any{1: 2, 3: -7, -1: 1, -2: point[1:33], -3: point[33:]}),
	)
}

func (k *softKey) entry() PasskeyConfig {
	return PasskeyConfig{
		Label: k.label, CredentialID: b64(k.id), PublicKey: b64(k.cose()),
		AAGUID: "00000000-0000-0000-0000-000000000000", BackupEligible: k.synced,
	}
}

type twist struct {
	flags      func(byte) byte
	clientData func(map[string]any)
	rpID       string
	signature  func([]byte) []byte
	id         []byte
	rawClient  func([]byte) []byte
}

func (k *softKey) authData(extra byte, rpID string, change func(byte) byte) []byte {
	flags := byte(0x05) | extra
	if k.synced {
		flags |= 0x18
	}
	if change != nil {
		flags = change(flags)
	}
	if rpID == "" {
		rpID = Host
	}
	sum := sha256.Sum256([]byte(rpID))
	return binary.BigEndian.AppendUint32(append(sum[:], flags), k.count)
}

func clientDataFor(kind, challenge string, tw twist) []byte {
	data := map[string]any{"type": kind, "challenge": challenge, "origin": Origin, "crossOrigin": false}
	if tw.clientData != nil {
		tw.clientData(data)
	}
	raw := must(json.Marshal(data))
	if tw.rawClient != nil {
		raw = tw.rawClient(raw)
	}
	return raw
}

func (k *softKey) assert(challenge string, tw twist) assertionBody {
	client := clientDataFor("webauthn.get", challenge, tw)
	auth := k.authData(0, tw.rpID, tw.flags)
	clientHash := sha256.Sum256(client)
	digest := sha256.Sum256(append(bytes.Clone(auth), clientHash[:]...))
	signature := must(k.key.Sign(rand.Reader, digest[:], crypto.SHA256))
	if tw.signature != nil {
		signature = tw.signature(signature)
	}
	id := k.id
	if tw.id != nil {
		id = tw.id
	}
	return assertionBody{ID: b64(id), RawID: b64(id), Type: "public-key", Response: assertionResponse{
		ClientDataJSON: b64(client), AuthenticatorData: b64(auth), Signature: b64(signature),
	}}
}

func (k *softKey) register(challenge string, tw twist) registrationBody {
	client := clientDataFor("webauthn.create", challenge, tw)
	auth := k.authData(0x40, tw.rpID, tw.flags)
	auth = append(auth, make([]byte, 16)...)
	auth = binary.BigEndian.AppendUint16(auth, uint16(len(k.id)))
	auth = append(append(auth, k.id...), k.cose()...)
	object := must(cbor.Marshal(map[string]any{"fmt": "none", "attStmt": map[string]any{}, "authData": auth}))
	return registrationBody{ID: b64(k.id), RawID: b64(k.id), Type: "public-key", Response: registrationResponse{
		ClientDataJSON: b64(client), AttestationObject: b64(object),
	}}
}

type fixture struct {
	t      *testing.T
	dir    string
	config Config
	idp    *fakeIDP
	ntfy   *fakeNtfy
	logs   *syncBuffer
	offset atomic.Int64
	ca     authority
	phone  *softKey
	yubi   *softKey
	b      *Broker
}

func newFixture(t *testing.T, change func(*Config)) *fixture {
	t.Helper()
	f := &fixture{
		t:     t,
		dir:   t.TempDir(),
		logs:  newSyncBuffer(),
		ca:    newAuthority(issuerOrg),
		phone: newSoftKey("phone", true),
		yubi:  newSoftKey("yubikey", false),
	}
	f.yubi.count = 10
	f.idp = newFakeIDP(t, f.now)
	f.ntfy = newFakeNtfy(t)
	f.write("idp.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: f.idp.server.Certificate().Raw}))
	f.write("ntfy.pem", pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: f.ntfy.server.Certificate().Raw}))
	f.write("roots.pem", f.ca.pem())
	f.write("client-secret", []byte(testSecret+"\n"))
	f.write("ntfy-password", []byte(ntfySecret+"\n"))
	f.writeCert(f.ca.issue(nil))
	if err := os.Mkdir(f.path("state"), 0o700); err != nil {
		t.Fatal(err)
	}
	f.config = Config{
		StateDir: f.path("state"),
		TLS: TLSConfig{
			CertFile:           f.path("cert.pem"),
			KeyFile:            f.path("key.pem"),
			RootsFile:          f.path("roots.pem"),
			IssuerOrganization: issuerOrg,
		},
		OIDC: OIDCConfig{
			Issuer: f.idp.issuer(), ClientID: testClient, ClientSecretFile: f.path("client-secret"),
			CAFile: f.path("idp.pem"), Subject: testSubject, Group: testGroup,
		},
		Ntfy: NtfyConfig{
			URL:          f.ntfy.server.URL + "/",
			Topic:        "broker-approvals",
			Username:     "broker",
			PasswordFile: f.path("ntfy-password"),
			CAFile:       f.path("ntfy.pem"),
		},
		Passkeys: []PasskeyConfig{f.phone.entry(), f.yubi.entry()},
	}
	if change != nil {
		change(&f.config)
	}
	f.start()
	t.Cleanup(func() { f.b.Close() })
	return f
}

func (f *fixture) now() time.Time { return time.Now().Add(time.Duration(f.offset.Load())) }

func (f *fixture) advance(d time.Duration) { f.offset.Add(int64(d)) }

func (f *fixture) path(name string) string { return filepath.Join(f.dir, name) }

func (f *fixture) write(name string, data []byte) {
	f.t.Helper()
	if err := os.WriteFile(f.path(name), data, 0o600); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) writeCert(pair issued) {
	f.t.Helper()
	f.write("cert.pem", pair.cert)
	f.write("key.pem", pair.key)
}

func (f *fixture) start() {
	f.t.Helper()
	b, err := New(f.t.Context(), f.config, "test", NewEventLog(f.logs, f.now), f.now)
	if err != nil {
		f.t.Fatal(err)
	}
	f.b = b
}

func (f *fixture) restart() {
	f.t.Helper()
	if err := f.b.Close(); err != nil {
		f.t.Fatal(err)
	}
	f.start()
}

func (f *fixture) count(query string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.b.store.db.QueryRow(query, args...).Scan(&n); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fixture) exec(query string, args ...any) {
	f.t.Helper()
	if _, err := f.b.store.db.Exec(query, args...); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) state(id string) string {
	f.t.Helper()
	var state, outcome string
	if err := f.b.store.db.QueryRow("SELECT state, ifnull(outcome, '') FROM requests WHERE id = ?", id).
		Scan(&state, &outcome); err != nil {
		f.t.Fatal(err)
	}
	return strings.TrimSuffix(state+"/"+outcome, "/")
}

func (f *fixture) events(name eventName) []map[string]any {
	f.t.Helper()
	var out []map[string]any
	for line := range strings.Lines(f.logs.String()) {
		var e map[string]any
		if err := json.Unmarshal([]byte(line), &e); err != nil {
			f.t.Fatalf("log line is not JSON: %q", line)
		}
		if e["event"] == string(name) {
			out = append(out, e)
		}
	}
	return out
}

func (f *fixture) lastDetail(name eventName) string {
	f.t.Helper()
	found := f.events(name)
	if len(found) == 0 {
		f.t.Fatalf("no %s event in\n%s", name, f.logs.String())
	}
	detail, _ := found[len(found)-1]["detail"].(string)
	return detail
}

type browser struct {
	f       *fixture
	cookies map[string]string
	csrf    string
}

var csrfPattern = regexp.MustCompile(`<meta name="csrf" content="([^"]*)">`)

func (f *fixture) browser() *browser { return &browser{f: f, cookies: map[string]string{}} }

func (c *browser) send(r *http.Request) *httptest.ResponseRecorder {
	r.Host = Host
	for name, value := range c.cookies {
		r.AddCookie(&http.Cookie{Name: name, Value: value})
	}
	w := httptest.NewRecorder()
	c.f.b.uiHandler().ServeHTTP(w, r)
	for _, cookie := range w.Result().Cookies() {
		if cookie.MaxAge < 0 {
			delete(c.cookies, cookie.Name)
		} else {
			c.cookies[cookie.Name] = cookie.Value
		}
	}
	return w
}

func (c *browser) get(path string) *httptest.ResponseRecorder {
	w := c.send(httptest.NewRequest(http.MethodGet, path, nil))
	if m := csrfPattern.FindStringSubmatch(w.Body.String()); m != nil && m[1] != "" {
		c.csrf = m[1]
	}
	return w
}

func (c *browser) request(path, contentType, body string) *http.Request {
	r := httptest.NewRequest(http.MethodPost, path, strings.NewReader(body))
	r.Header.Set("Content-Type", contentType)
	r.Header.Set("Origin", Origin)
	r.Header.Set("Sec-Fetch-Site", "same-origin")
	return r
}

func (c *browser) form(path string, values url.Values) *httptest.ResponseRecorder {
	all := url.Values{"csrf": {c.csrf}}
	maps.Copy(all, values)
	return c.send(c.request(path, "application/x-www-form-urlencoded", all.Encode()))
}

func (c *browser) raw(path, body string) *httptest.ResponseRecorder {
	r := c.request(path, "application/json", body)
	r.Header.Set("X-Csrf-Token", c.csrf)
	return c.send(r)
}

func (c *browser) json(path string, body any) *httptest.ResponseRecorder {
	return c.raw(path, string(must(json.Marshal(body))))
}

func (c *browser) login() *browser {
	c.f.t.Helper()
	w := c.get("/auth/login")
	if w.Code != http.StatusSeeOther {
		c.f.t.Fatalf("login: %d %s", w.Code, w.Body)
	}
	state, code := c.f.idp.authorize(w.Header().Get("Location"))
	w = c.get("/auth/callback?" + url.Values{"state": {state}, "code": {code}}.Encode())
	if w.Code != http.StatusSeeOther {
		c.f.t.Fatalf("callback: %d %s\n%s", w.Code, w.Body, c.f.logs.String())
	}
	if w = c.get("/"); w.Code != http.StatusOK || c.csrf == "" {
		c.f.t.Fatalf("home: %d %s", w.Code, w.Body)
	}
	return c
}

func (c *browser) create(reason string) string {
	c.f.t.Helper()
	w := c.form("/requests/noop", url.Values{"reason": {reason}})
	if w.Code != http.StatusSeeOther {
		c.f.t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	return strings.TrimPrefix(w.Header().Get("Location"), "/r/")
}

var digestPattern = regexp.MustCompile(`data-digest="([0-9a-f]{64})"`)

func (c *browser) shownDigest(path string) string {
	c.f.t.Helper()
	m := digestPattern.FindStringSubmatch(c.get(path).Body.String())
	if m == nil {
		c.f.t.Fatalf("%s shows no digest", path)
	}
	return m[1]
}

type offer struct {
	Ceremony  string `json:"ceremony"`
	PublicKey struct {
		Challenge        string `json:"challenge"`
		RPID             string `json:"rpId"`
		UserVerification string `json:"userVerification"`
		Timeout          int    `json:"timeout"`
		AllowCredentials []struct {
			ID string `json:"id"`
		} `json:"allowCredentials"`
	} `json:"public_key"`
}

func (c *browser) offer(path, digest string) offer {
	c.f.t.Helper()
	w := c.json(path+"/options", map[string]string{"digest": digest})
	if w.Code != http.StatusOK {
		c.f.t.Fatalf("options: %d %s", w.Code, w.Body)
	}
	var o offer
	if err := json.Unmarshal(w.Body.Bytes(), &o); err != nil {
		c.f.t.Fatal(err)
	}
	return o
}

func (c *browser) finish(path string, o offer, credential assertionBody) *httptest.ResponseRecorder {
	response := map[string]any{
		"clientDataJSON":    credential.Response.ClientDataJSON,
		"authenticatorData": credential.Response.AuthenticatorData,
		"signature":         credential.Response.Signature,
	}
	if credential.Response.UserHandle != "" {
		response["userHandle"] = credential.Response.UserHandle
	}
	return c.json(path, map[string]any{"ceremony": o.Ceremony, "credential": map[string]any{
		"id": credential.ID, "rawId": credential.RawID, "type": credential.Type, "response": response,
	}})
}

func (c *browser) unfreeze(k *softKey) *httptest.ResponseRecorder {
	c.f.t.Helper()
	o := c.offer("/agents/owner/unfreeze", c.shownDigest("/"))
	return c.finish("/agents/owner/unfreeze", o, k.assert(o.PublicKey.Challenge, twist{}))
}
