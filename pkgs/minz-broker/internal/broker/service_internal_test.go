package broker

import (
	"context"
	"crypto/tls"
	"crypto/x509"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strings"
	"sync"
	"testing"
	"time"
)

type issued struct{ cert, key []byte }

func changed(change func(*x509.Certificate)) func(authority) issued {
	return func(a authority) issued { return a.issue(change) }
}

func named(names ...string) func(authority) issued {
	return changed(func(c *x509.Certificate) { c.DNSNames = names })
}

func TestCertificateChecks(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		issue func(authority) issued
		want  string
	}{
		"self-signed": {func(authority) issued {
			self := newAuthority(issuerOrg)
			self.cert.IsCA = false
			return self.issue(func(c *x509.Certificate) { c.Subject = self.cert.Subject })
		}, "unknown authority"},
		"unknown root":  {func(authority) issued { return newAuthority(issuerOrg).issue(nil) }, "unknown authority"},
		"other issuer":  {func(authority) issued { return newAuthority("homelab").issue(nil) }, "issuer"},
		"other name":    {named("auth.minz1.com"), "names"},
		"internal name": {named("minz-broker-0.internal"), "names"},
		"additional":    {named(Host, "x.minz1.com"), "names"},
		"wildcard":      {named("*.minz1.com"), "names"},
		"no name":       {named(), "names"},
		"address": {changed(func(c *x509.Certificate) {
			c.IPAddresses = []net.IP{{10, 10, 0, 16}}
		}), "names"},
		"expired": {changed(func(c *x509.Certificate) {
			c.NotAfter = time.Now().Add(-time.Minute)
		}), "expired"},
		"not yet valid": {changed(func(c *x509.Certificate) {
			c.NotBefore = time.Now().Add(time.Hour)
		}), "not yet valid"},
		"client only": {changed(func(c *x509.Certificate) {
			c.ExtKeyUsage = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
		}), "usage"},
		"other key": {func(a authority) issued {
			return issued{cert: a.issue(nil).cert, key: a.issue(nil).key}
		}, "private key"},
		"empty files": {func(authority) issued { return issued{} }, "failed to find"},
		"CA certificate": {changed(func(c *x509.Certificate) {
			c.IsCA, c.BasicConstraintsValid = true, true
		}), "CA"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			f.writeCert(c.issue(f.ca))
			fresh := &certificate{config: f.config.TLS, now: f.now}
			if err := fresh.load(); err == nil || !strings.Contains(err.Error(), c.want) {
				t.Fatalf("got %v, want %q", err, c.want)
			}
			if _, err := fresh.tlsConfig().GetCertificate(nil); !errors.Is(err, errNoCertificate) {
				t.Fatal("a refused certificate is served")
			}
			before := f.b.certificate.current.Load()
			f.b.reloadCertificate()
			if before == nil || f.b.certificate.current.Load() != before {
				t.Fatal("a failed reload replaced the certificate")
			}
			if !strings.Contains(f.lastDetail(eventCertificateRejected), c.want) {
				t.Fatal("the failed reload is not logged")
			}
		})
	}
}

func TestOtherIssuerWithTrustedRoot(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	fleet := newAuthority("homelab")
	f.write("roots.pem", append(f.ca.pem(), fleet.pem()...))
	f.writeCert(fleet.issue(nil))
	f.b.reloadCertificate()
	if !strings.Contains(f.lastDetail(eventCertificateRejected), "issuer") {
		t.Fatal("the fleet's own CA was accepted")
	}
}

func TestGoodReloadReplacesTheCertificate(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	before := f.b.certificate.current.Load()
	f.writeCert(f.ca.issue(nil))
	f.b.reloadCertificate()
	if f.b.certificate.current.Load() == before {
		t.Fatal("a good reload was ignored")
	}
}

const nowhere = "https://127.0.0.1:1/"

type running struct {
	address string
	stop    func()
	ready   chan struct{}
}

func (f *fixture) serve() running {
	f.t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		f.t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(f.t.Context())
	done := make(chan error, 1)
	ready := make(chan struct{})
	go func() {
		done <- f.b.Serve(ctx, listener, nil, func() error { close(ready); return nil })
	}()
	stop := sync.OnceFunc(func() {
		cancel()
		if serveErr := <-done; serveErr != nil {
			f.t.Errorf("serve: %v", serveErr)
		}
	})
	f.t.Cleanup(stop)
	return running{listener.Addr().String(), stop, ready}
}

func (f *fixture) client(address string, maxVersion uint16) *http.Client {
	roots := x509.NewCertPool()
	roots.AddCert(f.ca.cert)
	return &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{
		DisableKeepAlives: true,
		TLSClientConfig:   &tls.Config{RootCAs: roots, MaxVersion: maxVersion},
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", address)
		},
	}}
}

