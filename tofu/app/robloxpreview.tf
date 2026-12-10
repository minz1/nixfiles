resource "authentik_provider_proxy" "robloxpreview" {
  name               = "robloxpreview"
  external_host      = "https://${local.contracts.publicHosts.robloxpreview}"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  mode               = "forward_single"

  access_token_validity = "hours=24"
}

resource "authentik_application" "robloxpreview" {
  name              = "Roblox Asset Previewer"
  slug              = "robloxpreview"
  protocol_provider = authentik_provider_proxy.robloxpreview.id
  meta_launch_url   = "https://${local.contracts.publicHosts.robloxpreview}/robloxpreview/"
}

resource "authentik_policy_binding" "robloxpreview_access" {
  target = authentik_application.robloxpreview.uuid
  group  = authentik_group.media_fixer_admins.id
  order  = 0
}
