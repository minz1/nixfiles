resource "authentik_provider_oauth2" "broker" {
  name               = local.contracts.oidc.broker.clientId
  client_id          = local.contracts.oidc.broker.clientId
  client_type        = "confidential"
  grant_types        = ["authorization_code"]
  sub_mode           = "hashed_user_id"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  signing_key        = data.authentik_certificate_key_pair.oidc_signing.id
  property_mappings  = data.authentik_property_mapping_provider_scope.oidc.ids
  allowed_redirect_uris = [for u in local.contracts.oidc.broker.redirectUris : {
    matching_mode     = "strict"
    redirect_uri_type = "authorization"
    url               = u
  }]
}

resource "authentik_application" "broker" {
  name              = "Broker"
  slug              = local.contracts.oidc.broker.clientId
  protocol_provider = authentik_provider_oauth2.broker.id
  meta_launch_url   = "https://${local.contracts.internalHosts.broker.fqdn}/"
}

resource "authentik_group" "broker_approvers" {
  name  = local.contracts.oidc.broker.adminGroup
  users = [data.authentik_user.ssh_admin.pk]
}

resource "authentik_policy_binding" "broker_access" {
  target = authentik_application.broker.uuid
  group  = authentik_group.broker_approvers.id
  order  = 0
}

output "broker_client_secret" {
  value     = authentik_provider_oauth2.broker.client_secret
  sensitive = true
}

output "broker_owner_subject" {
  value = data.authentik_user.ssh_admin.uid
}
