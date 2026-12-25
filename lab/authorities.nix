{ lib }:
let
  directories = [
    "broker/"
    "pki/"
    "ssh/"
    "ssl/"
    "step-ca/"
  ];
  endings = [
    ".cer"
    ".crt"
    ".pem"
    ".pub"
  ];
  holdsKeys =
    name: source:
    lib.any (d: lib.hasPrefix d name) directories
    || lib.any (e: lib.hasSuffix e name || lib.hasSuffix e source) endings;
  given = lib.filter (f: f != null);

  filesOf =
    host:
    let
      c = host.config;
      trusted = c.services.openssh.settings.TrustedUserCAKeys or null;
      sources = lib.mapAttrs' (_: e: lib.nameValuePair e.target "${e.source}") (
        lib.filterAttrs (_: e: e.enable) c.environment.etc
      );
      behind =
        path: if lib.hasPrefix "/etc/" path then sources.${lib.removePrefix "/etc/" path} or path else path;
    in
    map (f: "${f}") (
      c.security.pki.certificateFiles
      ++ lib.concatMap (u: u.openssh.authorizedKeys.keyFiles) (lib.attrValues c.users.users)
      ++ given (map (k: k.publicKeyFile) (lib.attrValues c.programs.ssh.knownHosts))
      ++ given [
        (c.homelab.brokerTarget.caPublicKey or null)
        (c.homelab.broker.api.clientCaFile or null)
      ]
      ++ lib.optional (trusted != null && trusted != "none") (behind "${trusted}")
      ++ lib.optional (c.homelab.brokerTarget.enable or false) (behind brokerCa)
    )
    ++ lib.attrValues (lib.filterAttrs holdsKeys sources);

  sshAuthorities = import ../modules/lib/ssh-authorities.nix { inherit lib; };
  brokerCa = "/etc/ssh/broker_ca/user_ca.pub";

  inStore =
    path:
    let
      store = "${builtins.storeDir}/";
      entry = lib.head (lib.splitString "/" (lib.removePrefix store path));
    in
    lib.hasPrefix store path
    && entry != ""
    && entry != "."
    && !lib.hasInfix "/../" path
    && !lib.hasSuffix "/.." path;
in
{
  inherit filesOf inStore;

  files = hosts: lib.filter inStore (lib.unique (lib.concatMap filesOf (lib.attrValues hosts)));

  unreadable =
    hosts:
    lib.concatLists (
      lib.mapAttrsToList (
        name: host:
        map (f: "${name}: the key file ${f} isn't in the Nix store, so no check can read it") (
          lib.filter (f: !inStore f) (filesOf host)
        )
      ) hosts
    );

  hiddenTrust =
    hosts:
    let
      brokerBlock = ''
        Match User broker-deploy,broker-ops
          TrustedUserCAKeys ${brokerCa}
          AuthorizedPrincipalsFile /etc/ssh/broker_principals/%u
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
        Match all
      '';
    in
    lib.concatLists (
      lib.mapAttrsToList (
        name: host:
        let
          inherit (host.config.services.openssh) extraConfig settings;
          targeted = host.config.homelab.brokerTarget.enable or false;
          around = lib.splitString "\n${brokerBlock}" "\n${extraConfig}\n";
          others = if targeted && lib.length around == 2 then lib.concatLines around else extraConfig;
        in
        map (k: "${name}: services.openssh.extraConfig names ${k}, only the broker's Match block may") (
          sshAuthorities.named others
        )
        ++ lib.optional (sshAuthorities.heredocUnsafe extraConfig) "${name}: services.openssh.extraConfig contains shell heredoc syntax"
        ++ lib.optional (
          targeted && sshAuthorities.hasMatch others
        ) "${name}: services.openssh.extraConfig has a Match block outside the broker's Match block"
        ++ map (
          k:
          "${name}: services.openssh.settings holds ${builtins.toJSON k}, which could give sshd another authority"
        ) (sshAuthorities.inSettings settings)
      ) hosts
    );

  collect = ''
    collect() {
      local into=$1 index=0 file
      shift
      mkdir -p "$into"
      for file in "$@"; do
        cp -rL --no-preserve=mode "$file" "$into/$index-$(basename "$file")"
        index=$((index + 1))
      done
      [ "$(find "$into" -mindepth 1 -maxdepth 1 | wc -l)" -eq "$#" ]
    }
  '';
}
