{
  config,
  fleet,
  hostName,
  lib,
  mkHardened,
  node,
  pkgs,
  topology,
  ...
}:

let
  inherit (topology.contracts) publicHosts;
  inherit (topology.contracts.internalHosts.broker) fqdn;
  oidc = topology.contracts.oidc.broker;
  bridgeIp = node.networks.incus_bridge.ip;
  gatewayIp = topology.nodes.minz-home-nix-0.networks.incus_bridge.ip;
  uiPort = topology.services.broker-ui.port;
  nodeExporterPort = topology.hostPorts.node-exporter;

  acmeDirectories = {
    production = "https://acme-v02.api.letsencrypt.org/directory";
    staging = "https://acme-staging-v02.api.letsencrypt.org/directory";
  };
  acmeDirectory = acmeDirectories.production;

  unsetSubject = "unset";
  ownerSubject = "84da186603954dd470cb59e86bbc47c5f36df137e3492dcd847295fad958b926";

  set = lib.concatStringsSep ", ";
  mgmtIp = name: topology.nodes.${name}.networks.mgmt.ip;
  adminIps = map mgmtIp (fleet.withRole "admin-client");
  uiDeviceIps = map (n: n.networks.mgmt.ip) (
    lib.filter (n: lib.elem "broker-ui" n.allowedServices) (lib.attrValues topology.nodes)
  );
  monitorIp = topology.nodes.${topology.services.loki.host}.networks.incus_bridge.ip;
  endpoint =
    service:
    let
      s = topology.services.${service};
    in
    "${topology.nodes.${s.host}.networks.incus_bridge.ip} . tcp . ${toString s.port}";

  brokerConfig =
    pkgs.runCommand "broker.json"
      {
        nativeBuildInputs = [ pkgs.minz-broker ];
        value = builtins.toJSON {
          state_dir = "/var/lib/broker";
          ui_tls = {
            cert_file = "${config.security.acme.certs.${fqdn}.directory}/fullchain.pem";
            key_file = "${config.security.acme.certs.${fqdn}.directory}/key.pem";
            roots_file = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
            issuer_organization = "Let's Encrypt";
          };
          oidc = {
            issuer = "https://${publicHosts.auth}/application/o/${oidc.clientId}/";
            client_id = oidc.clientId;
            client_secret_file = config.sops.secrets.broker_oidc_client_secret.path;
            ca_file = "/etc/ssl/internal-ca.crt";
            subject = ownerSubject;
            group = oidc.adminGroup;
          };
          ntfy = {
            url = "https://${topology.services.services-caddy.host}.internal/";
            topic = "broker-approvals";
            username = "broker";
            password_file = config.sops.secrets.ntfy_broker_password.path;
            ca_file = "/etc/ssl/internal-ca.crt";
          };
          passkeys = import ../../common/broker-passkeys.nix;
        };
        passAsFile = [ "value" ];
      }
      ''
        cp "$valuePath" $out
        minz-broker --config $out --check-config
      '';
