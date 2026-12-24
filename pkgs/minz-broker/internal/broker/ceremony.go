package broker

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

var (
	errNoPasskey = errors.New("no passkey is pinned")
	errCeremony  = errors.New("the ceremony is unknown, used, replaced or expired")
	errCounter   = errors.New("the signature counter did not increase")
	errNotFrozen = errors.New("the agent is not frozen")
)

type ceremony struct {
	id, subject, ref          string
	decision                  decision
	digest, nonce, generation []byte
	expires                   int64
}

type response struct {
	session    session
	decision   decision
	ref        string
	ceremonyID string
	source     string
}

type decisionFunc func(ctx context.Context, t *txn, challenge []byte) error

func (s *store) challenge(c ceremony, sess session) ([]byte, error) {
	return canon.Digest(domain+string(c.decision), map[string]any{
		"subject_digest":  hex.EncodeToString(c.digest),
		"ceremony_nonce":  hex.EncodeToString(c.nonce),
		"generation":      hex.EncodeToString(s.generation),
		"session_id_hash": hex.EncodeToString(sess.idHash),
		"expires_at":      c.expires,
	})
}

func (b *Broker) requestSubject(ctx context.Context, t *txn, id string) (request, error) {
	r, err := t.request(ctx, id)
	if err != nil {
		return r, err
	}
	if r.phase.state != statePending {
		return r, errNotPending
	}
	return r, r.verify(b.actions)
}

func (b *Broker) subject(ctx context.Context, t *txn, kind decision, ref string) ([]byte, int64, error) {
	limit := t.now + seconds(ceremonyLifetime)
	switch kind {
	case decisionApprove:
		r, err := b.requestSubject(ctx, t, ref)
		return r.digest, min(limit, r.expires), err
	case decisionUnfreeze:
		a, err := t.agent(ctx, ref)
		if err != nil {
			return nil, 0, err
		}
		if !a.frozenAt.Valid {
			return nil, 0, errNotFrozen
		}
		digest, err := a.digest()
		return digest, limit, err
	case decisionRegister:
		digest, err := canon.Digest(domain+"enrolment", map[string]any{"subject": ref})
		return digest, limit, err
	case decisionResume:
	}
	return nil, 0, errNotFound
}

