{
  config,
  lib,
  pkgs,
  node,
  topology,
  ...
}:

let
  bridgeIp = node.networks.incus_bridge.ip;
  lanIp = node.networks.home_lan.ip;
  unifiUiPort = topology.services.unifi.port;
  unifiBackendPort = 11443;
  unifiUid = 902;
  unifiUser = "unifi-oci";
  stateDir = "/persist/unifi-os";
  unifiOsPkg = pkgs.unifi-os-server;

  fakeNtpService = pkgs.writeText "unifi-os-server-fake-ntp.service" ''
    [Unit]
    Description=Fake NTP service for UniFi OS Server timedatectl checks

    [Service]
    Type=oneshot
    ExecStart=/bin/true
    RemainAfterExit=yes

    [Install]
    WantedBy=multi-user.target
  '';

  fakeNtpList = pkgs.writeText "unifi-os-server-fake-ntp.list" ''
    unifi-os-server-fake-ntp.service
  '';

  ucorePreStartFix = pkgs.writeText "unifi-core-prestart-fix.conf" ''
    [Unit]
    Wants=unifi-os-server-fake-ntp.service
    After=unifi-os-server-fake-ntp.service

    [Service]
    ExecStartPre=-/bin/mkdir -p /data/unifi-core/config/http
  '';

  nginxPreStartFix = pkgs.writeText "nginx-prestart-fix.conf" ''
    [Service]
    ExecStartPre=-/bin/mkdir -p /var/log/nginx
  '';

  mongoPreStartFix = pkgs.writeText "mongodb-prestart-fix.conf" ''
    [Service]
    ExecStartPre=+/bin/bash -c "mkdir -p /var/log/mongodb && chown mongodb:mongodb /var/log/mongodb /var/lib/mongodb"
  '';

  prepareState = pkgs.writeShellScript "unifi-os-prepare-state" ''
    set -euo pipefail
    [ -d ${stateDir} ] || ${pkgs.coreutils}/bin/install -d -o ${unifiUser} -g ${unifiUser} -m 0750 ${stateDir}
    for sub in persistent log data srv unifi mongodb rabbitmq-ssl; do
      d="${stateDir}/$sub"
      [ -d "$d" ] || ${pkgs.coreutils}/bin/install -d -o ${unifiUser} -g ${unifiUser} -m 0755 "$d"
    done

    uuid_file="${stateDir}/data/uos_uuid"
    if ! ${pkgs.gnugrep}/bin/grep -qP '^[0-9a-f]{8}-[0-9a-f]{4}-5' "$uuid_file" 2>/dev/null; then
      ${pkgs.util-linux}/bin/uuidgen -s -n @dns -N "$(${pkgs.coreutils}/bin/cat /etc/machine-id)" > "$uuid_file"
      ${pkgs.coreutils}/bin/chown ${unifiUser}:${unifiUser} "$uuid_file"
      ${pkgs.coreutils}/bin/chmod 0644 "$uuid_file"
    fi

    props="${stateDir}/unifi/system.properties"
    if [ -s "$props" ]; then
      if ${pkgs.gnugrep}/bin/grep -q '^system_ip=' "$props"; then
        updated="$(${pkgs.gnused}/bin/sed "s|^system_ip=.*|system_ip=${lanIp}|" "$props")"
        printf '%s\n' "$updated" > "$props"
      else
        printf '\nsystem_ip=%s\n' "${lanIp}" >> "$props"
      fi
    else
      printf 'system_ip=%s\n' "${lanIp}" > "$props"
      ${pkgs.coreutils}/bin/chown ${unifiUser}:${unifiUser} "$props"
      ${pkgs.coreutils}/bin/chmod 0644 "$props"
    fi
  '';
