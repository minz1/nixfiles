{
  config,
  lib,
  mkHardened,
  pkgs,
  topology,
  ...
}:

let
  textfileDir = "/run/prometheus-node-exporter-textfile";
  inherit (topology.contracts.internalHosts) broker;

  watch = pkgs.writers.writePython3Bin "broker-cert-watch" {
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ../../scripts/broker_cert_watch.py);

  settings = pkgs.writeText "broker-cert-watch.json" (
    builtins.toJSON {
      inherit (broker) fqdn;
      ct_url = "https://api.certspotter.com/v1/issuances";
      doh_url = "https://cloudflare-dns.com/dns-query";
      issuer_unit = "acme-order-renew-${broker.fqdn}.service";
      loki_url = "http://127.0.0.1:${toString config.services.loki.configuration.server.http_listen_port}";
      ordered_keys = [
        {
          pubkey_sha256 = "621261a2900a7cc63f6d3149c260527490caf0a494cb5f5eeb96b89902e9a830";
          until = "2027-03-25T00:00:00Z";
        }
        {
          pubkey_sha256 = "a043cc49bb94632f6719acbfa8847ec17c526a488ce25b41aec151739b86496f";
          until = "2027-03-25T00:00:00Z";
        }
      ];
      records = [
        {
          name = broker.fqdn;
          type = "A";
          values = [ topology.nodes.${broker.host}.networks.incus_bridge.ip ];
        }
        {
          name = "_acme-challenge.${broker.fqdn}";
          type = "CNAME";
          values = [ "_acme-challenge.${broker.acmeDelegation.zone}" ];
        }
        {
          name = broker.acmeDelegation.zone;
          type = "NS";
          values = broker.acmeDelegation.nameservers;
        }
        {
          name = broker.acmeDelegation.zone;
          type = "DS";
          values = [ broker.acmeDelegation.ds ];
        }
        {
          name = broker.fqdn;
          type = "CAA";
          values = lib.optionals (broker.acmeAccount != null) [
            ''0 issue "letsencrypt.org;validationmethods=dns-01;accounturi=${broker.acmeAccount}"''
            ''0 issuewild ";"''
          ];
        }
      ];
      tenant = broker.host;
    }
  );
in
{
  systemd.services.broker-cert-watch = {
    description = "Compare the broker's DNS records and public certificates with what this repo expects";
    after = [
      "loki.service"
      "network-online.target"
    ];
    wants = [ "network-online.target" ];
    serviceConfig = mkHardened { } // {
      Type = "oneshot";
      ExecStart = "${lib.getExe watch} ${settings} ${textfileDir}";
      ProtectSystem = "strict";
      ReadWritePaths = [ textfileDir ];
      TimeoutStartSec = "10min";
    };
  };

  systemd.timers.broker-cert-watch = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "1h";
      AccuracySec = "1min";
    };
  };
}
