resource "authentik_group" "mendarr_admins" {
  name = "mendarr-admins"
}

resource "authentik_provider_proxy" "mendarr" {
  name               = "mendarr"
  external_host      = "https://${local.contracts.publicHosts.admin}"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  mode               = "forward_single"

  access_token_validity = "hours=24"
  intercept_header_auth = false
}

resource "authentik_application" "mendarr" {
  name              = "Mendarr"
  slug              = "mendarr"
  protocol_provider = authentik_provider_proxy.mendarr.id
  meta_launch_url   = "https://${local.contracts.publicHosts.admin}${local.contracts.mendarrPath}"
}

resource "authentik_policy_binding" "mendarr_access" {
  target = authentik_application.mendarr.uuid
  group  = authentik_group.mendarr_admins.id
  order  = 0
}

moved {
  from = authentik_group.media_fixer_admins
  to   = authentik_group.mendarr_admins
}

moved {
  from = authentik_provider_proxy.media_fixer
  to   = authentik_provider_proxy.mendarr
}

moved {
  from = authentik_application.media_fixer
  to   = authentik_application.mendarr
}

moved {
  from = authentik_policy_binding.media_fixer_access
  to   = authentik_policy_binding.mendarr_access
}

moved {
  from = sonarr_notification_webhook.media_fixer
  to   = sonarr_notification_webhook.mendarr
}

moved {
  from = seerr_notification_webhook.media_fixer
  to   = seerr_notification_webhook.mendarr
}
