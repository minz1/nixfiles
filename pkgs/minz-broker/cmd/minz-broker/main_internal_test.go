package main

import (
	"bufio"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/broker"
)

func TestMain(m *testing.M) {
	if os.Getenv("MINZ_BROKER_TEST_MAIN") == "1" {
		main()
		return
	}
	os.Exit(m.Run())
}

func must[T any](v T, err error) T {
	if err != nil {
		panic(err)
	}
	return v
}

type setup struct {
	t      *testing.T
	dir    string
	ca     *x509.Certificate
	caKey  *ecdsa.PrivateKey
	serial int64
}

func newSetup(t *testing.T, api bool) *setup {
	t.Helper()
	s := &setup{t: t, dir: t.TempDir(), caKey: must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))}
	template := &x509.Certificate{
		SerialNumber: big.NewInt(1), Subject: pkix.Name{Organization: []string{"Let's Encrypt"}},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour),
		IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign,
	}
	s.ca = must(
		x509.ParseCertificate(must(x509.CreateCertificate(rand.Reader, template, template, s.caKey.Public(), s.caKey))),
	)
	s.pem("ca.pem", "CERTIFICATE", s.ca.Raw)
	s.issue(broker.Host)
	s.file("secret", "secret")
	s.file("state/.keep", "")
	path := func(name string) string { return filepath.Join(s.dir, name) }
	config := map[string]any{
		"state_dir":         path("state"),
		"api_listener":      api,
		"heartbeat_seconds": 1,
		"ui_tls": map[string]any{
			"cert_file":           path("cert.pem"),
			"key_file":            path("key.pem"),
			"roots_file":          path("ca.pem"),
			"issuer_organization": "Let's Encrypt",
		},
		"oidc": map[string]any{
			"issuer":             "https://auth.invalid/",
			"client_id":          "broker",
			"client_secret_file": path("secret"),
			"ca_file":            path("ca.pem"),
			"subject":            "sub",
			"group":              "broker-approvers",
		},
		"ntfy": map[string]any{
			"url":           "https://ntfy.invalid/",
			"topic":         "t",
			"username":      "broker",
			"password_file": path("secret"),
			"ca_file":       path("ca.pem"),
		},
		"passkeys": []any{},
	}
	s.file("config.json", string(must(json.Marshal(config))))
	return s
}

func (s *setup) file(name, content string) {
	s.t.Helper()
	path := filepath.Join(s.dir, name)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		s.t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		s.t.Fatal(err)
	}
}

func (s *setup) pem(name, kind string, der []byte) {
	s.file(name, string(pem.EncodeToMemory(&pem.Block{Type: kind, Bytes: der})))
}

func (s *setup) issue(name string) int64 {
	s.serial++
	key := must(ecdsa.GenerateKey(elliptic.P256(), rand.Reader))
	template := &x509.Certificate{
		SerialNumber: big.NewInt(s.serial),
		DNSNames:     []string{name},
		NotBefore: time.Now().
			Add(-time.Hour),
		NotAfter:    time.Now().Add(time.Hour),
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	s.pem("cert.pem", "CERTIFICATE", must(x509.CreateCertificate(rand.Reader, template, s.ca, key.Public(), s.caKey)))
	s.pem("key.pem", "PRIVATE KEY", must(x509.MarshalPKCS8PrivateKey(key)))
	return s.serial
}

type process struct {
	s       *setup
	cmd     *exec.Cmd
	mu      sync.Mutex
	lines   []map[string]any
	changed chan struct{}
	done    chan error
	notify  *net.UnixConn
	address string
}

func (s *setup) start(names string, sockets int) *process {
	s.t.Helper()
	p := &process{s: s, done: make(chan error, 1), changed: make(chan struct{})}
	notifyPath := filepath.Join(s.dir, "notify")
	os.Remove(notifyPath)
	p.notify = must(net.ListenUnixgram("unixgram", &net.UnixAddr{Name: notifyPath, Net: "unixgram"}))
	s.t.Cleanup(func() { p.notify.Close() })
	p.cmd = exec.Command(
		"/bin/sh",
		"-c",
		`LISTEN_PID=$$ exec "$0" "$@"`,
		os.Args[0],
		"--config",
		filepath.Join(s.dir, "config.json"),
	)
	p.cmd.Env = append(
		os.Environ(),
		"MINZ_BROKER_TEST_MAIN=1",
		"NOTIFY_SOCKET="+notifyPath,
		"LISTEN_FDNAMES="+names,
		"LISTEN_FDS="+string(rune('0'+sockets)),
	)
	for range sockets {
		listener := must(net.ListenTCP("tcp", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)}))
		if p.address == "" {
			p.address = listener.Addr().String()
		}
		p.cmd.ExtraFiles = append(p.cmd.ExtraFiles, must(listener.File()))
		listener.Close()
	}
	out := must(p.cmd.StdoutPipe())
	p.cmd.Stderr = os.Stderr
	if err := p.cmd.Start(); err != nil {
		s.t.Fatal(err)
	}
	for _, file := range p.cmd.ExtraFiles {
		file.Close()
	}
	go func() {
		scanner := bufio.NewScanner(out)
		for scanner.Scan() {
			var line map[string]any
			if err := json.Unmarshal(scanner.Bytes(), &line); err != nil {
				s.t.Errorf("stdout is not JSON lines: %q", scanner.Text())
				continue
			}
			p.mu.Lock()
			p.lines = append(p.lines, line)
			close(p.changed)
			p.changed = make(chan struct{})
			p.mu.Unlock()
		}
		p.done <- p.cmd.Wait()
	}()
	s.t.Cleanup(func() { p.cmd.Process.Kill() })
	return p
}

