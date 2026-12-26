{ lib, pkgs }:
{
  host,
  hostKey,
  keyFile,
}:
let
  options = {
    AddressFamily = "inet";
    BatchMode = "yes";
    ClearAllForwardings = "yes";
    ConnectTimeout = "10";
    GlobalKnownHostsFile = "/dev/null";
    IdentitiesOnly = "yes";
    IdentityAgent = "none";
    IdentityFile = keyFile;
    StrictHostKeyChecking = "yes";
    UpdateHostKeys = "no";
    UserKnownHostsFile = "${pkgs.writeText "git-known-hosts" "${host} ${hostKey}\n"}";
  };
  flags = [
    "-F"
    "none"
  ]
  ++ lib.concatLists (
    lib.mapAttrsToList (name: value: [
      "-o"
      "${name}=${value}"
    ]) options
  );
in
pkgs.runCommand "git-ssh"
  {
    nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
    inherit flags;
    __structuredAttrs = true;
  }
  ''
    args=()
    for flag in "''${flags[@]}"; do
      args+=(--add-flag "$flag")
    done
    makeWrapper ${lib.getExe' pkgs.openssh "ssh"} $out/bin/ssh "''${args[@]}"
  ''
