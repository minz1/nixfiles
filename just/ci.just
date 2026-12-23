flake := justfile_directory()

[doc("Print the space-separated hosts whose system drvPath differs between the base commit and `after`.")]
affected-hosts before after="HEAD":
    nix run {{ flake }}#ci-affected-hosts -- "{{ before }}" "{{ after }}"

[doc("Print the resolved base commit and the affected hosts as base= and hosts= lines.")]
affected-outputs before after="HEAD":
    nix run {{ flake }}#ci-affected-hosts -- --outputs "{{ before }}" "{{ after }}"

[doc("Build the given hosts' closures and record which of them failed.")]
build *hosts:
    nix run {{ flake }}#ci-build -- {{ hosts }}

# Scan the given hosts' closures with vulnix, KEV-gated. Defaults to every deployed host.
vulnix *hosts:
    nix run {{ flake }}#ci-vulnix -- {{ hosts }}

# Check caddy.withPlugins pins still reproduce; skipped when flake.lock is unchanged between two known commits before and after.
caddy-pins before="" after="HEAD":
    nix run {{ flake }}#caddy-pins-check -- "{{ before }}" "{{ after }}"

[doc("Warn about security-sensitive paths and diff content changed between two commits; never fails.")]
sensitive-paths before="HEAD~1" after="HEAD" mode="":
    nix run {{ flake }}#ci-sensitive-paths -- "{{ before }}" "{{ after }}" "{{ mode }}"

[doc("Enforce commit message format and ban internal roadmap/plan identifiers across a commit range.")]
commit-msg before="HEAD~1" after="HEAD" mode="":
    nix run {{ flake }}#commit-msg-check -- --range "{{ before }}" "{{ after }}" "{{ mode }}"

[doc("Bump flake.lock and build every deployed host's closure. Leaves flake.lock updated for the workflow to upload as an artifact.")]
flake-update:
    nix run {{ flake }}#ci-flake-update
