{
  config,
  lib,
  pkgs,
  topology,
  mkHardened,
  node,
  ...
}:

let
  lp = topology.contracts.localPorts.minz-media-0;
  hosts = topology.contracts.publicHosts;
  oidc = topology.contracts.oidc;
  issuer = app: "https://${hosts.auth}/application/o/${app}/";
  absBasePath = "/audiobookshelf";
  readyDir = "/run/books-ready";
  fingerprintDir = "/var/lib/books-bootstrap";
  secret = name: config.sops.secrets.${name}.path;

  booksReady = pkgs.writeShellApplication {
    name = "books-volume-ready";
    runtimeInputs = [
      pkgs.util-linux
      pkgs.coreutils
    ];
    text = ''
      root="''${1:-/data/books}"
      mountpoint -q "$root"
      install -d -o oci -g media -m 2775 "$root" "$root/ebooks" "$root/audiobooks"
    '';
  };

  mkBootstrap =
    name:
    pkgs.writeShellApplication {
      name = "${name}-bootstrap";
      runtimeInputs = with pkgs; [
        coreutils
        curl
        jq
        gawk
        systemd
      ];
      text = builtins.readFile ../../scripts/${name}-bootstrap.sh;
    };

  invalidate = app: "+${pkgs.coreutils}/bin/rm -f ${readyDir}/${app}";

  bootstrapService = app: unit: env: {
    description = "Reconcile ${app} settings and open public access";
    after = [ unit ];
    partOf = [ unit ];
    wantedBy = [ unit ];
    environment = env // {
      READY_DIR = readyDir;
      FINGERPRINT_DIR = fingerprintDir;
    };
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Type = "simple";
      RemainAfterExit = true;
      ExecStart = pkgs.writeShellScript "${app}-bootstrap-retry" ''
        until ${mkBootstrap app}/bin/${app}-bootstrap; do
          echo "${app}-bootstrap: retrying in 30s"
          sleep 30
        done
      '';
      Restart = "on-failure";
      RestartSec = "30s";
      StateDirectory = "books-bootstrap";
      StateDirectoryMode = "0700";
      UMask = "0077";
    };
  };

  binderyImage = "ghcr.io/vavallee/bindery:v1.57.0@sha256:6f07142bec247e27bcbfb764e3f10068f13ba80a879791e3119550e062fd247a";

  reconcileMode = "enforce";
  ownerReview = { };

  reconcileStateDir = "/var/lib/bindery-reconcile";
  absVerifyStateDir = "/var/lib/bindery-abs-verify";

  pyPackage =
    name: file:
    pkgs.writers.writePython3Bin name { flakeIgnore = [ "E501" ]; } (
      builtins.readFile ../../scripts/${file}
    );
  binderyAbsVerify = pyPackage "bindery-abs-verify" "bindery_abs_verify.py";
  binderyReconcile = pyPackage "bindery-reconcile" "bindery_reconcile.py";

  userTemplate = owner: placeholder: {
    inherit owner;
    group = owner;
    mode = "0400";
    content = config.sops.placeholder.${placeholder};
  };
