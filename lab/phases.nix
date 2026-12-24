{ lib }:
let
  switches = { };
in
phase: host: {
  imports = lib.concatLists (
    lib.mapAttrsToList (
      opened: hosts: lib.optional (lib.toInt opened <= phase && hosts ? ${host}) hosts.${host}
    ) switches
  );
}
