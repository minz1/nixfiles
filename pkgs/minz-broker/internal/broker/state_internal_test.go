package broker

import (
	"context"
	"errors"
	"io"
	"maps"
	"net/http"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

func requestStates() []requestState {
	return slices.Sorted(maps.Keys(map[requestState]bool{
		statePending: true, stateApproved: true, stateExecuted: true,
		stateExpired: true, stateDenied: true, stateFrozen: true,
	}))
}

func requestOutcomes() []requestOutcome {
	return slices.Sorted(maps.Keys(map[requestOutcome]bool{
		outcomeNone: true, outcomeRunning: true, outcomeOK: true,
		outcomeFailed: true, outcomeRolledBack: true, outcomeUnknown: true,
	}))
}

func decisions() []decision {
	return slices.Sorted(maps.Keys(map[decision]bool{
		decisionApprove: true, decisionUnfreeze: true, decisionResume: true, decisionRegister: true,
	}))
}

func storable(p phase) bool { return (p.state == stateExecuted) == (p.outcome != outcomeNone) }

func phases() []phase {
	var out []phase
	for _, state := range requestStates() {
		for _, outcome := range requestOutcomes() {
			out = append(out, phase{state, outcome})
		}
	}
	return out
}

func legalMoves() map[phase][]phase {
	running := phase{stateExecuted, outcomeRunning}
	return map[phase][]phase{
		{state: statePending}: {
			{state: stateApproved}, {state: stateDenied}, {state: stateFrozen}, {state: stateExpired},
		},
		{state: stateApproved}: {running, {state: stateFrozen}, {state: stateExpired}},
		running: {
			{stateExecuted, outcomeOK},
			{stateExecuted, outcomeFailed},
			{stateExecuted, outcomeRolledBack},
			{stateExecuted, outcomeUnknown},
		},
	}
}

func checkedValues(column string) []string {
	found := regexp.MustCompile(`CHECK \(` + column + ` IN \(([^)]*)\)\)`).FindStringSubmatch(schema)
	if found == nil {
		return nil
	}
	values := strings.Split(strings.ReplaceAll(found[1], "'", ""), ",")
	slices.Sort(values)
	return values
}

func texts[T ~string](values []T) []string {
	var out []string
	for _, v := range values {
		if v != "" {
			out = append(out, string(v))
		}
	}
	return out
}

func TestEnumsMatchTheSchema(t *testing.T) {
	t.Parallel()
	for column, want := range map[string][]string{
		"state":    texts(requestStates()),
		"outcome":  texts(requestOutcomes()),
		"decision": texts(decisions()),
	} {
		if got := checkedValues(column); !slices.Equal(got, want) {
			t.Errorf("%s: the schema allows %v, the code knows %v", column, got, want)
		}
	}
	if n := strings.Count(schema, " IN ('") - strings.Count(schema, "WHERE state IN ('"); n != 3 {
		t.Errorf("the schema has %d value lists, this test knows 3", n)
	}
}

func (f *fixture) force(id string, p phase) {
	f.t.Helper()
	f.exec(`UPDATE requests SET state = ?, outcome = nullif(?, ''), approved_at = NULL, executed_at = NULL,
		finished_at = NULL, credential_id = NULL WHERE id = ?`, p.state, p.outcome, id)
}

func (f *fixture) move(id string, to phase) (request, error) {
	f.t.Helper()
	var r request
	err := f.b.store.tx(f.t.Context(), func(ctx context.Context, t *txn) error {
		var err error
		if r, err = t.request(ctx, id); err != nil {
			f.t.Fatal(err)
		}
		return t.transition(ctx, &r, to, "cred")
	})
	return r, err
}

func (f *fixture) stamps(id string) [4]bool {
	f.t.Helper()
	var out [4]bool
	err := f.b.store.db.QueryRow(`SELECT credential_id IS NOT NULL, approved_at IS NOT NULL, executed_at IS NOT NULL,
		finished_at IS NOT NULL FROM requests WHERE id = ?`, id).Scan(&out[0], &out[1], &out[2], &out[3])
	if err != nil {
		f.t.Fatal(err)
	}
	return out
}

func (f *fixture) fresh() request {
	f.t.Helper()
	r, err := f.b.createRequest(f.t.Context(), ownerID, "noop", "", "test")
	if err != nil {
		f.t.Fatal(err)
	}
	return r
}

func TestTransitionAllPairs(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	id := f.fresh().id
	moves, accepted := legalMoves(), 0
	for _, from := range phases() {
		for _, to := range phases() {
			legal := slices.Contains(moves[from], to)
			if from.allows(to) != legal {
				t.Errorf("%v to %v: allowed is %t, want %t", from, to, !legal, legal)
			}
			if storable(from) {
				f.checkMove(id, from, to, legal)
			}
			if legal {
				accepted++
			}
		}
	}
	if accepted != 11 {
		t.Fatalf("%d legal moves, want 11", accepted)
	}
}

func (f *fixture) checkMove(id string, from, to phase, legal bool) {
	f.t.Helper()
	f.force(id, from)
	r, err := f.move(id, to)
	stored := f.state(id)
	if !legal {
		if !errors.Is(err, errConflict) || r.phase != from || stored != label(from) {
			f.t.Errorf("%v to %v: got %v, now %s", from, to, err, stored)
		}
		return
	}
	if err != nil || r.phase != to || stored != label(to) {
		f.t.Errorf("%v to %v: got %v, now %s", from, to, err, stored)
	}
	approves, runs := to.state == stateApproved, to.outcome == outcomeRunning
	want := [4]bool{approves, approves, runs, !approves && !runs}
	if got := f.stamps(id); got != want {
		f.t.Errorf("%v to %v: stamps %v, want %v", from, to, got, want)
	}
}

func label(p phase) string { return strings.TrimSuffix(string(p.state)+"/"+string(p.outcome), "/") }

func (f *fixture) mustNotSpend(id string, from, to phase, change func(*request)) {
	f.t.Helper()
	f.force(id, from)
	r := must(scanRequest(f.b.store.db.QueryRow(selectRequests+"WHERE id = ?", id)))
	change(&r)
	err := f.b.store.tx(f.t.Context(), func(ctx context.Context, t *txn) error {
		return t.transition(ctx, &r, to, "")
	})
	if !errors.Is(err, errConflict) || f.state(id) != label(from) {
		f.t.Errorf("%v to %v: %v, %s", from, to, err, f.state(id))
	}
}

func TestSpendingAnApprovalIsGuarded(t *testing.T) {
	t.Parallel()
	keep := func(*request) {}
	for name, c := range map[string]struct {
		spoil  func(*fixture)
		change func(*request)
	}{
		"expired": {func(f *fixture) { f.advance(requestLifetime) }, keep},
		"frozen":  {func(f *fixture) { f.exec("UPDATE agents SET frozen_at = 1, freeze_id = 'frz_x'") }, keep},
		"other digest": {func(*fixture) {}, func(r *request) {
			r.digest = hash([]byte("other"))
		}},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			id := f.fresh().id
			c.spoil(f)
			running := phase{stateExecuted, outcomeRunning}
			f.mustNotSpend(id, phase{state: statePending}, phase{state: stateApproved}, c.change)
			f.mustNotSpend(id, phase{state: stateApproved}, running, c.change)
			f.force(id, running)
			if _, err := f.move(id, phase{stateExecuted, outcomeOK}); err != nil {
				t.Errorf("a running action can't finish: %v", err)
			}
		})
	}
}

