{
  config,
  topology,
  pkgs,
  ...
}:

{
  sops.secrets.jellyfin_admin_password = { };

  hardware.graphics.enable = true;
  hardware.graphics.extraPackages = with pkgs; [
    intel-media-driver
    intel-compute-runtime
    vpl-gpu-rt # Required for Intel Arc (DG2) QuickSync support
  ];

  # one-time setup wizard completion, so a fresh volume comes up usable without clicking through the UI
  systemd.services.jellyfin-init = {
    description = "Jellyfin one-time setup wizard";
    after = [ "jellyfin.service" ];
    requires = [ "jellyfin.service" ];
    wantedBy = [ "multi-user.target" ];

    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };

    path = [
      pkgs.curl
      pkgs.jq
      pkgs.coreutils
    ];

    script = ''
      url="http://127.0.0.1:${toString topology.contracts.localPorts.minz-media-0.jellyfin.port}"

      echo "jellyfin-init: waiting for Jellyfin to be ready..."
      for i in {1..60}; do
        if curl -sf "$url/System/Info/Public" > /dev/null 2>&1; then
          if curl -sf "$url/Startup/User" > /dev/null 2>&1 || [ "$(curl -s -o /dev/null -w "%{http_code}" "$url/Startup/User")" = "401" ]; then
            echo "jellyfin-init: Jellyfin is ready."
            break
          fi
        fi
        echo "jellyfin-init: waiting... ($i/60)"
        sleep 5
      done

      completed=$(curl -sf "$url/System/Info/Public" | jq -r '.StartupWizardCompleted')
      if [ "$completed" = "true" ]; then
        echo "jellyfin-init: wizard already completed, nothing to do."
        exit 0
      fi

      echo "jellyfin-init: setting initial configuration..."
      curl -sf -X POST "$url/Startup/Configuration" \
        -H "Content-Type: application/json" \
        -d "$(jq -n \
              --arg name "${config.networking.hostName}" \
              '{ServerName: $name, UICulture: "en-US", MetadataCountryCode: "US", PreferredMetadataLanguage: "en"}')"

      echo "jellyfin-init: initializing user creation..."
      curl -sf -X GET "$url/Startup/User" > /dev/null

      echo "jellyfin-init: creating admin user..."
      jq -Rs --arg name "admin" \
        'sub("[\r\n]+$"; "") | {Name: $name, Password: ., ConfirmPassword: .}' \
        < "${config.sops.secrets.jellyfin_admin_password.path}" \
        | curl -sf -X POST "$url/Startup/User" \
          -H "Content-Type: application/json" \
          --data-binary @-

      echo "jellyfin-init: configuring remote access..."
      curl -sf -X POST "$url/Startup/RemoteAccess" \
        -H "Content-Type: application/json" \
        -d '{"EnableRemoteAccess":true,"EnableAutomaticPortMapping":false}'

      echo "jellyfin-init: completing wizard..."
      curl -sf -X POST "$url/Startup/Complete"

      echo "jellyfin-init: wizard completed successfully."
    '';
  };

  # jellyfin needs render+video group membership to access /dev/dri/renderD128 in the container.
  sops.secrets.sonarr_api_key.restartUnits = [ "jellyfin.service" ];
  sops.secrets.radarr_api_key.restartUnits = [ "jellyfin.service" ];

  systemd.services.jellyfin = {
    after = [ "seerr.service" ];
    serviceConfig = {
      LimitCORE = 0;
      ExecStartPre = [
        "+${
          pkgs.writers.writePython3 "jellyfin-enhanced-keys" { } (
            builtins.readFile ./jellyfin-enhanced-keys.py
          )
        }"
      ];
    };
  };

  users.users.jellyfin.extraGroups = [
    "render"
    "video"
  ];

  services.jellyfin = {
    enable = true;
    hardwareAcceleration = {
      enable = true;
      type = "qsv";
      device = "/dev/dri/renderD128";
    };
    forceEncodingConfig = true;
    transcoding = {
      enableHardwareEncoding = true;
      throttleTranscoding = true;
      enableToneMapping = true;
      hardwareDecodingCodecs = {
        h264 = true;
        hevc = true;
        hevc10bit = true;
        vp9 = true;
        av1 = true;
        mpeg2 = true;
        vc1 = true;
      };
      hardwareEncodingCodecs = {
        hevc = true;
        av1 = true;
      };
    };
  };

  users.groups.jellyfin-logs = { };

  systemd.tmpfiles.settings."zz-jellyfin-logs" = {
    ${config.services.jellyfin.dataDir}."a+".argument = "group:jellyfin-logs:--x,mask::--x";
    ${config.services.jellyfin.logDir}."a+".argument =
      "group:jellyfin-logs:r-x,mask::r-x,default:group:jellyfin-logs:r--,default:mask::r--";
  };

  systemd.services.alloy.serviceConfig.SupplementaryGroups = [ "jellyfin-logs" ];

  environment.etc."alloy/jellyfin-transcode.alloy".text = ''
    local.file_match "jellyfin_transcode" {
      path_targets = [{
        "__path__" = "${config.services.jellyfin.logDir}/FFmpeg.Transcode-*.log",
        "job"      = "jellyfin-transcode",
        "host"     = "${config.networking.hostName}",
        "unit"     = "jellyfin.service",
      }]
      ignore_older_than = "1h"
    }

    loki.source.file "jellyfin_transcode" {
      targets    = local.file_match.jellyfin_transcode.targets
      forward_to = [loki.process.scrub.receiver]
    }
  '';
}
