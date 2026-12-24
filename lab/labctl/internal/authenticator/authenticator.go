package authenticator

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"slices"
	"time"
)

const (
	AAGUID = "00000000-0000-0000-0000-000000000000"

	flagPresent  byte = 0x01
	flagVerified byte = 0x04
	flagEligible byte = 0x08
	flagBackedUp byte = 0x10

	coordinateBytes = 32
)

var (
	errOffer  = errors.New("the options can't be answered")
	errTamper = errors.New("unknown way to tamper")
)

type Tamper string

const (
	TamperNone         Tamper = ""
	TamperSignature    Tamper = "signature"
	TamperOrigin       Tamper = "origin"
	TamperRelyingParty Tamper = "relying-party"
	TamperChallenge    Tamper = "challenge"
	TamperPresence     Tamper = "user-presence"
	TamperVerification Tamper = "user-verification"
)

func Tampers() []Tamper {
	return []Tamper{
		TamperSignature, TamperOrigin, TamperRelyingParty, TamperChallenge, TamperPresence, TamperVerification,
	}
}

func ParseTamper(name string) (Tamper, error) {
	t := Tamper(name)
	if t != TamperNone && !slices.Contains(Tampers(), t) {
		return TamperNone, fmt.Errorf("%w: %q, want one of %q", errTamper, name, Tampers())
	}
	return t, nil
}

type Passkey struct {
	Label  string
	ID     []byte
	Key    *ecdsa.PrivateKey
	Synced bool

	SignCount *uint32
}

type Entry struct {
	Label          string `json:"label"`
	CredentialID   string `json:"credential_id"`
	PublicKey      string `json:"public_key"`
	AAGUID         string `json:"aaguid"`
	BackupEligible bool   `json:"backup_eligible"`
}

type Offer struct {
	Challenge        string       `json:"challenge"`
	RelyingParty     string       `json:"rpId"`
	UserVerification string       `json:"userVerification"`
	AllowCredentials []Descriptor `json:"allowCredentials"`
}

type Descriptor struct {
	ID   string `json:"id"`
	Type string `json:"type"`
}

type Assertion struct {
	ID       string   `json:"id"`
	RawID    string   `json:"rawId"`
	Type     string   `json:"type"`
	Response Response `json:"response"`
}

type Response struct {
	ClientDataJSON    string `json:"clientDataJSON"`
	AuthenticatorData string `json:"authenticatorData"`
	Signature         string `json:"signature"`
}

type clientData struct {
	Type        string `json:"type"`
	Challenge   string `json:"challenge"`
	Origin      string `json:"origin"`
	CrossOrigin bool   `json:"crossOrigin"`
}

func encode(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func (p Passkey) cose() ([]byte, error) {
	point, err := p.Key.PublicKey.Bytes()
	if err != nil {
		return nil, err
	}
	if p.Key.Curve != elliptic.P256() {
		return nil, errors.New("only P-256 keys are supported")
	}
	x, y := point[1:1+coordinateBytes], point[1+coordinateBytes:]
	return slices.Concat(
		[]byte{0xa5, 0x01, 0x02, 0x03, 0x26, 0x20, 0x01, 0x21, 0x58, coordinateBytes}, x,
		[]byte{0x22, 0x58, coordinateBytes}, y,
	), nil
}

func (p Passkey) Entry() (Entry, error) {
	key, err := p.cose()
	if err != nil {
		return Entry{}, err
	}
	return Entry{
		Label: p.Label, CredentialID: encode(p.ID), PublicKey: encode(key), AAGUID: AAGUID, BackupEligible: p.Synced,
	}, nil
}

func (p Passkey) data(relyingParty string, now time.Time, tamper Tamper) []byte {
	flags := flagPresent | flagVerified
	var count uint32
	if p.Synced {
		flags |= flagEligible | flagBackedUp
	} else {
		count = uint32(max(now.Unix(), 0) & math.MaxUint32)
	}
	if p.SignCount != nil {
		count = *p.SignCount
	}
	switch tamper {
	case TamperPresence:
		flags &^= flagPresent
	case TamperVerification:
		flags &^= flagVerified
	case TamperRelyingParty:
		relyingParty = "other." + relyingParty
	case TamperNone, TamperSignature, TamperOrigin, TamperChallenge:
	}
	party := sha256.Sum256([]byte(relyingParty))
	return binary.BigEndian.AppendUint32(append(party[:], flags), count)
}

func (o Offer) allows(id string) bool {
	return len(o.AllowCredentials) == 0 ||
		slices.ContainsFunc(o.AllowCredentials, func(d Descriptor) bool { return d.ID == id })
}

func (o Offer) client(origin string, tamper Tamper) ([]byte, error) {
	data := clientData{Type: "webauthn.get", Challenge: o.Challenge, Origin: origin}
	switch tamper {
	case TamperOrigin:
		data.Origin = "https://evil.example"
	case TamperChallenge:
		other := sha256.Sum256([]byte(o.Challenge))
		data.Challenge = encode(other[:])
	case TamperNone, TamperSignature, TamperRelyingParty, TamperPresence, TamperVerification:
	}
	return json.Marshal(data)
}

func (p Passkey) Assert(o Offer, origin string, now time.Time, tamper Tamper, force bool) (Assertion, error) {
	id := encode(p.ID)
	switch {
	case o.Challenge == "" || o.RelyingParty == "":
		return Assertion{}, fmt.Errorf("%w: no challenge or relying party", errOffer)
	case o.UserVerification != "required":
		return Assertion{}, fmt.Errorf("%w: user verification is %q", errOffer, o.UserVerification)
	case !force && !o.allows(id):
		return Assertion{}, fmt.Errorf("%w: passkey %q isn't allowed", errOffer, p.Label)
	}
	client, err := o.client(origin, tamper)
	if err != nil {
		return Assertion{}, err
	}
	data := p.data(o.RelyingParty, now, tamper)
	clientHash := sha256.Sum256(client)
	digest := sha256.Sum256(slices.Concat(data, clientHash[:]))
	if tamper == TamperSignature {
		digest = sha256.Sum256(digest[:])
	}
	signature, err := p.Key.Sign(nil, digest[:], crypto.SHA256)
	if err != nil {
		return Assertion{}, err
	}
	return Assertion{ID: id, RawID: id, Type: "public-key", Response: Response{
		ClientDataJSON: encode(client), AuthenticatorData: encode(data), Signature: encode(signature),
	}}, nil
}