func TestTransitionFromAStaleCopy(t *testing.T) {
	t.Parallel()
	f := newFixture(t, nil)
	stale := f.fresh()
	if _, err := f.b.deny(t.Context(), stale.id, "test"); err != nil {
		t.Fatal(err)
	}
	err := f.b.store.tx(t.Context(), func(ctx context.Context, tx *txn) error {
		return tx.transition(ctx, &stale, phase{state: stateApproved}, "")
	})
	if !errors.Is(err, errConflict) || stale.phase.state != statePending {
		t.Fatalf("got %v, copy is %s", err, stale.phase.state)
	}
	f.mustState(stale.id, "denied")
}

func (f *fixture) quiet() *Broker {
	silent, other := *f.b.store, *f.b
	silent.log = NewEventLog(io.Discard, f.now)
	other.store, other.log = &silent, silent.log
	return &other
}

func TestLostBetweenApprovalAndRun(t *testing.T) {
	t.Parallel()
	for name, c := range map[string]struct {
		between func(*fixture) error
		state   string
	}{
		"expiry": {func(f *fixture) error { f.advance(requestLifetime); return nil }, "expired"},
		"expiry and sweep": {func(f *fixture) error {
			f.advance(requestLifetime)
			return f.quiet().sweep(f.t.Context())
		}, "expired"},
		"freeze": {func(f *fixture) error { return f.quiet().freeze(f.t.Context(), ownerID, "test") }, "frozen"},
	} {
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			f := newFixture(t, nil)
			f.replaceNoop(func(context.Context, request) error {
				t.Error("the action ran")
				return nil
			})
			b := f.browser().login()
			id := b.create("")
			path := "/r/" + id
			o := b.offer(path, b.shownDigest(path))
			f.logs.watch(func(line string) {
				if strings.Contains(line, string(eventRequestApproved)) {
					if err := c.between(f); err != nil {
						t.Error(err)
					}
				}
			})
			w := b.finish(path+"/approve", o, f.phone.assert(o.PublicKey.Challenge, twist{}))
			if w.Code != http.StatusConflict {
				t.Errorf("status %d: %s", w.Code, w.Body)
			}
			f.mustState(id, c.state)
			if len(f.events(eventRequestApproved)) != 1 || len(f.events(eventInternalError)) != 0 {
				t.Errorf("log:\n%s", f.logs.String())
			}
		})
	}
}

