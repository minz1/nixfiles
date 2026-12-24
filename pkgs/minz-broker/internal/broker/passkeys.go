package broker

import (
	"bytes"
	"encoding/base64"
	"errors"
	"fmt"
	"slices"
	"strings"
	"unicode"

	"github.com/go-webauthn/webauthn/protocol"
	"github.com/go-webauthn/webauthn/protocol/webauthncose"
	"github.com/go-webauthn/webauthn/webauthn"
	"github.com/google/uuid"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

const maxLabel = 64

var errAssertion = errors.New("the passkey response was refused")

func algorithms() []webauthncose.COSEAlgorithmIdentifier {
	return []webauthncose.COSEAlgorithmIdentifier{
		webauthncose.AlgES256,
		webauthncose.AlgEdDSA,
		webauthncose.AlgRS256,
	}
}

type passkey struct {
	PasskeyConfig

	credential webauthn.Credential
}

type passkeys struct {
	rp     *webauthn.WebAuthn
	handle []byte
	pinned []passkey
}

type assertion struct {
	passkey   passkey
	signCount uint32
}

type assertionBody struct {
	ID       string            `json:"id"`
	RawID    string            `json:"rawId"`
	Type     string            `json:"type"`
	Response assertionResponse `json:"response"`
}

type assertionResponse struct {
	ClientDataJSON    string `json:"clientDataJSON"`
	AuthenticatorData string `json:"authenticatorData"`
	Signature         string `json:"signature"`
	UserHandle        string `json:"userHandle"        canon:"optional"`
}

type registrationBody struct {
	ID       string               `json:"id"`
	RawID    string               `json:"rawId"`
	Type     string               `json:"type"`
	Response registrationResponse `json:"response"`
}

type registrationResponse struct {
	ClientDataJSON    string `json:"clientDataJSON"`
	AttestationObject string `json:"attestationObject"`
}

func newPasskeys(subject string, entries []PasskeyConfig) (*passkeys, error) {
	handle, err := canon.Digest(domain+"user", subject)
	if err != nil {
		return nil, err
	}
	rp, err := webauthn.New(&webauthn.Config{
		RPID:          Host,
		RPDisplayName: "minz-broker",
		RPOrigins:     []string{Origin},
	})
	if err != nil {
		return nil, err
	}
	p := &passkeys{rp: rp, handle: handle}
	labels, ids := map[string]bool{}, map[string]bool{}
	for _, entry := range entries {
		pinned, parseErr := parsePasskey(entry)
		if parseErr != nil {
			return nil, fmt.Errorf("passkey %q: %w", entry.Label, parseErr)
		}
		if labels[entry.Label] || ids[entry.CredentialID] {
			return nil, fmt.Errorf("passkey %q is listed twice", entry.Label)
		}
		labels[entry.Label], ids[entry.CredentialID] = true, true
		p.pinned = append(p.pinned, pinned)
	}
	return p, nil
}

func validLabel(label string) bool {
	if label == "" || len(label) > maxLabel {
		return false
	}
	return !strings.ContainsFunc(label, func(r rune) bool { return r > unicode.MaxASCII || !unicode.IsPrint(r) })
}

func parsePasskey(entry PasskeyConfig) (passkey, error) {
	out := passkey{PasskeyConfig: entry}
	if !validLabel(entry.Label) {
		return out, errors.New("the label must be 1 to 64 printable ASCII characters")
	}
	id, err := base64.RawURLEncoding.Strict().DecodeString(entry.CredentialID)
	if err != nil || len(id) == 0 {
		return out, errors.New("credential_id is not base64url")
	}
	key, err := base64.RawURLEncoding.Strict().DecodeString(entry.PublicKey)
	if err != nil {
		return out, errors.New("public_key is not base64url")
	}
	if err = checkAlgorithm(key); err != nil {
		return out, err
	}
	aaguid, err := uuid.Parse(entry.AAGUID)
	if err != nil || aaguid.String() != entry.AAGUID {
		return out, errors.New("aaguid is not a lowercase UUID")
	}
	out.credential = webauthn.Credential{
		ID:            id,
		PublicKey:     key,
		Flags:         webauthn.CredentialFlags{BackupEligible: entry.BackupEligible},
		Authenticator: webauthn.Authenticator{AAGUID: aaguid[:]},
	}
	return out, nil
}

func checkAlgorithm(key []byte) error {
	parsed, err := webauthncose.ParsePublicKey(key)
	if err != nil {
		return fmt.Errorf("public_key: %w", err)
	}
	var alg int64
	switch k := parsed.(type) {
	case webauthncose.EC2PublicKeyData:
		alg = k.Algorithm
	case webauthncose.OKPPublicKeyData:
		alg = k.Algorithm
	case webauthncose.RSAPublicKeyData:
		alg = k.Algorithm
	}
	if !slices.Contains(algorithms(), webauthncose.COSEAlgorithmIdentifier(alg)) {
		return fmt.Errorf("public_key: algorithm %d is not allowed", alg)
	}
	return nil
}

func (p *passkeys) WebAuthnID() []byte          { return p.handle }
func (p *passkeys) WebAuthnName() string        { return ownerID }
func (p *passkeys) WebAuthnDisplayName() string { return ownerID }
func (p *passkeys) WebAuthnCredentials() []webauthn.Credential {
	out := make([]webauthn.Credential, len(p.pinned))
	for i, k := range p.pinned {
		out[i] = k.credential
	}
	return out
}

func (p *passkeys) descriptors() []protocol.CredentialDescriptor {
	return webauthn.Credentials(p.WebAuthnCredentials()).CredentialDescriptors()
}

func (p *passkeys) assertionOptions(challenge []byte) (any, error) {
	options, _, err := p.rp.BeginLogin(p,
		webauthn.WithChallenge(challenge),
		webauthn.WithUserVerification(protocol.VerificationRequired))
	if err != nil {
		return nil, err
	}
	options.Response.Timeout = int(ceremonyLifetime.Milliseconds())
	return options.Response, nil
}

func (p *passkeys) parameters() []protocol.CredentialParameter {
	allowed := algorithms()
	out := make([]protocol.CredentialParameter, len(allowed))
	for i, alg := range allowed {
		out[i] = protocol.CredentialParameter{Type: protocol.PublicKeyCredentialType, Algorithm: alg}
	}
	return out
}

func (p *passkeys) registrationOptions(challenge []byte) (any, error) {
	options, _, err := p.rp.BeginRegistration(p,
		func(o *protocol.PublicKeyCredentialCreationOptions) error {
			o.Challenge = challenge
			return nil
		},
		webauthn.WithCredentialParameters(p.parameters()),
		webauthn.WithExclusions(p.descriptors()),
		webauthn.WithConveyancePreference(protocol.PreferNoAttestation),
		webauthn.WithAuthenticatorSelection(protocol.AuthenticatorSelection{
			ResidentKey:      protocol.ResidentKeyRequirementPreferred,
			UserVerification: protocol.VerificationRequired,
		}))
	if err != nil {
		return nil, err
	}
	options.Response.Timeout = int(ceremonyLifetime.Milliseconds())
	return options.Response, nil
}

func (p *passkeys) session(challenge []byte) webauthn.SessionData {
	return webauthn.SessionData{
		Challenge:        base64.RawURLEncoding.EncodeToString(challenge),
		RelyingPartyID:   Host,
		UserID:           p.handle,
		UserVerification: protocol.VerificationRequired,
	}
}

func checkClientData(encoded string) error {
	raw, err := base64.RawURLEncoding.Strict().DecodeString(encoded)
	if err != nil {
		return fmt.Errorf("%w: clientDataJSON is not base64url", errAssertion)
	}
	v, err := canon.Parse(raw)
	if err != nil {
		return fmt.Errorf("%w: clientDataJSON: %w", errAssertion, err)
	}
	data, ok := v.(map[string]any)
	if !ok {
		return fmt.Errorf("%w: clientDataJSON is not an object", errAssertion)
	}
	if data["origin"] != Origin {
		return fmt.Errorf("%w: wrong origin", errAssertion)
	}
	if cross, present := data["crossOrigin"]; present && cross != false {
		return fmt.Errorf("%w: cross-origin", errAssertion)
	}
	if _, present := data["topOrigin"]; present {
		return fmt.Errorf("%w: embedded in another site", errAssertion)
	}
	return nil
}

func (p *passkeys) verifyAssertion(challenge []byte, body assertionBody) (assertion, error) {
	if err := checkClientData(body.Response.ClientDataJSON); err != nil {
		return assertion{}, err
	}
	response := map[string]any{
		"clientDataJSON":    body.Response.ClientDataJSON,
		"authenticatorData": body.Response.AuthenticatorData,
		"signature":         body.Response.Signature,
	}
	if body.Response.UserHandle != "" {
		response["userHandle"] = body.Response.UserHandle
	}
	clean, err := canon.Marshal(
		map[string]any{"id": body.ID, "rawId": body.RawID, "type": body.Type, "response": response},
	)
	if err != nil {
		return assertion{}, err
	}
	parsed, err := protocol.ParseCredentialRequestResponseBytes(clean)
	if err != nil {
		return assertion{}, fmt.Errorf("%w: %w", errAssertion, err)
	}
	if err = checkAuthenticatorData(parsed.Response.AuthenticatorData); err != nil {
		return assertion{}, err
	}
	for _, k := range p.pinned {
		if !bytes.Equal(k.credential.ID, parsed.RawID) {
			continue
		}
		data := p.session(challenge)
		data.AllowedCredentialIDs = [][]byte{k.credential.ID}
		if _, err = p.rp.ValidateLogin(p, data, parsed); err != nil {
			return assertion{}, fmt.Errorf("%w: %w", errAssertion, err)
		}
		return assertion{passkey: k, signCount: parsed.Response.AuthenticatorData.Counter}, nil
	}
	return assertion{}, fmt.Errorf("%w: the credential is not pinned", errAssertion)
}

func (p *passkeys) verifyRegistration(challenge []byte, label string, body registrationBody) (PasskeyConfig, error) {
	if err := checkClientData(body.Response.ClientDataJSON); err != nil {
		return PasskeyConfig{}, err
	}
	clean, err := canon.Marshal(map[string]any{
		"id": body.ID, "rawId": body.RawID, "type": body.Type,
		"response": map[string]any{
			"clientDataJSON":    body.Response.ClientDataJSON,
			"attestationObject": body.Response.AttestationObject,
		},
	})
	if err != nil {
		return PasskeyConfig{}, err
	}
	parsed, err := protocol.ParseCredentialCreationResponseBytes(clean)
	if err != nil {
		return PasskeyConfig{}, fmt.Errorf("%w: %w", errAssertion, err)
	}
	if err = checkAuthenticatorData(parsed.Response.AttestationObject.AuthData); err != nil {
		return PasskeyConfig{}, err
	}
	data := p.session(challenge)
	data.CredParams = p.parameters()
	made, err := p.rp.CreateCredential(p, data, parsed)
	if err != nil {
		return PasskeyConfig{}, fmt.Errorf("%w: %w", errAssertion, err)
	}
	aaguid, err := uuid.FromBytes(made.Authenticator.AAGUID)
	if err != nil {
		return PasskeyConfig{}, fmt.Errorf("%w: aaguid", errAssertion)
	}
	entry := PasskeyConfig{
		Label:          label,
		CredentialID:   base64.RawURLEncoding.EncodeToString(made.ID),
		PublicKey:      base64.RawURLEncoding.EncodeToString(made.PublicKey),
		AAGUID:         aaguid.String(),
		BackupEligible: made.Flags.BackupEligible,
	}
	if _, err = parsePasskey(entry); err != nil {
		return PasskeyConfig{}, fmt.Errorf("%w: %w", errAssertion, err)
	}
	return entry, nil
}

func checkAuthenticatorData(data protocol.AuthenticatorData) error {
	switch {
	case !bytes.Equal(data.RPIDHash, hash([]byte(Host))):
		return fmt.Errorf("%w: other relying party", errAssertion)
	case !data.Flags.UserPresent():
		return fmt.Errorf("%w: user presence is missing", errAssertion)
	case !data.Flags.UserVerified():
		return fmt.Errorf("%w: user verification is missing", errAssertion)
	}
	return nil
}
