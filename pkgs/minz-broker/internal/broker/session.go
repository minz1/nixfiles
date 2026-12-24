package broker

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"database/sql"
	"encoding/base64"
	"errors"
	"fmt"
	"net/http"
	"os"
	"regexp"
	"slices"
	"sync"
	"time"

	"github.com/coreos/go-oidc/v3/oidc"
	"golang.org/x/oauth2"
)

var (
	errSignIn    = errors.New("sign-in failed")
	errNoSession = errors.New("no session")
	errBusy      = errors.New("too many sign-ins in progress")

	returnPath = regexp.MustCompile(`^/(enroll|r/req_[0-9a-hjkmnp-tv-z]{26})?$`)
)

type session struct {
	idHash  []byte
	subject string
	csrf    string
}

type token struct {
	value string
	hash  []byte
}

func newToken() token {
	raw := randomBytes(secretBytes)
	return token{value: base64.RawURLEncoding.EncodeToString(raw), hash: hash(raw)}
}

func tokenHash(value string) ([]byte, bool) {
	raw, err := base64.RawURLEncoding.Strict().DecodeString(value)
	if err != nil || len(raw) != secretBytes {
		return nil, false
	}
	return hash(raw), true
}

func (s *store) csrf(idHash []byte) string {
	mac := hmac.New(sha256.New, s.generation)
	mac.Write([]byte(domain + "csrf\x00"))
	mac.Write(idHash)
	return base64.RawURLEncoding.EncodeToString(mac.Sum(nil))
}

func (s session) checkCSRF(got string) bool {
	return subtle.ConstantTimeCompare([]byte(got), []byte(s.csrf)) == 1
}

func (b *Broker) createSession(ctx context.Context, subject, previous, source string) (string, error) {
	fresh := newToken()
	err := b.store.tx(ctx, func(ctx context.Context, t *txn) error {
		if old, ok := tokenHash(previous); ok {
			if err := t.exec(ctx, "DELETE FROM sessions WHERE id_hash = ?", old); err != nil {
				return err
			}
		}
		err := t.exec(ctx, "DELETE FROM sessions WHERE created_at <= ? OR last_seen_at <= ?",
			t.now-seconds(sessionLifetime), t.now-seconds(sessionIdle))
		if err != nil {
			return err
		}
		err = t.one(ctx, `INSERT INTO sessions
			(id_hash, subject, csrf_hash, generation_hash, created_at, last_seen_at) VALUES (?, ?, ?, ?, ?, ?)`,
			fresh.hash, subject, hash([]byte(b.store.csrf(fresh.hash))), b.store.generationHash, t.now, t.now)
		if err != nil {
			return err
		}
		return t.audit(ctx, event{name: eventSessionCreated, source: source})
	})
	return fresh.value, err
}

func (b *Broker) findSession(ctx context.Context, value string) (session, error) {
	idHash, ok := tokenHash(value)
	if !ok {
		return session{}, errNoSession
	}
	s := session{idHash: idHash, csrf: b.store.csrf(idHash)}
	err := b.store.tx(ctx, func(ctx context.Context, t *txn) error {
		var csrfHash []byte
		err := t.row(ctx, `UPDATE sessions SET last_seen_at = ?1
			WHERE id_hash = ?2 AND generation_hash = ?3 AND subject = ?4 AND created_at > ?5 AND last_seen_at > ?6
			RETURNING subject, csrf_hash`,
			t.now, idHash, b.store.generationHash, b.config.OIDC.Subject,
			t.now-seconds(sessionLifetime), t.now-seconds(sessionIdle)).Scan(&s.subject, &csrfHash)
		if errors.Is(err, sql.ErrNoRows) {
			return errNoSession
		}
		if err != nil {
			return err
		}
		if subtle.ConstantTimeCompare(csrfHash, hash([]byte(s.csrf))) != 1 {
			return errNoSession
		}
		return nil
	})
	if err != nil {
		return session{}, err
	}
	return s, nil
}

