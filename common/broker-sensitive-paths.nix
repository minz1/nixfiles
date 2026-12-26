[
  {
    label = "Broker policy";
    paths = [
      "common/broker-*.nix"
      "common/release-signers"
      "common/ssh-host-keys.nix"
      "hosts/minz-broker-0/"
      "modules/lib/broker-*.nix"
      "modules/lib/git-ssh.nix"
      "modules/lib/release-signers.nix"
      "modules/nixos/broker-*.nix"
      "modules/nixos/closure-publisher*.nix"
      "pkgs/minz-broker/"
      "tofu/app/broker.tf"
    ];
  }
  {
    label = "Control plane";
    paths = [
      "hosts/minz-attic-0/"
      "hosts/minz-authentik-0/"
      "hosts/minz-home-nix-0/"
      "hosts/minz-pki-0/"
    ];
  }
  {
    label = "Deploy path";
    paths = [
      ".forgejo/workflows/"
      "flake.lock"
      "flake.nix"
      "modules/nixos/binary-cache.nix"
      "pkgs/deploy-txn/"
      "scripts/deploy-*"
      "scripts/release.sh"
    ];
  }
  {
    label = "Fleet topology and network";
    paths = [
      "common/contracts.nix"
      "common/fleet/"
      "common/internal-ca.nix"
      "common/services.nix"
      "common/topology.nix"
      "common/wireguard.nix"
      "modules/nixos/common.nix"
      "modules/nixos/internal-ca*.nix"
      "modules/nixos/internal-proxy.nix"
      "tofu/infra/acls.tf"
      "tofu/infra/dns.tf"
      "tofu/infra/vultr.tf"
    ];
  }
  {
    label = "Login and hardening";
    paths = [
      "common/ssh-keys.nix"
      "modules/lib/hardening.nix"
      "modules/lib/ssh-authorities.nix"
      "modules/nixos/admin-ssh.nix"
      "modules/nixos/auth-pin.nix"
      "modules/nixos/opkssh.nix"
      "tofu/app/mfa.tf"
      "tofu/app/opkssh.tf"
    ];
  }
  {
    label = "Agents";
    paths = [
      "AGENTS.md"
      "CLAUDE.md"
      "modules/home/agents.nix"
      "modules/nixos/agent*.nix"
    ];
  }
  {
    label = "Secrets policy";
    paths = [
      ".sops.yaml"
      "scripts/sops_policy_check.py"
    ];
  }
]
