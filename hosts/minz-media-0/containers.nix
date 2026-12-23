{
  config,
  topology,
  pkgs,
  ...
}:

let
  pins = import ../../common/pins.nix;
  lp = topology.contracts.localPorts.minz-media-0;
  sonarrPort = lp.sonarr.port;
  radarrPort = lp.radarr.port;
in
{
  sops.secrets.zilean_db_password = { };

  # Quadlet EnvironmentFile read by Podman before exec; owner must match the rootless UID
  sops.templates.zilean-postgres-env = {
    restartUnits = [
      "zilean-postgres.service"
    ];
    content = "POSTGRES_PASSWORD=${config.sops.placeholder.zilean_db_password}";
    owner = "oci";
  };
  sops.templates.zilean-app-env = {
    restartUnits = [
      "zilean-app.service"
    ];
    content = ''
      POSTGRES_PASSWORD=${config.sops.placeholder.zilean_db_password}
      Zilean__Database__ConnectionString=Host=localhost;Database=zilean;Username=zilean;Password=${config.sops.placeholder.zilean_db_password};Include Error Detail=true;Timeout=30;CommandTimeout=3600;
    '';
    owner = "oci";
  };
  sops.templates.seadexerr-env = {
    restartUnits = [ "seadexerr.service" ];
    content = ''
      SONARR_API_KEY=${config.sops.placeholder.sonarr_api_key}
      RADARR_API_KEY=${config.sops.placeholder.radarr_api_key}
    '';
    owner = "oci";
  };

  virtualisation.quadlet =
    let
      inherit (config.virtualisation.quadlet) pods containers volumes;
    in
    {
      pods.zilean = {
        rootlessConfig.uid = 902;
        podConfig.publishPorts = [ "127.0.0.1:${toString lp.zilean.port}:8181" ];
        podConfig.shmSize = "256m";
        podConfig.exitPolicy = "continue";
      };

      volumes.zilean-pg18 = {
        rootlessConfig.uid = 902;
      };

      containers = {
        zilean-postgres = {
          rootlessConfig.uid = 902;
          containerConfig = {
            inherit (pins.images.zileanPostgres) image;
            pod = pods.zilean.ref;
            volumes = [ "${volumes.zilean-pg18.ref}:/var/lib/postgresql" ];
            environments = {
              POSTGRES_DB = "zilean";
              POSTGRES_USER = "zilean";
            };
            environmentFiles = [ config.sops.templates.zilean-postgres-env.path ];
          };
        };

        zilean-app = {
          rootlessConfig.uid = 902;
          containerConfig = {
            # No upstream release since 2025-04-21 (project looks dormant); pinned to what's been running rather than following an inactive :latest tag.
            inherit (pins.images.zilean) image;
            pod = pods.zilean.ref;
            volumes = [ "/var/lib/zilean:/app/data" ];
            # DMM moved hashlists to lists/<id>.txt (2026-09); Zilean can't read them, so serve the existing index only.
            environments.Zilean__Dmm__EnableScraping = "false";
            environmentFiles = [ config.sops.templates.zilean-app-env.path ];
          };
          unitConfig = {
            After = [ containers."zilean-postgres".ref ];
            Requires = [ containers."zilean-postgres".ref ];
          };
        };

        flaresolverr = {
          rootlessConfig.uid = 902;
          containerConfig = {
            inherit (pins.images.flaresolverr) image;
            publishPorts = [ "127.0.0.1:${toString lp.flaresolverr.port}:8191" ];
            environments.LOG_LEVEL = "info";
          };
        };

        seadexerr = {
          rootlessConfig.uid = 902;
          containerConfig = {
            inherit (pins.images.seadexerr) image;
            publishPorts = [ "127.0.0.1:${toString lp.seadexerr.port}:2071" ];
            networks = [ "pasta:-T,${toString sonarrPort},-T,${toString radarrPort}" ];
            volumes = [
              "${pkgs.writeText "seadexerr-scoring.toml" "dual_audio = 150\n"}:/data/scoring.toml:ro"
            ];
            environments = {
              SONARR_BASE_URL = "http://127.0.0.1:${toString sonarrPort}${lp.sonarr.urlBase}/";
              RADARR_BASE_URL = "http://127.0.0.1:${toString radarrPort}${lp.radarr.urlBase}/";
              SEADEXERR_PUBLIC_BASE_URL = "http://127.0.0.1:${toString lp.seadexerr.port}";
            };
            environmentFiles = [ config.sops.templates.seadexerr-env.path ];
          };
        };

        comet = {
          rootlessConfig.uid = 902;
          containerConfig = {
            inherit (pins.images.comet) image;
            publishPorts = [ "127.0.0.1:${toString lp.comet.port}:8000" ];
            volumes = [ "/var/lib/comet:/app/data" ];
            environments = {
              DATABASE_TYPE = "sqlite";
              COMETNET_ENABLED = "False";
              SCRAPE_DMM = "both";
              DMM_INGEST_ENABLED = "True";
              SCRAPE_SEADEX = "both";
              SCRAPE_NYAA = "both";
              SCRAPE_ANIMETOSHO = "both";
            };
          };
        };
      };
    };
}