func (b *Broker) endSession(ctx context.Context, s session, source string) error {
	return b.store.tx(ctx, func(ctx context.Context, t *txn) error {
		if err := t.exec(ctx, "DELETE FROM sessions WHERE id_hash = ?", s.idHash); err != nil {
			return err
		}
		return t.audit(ctx, event{name: eventSessionEnded, source: source})
	})
}

type identityProvider struct {
	config OIDCConfig
	secret string
	client *http.Client

	mu       sync.Mutex
	provider *oidc.Provider
}

func pinnedClient(caFile string) (*http.Client, error) {
	pem, err := os.ReadFile(caFile)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return nil, fmt.Errorf("%s holds no certificate", caFile)
	}
	return &http.Client{
		Timeout:       outboundTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
		Transport: &http.Transport{
			TLSClientConfig:     &tls.Config{RootCAs: roots, MinVersion: tls.VersionTLS12},
			TLSHandshakeTimeout: outboundTimeout,
			IdleConnTimeout:     time.Minute,
			ForceAttemptHTTP2:   true,
		},
	}, nil
}

func newIdentityProvider(c OIDCConfig) (*identityProvider, error) {
	secret, err := readSecret(c.ClientSecretFile)
	if err != nil {
		return nil, err
	}
	client, err := pinnedClient(c.CAFile)
	if err != nil {
		return nil, err
	}
	return &identityProvider{config: c, secret: secret, client: client}, nil
}

func (p *identityProvider) discover(ctx context.Context) (*oidc.Provider, *oauth2.Config, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.provider == nil {
		provider, err := oidc.NewProvider(oidc.ClientContext(ctx, p.client), p.config.Issuer)
		if err != nil {
			return nil, nil, err
		}
		p.provider = provider
	}
	endpoint := p.provider.Endpoint()
	endpoint.AuthStyle = oauth2.AuthStyleInHeader
	return p.provider, &oauth2.Config{
		ClientID:     p.config.ClientID,
		ClientSecret: p.secret,
		Endpoint:     endpoint,
		RedirectURL:  callback,
		Scopes:       []string{oidc.ScopeOpenID, "profile"},
	}, nil
}

type loginStart struct {
	location string
	cookie   string
}

func (b *Broker) beginLogin(ctx context.Context, back string) (loginStart, error) {
	_, client, err := b.identity.discover(ctx)
	if err != nil {
		return loginStart{}, err
	}
	if !returnPath.MatchString(back) {
		back = "/"
	}
	state, cookie, nonce, verifier := newToken(), newToken(), newToken().value, oauth2.GenerateVerifier()
	err = b.store.tx(ctx, func(ctx context.Context, t *txn) error {
		if deleteErr := t.exec(ctx, "DELETE FROM oidc_transactions WHERE expires_at <= ?", t.now); deleteErr != nil {
			return deleteErr
		}
		var open int
		if countErr := t.row(ctx, "SELECT count(*) FROM oidc_transactions").Scan(&open); countErr != nil {
			return countErr
		}
		if open >= maxPendingLogins {
			return errBusy
		}
		return t.one(ctx, `INSERT INTO oidc_transactions
			(state_hash, login_cookie_hash, nonce, pkce_verifier, return_path, generation_hash, expires_at)
			VALUES (?, ?, ?, ?, ?, ?, ?)`,
			state.hash, cookie.hash, nonce, verifier, back, b.store.generationHash, t.now+seconds(loginLifetime))
	})
	if err != nil {
		return loginStart{}, err
	}
	location := client.AuthCodeURL(state.value, oidc.Nonce(nonce), oauth2.S256ChallengeOption(verifier))
	return loginStart{location: location, cookie: cookie.value}, nil
}

type loginReply struct {
	state    string
	cookie   string
	code     string
	previous string
	source   string
}

type pendingLogin struct {
	nonce    string
	verifier string
	back     string
}

