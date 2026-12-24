package broker

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

var (
	errNotFound   = errors.New("not found")
	errDenied     = errors.New("the target host is never allowed")
	errFrozen     = errors.New("the requester is frozen")
	errOpen       = errors.New("another request is still open")
	errNotPending = errors.New("the request is not pending any more")
	errAltered    = errors.New("the stored request does not match its digest")
	errStale      = errors.New("the page is out of date")
	errReason     = fmt.Errorf("the reason must be at most %d printable characters", maxReason)
)

func DeniedHosts() []string {
	return []string{
		"minz-attic-0",
		"minz-authentik-0",
		"minz-broker-0",
		"minz-home-nix-0",
		"minz-pki-0",
	}
}

type action struct {
	version int64
	summary string
	targets []string
	run     func(context.Context, request) error
}

type actionError string

func (e actionError) Error() string { return string(e) }

func builtinActions() map[string]action {
	return map[string]action{
		"noop": {
			version: 1,
			summary: "Does nothing. It tests the way from request to approval and result.",
			targets: []string{},
			run:     func(context.Context, request) error { return nil },
		},
	}
}

func failureReason(err error) string {
	if reason, ok := errors.AsType[actionError](err); ok {
		return string(reason)
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return "the action timed out"
	}
	return fmt.Sprintf("the action failed with %T, its text is withheld", err)
}

func checkCeiling(hosts []string) error {
	for _, host := range hosts {
		if slices.Contains(DeniedHosts(), host) {
			return fmt.Errorf("%w: %s", errDenied, host)
		}
	}
	return nil
}

type request struct {
	id, requester, action   string
	params, targets, reason string
	review                  string
	phase                   phase
	nonce, digest           []byte
	credentialID            sql.NullString
	created, expires        int64
}

const selectRequests = `SELECT id, requester_id, action, params, target_hosts, reason, review,
	state, ifnull(outcome, ''), nonce, digest, credential_id, created_at, expires_at FROM requests `

type scanner interface{ Scan(dest ...any) error }

func scanRequest(row scanner) (request, error) {
	var r request
	err := row.Scan(&r.id, &r.requester, &r.action, &r.params, &r.targets, &r.reason, &r.review,
		&r.phase.state, &r.phase.outcome, &r.nonce, &r.digest, &r.credentialID, &r.created, &r.expires)
	if errors.Is(err, sql.ErrNoRows) {
		return r, errNotFound
	}
	return r, err
}

func (t *txn) request(ctx context.Context, id string) (request, error) {
	return scanRequest(t.row(ctx, selectRequests+"WHERE id = ?", id))
}

