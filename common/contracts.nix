{ config, ... }:
let
  hosts = config.contracts.publicHosts;
  internal = config.contracts.internalHosts;
in
{
  contracts = {
    publicHosts = {
      auth = "auth.minz1.com";
      grafana = "grafana.minz1.com";
      seerr = "seerr.minz1.com";
      arr = "arr.minz1.com";
      admin = "admin.minz1.com";
      jellyfin = "jellyfin.minz1.com";
      ntfy = "ntfy.minz1.com";
      books = "books.minz1.com";
      bindery = "bindery.minz1.com";
      download = "download.minz1.com";
    };
    internalHosts.broker = {
      fqdn = "broker.minz1.com";
      host = "minz-broker-0";
      acmeAccount = "https://acme-v02.api.letsencrypt.org/acme/acct/4157311266";
      acmeDelegation = {
        zone = "acme-broker.minz1.com";
        nameservers = [
          "ns1.desec.io"
          "ns2.desec.org"
        ];
        ds = "51992 13 2 416e81c956c79189a4166d67071cc3219608966d0d353c398b1ba3dbc38c1009";
      };
    };
    oidc.grafana = {
      clientId = "grafana";
      redirectUris = [ "https://${hosts.grafana}/login/generic_oauth" ];
      adminGroup = "grafana-admins";
    };
    oidc.seerr = {
      clientId = "seerr";
      redirectUris = [ "https://${hosts.seerr}/login" ];
    };
    oidc.audiobookshelf = {
      clientId = "audiobookshelf";
      redirectUris = [
        "https://${hosts.books}/audiobookshelf/auth/openid/callback"
        "https://${hosts.books}/audiobookshelf/auth/openid/mobile-redirect"
      ];
    };
    oidc.bindery = {
      clientId = "bindery";
      redirectUris = [ "https://${hosts.bindery}/api/v1/auth/oidc/authentik/callback" ];
    };
    oidc.broker = {
      clientId = "broker";
      redirectUris = [ "https://${internal.broker.fqdn}/auth/callback" ];
      adminGroup = "broker-approvers";
    };
    oidc.opkssh = {
      clientId = "opkssh";
      redirectUris = [
        "http://localhost:3000/login-callback"
        "http://localhost:10001/login-callback"
        "http://localhost:11110/login-callback"
      ];
      adminGroup = "ssh-admins";
    };
    mendarrPath = "/media";
    seerrIngestPath = "/ingest/seerr";
    sonarrIngestPath = "/ingest/sonarr";
    bazarrIngestPath = "/ingest/bazarr";
    pki = {
      certLifetimeHours = 168;
      validMinDays = 6;
    };
    localPorts.minz-media-0 = {
      sonarr = {
        port = 8989;
        urlBase = "/sonarr";
      };
      radarr = {
        port = 7878;
        urlBase = "/radarr";
      };
      prowlarr = {
        port = 9696;
        urlBase = "/prowlarr";
      };
      jellyfin.port = 8096;
      decypharr.port = 8282;
      mendarr-agent.port = 9191;
      seadexerr.port = 6868;
      zilean.port = 8181;
      comet.port = 8000;
      audiobookshelf.port = 13378;
      bindery.port = 8787;
    };
  };
}
