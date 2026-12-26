{
  identities,
  lib,
  pkgs,
}:
pkgs.runCommand "broker-lab-age-keys"
  {
    nativeBuildInputs = [
      pkgs.age
      pkgs.python3
    ];
  }
  ''
    mkdir $out
    python3 -I ${./age-keys.py} ${lib.escapeShellArg identities.seed} $out ${toString (lib.attrNames identities.secret_recipients)}
    ${lib.concatStrings (
      lib.mapAttrsToList (name: recipient: ''
        [ "$(age-keygen -y $out/${name}.txt)" = ${recipient} ]
      '') identities.secret_recipients
    )}
  ''
