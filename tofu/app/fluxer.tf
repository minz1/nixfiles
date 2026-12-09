resource "authentik_group" "fluxer_users" {
  name = "fluxer-users"
}

resource "authentik_provider_oauth2" "fluxer" {
  name               = local.contracts.oidc.fluxer.clientId
  client_id          = local.contracts.oidc.fluxer.clientId
  client_secret      = data.sops_file.fluxer.data["fluxer_oidc_client_secret"]
  client_type        = "confidential"
  grant_types        = ["authorization_code", "refresh_token"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.oidc_signing.id
  property_mappings  = data.authentik_property_mapping_provider_scope.oidc.ids
  allowed_redirect_uris = [for u in local.contracts.oidc.fluxer.redirectUris : {
    matching_mode     = "strict"
    redirect_uri_type = "authorization"
    url               = u
  }]
}

resource "authentik_application" "fluxer" {
  name              = "Fluxer"
  slug              = local.contracts.oidc.fluxer.clientId
  protocol_provider = authentik_provider_oauth2.fluxer.id
  meta_launch_url   = "https://${local.contracts.publicHosts.fluxer}"
}

locals {
  fluxer_access = {
    users  = { group = authentik_group.fluxer_users.id, order = 0 }
    admins = { group = authentik_group.arr_admins.id, order = 1 }
  }
}

resource "authentik_policy_binding" "fluxer_access" {
  for_each = local.fluxer_access
  target   = authentik_application.fluxer.uuid
  group    = each.value.group
  order    = each.value.order
}
