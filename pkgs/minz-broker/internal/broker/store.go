package broker

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"database/sql"
	_ "embed"
	"encoding/base32"
	"encoding/hex"
	"errors"
	"fmt"
	"net/url"
	"path/filepath"
	"time"

	"git.minz1.com/minz1/nixfiles/pkgs/minz-broker/internal/canon"
)

const (
	schemaVersion = 1
	idBytes       = 17
	idLength      = 26
	idAlphabet    = "0123456789abcdefghjkmnpqrstvwxyz"
)

//go:embed schema.sql
var schema string

var errRowCount = errors.New("statement did not change exactly one row")

type store struct {
	db             *sql.DB
	generation     []byte
	generationHash []byte
	log            *EventLog
	now            func() time.Time
}

type chained struct {
	event event
	chain []byte
}

type txn struct {
	tx     *sql.Tx
	store  *store
	now    int64
	events []chained
}

func randomBytes(n int) []byte {
	b := make([]byte, n)
	rand.Read(b)
	return b
}

func hash(b []byte) []byte {
	sum := sha256.Sum256(b)
	return sum[:]
}

func newID(prefix string) string {
	encoding := base32.NewEncoding(idAlphabet).WithPadding(base32.NoPadding)
	return prefix + encoding.EncodeToString(randomBytes(idBytes))[:idLength]
}

func seconds(d time.Duration) int64 { return int64(d / time.Second) }

func openStore(ctx context.Context, dir string, log *EventLog, now func() time.Time) (*store, error) {
	dsn := url.URL{
		Scheme: "file",
		Path:   filepath.Join(dir, databaseFile),
		RawQuery: url.Values{
			"_txlock": {"immediate"},
			"_pragma": {"busy_timeout(5000)", "journal_mode(WAL)", "synchronous(FULL)", "foreign_keys(ON)"},
		}.Encode(),
	}
	db, err := sql.Open("sqlite", dsn.String())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	generation := randomBytes(secretBytes)
	s := &store{db: db, generation: generation, generationHash: hash(generation), log: log, now: now}
	if err = s.checkPragmas(ctx); err == nil {
		err = s.start(ctx)
	}
	if err != nil {
		return nil, errors.Join(err, db.Close())
	}
	return s, nil
}

func (s *store) checkPragmas(ctx context.Context) error {
	for pragma, want := range map[string]string{
		"journal_mode": "wal",
		"synchronous":  "2",
		"foreign_keys": "1",
		"busy_timeout": "5000",
	} {
		var got string
		if err := s.db.QueryRowContext(ctx, "PRAGMA "+pragma).Scan(&got); err != nil {
			return fmt.Errorf("pragma %s: %w", pragma, err)
		}
		if got != want {
			return fmt.Errorf("pragma %s is %s, want %s", pragma, got, want)
		}
	}
	return nil
}

func (s *store) start(ctx context.Context) error {
	return s.tx(ctx, func(ctx context.Context, t *txn) error {
		if err := t.migrate(ctx); err != nil {
			return err
		}
		err := t.one(
			ctx,
			"INSERT INTO generations (generation_hash, started_at) VALUES (?, ?)",
			s.generationHash,
			t.now,
		)
		if err != nil {
			return err
		}
		if err = t.endPreviousRun(ctx); err != nil {
			return err
		}
		if err = t.exec(ctx, "INSERT INTO agents (id) VALUES (?) ON CONFLICT (id) DO NOTHING", ownerID); err != nil {
			return err
		}
		return t.audit(ctx, event{name: eventStarted, digest: s.generationHash})
	})
}

func (t *txn) migrate(ctx context.Context) error {
	var version int
	if err := t.row(ctx, "PRAGMA user_version").Scan(&version); err != nil {
		return err
	}
	switch version {
	case schemaVersion:
		return nil
	case 0:
		if err := t.exec(ctx, schema); err != nil {
			return fmt.Errorf("schema: %w", err)
		}
		return t.exec(ctx, fmt.Sprintf("PRAGMA user_version = %d", schemaVersion))
	default:
		return fmt.Errorf("database has schema version %d, this build knows %d", version, schemaVersion)
	}
}