type loginResult struct {
	token string
	back  string
}

func (b *Broker) takeLogin(ctx context.Context, reply loginReply) (pendingLogin, error) {
	stateHash, stateOK := tokenHash(reply.state)
	cookieHash, cookieOK := tokenHash(reply.cookie)
	if !stateOK || !cookieOK {
		return pendingLogin{}, fmt.Errorf("%w: state or login cookie is missing", errSignIn)
	}
	var pending pendingLogin
	err := b.store.tx(ctx, func(ctx context.Context, t *txn) error {
		return t.row(ctx, `DELETE FROM oidc_transactions
			WHERE state_hash = ? AND login_cookie_hash = ? AND generation_hash = ? AND expires_at > ?
			RETURNING nonce, pkce_verifier, return_path`,
			stateHash, cookieHash, b.store.generationHash, t.now).
			Scan(&pending.nonce, &pending.verifier, &pending.back)
	})
	if errors.Is(err, sql.ErrNoRows) {
		return pendingLogin{}, fmt.Errorf("%w: unknown, used or expired state", errSignIn)
	}
	return pending, err
}

func (b *Broker) finishLogin(ctx context.Context, reply loginReply) (loginResult, error) {
	pending, err := b.takeLogin(ctx, reply)
	if err != nil {
		return loginResult{}, err
	}
	if reply.code == "" {
		return loginResult{}, fmt.Errorf("%w: no code", errSignIn)
	}
	if err = b.identity.exchange(ctx, reply.code, pending, b.now); err != nil {
		return loginResult{}, err
	}
	value, err := b.createSession(ctx, b.config.OIDC.Subject, reply.previous, reply.source)
	if err != nil {
		return loginResult{}, err
	}
	return loginResult{token: value, back: pending.back}, nil
}

func (p *identityProvider) exchange(
	ctx context.Context,
	code string,
	pending pendingLogin,
	now func() time.Time,
) error {
	provider, client, err := p.discover(ctx)
	if err != nil {
		return err
	}
	ctx = oidc.ClientContext(ctx, p.client)
	tokens, err := client.Exchange(ctx, code, oauth2.VerifierOption(pending.verifier))
	if err != nil {
		return fmt.Errorf("%w: code exchange refused", errSignIn)
	}
	raw, ok := tokens.Extra("id_token").(string)
	if !ok {
		return fmt.Errorf("%w: no ID token", errSignIn)
	}
	id, err := provider.Verifier(&oidc.Config{
		ClientID:             p.config.ClientID,
		SupportedSigningAlgs: []string{oidc.RS256, oidc.ES256},
		Now:                  now,
	}).Verify(ctx, raw)
	if err != nil {
		return fmt.Errorf("%w: ID token: %w", errSignIn, err)
	}
	return p.checkIdentity(id, pending.nonce)
}

func (p *identityProvider) checkIdentity(id *oidc.IDToken, nonce string) error {
	var claims struct {
		AuthorizedParty string   `json:"azp"`
		Groups          []string `json:"groups"`
	}
	if err := id.Claims(&claims); err != nil {
		return fmt.Errorf("%w: claims", errSignIn)
	}
	switch {
	case subtle.ConstantTimeCompare([]byte(id.Nonce), []byte(nonce)) != 1:
		return fmt.Errorf("%w: nonce", errSignIn)
	case claims.AuthorizedParty != "" && claims.AuthorizedParty != p.config.ClientID:
		return fmt.Errorf("%w: azp", errSignIn)
	case claims.AuthorizedParty == "" && len(id.Audience) != 1:
		return fmt.Errorf("%w: several audiences without azp", errSignIn)
	case id.Subject != p.config.Subject:
		return fmt.Errorf("%w: subject", errSignIn)
	case !slices.Contains(claims.Groups, p.config.Group):
		return fmt.Errorf("%w: group", errSignIn)
	}
	return nil
}
