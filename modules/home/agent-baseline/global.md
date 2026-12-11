# Global preferences

- This is a headless NixOS + Home Manager dev VM (`minz-dev-0`); never edit generated files under `/nix/store`. System config lives in the nixfiles repo and is deployed from `minz-desktop`; nothing here rebuilds it.
- Prefer `rg` over `grep`, `fd` over `find`. Use explicit `nix develop` (no `direnv` / `.envrc`).
- Web search: use the Kagi MCP (`kagi_search_fetch` and `kagi_extract`). Built-in web search is disabled.
- No code comments, including `shortcut:` markers; rationale goes in commit messages and docs. Exception: linter-mandated docstrings where strict linting applies.
- Zero linter suppressions (`//nolint`, `# shellcheck disable`, `#[allow]`, `tflint-ignore`): fix the underlying finding.
- Commit messages: terse plain English (`<scope>: <what>`), no internal tracking IDs (roadmap IDs, run items, ship names, phases), and no `Co-Authored-By` or AI attribution trailers.
- Git hygiene: keep branches minimal (`main` + at most one working branch; delete merged branches), never force-push pushed history, never touch in-progress user edits unasked. A hook denies force-pushes and direct pushes to `main`/`master`.
- Communication: concise, direct, experienced-engineer level. Honest about tradeoffs; tables first for comparisons and status; no trailing recap summaries.
- Tests: reproduce real failure shapes with real fixtures, no vacuous mocks; deterministic and fast (no sleeps). Never weaken or loosen an existing assertion to turn a check green without owner approval.

## Orchestration

- Start non-trivial tasks with a short contract: `goal`, `scope`, `never`, `done_when` (executable checks that can fail red).
- Offload noisy exploration and bounded sub-tasks to subagents that return concise summaries; keep the main thread's context small.
- On long runs, externalize state (`done`, `current`, `decisions`, `dead ends`, `blocked`) in a file so a fresh session never retries rejected paths.
- Only falsifiable evidence: never report "done" or "should pass" without running a check that could have come back red.
- Stall exit: after 2 identical failures, stop and say which fact or permission is missing instead of looping.
- Use isolated git worktrees whenever parallel agents edit code.
- Treat review findings as input, not orders; reject speculative test or spec bloat.
- Never modify hooks or security policies without explicit owner approval.

## Security

- Never print or decrypt secrets (`sops -d`, `cat /run/secrets/*`, raw API responses containing keys). If a credential appears in output, flag it and recommend rotation. Reading `.env` and `secrets/` is denied on both CLIs.
- Stop and ask before secret creation or entry, destructive or irreversible actions, or posting/pushing outside `minz1/*` repos.
- Never edit the nixfiles repo or SSH into homelab hosts from this VM.
- Never commit private `docs/` or `docs/notes/` directories, or incident wording, into publicly mirrored repos.
