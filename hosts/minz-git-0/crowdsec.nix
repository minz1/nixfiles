{
  config,
  lib,
  pkgs,
  topology,
  ...
}:

let
  lapi = topology.services.crowdsec-lapi;
  lapiIp = topology.nodes.${lapi.host}.networks.edge.ip;
  publicIpOf = endpoint: lib.head (lib.splitString ":" endpoint);
  configDir = config.services.crowdsec.settings.config.config_paths.config_dir;

  hubSrc = pkgs.fetchFromGitHub {
    owner = "crowdsecurity";
    repo = "hub";
    rev = "1509fb1f457e605cf67b222023f52352b23f6216";
    hash = "sha256-scoq/FT2DUI/4Ln5Tv8ydz2mPbCt/f8PuO0HuB7U4Gk=";
  };
  hubItems = {
    "parsers/s00-raw" = [ "syslog-logs" ];
    "parsers/s01-parse" = [
      "sshd-logs"
      "sshd-success-logs"
    ];
    "parsers/s02-enrich" = [
      "dateparse-enrich"
      "public-dns-allowlist"
    ];
    scenarios = [
      "ssh-bf"
      "ssh-slow-bf"
      "ssh-time-based-bf"
      "ssh-cve-2024-6387"
      "ssh-refused-conn"
      "ssh-generic-test"
    ];
    contexts = [ "bf_base" ];
  };
  hubFiles = lib.concatLists (lib.mapAttrsToList (dir: map (name: "${dir}/${name}.yaml")) hubItems);
  hub = pkgs.runCommand "crowdsec-hub-sshd" { } ''
    ${lib.concatMapStrings (file: ''
      install -Dm444 ${hubSrc}/${dirOf file}/crowdsecurity/${baseNameOf file} $out/${file}
    '') hubFiles}
    echo '{}' > $out/index.json
  '';
in
{
  sops.secrets.crowdsec_git_agent_password.sopsFile = ../../secrets/shared/crowdsec-git-agent.yaml;
  sops.templates.crowdsec-lapi-creds = {
    owner = "crowdsec";
    restartUnits = [ "crowdsec.service" ];
    content = ''
      url: http://${lapiIp}:${toString lapi.port}
      login: ${config.networking.hostName}
      password: ${config.sops.placeholder.crowdsec_git_agent_password}
    '';
  };

  services.crowdsec = {
    enable = true;
    settings.config = {
      config_paths.index_path = "${hub}/index.json";
      api.server.enable = false;
      api.client.credentials_path = config.sops.templates.crowdsec-lapi-creds.path;
    };
    settings.acquisitions = [
      {
        source = "journalctl";
        journalctl_filter = [ "_SYSTEMD_UNIT=sshd.service" ];
        labels.type = "syslog";
      }
    ];
    settings.parsers.s02Enrich = [
      {
        name = "homelab/own-hosts";
        description = "Never alert on the fleet's own addresses";
        whitelist = {
          reason = "fleet host";
          ip = [
            (publicIpOf topology.nodes.minz-vultr-nix-1.networks.edge.endpoint)
            (publicIpOf topology.nodes.minz-vultr-nix-0.networks.mgmt.endpoint)
          ];
          cidr = [
            "10.0.0.0/8"
            "192.168.0.0/16"
            "172.16.0.0/12"
            "127.0.0.0/8"
          ];
        };
      }
      {
        name = "homelab/git-ssh-clients";
        description = "Ignore connections that close before naming a user, such as the uptime probe";
        filter = "evt.Meta.service == 'ssh' && evt.Meta.log_type == 'ssh_failed-auth'";
        whitelist = {
          reason = "banner probe";
          expression = [
            "evt.Parsed.message matches '^Connection closed by [0-9a-fA-F.:]+ port [0-9]+ \\\\[preauth\\\\]$'"
          ];
        };
      }
    ];
  };

  systemd.tmpfiles.settings."10-crowdsec" = lib.listToAttrs (
    map (file: {
      name = "${configDir}/${file}";
      value."L+".argument = "${hub}/${file}";
    }) hubFiles
  );

  systemd.services.crowdsec.reloadTriggers = [ hub ];
  systemd.services.crowdsec-setup.serviceConfig.ExecStart = lib.mkForce (
    lib.getExe' pkgs.coreutils "true"
  );
  systemd.services.crowdsec-data-dirs = {
    requiredBy = [ "crowdsec-setup.service" ];
    before = [ "crowdsec-setup.service" ];
    unitConfig.RequiresMountsFor = [ "/var/lib/crowdsec" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${config.systemd.package}/bin/systemd-tmpfiles --create --prefix=/var/lib/crowdsec";
    };
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/crowdsec";
      user = "crowdsec";
      group = "crowdsec";
      mode = "0750";
    }
  ];
}
