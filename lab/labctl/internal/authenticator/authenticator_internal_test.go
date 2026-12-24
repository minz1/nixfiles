package authenticator

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"slices"
	"testing"
	"time"
)

const (
	testOrigin = "https://broker.example"
	testParty  = "broker.example"
)

func testKey(t *testing.T, synced bool) Passkey {
	t.Helper()
	raw := sha256.Sum256([]byte("authenticator test"))
	key, err := ecdsa.ParseRawPrivateKey(elliptic.P256(), raw[:])
	if err != nil {
		t.Fatal(err)
	}
	return Passkey{Label: "test", ID: []byte("credential"), Key: key, Synced: synced}
}

func testOffer() Offer {
	return Offer{Challenge: "Y2hhbGxlbmdl", RelyingParty: testParty, UserVerification: "required"}
}

func decode(t *testing.T, text string) []byte {
	t.Helper()
	raw, err := base64.RawURLEncoding.DecodeString(text)
	if err != nil {
		t.Fatal(err)
	}
	return raw
}

type view struct {
	signed, party, present, verified bool
	client                           clientData
	flags                            byte
	count                            []byte
}

func open(t *testing.T, p Passkey, a Assertion) view {
	t.Helper()
	client, data := decode(t, a.Response.ClientDataJSON), decode(t, a.Response.AuthenticatorData)
	if len(data) != sha256.Size+5 {
		t.Fatalf("authenticator data has %d bytes", len(data))
	}
	clientHash, party := sha256.Sum256(client), sha256.Sum256([]byte(testParty))
	digest := sha256.Sum256(slices.Concat(data, clientHash[:]))
	v := view{
		signed: ecdsa.VerifyASN1(&p.Key.PublicKey, digest[:], decode(t, a.Response.Signature)),
		party:  slices.Equal(data[:sha256.Size], party[:]),
		flags:  data[sha256.Size],
		count:  data[sha256.Size+1:],
	}
	v.present, v.verified = v.flags&flagPresent != 0, v.flags&flagVerified != 0
	if err := json.Unmarshal(client, &v.client); err != nil {
		t.Fatal(err)
	}
	return v
}

func TestAssert(t *testing.T) {
	t.Parallel()
	good := clientData{Type: "webauthn.get", Challenge: testOffer().Challenge, Origin: testOrigin}
	for _, tamper := range append(Tampers(), TamperNone) {
		t.Run("tamper "+string(tamper), func(t *testing.T) {
			t.Parallel()
			p := testKey(t, true)
			a, err := p.Assert(testOffer(), testOrigin, time.Unix(100, 0), tamper, false)
			if err != nil {
				t.Fatal(err)
			}
			v := open(t, p, a)
			got := map[Tamper]bool{
				TamperNone:         tamper == TamperNone,
				TamperSignature:    !v.signed,
				TamperOrigin:       v.client.Origin != good.Origin,
				TamperRelyingParty: !v.party,
				TamperChallenge:    v.client.Challenge != good.Challenge,
				TamperPresence:     !v.present,
				TamperVerification: !v.verified,
			}
			for kind, changed := range got {
				if changed != (kind == tamper) {
					t.Errorf("%s: changed is %t", kind, changed)
				}
			}
			if v.client.Type != good.Type || v.client.CrossOrigin {
				t.Errorf("client data %+v", v.client)
			}
		})
	}
}

func TestCounter(t *testing.T) {
	t.Parallel()
	for _, c := range []struct {
		synced bool
		flags  byte
		count  []byte
	}{
		{true, 0x1d, []byte{0, 0, 0, 0}},
		{false, 0x05, []byte{0, 0, 1, 2}},
	} {
		p := testKey(t, c.synced)
		a, err := p.Assert(testOffer(), testOrigin, time.Unix(0x102, 0), TamperNone, false)
		if err != nil {
			t.Fatal(err)
		}
		if v := open(t, p, a); v.flags != c.flags || !slices.Equal(v.count, c.count) {
			t.Errorf("synced %t: flags %#x, count %v", c.synced, v.flags, v.count)
		}
	}
}

func TestSignCount(t *testing.T) {
	t.Parallel()
	for _, count := range []uint32{0, 7, 8, 0xffffffff} {
		p := testKey(t, false)
		p.SignCount = &count
		a, err := p.Assert(testOffer(), testOrigin, time.Unix(0x102, 0), TamperNone, false)
		if err != nil {
			t.Fatal(err)
		}
		if v := open(t, p, a); !v.signed || !slices.Equal(v.count, binary.BigEndian.AppendUint32(nil, count)) {
			t.Errorf("count %d: sent %v, signed %t", count, v.count, v.signed)
		}
	}
}

func TestDeterministic(t *testing.T) {
	t.Parallel()
	p := testKey(t, false)
	first, firstErr := p.Assert(testOffer(), testOrigin, time.Unix(1, 0), TamperNone, false)
	second, secondErr := p.Assert(testOffer(), testOrigin, time.Unix(1, 0), TamperNone, false)
	if err := errors.Join(firstErr, secondErr); err != nil {
		t.Fatal(err)
	}
	if first != second {
		t.Errorf("%+v differs from %+v", first, second)
	}
}

func TestBadOffers(t *testing.T) {
	t.Parallel()
	p := testKey(t, true)
	other := testOffer()
	other.AllowCredentials = []Descriptor{{ID: "b3RoZXI", Type: "public-key"}}
	preferred := testOffer()
	preferred.UserVerification = "preferred"
	empty := testOffer()
	empty.Challenge = ""
	for name, offer := range map[string]Offer{"other": other, "preferred": preferred, "empty": empty} {
		if _, err := p.Assert(offer, testOrigin, time.Unix(1, 0), TamperNone, false); !errors.Is(err, errOffer) {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := p.Assert(other, testOrigin, time.Unix(1, 0), TamperNone, true); err != nil {
		t.Errorf("forced: %v", err)
	}
}

func TestEntry(t *testing.T) {
	t.Parallel()
	entry, err := testKey(t, true).Entry()
	if err != nil {
		t.Fatal(err)
	}
	key := decode(t, entry.PublicKey)
	if len(key) != 77 || key[0] != 0xa5 {
		t.Errorf("COSE key %x", key)
	}
	if entry.CredentialID != "Y3JlZGVudGlhbA" || !entry.BackupEligible {
		t.Errorf("entry %+v", entry)
	}
}

func TestParseTamper(t *testing.T) {
	t.Parallel()
	if _, err := ParseTamper("origin"); err != nil {
		t.Error(err)
	}
	if _, err := ParseTamper("nothing"); !errors.Is(err, errTamper) {
		t.Errorf("got %v", err)
	}
}
