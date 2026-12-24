package fixtures

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/sha256"
	"errors"
	"fmt"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/authenticator"
)

const (
	Seed = "minz-broker-simulation-lab-seed-1"

	keyBytes        = 32
	serialBytes     = 16
	credentialBytes = 20
	scalarAttempts  = 8
)

var (
	errScalar  = errors.New("no valid P-256 scalar")
	errPasskey = errors.New("unknown passkey")
)

func derive(name string, length int) ([]byte, error) {
	return hkdf.Key(sha256.New, []byte(Seed), nil, name, length)
}

func P256(name string) (*ecdsa.PrivateKey, error) {
	for attempt := range scalarAttempts {
		raw, err := derive(fmt.Sprintf("p256/%s/%d", name, attempt), keyBytes)
		if err != nil {
			return nil, err
		}
		if key, parseErr := ecdsa.ParseRawPrivateKey(elliptic.P256(), raw); parseErr == nil {
			return key, nil
		}
	}
	return nil, fmt.Errorf("%w for %s", errScalar, name)
}

func Ed25519(name string) (ed25519.PrivateKey, error) {
	raw, err := derive("ed25519/"+name, ed25519.SeedSize)
	if err != nil {
		return nil, err
	}
	return ed25519.NewKeyFromSeed(raw), nil
}

func PasskeyNames() []string { return []string{"phone", "stranger", "yubikey"} }

func Passkey(name string) (authenticator.Passkey, error) {
	synced := map[string]bool{"phone": true, "stranger": true, "yubikey": false}
	backedUp, known := synced[name]
	if !known {
		return authenticator.Passkey{}, fmt.Errorf("%w: %q, want one of %q", errPasskey, name, PasskeyNames())
	}
	key, err := P256("passkey/" + name)
	if err != nil {
		return authenticator.Passkey{}, err
	}
	id, err := derive("credential/"+name, credentialBytes)
	if err != nil {
		return authenticator.Passkey{}, err
	}
	return authenticator.Passkey{Label: "lab " + name, ID: id, Key: key, Synced: backedUp}, nil
}
