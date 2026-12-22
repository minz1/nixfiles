data "authentik_user" "ssh_admin" {
  username = "minz1"
}

resource "authentik_group" "ssh_admins" {
  name  = local.contracts.oidc.opkssh.adminGroup
  users = [data.authentik_user.ssh_admin.pk]
}

resource "authentik_provider_oauth2" "opkssh" {
  name               = local.contracts.oidc.opkssh.clientId
  client_id          = local.contracts.oidc.opkssh.clientId
  client_type        = "public"
  grant_types        = ["authorization_code"]
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.oidc_signing.id
  property_mappings  = data.authentik_property_mapping_provider_scope.oidc.ids
  allowed_redirect_uris = [for u in local.contracts.oidc.opkssh.redirectUris : {
    matching_mode     = "strict"
    redirect_uri_type = "authorization"
    url               = u
  }]
}

resource "authentik_application" "opkssh" {
  name              = "Admin SSH"
  slug              = local.contracts.oidc.opkssh.clientId
  protocol_provider = authentik_provider_oauth2.opkssh.id
  meta_launch_url   = "blank://blank"
}

resource "authentik_policy_binding" "opkssh_access" {
  target = authentik_application.opkssh.uuid
  group  = authentik_group.ssh_admins.id
  order  = 0
}
