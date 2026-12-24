# minz-broker

Just-in-time escalation broker: an agent asks, the owner approves one exact request with a passkey, the broker runs it
once. This build is phase 2: the web UI, sign-in, passkeys and one action, `noop`. Design:
`docs/designs/2026-12-24-minz-broker-0-jit-escalation.md` in the owner's checkout (`docs/` isn't in git).

## Map
| Path | What |
|---|---|
| `cmd/minz-broker` | flags, signals, socket activation |
| `internal/broker` | the service; `state.go` is the request state machine, `schema.sql` the database |
| `internal/canon` | strict canonical JSON and digests, standard library only |
| `internal/systemd` | inherited sockets and readiness, standard library only |
| `internal/archtest` | tests that read the source and enforce the rules below |
| `inventory/class-map.md` | every file and type; the problem classes ruled out, each with its proof |
| `inventory/state.md` | every table, state machine and piece of memory; what is reserved |
| `inventory/errors.md` | every sentinel with its status, every event |
| `inventory/effects.md` | every external effect, its guard and what a crash does |

## Rules
Enforced by `internal/archtest`, each with a planted violation:
- No comments except `//go:embed`, in Go, SQL, JS, CSS, HTML, YAML and Nix. Reasons go in commit messages and `inventory/`.
- Request state and outcome change only in `broker.txn.transition`. A new state or edge starts in `successors`, the
  schema's CHECK list and `inventory/state.md`.
- No bare `go`: a goroutine belongs to a wait group that somebody waits for.
- No `context.Background`, `time.Now` or `time.Since` outside `main`: take the caller's context and `now`. No
  `time.Sleep` anywhere: tests use `testing/synctest` or a channel.
- A new type, file, table, sentinel, event or mutable field gets its inventory row in the same change; sentinels and
  events also get a test. Inventories name symbols, never line numbers.
- Struct fields below a mutex are the ones it guards.

Enforced by `golangci-lint`:
- `canon`, `systemd` and `archtest` import only the standard library. go-webauthn stays in `passkeys.go`, go-oidc and
  oauth2 in `session.go`. Logging goes through `broker.EventLog`, never the `log` package.
- No `//nolint`. Fix the code or the design.

Not enforced by a tool, so check them in review:
- Record a side effect in the database before doing it. Nothing is retried on its own.
- A lost race is `broker.errConflict`. `broker.errRowCount` means a bug.
- Never put a secret, a token, a challenge or an action's raw error text into an event.
- Compare secrets and digests in full; check everything again in the transaction that uses it.
- No new Go module and no code generator without the owner's yes.

## Checks
From the repo root (new files need `git add -N` first, or Nix doesn't see them):
```
nix build .#minz-broker .#checks.x86_64-linux.minz-broker-lint .#checks.x86_64-linux.minz-broker-race
```
In this directory, inside a shell with Go 1.27.5 and golangci-lint:
```
go test ./... && golangci-lint run ./...
go test ./internal/canon -run '^$' -fuzz FuzzParse -fuzztime 15s
go test ./internal/broker -run '^$' -fuzz FuzzRequestMachine -fuzztime 15s
```
After changing a check on digests, counters, generations, CSRF, passkey flags, origins or the ceiling: break the line,
see a test fail, put it back.

## Credits
`.golangci.yml` is based on https://github.com/maratori/golangci-lint-config, MIT License,
Copyright (c) 2021-2025 Marat Reimers.