func (t *txn) requests(ctx context.Context, query string, args ...any) ([]request, error) {
	rows, err := t.tx.QueryContext(ctx, query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []request
	for rows.Next() {
		r, scanErr := scanRequest(rows)
		if scanErr != nil {
			return nil, scanErr
		}
		found = append(found, r)
	}
	return found, rows.Err()
}

func (r request) hosts() ([]string, error) {
	v, err := canon.ParseCanonical([]byte(r.targets))
	if err != nil {
		return nil, err
	}
	items, ok := v.([]any)
	if !ok {
		return nil, canon.ErrType
	}
	hosts := make([]string, len(items))
	for i, item := range items {
		if hosts[i], ok = item.(string); !ok {
			return nil, canon.ErrType
		}
	}
	return hosts, nil
}

func (r request) event(name eventName) event {
	e := event{name: name, requestID: r.id, requester: r.requester, action: r.action, digest: r.digest}
	if hosts, err := r.hosts(); err == nil {
		e.host = strings.Join(hosts, ",")
	}
	return e
}

func (r request) computeDigest() ([]byte, error) {
	params, err := canon.ParseCanonical([]byte(r.params))
	if err != nil {
		return nil, fmt.Errorf("params: %w", err)
	}
	hosts, err := r.hosts()
	if err != nil {
		return nil, fmt.Errorf("target_hosts: %w", err)
	}
	return canon.Digest(domain+"request", map[string]any{
		"request_id":       r.id,
		"requester_id":     r.requester,
		keyAction:          r.action,
		"canonical_params": params,
		"target_hosts":     hosts,
		"expires_at":       r.expires,
		"single_use_nonce": hex.EncodeToString(r.nonce),
	})
}

func (r request) verify(actions map[string]action) error {
	digest, err := r.computeDigest()
	if err != nil {
		return fmt.Errorf("%w: %w", errAltered, err)
	}
	if !bytes.Equal(digest, r.digest) {
		return errAltered
	}
	params, err := canonicalObject(r.params)
	if err != nil {
		return fmt.Errorf("%w: params: %w", errAltered, err)
	}
	if params["review_digest"] != hex.EncodeToString(hash([]byte(r.review))) {
		return fmt.Errorf("%w: review", errAltered)
	}
	review, err := canonicalObject(r.review)
	if err != nil {
		return fmt.Errorf("%w: review: %w", errAltered, err)
	}
	if review["reason"] != r.reason {
		return fmt.Errorf("%w: reason", errAltered)
	}
	known, ok := actions[r.action]
	if !ok || params["action_version"] != known.version {
		return fmt.Errorf("%w: action", errAltered)
	}
	hosts, err := r.hosts()
	if err != nil {
		return fmt.Errorf("%w: %w", errAltered, err)
	}
	return checkCeiling(hosts)
}

func canonicalObject(text string) (map[string]any, error) {
	v, err := canon.ParseCanonical([]byte(text))
	if err != nil {
		return nil, err
	}
	object, ok := v.(map[string]any)
	if !ok {
		return nil, canon.ErrType
	}
	return object, nil
}

func validReason(reason string) bool {
	if !utf8.ValidString(reason) || utf8.RuneCountInString(reason) > maxReason {
		return false
	}
	return !strings.ContainsFunc(reason, func(r rune) bool { return !unicode.IsPrint(r) })
}

func draftRequest(requester, name, reason string, act action) (request, error) {
	targets, err := canon.Marshal(act.targets)
	if err != nil {
		return request{}, err
	}
	review, err := canon.Marshal(map[string]any{
		keyAction:      name,
		"summary":      act.summary,
		"requester":    requester,
		"reason":       reason,
		"target_hosts": act.targets,
	})
	if err != nil {
		return request{}, err
	}
	params, err := canon.Marshal(map[string]any{
		"action_version": act.version,
		"review_digest":  hex.EncodeToString(hash(review)),
	})
	if err != nil {
		return request{}, err
	}
	return request{
		id: newID("req_"), requester: requester, action: name,
		params: string(params), targets: string(targets), reason: reason,
		review: string(review), phase: phase{state: statePending}, nonce: randomBytes(secretBytes),
	}, nil
}

func (t *txn) mayOpen(ctx context.Context, requester string) error {
	a, err := t.agent(ctx, requester)
	if err != nil {
		return err
	}
	if a.frozenAt.Valid {
		return errFrozen
	}
	var open int
	err = t.row(ctx, "SELECT count(*) FROM requests WHERE requester_id = ? AND state IN ('pending','approved')",
		requester).Scan(&open)
	if err != nil {
		return err
	}
	if open > 0 {
		return errOpen
	}
	return nil
}

func (t *txn) insertRequest(ctx context.Context, r request) error {
	return t.one(ctx, `INSERT INTO requests
		(id, requester_id, action, params, target_hosts, reason, review, nonce, digest, state, created_at, expires_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		r.id, r.requester, r.action, r.params, r.targets, r.reason, r.review, r.nonce, r.digest,
		r.phase.state, r.created, r.expires)
}

func (b *Broker) createRequest(ctx context.Context, requester, name, reason, source string) (request, error) {
	act, ok := b.actions[name]
	if !ok {
		return request{}, errNotFound
	}
	if !validReason(reason) {
		return request{}, errReason
	}
	if err := checkCeiling(act.targets); err != nil {
		b.log.emit(event{
			name: eventDeniedTier, requester: requester, action: name,
			host: strings.Join(act.targets, ","), source: source,
		}, nil)
		return request{}, err
	}
	r, err := draftRequest(requester, name, reason, act)
	if err != nil {
		return request{}, err
	}
	err = b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		if openErr := t.mayOpen(ctx, requester); openErr != nil {
			return openErr
		}
		r.created, r.expires = t.now, t.now+seconds(requestLifetime)
		var digestErr error
		if r.digest, digestErr = r.computeDigest(); digestErr != nil {
			return digestErr
		}
		if insertErr := t.insertRequest(ctx, r); insertErr != nil {
			return insertErr
		}
		e := r.event(eventRequestCreated)
		e.source = source
		return t.audit(ctx, e)
	})
	if err != nil {
		return request{}, err
	}
	b.notifier.enqueue(r)
	return r, nil
}

type ending struct {
	state  requestState
	event  eventName
	detail string
}

func (t *txn) end(ctx context.Context, found []request, how ending) error {
	for i := range found {
		r := &found[i]
		if err := t.transition(ctx, r, phase{state: how.state}, ""); err != nil {
			return err
		}
		if err := t.dropCeremonies(ctx, r.id); err != nil {
			return err
		}
		e := r.event(how.event)
		e.detail = how.detail
		if err := t.audit(ctx, e); err != nil {
			return err
		}
	}
	return nil
}

func (t *txn) dropCeremonies(ctx context.Context, id string) error {
	return t.exec(ctx, "DELETE FROM ceremonies WHERE decision = 'approve' AND subject_ref = ?", id)
}

func (t *txn) expireDue(ctx context.Context) error {
	due, err := t.requests(ctx, selectRequests+
		"WHERE state IN ('pending','approved') AND expires_at <= ? ORDER BY created_at, id", t.now)
	if err != nil {
		return err
	}
	return t.end(ctx, due, ending{stateExpired, eventRequestExpired, "lifetime"})
}

func (b *Broker) deny(ctx context.Context, id, source string) (request, error) {
	var denied request
	err := b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		r, err := t.request(ctx, id)
		if err != nil {
			return err
		}
		if r.phase.state != statePending {
			return errNotPending
		}
		denied = r
		return t.end(ctx, []request{r}, ending{stateDenied, eventRequestDenied, "from " + source})
	})
	return denied, err
}

type agent struct {
	id       string
	frozenAt sql.NullInt64
	freezeID sql.NullString
}

func (t *txn) agent(ctx context.Context, id string) (agent, error) {
	a := agent{id: id}
	err := t.row(ctx, "SELECT frozen_at, freeze_id FROM agents WHERE id = ?", id).Scan(&a.frozenAt, &a.freezeID)
	if errors.Is(err, sql.ErrNoRows) {
		return a, errNotFound
	}
	return a, err
}

func (t *txn) agents(ctx context.Context) ([]agent, error) {
	rows, err := t.tx.QueryContext(ctx, "SELECT id, frozen_at, freeze_id FROM agents ORDER BY id")
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var found []agent
	for rows.Next() {
		var a agent
		if err = rows.Scan(&a.id, &a.frozenAt, &a.freezeID); err != nil {
			return nil, err
		}
		found = append(found, a)
	}
	return found, rows.Err()
}

func (a agent) digest() ([]byte, error) {
	return canon.Digest(domain+"freeze", map[string]any{"agent_id": a.id, "freeze_id": a.freezeID.String})
}

func (b *Broker) freeze(ctx context.Context, id, source string) error {
	return b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		a, err := t.agent(ctx, id)
		if err != nil || a.frozenAt.Valid {
			return err
		}
		err = t.one(ctx, "UPDATE agents SET frozen_at = ?, freeze_id = ? WHERE id = ? AND frozen_at IS NULL",
			t.now, newID("frz_"), id)
		if err != nil {
			return err
		}
		open, err := t.requests(ctx, selectRequests+
			"WHERE requester_id = ? AND state IN ('pending','approved') ORDER BY created_at, id", id)
		if err != nil {
			return err
		}
		if err = t.end(ctx, open, ending{stateFrozen, eventRequestFrozen, "agent frozen"}); err != nil {
			return err
		}
		return t.audit(ctx, event{name: eventAgentFrozen, requester: id, source: source, detail: "button"})
	})
}

func (b *Broker) claim(ctx context.Context, id string) (request, error) {
	var r request
	var refused error
	err := b.store.decide(ctx, func(ctx context.Context, t *txn) error {
		var err error
		if r, err = t.request(ctx, id); err != nil {
			return err
		}
		if r.phase.state == stateApproved {
			if refused = r.verify(b.actions); refused != nil {
				e := r.event(eventExecutionRefused)
				e.detail = refused.Error()
				return t.audit(ctx, e)
			}
		}
		if err = t.transition(ctx, &r, phase{stateExecuted, outcomeRunning}, ""); err != nil {
			return err
		}
		e := r.event(eventRequestExecuted)
		e.outcome = string(outcomeRunning)
		return t.audit(ctx, e)
	})
	if err != nil {
		return r, err
	}
	return r, refused
}

func (b *Broker) execute(ctx context.Context, id string) error {
	r, err := b.claim(ctx, id)
	if err != nil {
		return err
	}
	outcome, detail := outcomeOK, ""
	runCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), actionLimit)
	defer cancel()
	if err = b.actions[r.action].run(runCtx, r); err != nil {
		outcome, detail = outcomeFailed, failureReason(err)
	}
	return b.store.finish(ctx, r, outcome, detail)
}

func (s *store) finish(ctx context.Context, r request, outcome requestOutcome, detail string) error {
	return s.tx(ctx, func(ctx context.Context, t *txn) error {
		if err := t.transition(ctx, &r, phase{stateExecuted, outcome}, ""); err != nil {
			return err
		}
		e := r.event(eventRequestFinished)
		e.outcome, e.detail = string(outcome), detail
		return t.audit(ctx, e)
	})
}
