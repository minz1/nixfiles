{ lib }:
let
  trust = [
    "AuthorizedPrincipalsCommand"
    "AuthorizedPrincipalsFile"
    "TrustedUserCAKeys"
  ];
  caFile = "/etc/ssh/broker_ca/user_ca.pub";
  principals = "/etc/ssh/broker_principals/%u";
  pamService = "broker-target";
  pamServices.${pamService} = {
    unixAuth = false;
    startSession = false;
    setLoginUid = true;
  };
  matchBlock = ''
    Match User broker-deploy,broker-ops
      TrustedUserCAKeys ${caFile}
      AuthorizedPrincipalsFile ${principals}
      AuthorizedPrincipalsCommand none
      AuthorizedKeysFile none
      AuthorizedKeysCommand none
      AuthenticationMethods publickey
      KbdInteractiveAuthentication no
      PubkeyAcceptedAlgorithms ssh-ed25519-cert-v01@openssh.com
      AcceptEnv none
      DisableForwarding yes
      PermitTTY no
      PermitUserRC no
      MaxSessions 1
      PAMServiceName ${pamService}
    Match all
  '';
  named =
    text:
    lib.filter (keyword: lib.hasInfix (lib.toLower keyword) (lib.toLower text)) (
      trust ++ [ "Include" ]
    );
  isTrust = key: lib.elem (lib.toLower key) (map lib.toLower trust);
  unset =
    value:
    lib.elem value [
      null
      "none"
    ];
  hasMatch =
    text:
    lib.any (line: builtins.match "[[:space:]]*match([[:space:]=].*)?" (lib.toLower line) != null) (
      lib.splitString "\n" text
    );
  splitBlock =
    extraConfig:
    let
      around = lib.splitString "\n${matchBlock}" "\n${extraConfig}\n";
    in
    {
      once = lib.length around == 2;
      others = lib.concatLines around;
    };
in
{
  inherit
    caFile
    hasMatch
    matchBlock
    named
    pamService
    pamServices
    principals
    splitBlock
    ;

  inSettings =
    settings:
    lib.filter (key: hasMatch key || (named key != [ ] && !(isTrust key && unset settings.${key}))) (
      lib.attrNames settings
    );
}
