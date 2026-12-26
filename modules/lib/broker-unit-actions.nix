{ lib }:
let
  actions = import ../../common/broker-unit-actions.nix;
  guardUnits = [
    "alloy"
    "audit-rules-nixos"
    "auditd"
    "dbus"
    "dbus-broker"
    "deploy-txn"
    "firewall"
    "nftables"
    "sshd"
    "systemd-journald"
    "systemd-logind"
  ];
  baseName = unit: lib.head (lib.splitString "@" (lib.removeSuffix ".service" unit));
in
{
  inherit actions;

  guardsHost =
    unit:
    lib.elem (baseName unit) guardUnits
    || lib.hasPrefix "broker-" unit
    || lib.hasPrefix "deploy-txn-" unit;

  onTargets = targets: lib.filter (a: lib.elem a.host targets) actions;

  onHost =
    host:
    lib.concatMap (
      a:
      map (verb: {
        inherit (a) unit;
        verb = "unit-${verb}";
      }) a.verbs
    ) (lib.filter (a: a.host == host) actions);
}