type modelRequest struct {
	id      string
	phase   string
	expires int64
	runs    int
}

type machineModel struct {
	now      int64
	since    int64
	frozen   bool
	requests []*modelRequest
}

func (m *machineModel) pick(n int) *modelRequest {
	if len(m.requests) == 0 {
		return nil
	}
	return m.requests[len(m.requests)-1-n%len(m.requests)]
}

func (m *machineModel) open(r *modelRequest) bool {
	return r.phase == "pending" || r.phase == "approved"
}

func (m *machineModel) endOpen(phase string, due func(*modelRequest) bool) {
	for _, r := range m.requests {
		if m.open(r) && due(r) {
			r.phase = phase
		}
	}
}

func (m *machineModel) expire() {
	m.endOpen("expired", func(r *modelRequest) bool { return r.expires <= m.now })
}

func (m *machineModel) step(op string, r *modelRequest) error {
	if op != "ok" && op != "failed" && op != "rolled_back" && op != "unknown" && op != "unfreeze" {
		m.expire()
	}
	need := func(phase, next string, otherwise error) error {
		if r.phase != phase {
			return otherwise
		}
		r.phase = next
		return nil
	}
	switch op {
	case "create":
		if m.frozen {
			return errFrozen
		}
		if slices.ContainsFunc(m.requests, m.open) {
			return errOpen
		}
	case "approve":
		return need("pending", "approved", errConflict)
	case "deny":
		return need("pending", "denied", errNotPending)
	case "claim":
		err := need("approved", "executed/running", errConflict)
		if err == nil {
			r.runs++
		}
		return err
	case "ok", "failed", "rolled_back", "unknown":
		return need("executed/running", "executed/"+op, errConflict)
	case "freeze":
		m.frozen = true
		m.endOpen("frozen", func(*modelRequest) bool { return true })
	case "unfreeze":
		m.frozen = false
	case "restart":
		m.endOpen("expired", func(*modelRequest) bool { return true })
		for _, old := range m.requests {
			if old.phase == "executed/running" {
				old.phase = "executed/unknown"
			}
		}
	}
	return nil
}

type machine struct {
	*Broker

	now   int64
	agent string
}

func newMachine(tb testing.TB) *machine {
	tb.Helper()
	m := &machine{now: 1_800_000_000}
	now := func() time.Time { return time.Unix(m.now, 0) }
	log := NewEventLog(io.Discard, now)
	s, err := openStore(tb.Context(), tb.TempDir(), log, now)
	if err != nil {
		tb.Fatal(err)
	}
	tb.Cleanup(func() { s.db.Close() })
	m.Broker = &Broker{store: s, log: log, now: now, actions: builtinActions(), notifier: newNotifier(NtfyConfig{}, s)}
	return m
}

func (m *machine) restart(ctx context.Context, t *txn) error {
	if err := t.expireDue(ctx); err != nil {
		return err
	}
	return t.endPreviousRun(ctx)
}

