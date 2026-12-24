# labctl

Stand-ins and software passkeys for the minz-broker simulation lab. Never deployed: only lab VMs and checks run it.
Design: `docs/designs/2026-12-24-minz-broker-simulation-lab.md` in the owner's checkout (`docs/` isn't in git).

## Map
| Path | What |
|---|---|
| `cmd/labctl` | commands, flags, signals, the clock |
| `internal/fixtures` | every lab key and certificate, derived from one fixed seed |
| `internal/authenticator` | software passkeys and the ways to tamper with an assertion |
| `internal/browser` | the owner's browser: sign-in, approve, deny, freeze |
| `internal/idp`, `internal/ntfy` | stand-ins for Authentik and ntfy |
| `internal/archtest` | tests that read the source and enforce the rules below |

## Rules
Enforced by `internal/archtest`, each with a planted violation:
- No comments except `//go:embed`, so no `//nolint` either.
- Outside `cmd/labctl` and tests: no `time.Now`, `time.Since`, `time.Until`, `time.Sleep`, `context.Background`,
  `context.TODO` or bare `go`. Take the caller's context and clock.
- No dot imports.

Enforced by `golangci-lint`: standard library only.

Not enforced by a tool:
- Never import or copy code from `pkgs/minz-broker`. A mistake there must not be mirrored here.
- The seed is public, so every key is too. Lab keys never leave `lab/`; `broker-lab-isolation` checks it.
- After changing `internal/fixtures`, run `just lab fixtures` to write `lab/identities.json` again.

## Checks
From the repo root, after `git add -N` on new files:
```
nix build .#checks.x86_64-linux.labctl .#checks.x86_64-linux.labctl-lint .#checks.x86_64-linux.labctl-race
```
