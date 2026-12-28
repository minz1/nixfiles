data "sops_file" "arr" {
  source_file = "${path.root}/../../secrets/shared/arr.yaml"
}

ephemeral "sops_file" "arr" {
  source_file = "${path.root}/../../secrets/shared/arr.yaml"
}

data "sops_file" "seerr" {
  source_file = "${path.root}/../../secrets/shared/seerr.yaml"
}

data "sops_file" "decypharr" {
  source_file = "${path.root}/../../secrets/shared/decypharr.yaml"
}

data "sops_file" "minecraft" {
  source_file = "${path.root}/../../secrets/shared/minecraft.yaml"
}

ephemeral "sops_file" "prowlarr" {
  source_file = "${path.root}/../../secrets/shared/prowlarr.yaml"
}

data "sops_file" "prowlarr_indexers" {
  source_file = "${path.root}/../../secrets/shared/prowlarr.yaml"
}

ephemeral "sops_file" "seerr_api" {
  source_file = "${path.root}/../../secrets/shared/seerr-api.yaml"
}

data "sops_file" "sonarr_webhook" {
  source_file = "${path.root}/../../secrets/shared/sonarr-webhook.yaml"
}

data "sops_file" "radarr_webhook" {
  source_file = "${path.root}/../../secrets/shared/radarr-webhook.yaml"
}

data "sops_file" "bindery" {
  source_file = "${path.root}/../../secrets/shared/bindery.yaml"
}

data "sops_file" "audiobookshelf" {
  source_file = "${path.root}/../../secrets/shared/audiobookshelf.yaml"
}
