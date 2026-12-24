package fixtures

import (
	"bytes"
	"crypto/ed25519"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"maps"
	"os"
	"path/filepath"
	"slices"
	"testing"
	"time"
)

func TestSameEveryTime(t *testing.T) {
	t.Parallel()
	first, firstErr := build()
	second, secondErr := build()
	if err := errors.Join(firstErr, secondErr); err != nil {
		t.Fatal(err)
	}
	if !maps.EqualFunc(first.files, second.files, bytes.Equal) {
		t.Error("two runs wrote different files")
	}
}

func TestWrite(t *testing.T) {
	t.Parallel()
	dir := filepath.Join(t.TempDir(), "out")
	if err := Write(dir); err != nil {
		t.Fatal(err)
	}
	want, err := build()
	if err != nil {
		t.Fatal(err)
	}
	for name, content := range want.files {
		got, readErr := os.ReadFile(filepath.Join(dir, name))
		if readErr != nil {
			t.Fatal(readErr)
		}
		if !bytes.Equal(got, content) {
			t.Errorf("%s differs", name)
		}
	}
}

func TestBech32(t *testing.T) {
	t.Parallel()
	data, err := hex.DecodeString("00443214c74254b635cf84653a56d7c675be77df")
	if err != nil {
		t.Fatal(err)
	}
	if got := bech32("abcdef", data); got != "abcdef1qpzry9x8gf2tvdw0s3jn54khce6mua7lmqqqxw" {
		t.Errorf("got %s", got)
	}
}

func TestFingerprint(t *testing.T) {
	t.Parallel()
	key, err := base64.StdEncoding.DecodeString("ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICA=")
	if err != nil {
		t.Fatal(err)
	}
	const (
		public      = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg"
		fingerprint = "SHA256:vNm4r3VaEA6ns1/VU6RfTy9kWAWDzgpVF8dWDboyL0o"
	)
	if got := sshPublic(ed25519.PublicKey(key)); got != public {
		t.Errorf("public key %s", got)
	}
	if got := sshFingerprint(ed25519.PublicKey(key)); got != fingerprint {
		t.Errorf("fingerprint %s", got)
	}
}

func TestChains(t *testing.T) {
	t.Parallel()
	made, err := certificates()
	if err != nil {
		t.Fatal(err)
	}
	roots, err := Roots()
	if err != nil {
		t.Fatal(err)
	}
	for name, host := range map[string]string{"ui": "broker.minz1.com", "services": "auth.minz1.com"} {
		chain := x509.NewCertPool()
		for _, cert := range made[name].chain {
			chain.AddCert(cert)
		}
		_, err = made[name].cert.Verify(x509.VerifyOptions{
			DNSName: host, Roots: roots, Intermediates: chain,
			CurrentTime: time.Date(firstYear, time.December, 24, 0, 0, 0, 0, time.UTC),
		})
		if err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	if org := made["ui"].cert.Issuer.Organization; !slices.Equal(org, []string{"Let's Encrypt"}) {
		t.Errorf("UI issuer %q", org)
	}
	if len(made["ui"].chain) != 0 || len(made["services"].chain) != 1 {
		t.Error("only the services certificate carries an intermediate")
	}
}

func TestUnknownPasskey(t *testing.T) {
	t.Parallel()
	if _, err := Passkey("nobody"); !errors.Is(err, errPasskey) {
		t.Errorf("got %v", err)
	}
}
