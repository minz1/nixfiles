# nixfiles

## Hosts

| Host | Role | Network |
|------|------|---------|
| `minz-vultr-nix-0` | WireGuard hub, Forgejo + Postgres, RustFS (S3 state backend) | `10.8.0.1` |
| `minz-vultr-nix-1` | Edge ingress — Caddy + CrowdSec + Velocity (Minecraft proxy) | `10.8.0.6` / `10.9.0.1` |
| `minz-home-nix-0` | Bare metal, Incus host | `10.8.0.5` / `10.10.0.1` |
| `minz-obs-0` | VictoriaMetrics, Loki, Grafana; Alloy fleet-wide log/metric shipping | `10.10.0.2` |
| `minz-authentik-0` | Authentik SSO + LDAP outpost | `10.10.0.3` |
| `minz-media-0` | Jellyfin, Seerr, Sonarr, Radarr, Prowlarr, Bazarr, Decypharr, mendarr-agent | `10.10.0.7` |
| `minz-services-0` | ntfy, mendarr | `10.10.0.6` |
| `minz-pki-0` | step-ca internal CA (ACME + mTLS client cert issuance) | `10.10.0.8` |
| `minz-game-0` | Minecraft server: Fabric 26.3, vanilla-compatible (rootless Podman, oci user) | `10.10.0.9` |
| `minz-attic-0` | Attic binary cache (filled by the desktop at deploy time, fleet substituter) | `10.10.0.12` |
| `minz-runner-0` | Forgejo Actions runner (rootless Podman job containers) | `10.10.0.13` |
| `minz-git-0` | Public Forgejo at git.minz1.com + Postgres (SSH :22 via the edge) | `10.10.0.14` |
| `minz-broker-0` | Just-in-time escalation broker, approvals at broker.minz1.com (WireGuard only) | `10.10.0.16` |

Incus VMs/containers run on `minz-home-nix-0` bridged at `10.10.0.0/24`.

## Usage

```bash
nix develop                          # enter dev shell

just deploy node <host>              # deploy one host
just deploy all                      # deploy all hosts
just deploy phased                   # deploy in dependency order

just admin check                     # flake check + fmt + shellcheck
just admin update                    # bump flake.lock, build every host closure
just admin build-all                 # build every host closure
just admin health                    # fleet-wide failed-unit / crash-loop check

just tofu infra-plan                 # plan Incus VM lifecycle
just tofu infra-apply
just tofu app-plan                   # plan app config (Authentik, DNS, etc.)
just tofu app-apply
```

CI (Forgejo Actions, `minz-runner-0`) builds affected hosts on every push — see `just ci` and
`.forgejo/workflows/`. It has no deploy authority and pushes nothing to Attic; deploys are
always run by a human from the desktop, which fills Attic along the way.

## Structure

```
common/     topology, SSH keys, WireGuard
hosts/      per-host NixOS configurations
modules/    reusable NixOS modules (profiles, services, hardening)
pkgs/       custom package overlays
scripts/    shell scripts backing justfile recipes
just/       justfile submodules (admin, bootstrap, ci, deploy, tofu)
secrets/    sops-encrypted secrets (per-host + shared)
tofu/       OpenTofu — infra/ (Incus VMs) and app/ (Authentik, arr stack)
```

## Secrets

Each host decrypts its own secrets using its SSH ed25519 host key as an age identity. New host ceremony:

```bash
just bootstrap keygen <host>      # generate SSH host key in RAM, print age pubkey
# add the age pubkey to .sops.yaml, then re-encrypt every file the host reads:
sops updatekeys secrets/<host>.yaml
just bootstrap install-vm <host>  # provision via nixos-anywhere, key copied from RAM
just deploy node <host>
```

The private key is never stored in the repo. A rebuilt host gets a new key and the same `.sops.yaml` step. For Incus containers, generate the key on the container (or `incus file push` it) instead of running `install-vm`.