func (m *machine) step(ctx context.Context, op, id string) (string, error) {
	switch op {
	case "create":
		r, err := m.createRequest(ctx, m.agent, "noop", "", "fuzz")
		return r.id, err
	case "approve":
		return "", m.store.decide(ctx, func(ctx context.Context, t *txn) error {
			return t.approve(ctx, id, passkey{}, "fuzz")
		})
	case "deny":
		_, err := m.deny(ctx, id, "fuzz")
		return "", err
	case "claim":
		_, err := m.claim(ctx, id)
		return "", err
	case "ok", "failed", "rolled_back", "unknown":
		return "", m.store.finish(ctx, m.read(ctx, id), requestOutcome(op), "")
	case "freeze":
		return "", m.freeze(ctx, m.agent, "fuzz")
	case "unfreeze":
		return "", m.store.tx(ctx, func(ctx context.Context, t *txn) error {
			return t.exec(ctx, "UPDATE agents SET frozen_at = NULL, freeze_id = NULL WHERE id = ?", m.agent)
		})
	case "restart":
		return "", m.store.tx(ctx, m.restart)
	}
	return "", m.sweep(ctx)
}

func (m *machine) read(ctx context.Context, id string) request {
	return must(scanRequest(m.store.db.QueryRowContext(ctx, selectRequests+"WHERE id = ?", id)))
}

func (m *machine) runs(ctx context.Context, since int64, id string) int {
	var n int
	err := m.store.db.QueryRowContext(ctx, `SELECT count(*) FROM audit WHERE seq > ?
		AND event ->> 'event' = 'request_executed' AND event ->> 'request_id' = ?`, since, id).Scan(&n)
	return must(n, err)
}

func (m *machine) compare(ctx context.Context, t *testing.T, model *machineModel) {
	t.Helper()
	for i, r := range model.requests {
		if got := label(m.read(ctx, r.id).phase); got != r.phase {
			t.Fatalf("request %d is %s, the model says %s", i, got, r.phase)
		}
		if got := m.runs(ctx, model.since, r.id); got != r.runs || got > 1 {
			t.Fatalf("request %d ran %d times, the model says %d", i, got, r.runs)
		}
	}
}

func machineOps() []string {
	return []string{
		"create", "approve", "claim", "ok", "deny", "freeze", "unfreeze", "restart",
		"failed", "rolled_back", "unknown", "sweep", "wait",
	}
}

func FuzzRequestMachine(f *testing.F) {
	ops := machineOps()
	for _, seed := range []string{
		"create approve claim ok create deny",
		"create wait approve claim failed claim",
		"create approve wait wait claim ok create",
		"create approve freeze claim create unfreeze create approve claim unknown",
		"create approve claim restart ok create restart approve",
		"create create approve approve deny claim claim rolled_back ok sweep",
		"create wait wait sweep deny approve create freeze restart unfreeze",
	} {
		var script []byte
		for name := range strings.FieldsSeq(seed) {
			script = append(script, byte(slices.Index(ops, name)))
		}
		f.Add(script)
	}
	m := newMachine(f)
	f.Fuzz(func(t *testing.T, script []byte) {
		model := m.begin(t)
		for _, code := range script[:min(len(script), 48)] {
			m.play(t, model, ops[int(code)%len(ops)], int(code)/len(ops))
		}
	})
}

func (m *machine) begin(t *testing.T) *machineModel {
	t.Helper()
	m.agent = newID("agt_")
	if _, err := m.store.db.ExecContext(t.Context(), "INSERT INTO agents (id) VALUES (?)", m.agent); err != nil {
		t.Fatal(err)
	}
	model := &machineModel{now: m.now}
	if err := m.store.db.QueryRowContext(t.Context(), "SELECT max(seq) FROM audit").Scan(&model.since); err != nil {
		t.Fatal(err)
	}
	return model
}

func (m *machine) play(t *testing.T, model *machineModel, op string, pick int) {
	t.Helper()
	if op == "wait" {
		m.now += int64(150 * (1 + pick%3))
		model.now = m.now
		return
	}
	target := model.pick(pick)
	if target == nil {
		if !slices.Contains([]string{"create", "freeze", "unfreeze", "restart", "sweep"}, op) {
			return
		}
		target = &modelRequest{}
	}
	want := model.step(op, target)
	made, got := m.step(t.Context(), op, target.id)
	if !errors.Is(got, want) || (want == nil) != (got == nil) {
		t.Fatalf("%s: got %v, the model says %v", op, got, want)
	}
	if op == "create" && got == nil {
		model.requests = append(model.requests, &modelRequest{
			id: made, phase: "pending", expires: m.now + seconds(requestLifetime),
		})
	}
	m.compare(t.Context(), t, model)
}
