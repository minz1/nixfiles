resource "authentik_group" "arr_admins" {
  name = "arr-admins"
}

resource "authentik_provider_proxy" "arrs" {
  name               = "arrs"
  external_host      = "https://${local.contracts.publicHosts.arr}"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  mode               = "forward_single"

  access_token_validity = "hours=24"
  intercept_header_auth = false
}

resource "authentik_application" "arrs" {
  name              = "Arrs"
  slug              = "arrs"
  protocol_provider = authentik_provider_proxy.arrs.id
  meta_launch_url   = "blank://blank"
}

resource "authentik_policy_binding" "arrs_access" {
  target = authentik_application.arrs.uuid
  group  = authentik_group.arr_admins.id
  order  = 0
}

# Manages the embedded outpost authentik creates on first startup; import it if it already exists (see ops.md).
resource "authentik_outpost" "proxy" {
  name = "authentik Embedded Outpost"
  type = "proxy"

  protocol_providers = [
    authentik_provider_proxy.arrs.id,
    authentik_provider_proxy.mendarr.id,
    authentik_provider_proxy.download.id,
  ]

  config = jsonencode({
    authentik_host = "https://${local.contracts.publicHosts.auth}"
  })
}
