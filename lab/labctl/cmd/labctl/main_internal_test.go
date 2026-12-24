package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/fixtures"
)

type lines chan string

func (l lines) Write(p []byte) (int, error) {
	l <- string(p)
	return len(p), nil
}

func secretFile(t *testing.T, content string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "secret")
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func start(t *testing.T, args ...string) (string, func()) {
	t.Helper()
	ctx, cancel := context.WithCancel(t.Context())
	out, done := make(lines, 1), make(chan error, 1)
	go func() { done <- run(ctx, program{out: out, now: time.Now}, args) }()
	select {
	case line := <-out:
		address := strings.TrimSpace(strings.TrimPrefix(line, "listening on "))
		return address, func() {
			cancel()
			if err := <-done; err != nil {
				t.Errorf("%s stopped with %v", args[0], err)
			}
		}
	case err := <-done:
		cancel()
		t.Fatalf("%s: %v", args[0], err)
	}
	return "", cancel
}

func status(t *testing.T, address, host, path string) int {
	t.Helper()
	roots, err := fixtures.Roots()
	if err != nil {
		t.Fatal(err)
	}
	client := &http.Client{Transport: &http.Transport{
		TLSClientConfig: &tls.Config{RootCAs: roots, ServerName: host, MinVersion: tls.VersionTLS12},
	}}
	defer client.CloseIdleConnections()
	r, err := http.NewRequestWithContext(t.Context(), http.MethodGet, "https://"+address+path, http.NoBody)
	if err != nil {
		t.Fatal(err)
	}
	response, err := client.Do(r)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	return response.StatusCode
}

func TestServers(t *testing.T) {
	t.Parallel()
	secret := secretFile(t, "secret\n")
	for _, c := range []struct {
		args       []string
		host, path string
	}{
		{
			[]string{"idp", "--listen", "127.0.0.1:0", "--client-secret-file", secret},
			"auth.minz1.com", "/application/o/broker/.well-known/openid-configuration",
		},
		{
			[]string{"ntfy", "--listen", "127.0.0.1:0", "--password-file", secret},
			"minz-services-0.internal", "/lab/messages",
		},
	} {
		address, stop := start(t, c.args...)
		if got := status(t, address, c.host, c.path); got != http.StatusOK {
			t.Errorf("%s: %d", c.args[0], got)
		}
		stop()
	}
}

func TestUsage(t *testing.T) {
	t.Parallel()
	for _, args := range [][]string{
		{}, {"unknown"}, {"fixtures"}, {"idp", "extra"}, {"approve"}, {"approve", "--create", "x", "req_1"},
		{"deny", "req_1", "req_2"}, {"freeze"},
	} {
		var out bytes.Buffer
		if err := run(t.Context(), program{out: &out, now: time.Now}, args); !errors.Is(err, errUsage) {
			t.Errorf("%v: %v", args, err)
		}
	}
}

func TestBadSignCount(t *testing.T) {
	t.Parallel()
	for _, count := range []string{"-1", "4294967296", "many", ""} {
		args := []string{"approve", "--sign-count", count, "req_1"}
		err := run(t.Context(), program{out: io.Discard, now: time.Now}, args)
		if err == nil || !strings.Contains(err.Error(), "sign-count") {
			t.Errorf("%q: %v", count, err)
		}
	}
}

func TestSecretFiles(t *testing.T) {
	t.Parallel()
	if _, err := readSecret(secretFile(t, "\n")); !errors.Is(err, errEmpty) {
		t.Errorf("empty file: %v", err)
	}
	if got, err := readSecret(secretFile(t, "value\n")); err != nil || got != "value" {
		t.Errorf("got %q, %v", got, err)
	}
}

func TestOwnerFlags(t *testing.T) {
	t.Parallel()
	var o owner
	flags := o.flags("test")
	if err := flags.Parse([]string{"--source", "10.8.0.8", "--resolve", "a:1=b:2"}); err != nil {
		t.Fatal(err)
	}
	if o.config.Source.String() != "10.8.0.8" || o.config.Resolve["a:1"] != "b:2" {
		t.Errorf("config %+v", o.config)
	}
}
