{
  config,
  lib,
  topology,
  fleet,
  ...
}:

let
  sshKeys = import ../../common/ssh-keys.nix;
  me = topology.nodes.${config.networking.hostName} or { };
  entries = lib.filterAttrs (_: v: v != null) (
    lib.mapAttrs (name: _: fleet.addressOf config.networking.hostName name) (
      lib.filterAttrs (n: _: n != config.networking.hostName) topology.nodes
    )
  );
  pkiPort = topology.services.step-ca.port;
  incusHosts = lib.attrNames (lib.filterAttrs (_: n: n.kind == "incus-host") topology.nodes);
  acmeValidatorIps = map (fleet.addressOf config.networking.hostName) (
    [ topology.services.step-ca.host ]
    ++ lib.optionals (!(me.networks or { }) ? incus_bridge) incusHosts
  );
  allHostIps = lib.mapAttrsToList (_: net: net.ip) (
    lib.filterAttrs (
      name: _:
      name != "edge" && topology.networks.${name}.type != "lan" && !topology.networks.${name}.isolated
    ) (me.networks or { })
  );
in
{
  networking.extraHosts = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: ip: "${ip}  ${name}.internal") entries
  );

  security.acme.acceptTerms = true;
  security.acme.defaults.server = lib.mkDefault "https://${topology.services.step-ca.host}.internal:${toString pkiPort}/acme/acme/directory";
  security.acme.defaults.email = lib.mkDefault "emerytang@gmail.com";
  security.acme.defaults.renewInterval = "*-*-* 0/6:00:00";
  security.acme.certs."${config.networking.hostName}.internal" = {
    # overridable: hosts whose own Caddy already owns :80 (e.g. vultr-nix-1) need an alt port
    listenHTTP = lib.mkDefault ":80";
    group = "caddy";
    reloadServices = lib.optional config.services.caddy.enable "caddy.service";
    extraDomainNames = allHostIps;
    validMinDays = topology.contracts.pki.validMinDays;
  };

  # renew ~daily (6 of 7 days left) without upstream's 24h jitter; retry failed orders
  systemd.timers."acme-renew-${config.networking.hostName}.internal".timerConfig = {
    RandomizedDelaySec = lib.mkForce "30m";
    FixedRandomDelay = lib.mkForce false;
    AccuracySec = lib.mkForce "1m";
  };
  systemd.services."acme-order-renew-${config.networking.hostName}.internal".serviceConfig.Restart =
    "on-failure";

  # reloadServices only reloads Caddy after a renewal — it doesn't order startup, so a full
  # reboot can race Caddy's first read of cert.pem against the cert's first-ever issuance.
  systemd.services.caddy = lib.mkIf config.services.caddy.enable {
    after = [ "acme-${config.networking.hostName}.internal.service" ];
    wants = [ "acme-${config.networking.hostName}.internal.service" ];
  };

  # The internal cert above is group caddy; hosts without Caddy still need the group so Alloy/node_exporter can read it.
  users.groups.caddy = { };

  # NixOS ACME module doesn't auto-open the listenHTTP port; add it here.
  networking.firewall.extraInputRules = lib.mkIf (config.networking.firewall.backend == "nftables") ''
    ip saddr { ${lib.concatStringsSep ", " acmeValidatorIps} } tcp dport 80 accept
  '';
  networking.firewall.extraCommands = lib.mkIf (config.networking.firewall.backend == "iptables") (
    lib.concatMapStrings (ip: ''
      iptables -A nixos-fw -s ${ip} -p tcp --dport 80 -j nixos-fw-accept
    '') acmeValidatorIps
  );

  assertions = [
    {
      assertion =
        !config.services.caddy.enable || !(config.systemd.services.caddy.serviceConfig ? SystemCallFilter);
      message = "caddy.service takes no SystemCallFilter (mkHardened included): it crashes with SIGSYS on fchownat; the upstream unit is already hardened.";
    }
  ];

  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowTcpForwarding = false;
      AllowAgentForwarding = false;
    };
    startWhenNeeded = false;
    hostKeys = [
      {
        type = "rsa";
        bits = 4096;
        path = "/etc/ssh/ssh_host_rsa_key";
      }
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
    ];
  };

  users.users.minz1 = {
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = sshKeys.minz1;
  };

  nix.settings.trusted-users = [ "minz1" ];

  # Fleet-wide GC: weekly time-based sweep; min-free/max-free below is the actual burst backstop.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };
  nix.settings.min-free = 1024 * 1024 * 1024; # 1 GiB — GC kicks in below this
  nix.settings.max-free = 3 * 1024 * 1024 * 1024; # free up to this, then stop
  nix.optimise.automatic = true;

  # No-op on hosts without systemd-boot (e.g. the minz-media-0 LXC container).
  boot.loader.systemd-boot.configurationLimit = lib.mkDefault 10;
  security.sudo.wheelNeedsPassword = false;
  users.mutableUsers = false;
  zramSwap.enable = true;
  programs.neovim.enable = true;
}
