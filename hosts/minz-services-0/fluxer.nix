{
  config,
  lib,
  topology,
  endpoints,
  ...
}:

let
  contracts = topology.contracts;
  host = contracts.publicHosts.fluxer;
  oidc = contracts.oidc.fluxer;
  port = contracts.localPorts.minz-services-0.fluxer.port;
  edgePublicIp = lib.head (
    lib.splitString ":" topology.nodes.minz-vultr-nix-1.networks.edge.endpoint
  );
  uid = 902;
  dataDir = "/var/lib/fluxer";
  ssoSecretInContainer = "/run/secrets/fluxer_oidc_client_secret";
  tcpPort = toString endpoints.fluxer-voice-tcp.port;
  udpPort = toString endpoints.fluxer-voice-udp.port;
in
{
  imports = [ ../../modules/nixos/rootless-podman.nix ];

  services.rootless-podman = {
    enable = true;
    user = "oci";
    inherit uid;
  };

  sops.secrets.fluxer_oidc_client_secret = {
    sopsFile = ../../secrets/shared/fluxer.yaml;
    owner = "oci";
    mode = "0400";
    restartUnits = [ "fluxer.service" ];
  };

  systemd.tmpfiles.rules = [ "d ${dataDir} 0700 oci oci -" ];

  virtualisation.quadlet.containers.fluxer = {
    rootlessConfig.uid = uid;
    serviceConfig = {
      TimeoutStartSec = 900;
      TimeoutStopSec = 150;
    };
    containerConfig = {
      image = "ghcr.io/fluxerapp/fluxer:2026.1209.24640@sha256:97b08413cba83e690527a72cf265a7ca22064555291c5dd91561e5a264b2a94a";
      userns = "keep-id:uid=65532,gid=65532";
      stopTimeout = 130;
      publishPorts = [
        "127.0.0.1:${toString port}:8080"
        "${tcpPort}:${tcpPort}"
        "${udpPort}:${udpPort}/udp"
      ];
      volumes = [
        "${dataDir}:/var/lib/fluxer"
        "${config.sops.secrets.fluxer_oidc_client_secret.path}:${ssoSecretInContainer}:ro"
      ];
      environments = {
        FLUXER_DOMAIN = host;
        FLUXER_EDGE_MODE = "proxy";
        FLUXER_ACCOUNT_IDENTITY = "username";
        FLUXER_LIVEKIT_NODE_IP = edgePublicIp;
        FLUXER_LIVEKIT_USE_EXTERNAL_IP = "false";
        FLUXER_LIVEKIT_TCP_PORT = tcpPort;
        FLUXER_LIVEKIT_UDP_PORT = udpPort;
        FLUXER_SSO_ENABLED = "true";
        FLUXER_SSO_ISSUER = "https://${contracts.publicHosts.auth}/application/o/${oidc.clientId}/";
        FLUXER_SSO_CLIENT_ID = oidc.clientId;
        FLUXER_SSO_CLIENT_SECRET_FILE = ssoSecretInContainer;
        FLUXER_SSO_DISPLAY_NAME = "Authentik";
        FLUXER_SSO_ENFORCED = "true";
      };
    };
  };

  environment.persistence."/persist".directories = [
    {
      directory = "/var/lib/oci";
      user = "oci";
      group = "oci";
      mode = "0700";
    }
    {
      directory = dataDir;
      user = "oci";
      group = "oci";
      mode = "0700";
    }
  ];
}
