data "forgejo_repository" "atm10ultimate" {
  owner = "minz1"
  name  = "atm10ultimate"
}

resource "forgejo_collaborator" "atm10_download" {
  repository_id = data.forgejo_repository.atm10ultimate.id
  user          = "atm10-download"
  permission    = "read"
}

resource "authentik_provider_proxy" "download" {
  name               = "download"
  external_host      = "https://${local.contracts.publicHosts.download}"
  authorization_flow = data.authentik_flow.default_authorization.id
  invalidation_flow  = data.authentik_flow.default_invalidation.id
  mode               = "forward_single"

  access_token_validity = "hours=24"
  intercept_header_auth = false
}

resource "authentik_application" "download" {
  name              = "ATM10 Ultimate download"
  slug              = "download"
  protocol_provider = authentik_provider_proxy.download.id
  meta_launch_url   = "https://${local.contracts.publicHosts.download}/atm10ultimate/"
}

resource "authentik_policy_expression" "minecraft_linked" {
  name       = "minecraft-account-linked"
  expression = file("${path.module}/policies/minecraft-linked.py")
}

resource "authentik_policy_binding" "download_minecraft_linked" {
  target = authentik_application.download.uuid
  policy = authentik_policy_expression.minecraft_linked.id
  order  = 0
}
