resource "seerr_api_object" "jellyfin_settings" {
  path          = "/api/v1/settings/jellyfin"
  read_method   = "GET"
  create_method = "POST"
  update_method = "POST"
  skip_delete   = true

  request_body_json = jsonencode({
    ip                        = "127.0.0.1"
    port                      = local.media_ports.jellyfin.port
    useSsl                    = false
    apiKey                    = var.jellyfin_api_key
    externalHostname          = "https://${local.contracts.publicHosts.jellyfin}"
    jellyfinForgotPasswordUrl = "https://${local.contracts.publicHosts.auth}/if/flow/${authentik_flow.recovery.slug}/"
  })
}

resource "seerr_main_settings" "main" {
  local_login = false
}

resource "seerr_network_settings" "main" {
  trust_proxy = true
}

resource "seerr_sonarr_server" "default" {
  name                   = "Sonarr"
  hostname               = local.media_ip
  port                   = local.media_caddy.port
  base_url               = local.media_ports.sonarr.urlBase
  use_ssl                = true
  api_key                = data.sops_file.arr.data["sonarr_api_key"]
  active_directory       = "/data/library/tv"
  active_anime_directory = "/data/library/anime"
  is_default             = true
  enable_season_folders  = true
  quality_profile_id     = 7 # WEB-2160p (Combined)
  extra_payload_json = jsonencode({
    activeAnimeProfileId = 8 # Remux-1080p Anime
    externalUrl          = "https://${local.contracts.publicHosts.arr}${local.media_ports.sonarr.urlBase}"
  })
  lifecycle { ignore_changes = [quality_profile_name, anime_tags, tags] }
}

resource "seerr_radarr_server" "default" {
  name               = "Radarr"
  hostname           = local.media_ip
  port               = local.media_caddy.port
  base_url           = local.media_ports.radarr.urlBase
  use_ssl            = true
  api_key            = data.sops_file.arr.data["radarr_api_key"]
  active_directory   = "/data/library/movies"
  is_default         = true
  quality_profile_id = 7 # Remux 2160p (Combined)
  extra_payload_json = jsonencode({
    externalUrl = "https://${local.contracts.publicHosts.arr}${local.media_ports.radarr.urlBase}"
  })
  lifecycle { ignore_changes = [quality_profile_name, tags] }
}

resource "authentik_provider_oauth2" "seerr" {
  name               = local.contracts.oidc.seerr.clientId
  client_id          = local.contracts.oidc.seerr.clientId
  client_type        = "confidential"
  grant_types        = ["authorization_code", "refresh_token"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  property_mappings  = data.authentik_property_mapping_provider_scope.oidc.ids
  allowed_redirect_uris = [for u in local.contracts.oidc.seerr.redirectUris : {
    matching_mode     = "strict"
    redirect_uri_type = "authorization"
    url               = u
  }]
}

resource "authentik_application" "seerr" {
  name              = "Seerr"
  slug              = "seerr"
  protocol_provider = authentik_provider_oauth2.seerr.id
}

output "seerr_client_secret" {
  value     = authentik_provider_oauth2.seerr.client_secret
  sensitive = true
}

resource "seerr_notification_email" "main" {
  enabled      = true
  embed_poster = false
  notification_types = [
    "MEDIA_APPROVED",
    "MEDIA_AVAILABLE",
    "MEDIA_DECLINED",
    "MEDIA_AUTO_APPROVED",
  ]
  email = {
    email_from  = "noreply@minz1.com"
    smtp_host   = "smtp.resend.com"
    smtp_port   = 587
    require_tls = true
    auth_user   = "resend"
    auth_pass   = var.seerr_smtp_password
    sender_name = "Seerr"

    secure            = false
    ignore_tls        = false
    allow_self_signed = false
  }
}

resource "seerr_notification_discord" "main" {
  enabled      = true
  embed_poster = true
  notification_types = [
    "MEDIA_APPROVED",
    "MEDIA_AVAILABLE",
    "MEDIA_DECLINED",
    "MEDIA_AUTO_APPROVED",
  ]
  discord = {
    webhook_url     = var.seerr_discord_webhook
    enable_mentions = false
  }
}

resource "seerr_notification_webhook" "mendarr" {
  enabled      = true
  embed_poster = false
  notification_types = [
    "ISSUE_CREATED",
    "ISSUE_REOPENED",
  ]
  webhook = {
    webhook_url = "https://${var.fleet.services["services-caddy"].host}.internal${local.contracts.seerrIngestPath}"
    auth_header = "Bearer ${data.sops_file.seerr.data["seerr_webhook_secret"]}"
    json_payload = jsonencode({
      notification_type     = "{{notification_type}}"
      subject               = "{{subject}}"
      message               = "{{message}}"
      issue_id              = "{{issue_id}}"
      issue_type            = "{{issue_type}}"
      issue_status          = "{{issue_status}}"
      media_type            = "{{media_type}}"
      media_tmdbid          = "{{media_tmdbid}}"
      media_jellyfinMediaId = "{{media_jellyfinMediaId}}"
      reported_by           = "{{reportedBy_username}}"
      "{{extra}}"           = []
    })
  }
}
