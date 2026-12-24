{
  config,
  lib,
  pkgs,
  topology,
  ...
}:

let
  inherit (topology.contracts) publicHosts;
  inherit (topology.contracts.oidc.opkssh) clientId;
  issuer = "https://${publicHosts.auth}/application/o/${clientId}/";
  opksshSrc = "${config.services.opkssh.package}/bin/opkssh";
  opksshDir = "/run/opkssh";
  opksshBin = "${opksshDir}/opkssh";
  opksshStamp = "${opksshDir}/.source";
in
{
  options.homelab.opkssh.enable = lib.mkEnableOption "SSH login as minz1 with an Authentik token" // {
    default = true;
  };

  config = lib.mkIf config.homelab.opkssh.enable {
    services.opkssh = {
      enable = true;
      providers.authentik = {
        inherit issuer clientId;
        lifetime = "12h";
      };
      authorizations = [
        {
          user = "minz1";
          principal = "emerytang@gmail.com";
          inherit issuer;
        }
      ];
    };

    services.openssh.authorizedKeysCommand = lib.mkForce "${opksshBin} verify %u %k %t";

    system.activationScripts.opkssh-bin = {
      text = ''
        ${lib.getExe' pkgs.coreutils "install"} -d -m 0755 -o root -g root ${opksshDir}
        if [ ! -x ${opksshBin} ] || [ "$(${lib.getExe' pkgs.coreutils "cat"} ${opksshStamp} 2>/dev/null || true)" != "${opksshSrc}" ]; then
          tmp="$(${lib.getExe' pkgs.coreutils "mktemp"} ${opksshDir}/.opkssh.XXXXXX)"
          ${lib.getExe' pkgs.coreutils "cp"} ${opksshSrc} "$tmp"
          ${lib.getExe' pkgs.coreutils "chown"} root:root "$tmp"
          ${lib.getExe' pkgs.coreutils "chmod"} 0555 "$tmp"
          ${lib.getExe' pkgs.coreutils "mv"} -f "$tmp" ${opksshBin}
          printf '%s' "${opksshSrc}" > ${opksshStamp}
          ${lib.getExe' pkgs.coreutils "chmod"} 0644 ${opksshStamp}
        fi
      '';
    };

    security.audit.rules = lib.mkIf (!config.boot.isContainer) (
      lib.mkBefore [
        "-a exit,never -F arch=b64 -F uid=${config.services.opkssh.user} -F exe=${opksshBin} -S execve"
      ]
    );

    systemd.services.audit-rules-nixos.restartTriggers = lib.mkIf (!config.boot.isContainer) [
      opksshSrc
    ];

    environment.etc."opk/providers".user = lib.mkForce "root";
    environment.etc."opk/auth_id".user = lib.mkForce "root";
  };
}
