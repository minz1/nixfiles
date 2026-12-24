package broker

import (
	"context"
	"errors"
	"fmt"
	"slices"
)

var errConflict = errors.New("the request changed in the meantime")

type requestState string

const (
	statePending  requestState = "pending"
	stateApproved requestState = "approved"
	stateExecuted requestState = "executed"
	stateExpired  requestState = "expired"
	stateDenied   requestState = "denied"
	stateFrozen   requestState = "frozen"
)

func (s requestState) successors() []requestState {
	switch s {
	case statePending:
		return []requestState{stateApproved, stateDenied, stateFrozen, stateExpired}
	case stateApproved:
		return []requestState{stateExecuted, stateFrozen, stateExpired}
	case stateExecuted, stateExpired, stateDenied, stateFrozen:
	}
	return nil
}

type requestOutcome string

const (
	outcomeNone       requestOutcome = ""
	outcomeRunning    requestOutcome = "running"
	outcomeOK         requestOutcome = "ok"
	outcomeFailed     requestOutcome = "failed"
	outcomeRolledBack requestOutcome = "rolled_back"
	outcomeUnknown    requestOutcome = "unknown"
)

func (o requestOutcome) successors() []requestOutcome {
	switch o {
	case outcomeRunning:
		return []requestOutcome{outcomeOK, outcomeFailed, outcomeRolledBack, outcomeUnknown}
	case outcomeNone, outcomeOK, outcomeFailed, outcomeRolledBack, outcomeUnknown:
	}
	return nil
}

type decision string

const (
	decisionApprove  decision = "approve"
	decisionUnfreeze decision = "unfreeze"
	decisionResume   decision = "resume"
	decisionRegister decision = "register"
)

type phase struct {
	state   requestState
	outcome requestOutcome
}

func (p phase) allows(to phase) bool {
	if p.state == stateExecuted && to.state == stateExecuted {
		return slices.Contains(p.outcome.successors(), to.outcome)
	}
	entry := outcomeNone
	if to.state == stateExecuted {
		entry = outcomeRunning
	}
	return p.outcome == outcomeNone && to.outcome == entry && slices.Contains(p.state.successors(), to.state)
}

func (p phase) final() bool {
	return len(p.state.successors()) == 0 && p.outcome != outcomeRunning
}

func (p phase) spendsTheApproval() bool {
	return p.state == stateApproved || p.outcome == outcomeRunning
}

func (t *txn) transition(ctx context.Context, r *request, to phase, credentialID string) error {
	if !r.phase.allows(to) {
		return fmt.Errorf("%w: it is %s", errConflict, r.phase.state)
	}
	err := t.one(ctx, `UPDATE requests SET state = ?1, outcome = nullif(?2, ''),
			credential_id = iif(?1 = 'approved', ?3, credential_id),
			approved_at = iif(?1 = 'approved', ?4, approved_at),
			executed_at = iif(?2 = 'running', ?4, executed_at),
			finished_at = iif(?5, ?4, finished_at)
		WHERE id = ?6 AND state = ?7 AND ifnull(outcome, '') = ?8
		AND (NOT ?9 OR (expires_at > ?4 AND digest = ?10
			AND NOT EXISTS (SELECT 1 FROM agents WHERE agents.id = requests.requester_id AND frozen_at IS NOT NULL)))`,
		to.state, to.outcome, credentialID, t.now, to.final(),
		r.id, r.phase.state, r.phase.outcome, to.spendsTheApproval(), r.digest)
	if errors.Is(err, errRowCount) {
		return errConflict
	}
	if err != nil {
		return err
	}
	r.phase = to
	return nil
}
