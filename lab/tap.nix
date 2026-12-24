{
  config,
  lib,
  pkgs,
  ...
}:
let
  each = f: lib.concatMapStringsSep "\n  " f config.lab.tapPorts;
  count =
    verdict: port: "tcp dport ${toString port} ct state new counter name ${verdict}_${toString port}";
  chain =
    verdict: priority:
    "chain ${verdict} { type filter hook input priority filter ${priority}; policy accept;\n    ${
      lib.concatMapStringsSep "\n    " (count verdict) config.lab.tapPorts
    }\n  }";
  tapRules = pkgs.writeText "lab-tap.nft" ''
    table inet lab_tap
    delete table inet lab_tap
    table inet lab_tap {
      ${each (port: "counter arrived_${toString port} { }")}
      ${each (port: "counter passed_${toString port} { }")}
      ${chain "arrived" "- 1"}
      ${chain "passed" "+ 1"}
    }
  '';
in
{
  options.lab.tapPorts = lib.mkOption {
    type = lib.types.listOf lib.types.port;
    default = [
      22
      80
      443
      3101
      3443
      8443
      9091
      9100
      9443
      9444
    ];
    description = "TCP ports whose new connections are counted before and after the host's own firewall.";
  };

  config.systemd.services.lab-tap = {
    description = "Count connections before and after the host's firewall";
    after = [ "nftables.service" ];
    wantedBy = [ "multi-user.target" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${lib.getExe pkgs.nftables} -f ${tapRules}";
    };
  };
}
