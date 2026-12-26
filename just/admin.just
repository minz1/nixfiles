set tempdir := "/tmp"

flake := justfile_directory()

[doc("Resolve `user@host` SSH target for a node from the deploy.nodes flake output.")]
[private]
_target host:
    @nix run {{ flake }}#fleet-cli -- target {{ host }}

[doc("Reboot a single host and wait for it to come back healthy.")]
reboot host:
    #!/usr/bin/env bash
    set -euo pipefail
    target=$(just admin _target {{ host }})
    echo "==> Rebooting {{ host }} ($target)"
    ssh "$target" 'sudo reboot' || true
    echo "Waiting for {{ host }} to come back..."
    nix run {{ flake }}#deploy-wait-healthy -- {{ host }} 180

[doc("Fleet-wide health check: each host's fleet-health probes and failed units, crash-looping services, VictoriaMetrics scrape targets.")]
health:
    nix run {{ flake }}#health-check

[doc("Reboot the full fleet (VPSes, then the Incus host, whose guests autostart with it).")]
reboot-all:
    nix run {{ flake }}#reboot-fleet

[doc("Update flake inputs, then build every host closure so hash breakage (e.g. a pkgs.caddy.withPlugins vendor hash going stale) surfaces now, not at deploy time. Does not touch anything outside flake.lock.")]
update:
    nix flake update --flake "{{ flake }}"
    just admin build-all
    just admin caddy-pins

[doc("Rebuild every host's caddy.withPlugins source FOD and fail if a pin no longer reproduces under the current Go.")]
caddy-pins:
    nix run {{ flake }}#caddy-pins-check

[doc("Scan the locked minz-broker source for reachable Go vulnerabilities; fetches the vulnerability database, so it is not part of nix flake check.")]
govulncheck:
    nix run {{ flake }}#minz-broker-govulncheck

[doc("Issue a client certificate for agent/<host> or publisher/<host>; needs BROKER_AGENT_CA_KEY and BROKER_AGENT_OUT_DIR.")]
broker-agent-enroll identity:
    nix run {{ flake }}#broker-agent-enroll -- {{ identity }}

[doc("Install the closure publisher's Attic token from secrets/closure-publisher.env; run on the desktop.")]
publisher-token-install:
    nix run {{ flake }}#publisher-token-install

[doc("Freeze every agent and put the broker into recovery, for a restored or doubted database.")]
broker-recover:
    ssh "$(just admin _target minz-broker-0)" sudo broker-recover

[doc("Compare the broker's audit table with the evidence on the CA host and each brokered host's journal.")]
broker-audit:
    nix run {{ flake }}#broker-audit

[doc("Build every host's system closure.")]
build-all:
    nix build --no-link $(just deploy list | sed "s|.*|{{ flake }}#nixosConfigurations.&.config.system.build.toplevel|")

[doc("Fail if anything tracked under secrets/ isn't sops-encrypted.")]
check-secrets:
    nix build --no-link "{{ flake }}#checks.x86_64-linux.sops-policy"

[doc("nix flake check (script tests and shellcheck included) + formatting; run before committing.")]
check:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "==> nix flake check"
    nix flake check --option allow-import-from-derivation false "{{ flake }}"
    echo "==> nix fmt --fail-on-change"
    nix fmt -- --fail-on-change "{{ flake }}"
