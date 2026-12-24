provider "forgejo" {
  host      = "https://git.minz1.com"
  api_token = var.forgejo_api_token
}

variable "forgejo_api_token" {
  description = "PAT of the Forgejo admin minz1. Set via TF_VAR_forgejo_api_token in secrets/tofu.env."
  type        = string
  sensitive   = true
}

locals {
  forgejo_repos = {
    nixfiles             = { private = false, description = null }
    robloxassetpreviewer = { private = false, description = null }
    nixfiles-docs        = { private = true, description = "nixfiles docs/ backup (gitignored in nixfiles)" }
    minz-broker          = { private = true, description = null }
    minz-broker-labctl   = { private = true, description = null }
  }
}

resource "forgejo_repository" "repo" {
  for_each = local.forgejo_repos

  name           = each.key
  description    = each.value.description
  default_branch = "main"
  private        = each.value.private
  has_actions    = false
  auto_init      = false

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [auto_init]
  }
}