in
{
  users.users.bindery-abs-verify = {
    isSystemUser = true;
    group = "bindery-abs-verify";
  };
  users.groups.bindery-abs-verify = { };
  users.users.bindery-reconcile = {
    isSystemUser = true;
    group = "bindery-reconcile";
    extraGroups = [ "bindery-abs-verify" ];
  };
  users.groups.bindery-reconcile = { };

  users.users.oci.extraGroups = [ "media" ];
  users.users.audiobookshelf.extraGroups = [ "media" ];

  systemd.tmpfiles.rules = [
    "d /data/downloads/bindery 2770 decypharr media 14d"
    "d ${readyDir} 0755 root root -"
    "d /var/lib/bindery 0700 oci oci -"
    "d ${reconcileStateDir} 0700 bindery-reconcile bindery-reconcile -"
    "d ${absVerifyStateDir} 0750 bindery-abs-verify bindery-abs-verify -"
  ];

  systemd.services.books-volume-ready = {
    description = "Check the books volume is mounted and prepare its folders";
    wantedBy = [ "multi-user.target" ];
    unitConfig.RequiresMountsFor = [ "/data/books" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${booksReady}/bin/books-volume-ready /data/books";
    };
  };

  sops.secrets = {
    audiobookshelf_oidc_client_secret = {
      sopsFile = ../../secrets/shared/audiobookshelf.yaml;
      restartUnits = [ "audiobookshelf-bootstrap.service" ];
    };
    audiobookshelf_root_password = {
      sopsFile = ../../secrets/shared/audiobookshelf.yaml;
      restartUnits = [ "audiobookshelf-bootstrap.service" ];
    };
    bindery_api_key = {
      sopsFile = ../../secrets/shared/bindery.yaml;
      restartUnits = [ "bindery.service" ];
    };
    bindery_oidc_client_secret = {
      sopsFile = ../../secrets/shared/bindery.yaml;
      restartUnits = [ "bindery-bootstrap.service" ];
    };
    bindery_ntfy_password = {
      sopsFile = ../../secrets/shared/bindery.yaml;
      restartUnits = [ "bindery-bootstrap.service" ];
    };
    decypharr_api_token.restartUnits = [ "bindery-bootstrap.service" ];
    prowlarr_api_key.restartUnits = [ "bindery-bootstrap.service" ];
  };

  sops.templates = {
    bindery-env = {
      restartUnits = [ "bindery.service" ];
      content = "BINDERY_API_KEY=${config.sops.placeholder.bindery_api_key}";
      owner = "oci";
    };
    bindery-reconcile-api-key = userTemplate "bindery-reconcile" "bindery_api_key";
    bindery-reconcile-ntfy = userTemplate "bindery-reconcile" "bindery_ntfy_password";
    bindery-reconcile-decypharr = userTemplate "bindery-reconcile" "decypharr_api_token";
    bindery-abs-verify-password = userTemplate "bindery-abs-verify" "audiobookshelf_root_password";
  };

  services.audiobookshelf = {
    enable = true;
    package = pkgs.audiobookshelf.override { routerBasePath = absBasePath; };
    host = "127.0.0.1";
    port = lp.audiobookshelf.port;
  };

  systemd.services.audiobookshelf = {
    environment.NODE_EXTRA_CA_CERTS = "/etc/ssl/certs/ca-bundle.crt";
    restartTriggers = [ config.environment.etc."ssl/certs/ca-bundle.crt".source ];
    requires = [ "books-volume-ready.service" ];
    after = [ "books-volume-ready.service" ];
    serviceConfig =
      mkHardened {
        privateUsers = false;
        extraSystemCallFilter = [ "@chown" ];
      }
      // {
        ExecStartPre = [ (invalidate "audiobookshelf") ];
        ExecStopPost = [ (invalidate "audiobookshelf") ];
        ReadOnlyPaths = [ "/data/books" ];
      };
  };

  systemd.services.audiobookshelf-bootstrap =
    bootstrapService "audiobookshelf" "audiobookshelf.service"
      {
        ABS_URL = "http://127.0.0.1:${toString lp.audiobookshelf.port}";
        OIDC_DISCOVERY_URL = "${issuer "audiobookshelf"}.well-known/openid-configuration";
        OIDC_CLIENT_ID = oidc.audiobookshelf.clientId;
        OIDC_SECRET_FILE = secret "audiobookshelf_oidc_client_secret";
        ROOT_PASSWORD_FILE = secret "audiobookshelf_root_password";
        LIBRARY_EBOOKS = "/data/books/ebooks";
        LIBRARY_AUDIOBOOKS = "/data/books/audiobooks";
        REDIRECT_SUBFOLDER = absBasePath;
      };

  virtualisation.containers.containersConf.settings.engine.runtime = "crun";

  virtualisation.quadlet.containers.bindery = {
    rootlessConfig.uid = 902;
    unitConfig = {
      Requires = [ "books-volume-ready.service" ];
      After = [ "books-volume-ready.service" ];
    };
    serviceConfig = {
      ExecStartPre = [
        (invalidate "bindery")
        "${pkgs.writeShellScript "bindery-reset-api-key" ''
          db=/var/lib/bindery/bindery.db
          if [ -f "$db" ]; then
            ${lib.getExe pkgs.sqlite} "$db" "DELETE FROM settings WHERE key = 'auth.api_key';"
          fi
        ''}"
      ];
      ExecStopPost = [ (invalidate "bindery") ];
    };
    containerConfig = {
      image = binderyImage;
      publishPorts = [ "127.0.0.1:${toString lp.bindery.port}:8787" ];
      userns = "keep-id:uid=65532,gid=65532";
      addGroups = [ "keep-groups" ];
      networks = [ "pasta:-T,${toString lp.prowlarr.port},-T,${toString lp.decypharr.port}" ];
      volumes = [
        "/var/lib/bindery:/config"
        "/data/books:/data/books"
        "/data/downloads/bindery:/data/downloads/bindery"
        "${config.environment.etc."ssl/certs/ca-bundle.crt".source}:/etc/ssl/certs/ca-certificates.crt:ro"
      ];
      environments = {
        BINDERY_OIDC_DEFAULT_ROLE = "requester";
        BINDERY_OIDC_ADMIN_GROUP = "arr-admins";
        BINDERY_OIDC_GROUP_CLAIM = "groups";
        BINDERY_LOCAL_AUTH_ENABLED = "false";
        BINDERY_DIR_MODE = "755";
        BINDERY_TELEMETRY_DISABLED = "true";
        BINDERY_DOWNLOAD_ALLOW_LOOPBACK = "1";
        BINDERY_DOWNLOAD_DIR = "/data/downloads/bindery";
        BINDERY_LIBRARY_DIR = "/data/books/ebooks";
        BINDERY_AUDIOBOOK_DIR = "/data/books/audiobooks";
        BINDERY_OIDC_REDIRECT_BASE_URL = "https://${hosts.bindery}";
        BINDERY_ALLOWED_HOSTS = hosts.bindery;
        BINDERY_TRUSTED_PROXY = node.networks.incus_bridge.ip;
      };
      environmentFiles = [ config.sops.templates.bindery-env.path ];
    };
  };

  systemd.services.bindery-bootstrap = bootstrapService "bindery" "bindery.service" {
    BINDERY_URL = "http://127.0.0.1:${toString lp.bindery.port}";
    API_KEY_FILE = secret "bindery_api_key";
    OIDC_ISSUER = issuer "bindery";
    OIDC_CLIENT_ID = oidc.bindery.clientId;
    OIDC_SECRET_FILE = secret "bindery_oidc_client_secret";
    PROWLARR_URL = "http://127.0.0.1:${toString lp.prowlarr.port}${lp.prowlarr.urlBase}";
    PROWLARR_KEY_FILE = secret "prowlarr_api_key";
    DECYPHARR_HOST = "127.0.0.1";
    DECYPHARR_PORT = toString lp.decypharr.port;
    DECYPHARR_TOKEN_FILE = secret "decypharr_api_token";
    NTFY_URL = "https://${hosts.ntfy}";
    NTFY_TOPIC = "books-requests";
    NTFY_USER = "bindery";
    NTFY_PASSWORD_FILE = secret "bindery_ntfy_password";
  };

  systemd.services.bindery-abs-verify = {
    description = "Check Audiobookshelf has indexed every book on disk";
    after = [ "audiobookshelf.service" ];
    restartIfChanged = false;
    unitConfig.RequiresMountsFor = "/data/books";
    environment = {
      MODE = reconcileMode;
      ABS_URL = "http://127.0.0.1:${toString lp.audiobookshelf.port}";
      PASSWORD_FILE = config.sops.templates.bindery-abs-verify-password.path;
      READY_FILE = "${readyDir}/audiobookshelf";
      STATE_DIR = absVerifyStateDir;
      BOOKS_ROOT = "/data/books";
    };
    serviceConfig = mkHardened { umask = "0027"; } // {
      Type = "oneshot";
      User = "bindery-abs-verify";
      Group = "bindery-abs-verify";
      ExecStart = "${binderyAbsVerify}/bin/bindery-abs-verify";
      ProtectSystem = "strict";
      ReadWritePaths = [ absVerifyStateDir ];
      ReadOnlyPaths = [ "/data/books" ];
      TimeoutStartSec = "10min";
      TimeoutStopSec = "2min";
    };
  };

  systemd.services.bindery-reconcile = {
    description = "Drive approved Bindery book requests to a verified import";
    wants = [ "bindery-abs-verify.service" ];
    after = [
      "bindery-abs-verify.service"
      "bindery.service"
    ];
    restartIfChanged = false;
    environment = {
      MODE = reconcileMode;
      BINDERY_URL = "http://127.0.0.1:${toString lp.bindery.port}";
      API_KEY_FILE = config.sops.templates.bindery-reconcile-api-key.path;
      DECYPHARR_URL = "http://127.0.0.1:${toString lp.decypharr.port}";
      DECYPHARR_TOKEN_FILE = config.sops.templates.bindery-reconcile-decypharr.path;
      NTFY_URL = "https://${hosts.ntfy}";
      NTFY_TOPIC = "books-requests";
      NTFY_USER = "bindery";
      NTFY_PASSWORD_FILE = config.sops.templates.bindery-reconcile-ntfy.path;
      READY_FILE = "${readyDir}/bindery";
      STATE_DIR = reconcileStateDir;
      VERIFY_DIR = absVerifyStateDir;
      BOOKS_ROOT = "/data/books";
      OWNER_REVIEW = builtins.toJSON ownerReview;
    };
    serviceConfig =
      mkHardened {
        umask = "0077";
        privateUsers = false;
      }
      // {
        Type = "oneshot";
        User = "bindery-reconcile";
        Group = "bindery-reconcile";
        ExecStart = "${binderyReconcile}/bin/bindery-reconcile";
        ProtectSystem = "strict";
        ReadWritePaths = [ reconcileStateDir ];
        ReadOnlyPaths = [
          "/data/books"
          absVerifyStateDir
        ];
        TimeoutStartSec = "20min";
        TimeoutStopSec = "3min";
      };
  };

  systemd.timers.bindery-reconcile = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/30";
      Persistent = true;
    };
  };

  homelab.backups.targets.books = {
    paths = [ "/data/books" ];
    prepareCommand = "${pkgs.util-linux}/bin/mountpoint -q /data/books";
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00 America/New_York";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };
}
