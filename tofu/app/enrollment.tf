module "jellyfin" {
  source   = "./modules/app-enrollment"
  app_name = "jellyfin"
  group_id = authentik_group.jellyfin_users.id
}

module "homelab" {
  source   = "./modules/app-enrollment"
  app_name = "homelab"
}

module "books" {
  source   = "./modules/app-enrollment"
  app_name = "books"
  group_id = authentik_group.book_users.id
}

module "fluxer" {
  source       = "./modules/app-enrollment"
  app_name     = "fluxer"
  group_id     = authentik_group.fluxer_users.id
  redirect_url = "https://${local.contracts.publicHosts.fluxer}/"
}
