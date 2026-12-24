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
  }
}

resource "forgejo_repository" "repo" {
  for_each = local.forgejo_repos

  # no owner: the token's own user (minz1); with owner set the provider probes orgs/admin APIs
  name           = each.key
  description    = each.value.description
  default_branch = "main"
  private        = each.value.private
  has_actions    = false
  # repos are filled by pushing; the provider's default auto_init adds a README commit that blocks the first push
  auto_init = false

  lifecycle {
    prevent_destroy = true
    # auto_init forces replacement; nixfiles was created with the default before it was set
    ignore_changes = [auto_init]
  }
}
