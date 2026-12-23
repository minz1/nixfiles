flake := justfile_directory()

# Print the space-separated hosts whose system drvPath differs between `before` and `after`.
affected-hosts before after="HEAD":
    nix run {{ flake }}#ci-affected-hosts -- "{{ before }}" "{{ after }}"

[doc("Build the given hosts' closures and record which of them failed.")]
build *hosts:
    nix run {{ flake }}#ci-build -- {{ hosts }}

# Scan the given hosts' closures with vulnix, KEV-gated. Defaults to every deployed host.
vulnix *hosts:
    nix run {{ flake }}#ci-vulnix -- {{ hosts }}

# Check caddy.withPlugins pins still reproduce; skipped when flake.lock is unchanged between two known commits before and after.
caddy-pins before="" after="HEAD":
    nix run {{ flake }}#caddy-pins-check -- "{{ before }}" "{{ after }}"

[doc("Bump flake.lock and build every deployed host's closure. Leaves flake.lock updated for the workflow to upload as an artifact.")]
flake-update:
    nix run {{ flake }}#ci-flake-update