in
{
  imports = [
    ../../modules/nixos/rootless-podman.nix
  ];

  system.stateVersion = "25.11";

  nixpkgs.config.allowUnfreePredicate =
    pkg:
    builtins.elem (lib.getName pkg) [
      "unifi-os-server"
    ];

  systemd.network.networks."10-enp".matchConfig.Name = lib.mkForce "enp5s0";
  systemd.network.networks."20-lan" = {
    matchConfig.Name = "enp6s0";
    address = [ "${lanIp}/24" ];
    networkConfig = {
      IPv6AcceptRA = false;
      LinkLocalAddressing = "no";
    };
    linkConfig.RequiredForOnline = "no";
  };

  services.openssh.openFirewall = false;
  services.openssh.listenAddresses = lib.mkForce [
    {
      addr = bridgeIp;
      port = 22;
    }
  ];

  services.rootless-podman = {
    enable = true;
    user = unifiUser;
    uid = unifiUid;
  };

  virtualisation.quadlet = {
    images.unifi-os-server = {
      rootlessConfig.uid = unifiUid;
      imageConfig = {
        image = "oci-archive:${unifiOsPkg}/image.tar";
        tag = "docker.io/library/uosserver:${unifiOsPkg.passthru.imageTag}";
      };
    };

    containers.unifi-os-server = {
      rootlessConfig.uid = unifiUid;
      containerConfig = {
        image = config.virtualisation.quadlet.images.unifi-os-server.ref;
        networks = [ "pasta:--ns-ifname,eth0,--ns-mac-addr,02:55:6e:69:66:69" ];
        pidsLimit = 8192;
        addHosts = [ "host.docker.internal:host-gateway" ];
        stopSignal = "SIGRTMIN+3";
        stopTimeout = 60;
        podmanArgs = [ "--systemd=always" ];
        tmpfses = [ "/var/opt/unifi/tmp:size=64m" ];
        publishPorts = [
          "127.0.0.1:${toString unifiBackendPort}:443"
          "8080:8080"
          "8443:8443"
          "6789:6789"
          "5671:5671"
          "3478:3478/udp"
          "10001:10001/udp"
        ];
        environments = {
          APP_MODEL = "UOSSERVER";
          APP_VERSION = unifiOsPkg.version;
          PRODUCT_NAME = "uosserver";
          UOS_SERVER_VERSION = unifiOsPkg.version;
          UOS_SYSTEM_IP = lanIp;
          FIRMWARE_PLATFORM = "linux-x64";
        };
        volumes = [
          "${stateDir}/persistent:/persistent"
          "${stateDir}/log:/var/log"
          "${stateDir}/data:/data"
          "${stateDir}/srv:/srv"
          "${stateDir}/unifi:/var/lib/unifi"
          "${stateDir}/mongodb:/var/lib/mongodb"
          "${stateDir}/rabbitmq-ssl:/etc/rabbitmq/ssl"
          "${fakeNtpService}:/etc/systemd/system/unifi-os-server-fake-ntp.service:ro"
          "${fakeNtpList}:/etc/systemd/ntp-units.d/unifi-os-server-fake-ntp.list:ro"
          "${ucorePreStartFix}:/etc/systemd/system/unifi-core.service.d/prestart-fix.conf:ro"
          "${nginxPreStartFix}:/etc/systemd/system/nginx.service.d/prestart-fix.conf:ro"
          "${mongoPreStartFix}:/etc/systemd/system/mongodb.service.d/prestart-fix.conf:ro"
        ];
      };
      serviceConfig = {
        Delegate = true;
        ExecStartPre = [ "+${prepareState}" ];
        RestartSec = "30s";
      };
    };
  };

  homelab.internalProxy.servers.unifi = {
    port = unifiUiPort;
    routes = [
      {
        handle = [
          {
            handler = "reverse_proxy";
            upstreams = [ { dial = "127.0.0.1:${toString unifiBackendPort}"; } ];
            headers.request.set."Host" = [ "{http.request.host}" ];
            flush_interval = -1;
            transport = {
              protocol = "http";
              tls.insecure_skip_verify = true;
            };
          }
        ];
      }
    ];
  };

  networking.firewall.interfaces.enp5s0.allowedTCPPorts = [
    22
    unifiUiPort
  ];
  networking.firewall.interfaces.enp6s0 = {
    allowedTCPPorts = [
      unifiUiPort
      8080
      8443
      6789
      5671
    ];
    allowedUDPPorts = [
      3478
      10001
    ];
  };
  homelab.drift.expectedListeners = [
    { port = 8080; }
    { port = 8443; }
    { port = 6789; }
    { port = 5671; }
    {
      protocol = "udp";
      port = 3478;
    }
    {
      protocol = "udp";
      port = 10001;
    }
  ];

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/${unifiUser}";
      user = unifiUser;
      group = unifiUser;
      mode = "0700";
    }
  ];

  homelab.backups.targets.unifi-os-data = {
    paths = [ stateDir ];
    exclude = [ "${stateDir}/log" ];
    prepareCommand = "systemctl stop unifi-os-server.service";
    cleanupCommand = "systemctl start unifi-os-server.service";
    timerConfig = {
      OnCalendar = "*-*-* 04:00:00";
      RandomizedDelaySec = "30m";
      Persistent = true;
    };
  };
}