func (t *txn) replaceCeremony(ctx context.Context, sess session, c ceremony) error {
	err := t.exec(ctx, `DELETE FROM ceremonies
		WHERE expires_at <= ? OR (session_id_hash = ? AND decision = ? AND subject_ref = ?)`,
		t.now, sess.idHash, c.decision, c.ref)
	if err != nil {
		return err
	}
	return t.one(ctx, `INSERT INTO ceremonies
		(id, session_id_hash, subject, decision, subject_ref, subject_digest, ceremony_nonce, generation_hash, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		c.id, sess.idHash, c.subject, c.decision, c.ref, c.digest, c.nonce, c.generation, c.expires)
}

func (b *Broker) beginCeremony(
	ctx context.Context,
	sess session,
	kind decision,
	ref string,
	shown []byte,
) (string, []byte, error) {
	if kind != decisionRegister && len(b.passkeys.pinned) == 0 {
		return "", nil, errNoPasskey
	}
	c := ceremony{
		id: newID("cer_"), subject: sess.subject, decision: kind, ref: ref,
		nonce: randomBytes(secretBytes), generation: b.store.generationHash,
	}
	err := b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		var err error
		if c.digest, c.expires, err = b.subject(ctx, t, kind, ref); err != nil {
			return err
		}
		if kind != decisionRegister && !bytes.Equal(shown, c.digest) {
			return errStale
		}
		return t.replaceCeremony(ctx, sess, c)
	})
	if errors.Is(err, errAltered) || errors.Is(err, errDenied) {
		b.log.emit(event{name: eventPasskeyFailed, requestID: ref, action: string(kind), detail: err.Error()}, nil)
	}
	if err != nil {
		return "", nil, err
	}
	challenge, err := b.store.challenge(c, sess)
	return c.id, challenge, err
}

func (r response) refusal(reason error) event {
	e := event{name: eventPasskeyFailed, action: string(r.decision), source: r.source, detail: reason.Error()}
	switch r.decision {
	case decisionApprove:
		e.requestID = r.ref
	case decisionUnfreeze:
		e.requester = r.ref
	case decisionResume, decisionRegister:
	}
	return e
}

func (b *Broker) finishCeremony(ctx context.Context, r response, apply decisionFunc) error {
	var refused error
	err := b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		c, err := t.takeCeremony(ctx, r)
		if errors.Is(err, sql.ErrNoRows) {
			refused = errCeremony
			return t.audit(ctx, r.refusal(refused))
		}
		if err != nil {
			return err
		}
		refused, err = t.attempt(ctx, func(ctx context.Context, t *txn) error {
			challenge, checkErr := b.checkCeremony(ctx, t, r, c)
			if checkErr != nil {
				return checkErr
			}
			return apply(ctx, t, challenge)
		})
		if err != nil || refused == nil {
			return err
		}
		return t.audit(ctx, r.refusal(refused))
	})
	if err != nil {
		return err
	}
	return refused
}

func (t *txn) takeCeremony(ctx context.Context, r response) (ceremony, error) {
	c := ceremony{id: r.ceremonyID}
	err := t.row(ctx, `DELETE FROM ceremonies WHERE id = ? AND session_id_hash = ?
		RETURNING subject, decision, subject_ref, subject_digest, ceremony_nonce, generation_hash, expires_at`,
		r.ceremonyID, r.session.idHash).
		Scan(&c.subject, &c.decision, &c.ref, &c.digest, &c.nonce, &c.generation, &c.expires)
	return c, err
}

func (b *Broker) checkCeremony(ctx context.Context, t *txn, r response, c ceremony) ([]byte, error) {
	if c.decision != r.decision || c.ref != r.ref || c.subject != r.session.subject {
		return nil, fmt.Errorf("%w: other subject", errCeremony)
	}
	if !bytes.Equal(c.generation, b.store.generationHash) {
		return nil, fmt.Errorf("%w: other generation", errCeremony)
	}
	if c.expires <= t.now {
		return nil, fmt.Errorf("%w: expired", errCeremony)
	}
	current, _, err := b.subject(ctx, t, r.decision, r.ref)
	if err != nil {
		return nil, err
	}
	if !bytes.Equal(current, c.digest) {
		return nil, errAltered
	}
	return b.store.challenge(c, r.session)
}

func (s *store) addCounters(ctx context.Context, pinned []passkey) error {
	return s.tx(ctx, func(ctx context.Context, t *txn) error {
		for _, k := range pinned {
			err := t.exec(ctx, `INSERT INTO passkey_counters (credential_id, sign_count, last_used_at) VALUES (?, 0, 0)
				ON CONFLICT (credential_id) DO NOTHING`, k.CredentialID)
			if err != nil {
				return err
			}
		}
		return nil
	})
}

func (t *txn) useCounter(ctx context.Context, used assertion) error {
	err := t.one(ctx, `UPDATE passkey_counters SET sign_count = ?1, last_used_at = ?2
		WHERE credential_id = ?3 AND (?1 > sign_count OR (?1 = 0 AND sign_count = 0))`,
		used.signCount, t.now, used.passkey.CredentialID)
	if errors.Is(err, errRowCount) {
		return errCounter
	}
	return err
}

func (b *Broker) useAssertion(
	ctx context.Context,
	t *txn,
	challenge []byte,
	credential assertionBody,
) (passkey, error) {
	used, err := b.passkeys.verifyAssertion(challenge, credential)
	if err != nil {
		return passkey{}, err
	}
	return used.passkey, t.useCounter(ctx, used)
}

func (t *txn) approve(ctx context.Context, id string, used passkey, source string) error {
	r, err := t.request(ctx, id)
	if err != nil {
		return err
	}
	if err = t.transition(ctx, &r, phase{state: stateApproved}, used.CredentialID); err != nil {
		return err
	}
	if err = t.dropCeremonies(ctx, id); err != nil {
		return err
	}
	e := r.event(eventRequestApproved)
	e.credentialLabel, e.source = used.Label, source
	return t.audit(ctx, e)
}

func (b *Broker) approve(ctx context.Context, r response, credential assertionBody) error {
	r.decision = decisionApprove
	err := b.finishCeremony(ctx, r, func(ctx context.Context, t *txn, challenge []byte) error {
		used, err := b.useAssertion(ctx, t, challenge, credential)
		if err != nil {
			return err
		}
		return t.approve(ctx, r.ref, used, r.source)
	})
	if err != nil {
		return err
	}
	return b.execute(ctx, r.ref)
}

func (b *Broker) unfreeze(ctx context.Context, r response, credential assertionBody) error {
	r.decision = decisionUnfreeze
	return b.finishCeremony(ctx, r, func(ctx context.Context, t *txn, challenge []byte) error {
		used, err := b.useAssertion(ctx, t, challenge, credential)
		if err != nil {
			return err
		}
		err = t.one(ctx, `UPDATE agents SET frozen_at = NULL, freeze_id = NULL,
				consecutive_denials = 0, consecutive_unapproved = 0, cooldown_until = 0
			WHERE id = ? AND frozen_at IS NOT NULL`, r.ref)
		if err != nil {
			return err
		}
		return t.audit(ctx, event{
			name: eventAgentUnfrozen, requester: r.ref, credentialLabel: used.Label, source: r.source,
		})
	})
}

func (b *Broker) enrol(
	ctx context.Context,
	r response,
	label string,
	credential registrationBody,
) (PasskeyConfig, error) {
	r.decision, r.ref = decisionRegister, r.session.subject
	var entry PasskeyConfig
	err := b.finishCeremony(ctx, r, func(ctx context.Context, t *txn, challenge []byte) error {
		var err error
		if entry, err = b.passkeys.verifyRegistration(challenge, label, credential); err != nil {
			return err
		}
		return t.audit(ctx, event{name: eventPasskeyPrinted, credentialLabel: label, source: r.source})
	})
	return entry, err
}