func TestListener(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	s := f.serve()
	<-s.ready
	resp, err := f.client(s.address, 0).Get(Origin + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.TLS.Version != tls.VersionTLS13 || resp.StatusCode != http.StatusOK ||
		resp.Header.Get("Strict-Transport-Security") == "" {
		t.Fatalf("version %x, status %d", resp.TLS.Version, resp.StatusCode)
	}
	_, err = f.client(s.address, tls.VersionTLS12).Get(Origin + "/healthz")
	if err == nil || !strings.Contains(err.Error(), "protocol version") {
		t.Fatalf("TLS 1.2: %v", err)
	}
	s.stop()
	if !strings.Contains(f.lastDetail(eventHTTPError), "TLS handshake error") {
		t.Fatal("the handshake error is not logged")
	}
}

func TestReadyWithoutNetworkOrCertificate(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	f.config.OIDC.Issuer, f.config.Ntfy.URL = nowhere, nowhere
	f.writeCert(newAuthority("minica").issue(nil))
	f.restart()
	s := f.serve()
	select {
	case <-s.ready:
	case <-time.After(5 * time.Second):
		t.Fatal("not ready")
	}
	client := f.client(s.address, 0)
	if _, err := client.Get(Origin + "/healthz"); err == nil {
		t.Fatal("served without a valid certificate")
	}
	f.writeCert(f.ca.issue(nil))
	f.b.reloadCertificate()
	resp, err := client.Get(Origin + "/healthz")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	resp, err = client.Get(Origin + "/auth/login")
	if err != nil {
		t.Fatal(err)
	}
	resp.Body.Close()
	if resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("login without Authentik: %d", resp.StatusCode)
	}
}

func TestDiscoveryIsRetried(t *testing.T) {
	t.Parallel()
	f := newFixture(t, func(c *Config) { c.OIDC.Issuer = strings.TrimSuffix(c.OIDC.Issuer, "/") + "x/" })
	if w := f.browser().get("/auth/login"); w.Code != http.StatusServiceUnavailable {
		t.Fatalf("%d", w.Code)
	}
	f.b.identity.config.Issuer = f.idp.issuer()
	f.browser().login()
}

func (f *fixture) waitFor(what string, ok func() bool) {
	f.t.Helper()
	limit := time.After(10 * time.Second)
	for {
		changed := f.logs.next()
		if ok() {
			return
		}
		select {
		case <-changed:
		case <-limit:
			f.t.Fatalf("timed out waiting for %s\n%s", what, f.logs.String())
		}
	}
}

func TestNotification(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	delivered := make(chan error, 1)
	send := f.b.notifier.deliver
	f.b.notifier.deliver = func(ctx context.Context, r request) error {
		err := send(ctx, r)
		delivered <- err
		return err
	}
	s := f.serve()
	<-s.ready
	c := f.browser().login()
	id := c.create("secret reason")
	var got map[string]any
	body := <-f.ntfy.received
	if err := json.Unmarshal([]byte(body), &got); err != nil {
		t.Fatal(err)
	}
	message, _ := got["message"].(string)
	link := Origin + "/r/" + id
	if got["topic"] != "broker-approvals" || got["click"] != link || len(got) != 4 {
		t.Fatalf("got %v", got)
	}
	for _, part := range []string{"owner", "noop", "no host", "Expires", link} {
		if !strings.Contains(message, part) {
			t.Errorf("the message lacks %q: %s", part, message)
		}
	}
	if strings.Contains(body, "secret reason") || strings.Contains(body, c.shownDigest("/r/"+id)) {
		t.Fatalf("the message says too much: %s", body)
	}
	if err := <-delivered; err != nil {
		t.Fatal(err)
	}
	s.stop()
	if n := f.count("SELECT notified FROM requests WHERE id = ?", id); n != 1 {
		t.Fatalf("notified is %d", n)
	}
}

