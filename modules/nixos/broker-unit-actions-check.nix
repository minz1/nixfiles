{
  hosts,
  lib,
  pkgs,
  topology,
}:
let
  unitActions = import ../lib/broker-unit-actions.nix { inherit lib; };

  stopsServices =
    config: name:
    let
      backup = lib.removePrefix "restic-backups-" name;
      prepare = config.services.restic.backups.${backup}.backupPrepareCommand or null;
    in
    lib.hasPrefix "restic-backups-" name && prepare != null && lib.hasInfix "systemctl stop" prepare;

  judge =
    action:
    let
      inherit (action) host unit verbs;
      name = lib.removeSuffix ".service" unit;
      node = topology.nodes.${host} or null;
      config = hosts.${host}.config;
      at = message: "${unit} on ${host}: ${message}";
      brokered = node != null && node.kind != "device" && !lib.elem "control-plane" (node.roles or [ ]);
    in
    if !(hosts ? ${host}) || node == null then
      [ (at "there is no such host") ]
    else if !brokered then
      [ (at "the broker may never reach this host") ]
    else
      lib.optional (builtins.match "[a-z0-9][a-z0-9@.-]*\\.service" unit == null) (
        at "not a service name"
      )
      ++ lib.optional (!(config.systemd.services ? ${name}) || !config.systemd.services.${name}.enable) (
        at "the host doesn't have this unit"
      )
      ++ lib.optional (unitActions.guardsHost unit) (at "this unit guards the host or is the broker's")
      ++ lib.optional (
        verbs == [ ]
        || !lib.allUnique verbs
        ||
          lib.subtractLists [
            "start"
            "restart"
          ] verbs != [ ]
      ) (at "a verb is missing, unknown or repeated")
      ++ lib.optional (!action.disruptive && stopsServices config name) (
        at "the backup stops a service, so it must be disruptive"
      );

  problems =
    actions:
    lib.concatMap judge actions
    ++ lib.optional (
      !lib.allUnique (map (a: "${a.unit} on ${a.host}") actions)
    ) "a unit is listed twice for one host";

  good = {
    host = "minz-unifi-0";
    unit = "drift-metrics.service";
    verbs = [ "start" ];
    disruptive = false;
  };
  planted = {
    "there is no such host" = [ (good // { host = "minz-nowhere-0"; }) ];
    "the broker may never reach this host" = [ (good // { host = "minz-pki-0"; }) ];
    "not a service name" = [ (good // { unit = "drift-metrics.timer"; }) ];
    "the host doesn't have this unit" = [ (good // { unit = "planted.service"; }) ];
    "this unit guards the host or is the broker's" = [ (good // { unit = "sshd.service"; }) ];
    "a verb is missing, unknown or repeated" = [ (good // { verbs = [ "stop" ]; }) ];
    "the backup stops a service" = [ (good // { unit = "restic-backups-unifi-os-data.service"; }) ];
    "a unit is listed twice for one host" = [
      good
      good
    ];
  };
  unnoticed = lib.attrNames (
    lib.filterAttrs (message: actions: !lib.any (lib.hasInfix message) (problems actions)) planted
  );
  found =
    problems unitActions.actions
    ++ map (message: "a planted entry went unnoticed: ${message}") unnoticed
    ++ map (message: "a good entry was refused: ${message}") (problems [ good ]);
in
pkgs.runCommand "broker-unit-actions" { } (
  if found == [ ] then "touch $out" else throw "broker-unit-actions:\n${lib.concatLines found}"
)