in
{
  system.stateVersion = "25.11";

  homelab.opkssh.enable = false;

  nix.gc = {
    dates = lib.mkForce "daily";
    options = lib.mkForce "--delete-older-than 3d";
  };

  warnings = lib.optional (
    ownerSubject == unsetSubject
  ) "${hostName}: ownerSubject is not set, so the broker refuses every sign-in";

  users.groups.broker.gid = 903;
  users.users.broker = {
    isSystemUser = true;
    uid = 903;
    group = "broker";
  };

  sops.secrets = {
    broker_oidc_client_secret = {
      owner = "broker";
      restartUnits = [ "broker.service" ];
    };
    ntfy_broker_password = {
      owner = "broker";
      restartUnits = [ "broker.service" ];
    };
    broker_acme_dns = { };
  };

  security.acme.certs.${fqdn} = {
    server = acmeDirectory;
    group = "broker";
    listenHTTP = null;
    dnsProvider = "desec";
    dnsResolver = "${gatewayIp}:53";
    dnsAuthoritativePropagationCheck = false;
    dnsRecursivePropagationCheck = true;
    credentialFiles.DESEC_TOKEN_FILE = config.sops.secrets.broker_acme_dns.path;
    environmentFile = pkgs.writeText "broker-acme-env" ''
      DESEC_TTL=900
      DESEC_PROPAGATION_TIMEOUT=1500
      LEGO_EXPERIMENTAL_NOT_FOUND_RETRY=true
    '';
    postRun = ''
      spki=$(${lib.getExe pkgs.openssl} x509 -noout -pubkey -in cert.pem | ${lib.getExe pkgs.openssl} pkey -pubin -outform DER | ${pkgs.coreutils}/bin/sha256sum)
      echo "broker-cert-issued pubkey_sha256=''${spki%% *}"
    '';
    reloadServices = [ "broker.service" ];
  };

  systemd.sockets.broker-ui = {
    description = "Approval UI of the escalation broker";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "${bridgeIp}:${toString uiPort}" ];
    socketConfig = {
      Service = "broker.service";
      FileDescriptorName = "ui";
      FreeBind = true;
    };
  };

  systemd.services.broker =
    let
      sockets = [ "broker-ui.socket" ];
      certs = [ "acme-${fqdn}.service" ];
    in
    {
      description = "Just-in-time escalation broker";
      wantedBy = [ "multi-user.target" ];
      requires = sockets;
      after = sockets ++ [ "network-online.target" ] ++ certs;
      wants = [ "network-online.target" ] ++ certs;
      restartTriggers = [ config.environment.etc."ssl/internal-ca.crt".source ];
      serviceConfig = mkHardened { privateUsers = false; } // {
        Type = "notify";
        ExecStart = "${lib.getExe pkgs.minz-broker} --config ${brokerConfig}";
        ExecReload = "${pkgs.coreutils}/bin/kill -HUP $MAINPID";
        User = "broker";
        Group = "broker";
        StateDirectory = "broker";
        StateDirectoryMode = "0700";
        ProtectSystem = "strict";
        MemoryDenyWriteExecute = true;
        MemoryMax = "512M";
        TasksMax = 128;
        Restart = "on-failure";
        RestartSec = 5;
      };
    };

  networking.extraHosts = "${bridgeIp}  ${fqdn}\n";
  homelab.health.probes.broker.url = "https://${fqdn}/healthz";

  services.openssh.openFirewall = lib.mkForce false;
  services.prometheus.exporters.node.openFirewall = lib.mkForce false;

  networking.nftables.enable = true;
  networking.firewall.extraInputRules = ''
    ip saddr { ${set adminIps} } tcp dport 22 accept
    ip saddr { ${set (adminIps ++ uiDeviceIps ++ [ monitorIp ])} } tcp dport ${toString uiPort} accept
    ip saddr ${monitorIp} tcp dport ${toString nodeExporterPort} accept
    ip saddr { ${topology.networks.incus_bridge.subnet}, ${topology.networks.edge.subnet} } tcp dport { 22, ${toString uiPort}, ${toString nodeExporterPort} } counter drop
    tcp dport { 22, ${toString uiPort}, ${toString nodeExporterPort} } counter drop
  '';

  networking.nftables.tables.broker-egress = {
    family = "inet";
    content = ''
      chain output {
        type filter hook output priority filter; policy accept;
        meta skuid ${toString config.users.users.broker.uid} jump broker
      }
      chain broker {
        ct state established,related accept
        oifname "lo" ip daddr . meta l4proto . th dport { 127.0.0.53 . udp . 53, 127.0.0.53 . tcp . 53 } accept
        ip daddr . meta l4proto . th dport { ${
          set [
            "${gatewayIp} . udp . 53"
            "${gatewayIp} . tcp . 53"
            (endpoint "authentik-oidc")
            (endpoint "services-caddy")
          ]
        } } accept
        counter reject with icmpx admin-prohibited
      }
    '';
  };

  assertions =
    let
      fw = config.networking.firewall;
      opensPorts =
        c:
        lib.any (option: c.${option} != [ ]) [
          "allowedTCPPorts"
          "allowedTCPPortRanges"
          "allowedUDPPorts"
          "allowedUDPPortRanges"
        ];
    in
    [
      {
        assertion = !lib.any opensPorts ([ fw ] ++ lib.attrValues fw.interfaces);
        message = "${hostName}: a module opens a firewall port to every source; add a source-limited rule to extraInputRules instead";
      }
      {
        assertion = fw.trustedInterfaces == [ "lo" ];
        message = "${hostName}: only lo may be a trusted firewall interface";
      }
      {
        assertion = config.networking.firewall.enable && fw.backend == "nftables";
        message = "${hostName}: the source limits need the nftables firewall";
      }
    ];

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/broker";
      user = "broker";
      group = "broker";
      mode = "0700";
    }
  ];
}