func (p *process) events(name string) []map[string]any {
	p.mu.Lock()
	defer p.mu.Unlock()
	var out []map[string]any
	for _, line := range p.lines {
		if line["event"] == name {
			out = append(out, line)
		}
	}
	return out
}

func (p *process) wait(name string, count int) {
	p.s.t.Helper()
	limit := time.After(20 * time.Second)
	for {
		p.mu.Lock()
		changed := p.changed
		p.mu.Unlock()
		if len(p.events(name)) >= count {
			return
		}
		select {
		case <-changed:
		case <-limit:
			p.s.t.Fatalf("no %s event", name)
		}
	}
}

func (p *process) notified(want string) {
	p.s.t.Helper()
	p.notify.SetReadDeadline(time.Now().Add(20 * time.Second))
	buf := make([]byte, 64)
	n, err := p.notify.Read(buf)
	if err != nil || string(buf[:n]) != want {
		p.s.t.Fatalf("notify: %q, %v", buf[:n], err)
	}
}

func (p *process) servedSerial() (int64, error) {
	roots := x509.NewCertPool()
	roots.AddCert(p.s.ca)
	var serial int64
	client := &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{
		TLSClientConfig: &tls.Config{RootCAs: roots}, DisableKeepAlives: true,
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", p.address)
		},
	}}
	resp, err := client.Get(broker.Origin + "/healthz")
	if err != nil {
		return 0, err
	}
	defer resp.Body.Close()
	serial = resp.TLS.PeerCertificates[0].SerialNumber.Int64()
	if resp.StatusCode != http.StatusOK {
		return serial, errors.New(resp.Status)
	}
	return serial, nil
}

func (p *process) stop() {
	p.s.t.Helper()
	p.cmd.Process.Signal(syscall.SIGTERM)
	p.notified("STOPPING=1")
	if err := <-p.done; err != nil {
		p.s.t.Fatalf("exit: %v", err)
	}
}

func TestDaemon(t *testing.T) {
	t.Parallel()
	s := newSetup(t, false)
	p := s.start("ui", 1)
	p.notified("READY=1")
	if serial, err := p.servedSerial(); err != nil || serial != 1 {
		t.Fatalf("serial %d, %v", serial, err)
	}
	p.wait("heartbeat", 2)

	s.issue("auth.minz1.com")
	p.cmd.Process.Signal(syscall.SIGHUP)
	p.wait("certificate_rejected", 1)
	if serial, err := p.servedSerial(); err != nil || serial != 1 {
		t.Fatalf("after a bad reload: serial %d, %v", serial, err)
	}

	want := s.issue(broker.Host)
	p.cmd.Process.Signal(syscall.SIGHUP)
	p.wait("certificate_loaded", 2)
	if serial, err := p.servedSerial(); err != nil || serial != want {
		t.Fatalf("after a good reload: serial %d, %v", serial, err)
	}
	p.stop()
	if len(p.events("started")) != 1 {
		t.Fatal("a reload restarted the broker")
	}

	info := must(os.Stat(filepath.Join(s.dir, "state", "broker.db")))
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("database mode is %v", info.Mode())
	}

	again := s.start("ui", 1)
	again.notified("READY=1")
	again.wait("started", 1)
	if again.events("started")[0]["chain"] == p.events("started")[0]["chain"] {
		t.Fatal("two starts share a chain")
	}
	again.stop()
}

func TestDaemonRefusesOtherSockets(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		api     bool
		names   string
		sockets int
	}{
		"unknown name":      {false, "web", 1},
		"extra socket":      {false, "ui:api", 2},
		"api missing":       {true, "ui", 1},
		"none":              {false, "", 0},
		"names do not fit":  {false, "ui", 2},
		"the same one more": {false, "ui:ui", 2},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			s := newSetup(t, c.api)
			p := s.start(c.names, c.sockets)
			if err := <-p.done; err == nil {
				t.Fatal("exited without an error")
			}
			failed := p.events("start_failed")
			if len(failed) != 1 || !strings.Contains(fmt.Sprint(failed[0]["detail"]), "socket activation") {
				t.Fatalf("log: %v", p.lines)
			}
			if _, err := os.Stat(filepath.Join(s.dir, "state", "broker.db")); err == nil {
				t.Fatal("the database was opened")
			}
		})
	}
}

func TestDaemonWithAPISocket(t *testing.T) {
	t.Parallel()
	p := newSetup(t, true).start("ui:api", 2)
	p.notified("READY=1")
	p.wait("api_listener_closed", 1)
	if _, err := p.servedSerial(); err != nil {
		t.Fatal(err)
	}
	p.stop()
}
