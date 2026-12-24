package fixtures

import (
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"

	"git.minz1.com/minz1/nixfiles/lab/labctl/internal/authenticator"
)

const (
	cacheName  = "minz-broker-lab-1"
	filePerm   = 0o600
	folderPerm = 0o700
)

var errKeyType = errors.New("not an Ed25519 public key")

type SSHKey struct {
	Public      string `json:"public"`
	Fingerprint string `json:"fingerprint"`
}

type JWK struct {
	KeyType   string `json:"kty"`
	Curve     string `json:"crv"`
	X         string `json:"x"`
	Y         string `json:"y"`
	ID        string `json:"kid"`
	Algorithm string `json:"alg"`
	Use       string `json:"use"`
	D         string `json:"d,omitempty"`
}

type Identities struct {
	Seed         string                         `json:"seed"`
	Certificates map[string]Certificate         `json:"certificates"`
	SSH          map[string]SSHKey              `json:"ssh"`
	Passkeys     map[string]authenticator.Entry `json:"passkeys"`
	JWKs         map[string]JWK                 `json:"jwks"`
	CacheKey     string                         `json:"cache_key"`
	Age          string                         `json:"age"`
}

type bundle struct {
	identities Identities
	files      map[string][]byte
}

func sshNames() []string { return []string{"client", "release", "user-ca"} }

func PublicJWK(key *ecdsa.PublicKey) (JWK, error) {
	point, err := key.Bytes()
	if err != nil {
		return JWK{}, err
	}
	b64 := base64.RawURLEncoding
	half := 1 + keyBytes
	k := JWK{KeyType: "EC", Curve: "P-256", X: b64.EncodeToString(point[1:half]), Y: b64.EncodeToString(point[half:])}
	sum := sha256.Sum256(fmt.Appendf(nil, `{"crv":%q,"kty":%q,"x":%q,"y":%q}`, k.Curve, k.KeyType, k.X, k.Y))
	k.ID, k.Algorithm, k.Use = b64.EncodeToString(sum[:]), "ES256", "sig"
	return k, nil
}

func SigningKey() (*ecdsa.PrivateKey, error) { return P256("jwk/idp") }

func (b *bundle) addCertificates() error {
	made, err := certificates()
	if err != nil {
		return err
	}
	for name, p := range made {
		b.identities.Certificates[name] = p.public()
		b.files[name+".crt"] = p.certificatePEM()
		if b.files[name+".key"], err = p.keyPEM(); err != nil {
			return err
		}
	}
	return nil
}

func (b *bundle) addSSH() error {
	for _, name := range sshNames() {
		key, err := Ed25519("ssh/" + name)
		if err != nil {
			return err
		}
		public, ok := key.Public().(ed25519.PublicKey)
		if !ok {
			return errKeyType
		}
		entry := SSHKey{Public: sshPublic(public), Fingerprint: sshFingerprint(public)}
		b.identities.SSH[name] = entry
		b.files["ssh-"+name] = sshPrivate(key, public, "lab-"+name)
		b.files["ssh-"+name+".pub"] = []byte(entry.Public + "\n")
	}
	return nil
}

func (b *bundle) addPasskeys() error {
	for _, name := range PasskeyNames() {
		key, err := Passkey(name)
		if err != nil {
			return err
		}
		if b.identities.Passkeys[name], err = key.Entry(); err != nil {
			return err
		}
	}
	return nil
}

func (b *bundle) addJWKs() error {
	for _, name := range []string{"broker-ssh", "idp"} {
		key, err := P256("jwk/" + name)
		if err != nil {
			return err
		}
		public, err := PublicJWK(&key.PublicKey)
		if err != nil {
			return err
		}
		b.identities.JWKs[name] = public
		raw, err := key.Bytes()
		if err != nil {
			return err
		}
		public.D = base64.RawURLEncoding.EncodeToString(raw)
		if b.files[name+".jwk"], err = json.Marshal(public); err != nil {
			return err
		}
	}
	return nil
}

func (b *bundle) addCacheAndAge() error {
	key, err := Ed25519("cache")
	if err != nil {
		return err
	}
	public, ok := key.Public().(ed25519.PublicKey)
	if !ok {
		return errKeyType
	}
	b.identities.CacheKey = cacheName + ":" + base64.StdEncoding.EncodeToString(public)
	b.files["cache.secret"] = []byte(cacheName + ":" + base64.StdEncoding.EncodeToString(key))
	identity, recipient, err := ageIdentity("hosts")
	if err != nil {
		return err
	}
	b.identities.Age = recipient
	b.files["age.txt"] = []byte(identity + "\n")
	return nil
}

func build() (bundle, error) {
	b := bundle{
		identities: Identities{
			Seed:         Seed,
			Certificates: map[string]Certificate{},
			SSH:          map[string]SSHKey{},
			Passkeys:     map[string]authenticator.Entry{},
			JWKs:         map[string]JWK{},
		},
		files: map[string][]byte{},
	}
	for _, add := range []func() error{
		b.addCertificates, b.addSSH, b.addPasskeys, b.addJWKs, b.addCacheAndAge,
	} {
		if err := add(); err != nil {
			return bundle{}, err
		}
	}
	listing, err := json.MarshalIndent(b.identities, "", "  ")
	if err != nil {
		return bundle{}, err
	}
	b.files["identities.json"] = append(listing, '\n')
	return b, nil
}

func Write(dir string) error {
	b, err := build()
	if err != nil {
		return err
	}
	if err = os.MkdirAll(dir, folderPerm); err != nil {
		return err
	}
	for name, content := range b.files {
		if err = os.WriteFile(filepath.Join(dir, name), content, filePerm); err != nil {
			return err
		}
	}
	return nil
}