func TestNotificationFailureIsNotFatal(t *testing.T) {
	t.Parallel()
	for name, breakIt := range map[string]func(*fixture){
		"refused":     func(f *fixture) { f.ntfy.code.Store(http.StatusForbidden) },
		"down":        func(f *fixture) { f.config.Ntfy.URL = nowhere },
		"no password": func(f *fixture) { os.Remove(f.path("ntfy-password")) },
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			breakIt(f)
			f.restart()
			<-f.serve().ready
			c := f.browser().login()
			id := c.create("")
			f.waitFor("the error", func() bool { return len(f.events(eventNotifyFailed)) == 1 })
			if f.count("SELECT notified FROM requests WHERE id = ?", id) != 0 {
				t.Fatal("marked as notified")
			}
			if err := c.approval(id, f.phone).run(); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestFullQueueDoesNotBlock(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	for range cap(f.b.notifier.queue) + 1 {
		f.b.notifier.enqueue(request{id: "x", targets: "[]"})
	}
	if len(f.events(eventNotifyFailed)) != 1 || f.lastDetail(eventNotifyFailed) != errQueueFull.Error() {
		t.Fatal("the dropped message is not logged")
	}
}

func TestLogHoldsNoSecrets(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	c := f.browser()
	w := c.get("/auth/login")
	location := must(url.Parse(w.Header().Get("Location"))).Query()
	secrets := []string{testSecret, ntfySecret, location.Get("state"), location.Get("nonce"), c.cookies[loginCookie]}
	state, code := f.idp.authorize(w.Header().Get("Location"))
	c.callback(state, code)
	c.get("/")
	secrets = append(secrets, code, c.cookies[sessionCookie], c.csrf)
	id := c.create("private words")
	path := "/r/" + id
	o := c.offer(path, c.shownDigest(path))
	c.finish(
		path+"/approve",
		o,
		f.phone.assert(o.PublicKey.Challenge, twist{clientData: func(m map[string]any) { m["challenge"] = "x" }}),
	)
	o2 := c.offer(path, c.shownDigest(path))
	c.finish(path+"/approve", o2, f.phone.assert(o2.PublicKey.Challenge, twist{}))
	secrets = append(secrets, o.PublicKey.Challenge, o2.PublicKey.Challenge, "private words")
	c.callback(state, code)
	logs := f.logs.String()
	for _, secret := range secrets {
		if secret == "" || strings.Contains(logs, secret) {
			t.Errorf("the log holds %q", secret)
		}
	}
	known := map[string]bool{}
	for _, name := range []string{
		"time", "event", "request_id", "requester", "action", "host", "digest", "serial", "source", "credential_label", "outcome", "chain", "detail",
	} {
		known[name] = true
	}
	for line := range strings.Lines(logs) {
		var fields map[string]any
		if err := json.Unmarshal([]byte(line), &fields); err != nil {
			t.Fatal(err)
		}
		for name := range fields {
			if !known[name] {
				t.Errorf("unexpected field %q", name)
			}
		}
	}
}

func TestConfig(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	good := string(must(json.Marshal(configJSON(f.config))))
	try := func(text string) error {
		f.write("config.json", []byte(text))
		return CheckConfig(f.path("config.json"))
	}
	if err := try(good); err != nil {
		t.Fatal(err)
	}
	for name, c := range map[string]struct{ old, new, want string }{
		"unknown field":      {`"state_dir"`, `"x":1,"state_dir"`, "unknown field"},
		"duplicate field":    {`"state_dir"`, `"state_dir":"/x","state_dir"`, "duplicate key"},
		"missing field":      {`"state_dir"`, `"state_dirs"`, "missing field"},
		"relative path":      {`"state_dir":"/`, `"state_dir":"`, "absolute"},
		"plain HTTP issuer":  {`"issuer":"https`, `"issuer":"http`, "https"},
		"plain HTTP ntfy":    {`"url":"https`, `"url":"http`, "https"},
		"no pinned subject":  {`"subject":"owner-sub"`, `"subject":""`, "empty"},
		"no group":           {`"group":"broker-approvers"`, `"group":""`, "empty"},
		"slow heartbeat":     {`"heartbeat_seconds":0`, `"heartbeat_seconds":3600`, "heartbeat"},
		"same label":         {`"label":"yubikey"`, `"label":"phone"`, "twice"},
		"padded credential":  {`"credential_id":"`, `"credential_id":"=`, "base64url"},
		"broken key":         {`"public_key":"`, `"public_key":"AAAA`, "public_key"},
		"broken aaguid":      {`"aaguid":"0`, `"aaguid":"`, "aaguid"},
		"control characters": {`"label":"phone"`, `"label":"a\nb"`, "label"},
	} {
		if !strings.Contains(good, c.old) {
			t.Fatalf("%s: %q is not in the config", name, c.old)
		}
		if err := try(strings.Replace(good, c.old, c.new, 1)); err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: got %v", name, err)
		}
	}
	if got := f.config.SocketNames(); len(got) != 1 || got[0] != "ui" {
		t.Fatalf("sockets: %v", got)
	}
	f.config.APIListener = true
	if got := f.config.SocketNames(); len(got) != 2 {
		t.Fatalf("sockets: %v", got)
	}
}

func configJSON(c Config) map[string]any {
	raw := must(json.Marshal(c))
	var out map[string]any
	if err := json.Unmarshal(raw, &out); err != nil {
		panic(err)
	}
	return out
}

func TestAlgorithms(t *testing.T) {
	t.Parallel()
	es256k := newSoftKey("x", false)
	key := es256k.cose()
	for i, b := range key {
		if b == 0x26 {
			key[i] = 0x27
			break
		}
	}
	if err := checkAlgorithm(key); err == nil {
		t.Fatal("a key with a swapped algorithm was accepted")
	}
}

func TestMissingSecretsStopTheStart(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	f.write("client-secret", nil)
	if _, err := New(f.t.Context(), f.config, "test", NewEventLog(io.Discard, f.now), f.now); err == nil {
		t.Fatal("started without a client secret")
	}
}