func (t *txn) endPreviousRun(ctx context.Context) error {
	for _, statement := range []string{
		"DELETE FROM ceremonies",
		"DELETE FROM sessions",
		"DELETE FROM oidc_transactions",
	} {
		if err := t.exec(ctx, statement); err != nil {
			return err
		}
	}
	open, err := t.requests(ctx, selectRequests+"WHERE state IN ('pending','approved') ORDER BY created_at, id")
	if err != nil {
		return err
	}
	if err = t.end(ctx, open, ending{stateExpired, eventRequestExpired, "restart"}); err != nil {
		return err
	}
	running, err := t.requests(ctx, selectRequests+"WHERE outcome = 'running' ORDER BY created_at, id")
	if err != nil {
		return err
	}
	for i := range running {
		if err = t.transition(ctx, &running[i], phase{stateExecuted, outcomeUnknown}, ""); err != nil {
			return err
		}
	}
	return nil
}

func (s *store) tx(ctx context.Context, fn func(context.Context, *txn) error) error {
	ctx = context.WithoutCancel(ctx)
	inner, err := s.db.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer func() {
		if undo := inner.Rollback(); undo != nil && !errors.Is(undo, sql.ErrTxDone) {
			s.log.emit(event{name: eventInternalError, detail: "rollback: " + undo.Error()}, nil)
		}
	}()
	t := &txn{tx: inner, store: s, now: s.now().Unix()}
	if err = fn(ctx, t); err != nil {
		return err
	}
	if err = inner.Commit(); err != nil {
		return err
	}
	for _, e := range t.events {
		s.log.emit(e.event, e.chain)
	}
	return nil
}

func (s *store) decide(ctx context.Context, fn func(context.Context, *txn) error) error {
	var refused error
	err := s.tx(ctx, func(ctx context.Context, t *txn) error {
		if err := t.expireDue(ctx); err != nil {
			return err
		}
		var err error
		refused, err = t.attempt(ctx, fn)
		return err
	})
	if err != nil {
		return err
	}
	return refused
}

func (t *txn) exec(ctx context.Context, query string, args ...any) error {
	_, err := t.tx.ExecContext(ctx, query, args...)
	return err
}

func (t *txn) row(ctx context.Context, query string, args ...any) *sql.Row {
	return t.tx.QueryRowContext(ctx, query, args...)
}

func (t *txn) one(ctx context.Context, query string, args ...any) error {
	result, err := t.tx.ExecContext(ctx, query, args...)
	if err != nil {
		return err
	}
	n, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if n != 1 {
		return errRowCount
	}
	return nil
}

func (t *txn) attempt(ctx context.Context, fn func(context.Context, *txn) error) (error, error) {
	if err := t.exec(ctx, "SAVEPOINT attempt"); err != nil {
		return nil, err
	}
	kept := len(t.events)
	refused := fn(ctx, t)
	if refused != nil {
		if err := t.exec(ctx, "ROLLBACK TO attempt"); err != nil {
			return refused, errors.Join(refused, err)
		}
		t.events = t.events[:kept]
	}
	if err := t.exec(ctx, "RELEASE attempt"); err != nil {
		return refused, errors.Join(refused, err)
	}
	return refused, nil
}

func auditHash(seq, at int64, body string, prev []byte) ([]byte, error) {
	return canon.Digest(domain+"audit", map[string]any{
		"seq":       seq,
		"at":        at,
		"event":     body,
		"prev_hash": hex.EncodeToString(prev),
	})
}

func (t *txn) audit(ctx context.Context, e event) error {
	var seq int64
	prev := make([]byte, sha256.Size)
	err := t.row(ctx, "SELECT seq, hash FROM audit ORDER BY seq DESC LIMIT 1").Scan(&seq, &prev)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}
	seq++
	body, err := canon.Marshal(e.fields())
	if err != nil {
		return err
	}
	chain, err := auditHash(seq, t.now, string(body), prev)
	if err != nil {
		return err
	}
	err = t.one(ctx, "INSERT INTO audit (seq, at, event, prev_hash, hash) VALUES (?, ?, ?, ?, ?)",
		seq, t.now, string(body), prev, chain)
	if err != nil {
		return err
	}
	t.events = append(t.events, chained{e, chain})
	return nil
}

func (s *store) head(ctx context.Context) ([]byte, error) {
	var chain []byte
	err := s.db.QueryRowContext(ctx, "SELECT hash FROM audit ORDER BY seq DESC LIMIT 1").Scan(&chain)
	return chain, err
}
