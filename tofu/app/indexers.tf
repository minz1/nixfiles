# Public indexers built from Prowlarr's own definition schemas. fields only seed the indexer on
# create (ignore_changes below), so later edits in the Prowlarr UI stick.
locals {
  schema_indexers = {
    yts = {
      name         = "YTS"
      priority     = 25
      flaresolverr = false
      fields       = [{ name = "definitionFile", text_value = "yts" }]
    }
    nyaa = {
      name         = "Nyaa.si"
      priority     = 5
      flaresolverr = false
      fields       = [{ name = "definitionFile", text_value = "nyaasi" }]
    }
    animetosho = {
      name         = "AnimeTosho"
      priority     = 5
      flaresolverr = false
      fields = [
        { name = "baseUrl", text_value = "https://feed.animetosho.net" },
        { name = "apiPath", text_value = "/api" },
      ]
    }
    animetosho_usenet = {
      name         = "AnimeTosho (Usenet)"
      priority     = 5
      flaresolverr = false
      fields = [
        { name = "baseUrl", text_value = "https://feed.animetosho.net" },
        { name = "apiPath", text_value = "/api" },
      ]
    }
    subsplease = {
      name         = "SubsPlease"
      priority     = 5
      flaresolverr = false
      fields       = []
    }
    knaben = {
      name         = "Knaben"
      priority     = 25
      flaresolverr = false
      fields       = []
    }
    torrents_csv = {
      name         = "TorrentsCSV"
      priority     = 25
      flaresolverr = false
      fields       = [{ name = "baseUrl", text_value = "https://torrents-csv.com" }]
    }
    tpb = {
      name         = "The Pirate Bay"
      priority     = 25
      flaresolverr = false
      fields       = [{ name = "definitionFile", text_value = "thepiratebay" }]
    }
  }
}

data "prowlarr_indexer_schema" "public" {
  for_each = local.schema_indexers
  name     = each.value.name
}

resource "prowlarr_indexer" "public" {
  for_each = local.schema_indexers

  enable          = true
  name            = each.value.name
  implementation  = data.prowlarr_indexer_schema.public[each.key].implementation
  config_contract = data.prowlarr_indexer_schema.public[each.key].config_contract
  protocol        = data.prowlarr_indexer_schema.public[each.key].protocol
  redirect        = data.prowlarr_indexer_schema.public[each.key].protocol == "usenet"
  app_profile_id  = 1
  priority        = each.value.priority
  tags            = each.value.flaresolverr ? [prowlarr_tag.flaresolverr.id] : null
  fields          = each.value.fields

  lifecycle {
    ignore_changes = [fields]
  }
}


resource "prowlarr_indexer" "torrentio" {
  enable          = true
  name            = "Torrentio"
  implementation  = "Cardigann"
  config_contract = "CardigannSettings"
  protocol        = "torrent"
  app_profile_id  = 1
  priority        = 1

  fields = [
    { name = "definitionFile", text_value = "torrentio" },
    { name = "debrid_provider", text_value = "realdebrid" },
    { name = "debrid_provider_key", sensitive_value = var.torrentio_debrid_key },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "seadexerr" {
  enable          = true
  name            = "Seadexerr"
  implementation  = "Torznab"
  config_contract = "TorznabSettings"
  protocol        = "torrent"
  app_profile_id  = 1
  priority        = 25

  fields = [
    { name = "baseUrl", text_value = local.local_url.seadexerr },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", text_value = "" },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "zilean" {
  enable          = true
  name            = "Zilean"
  implementation  = "Torznab"
  config_contract = "TorznabSettings"
  protocol        = "torrent"
  app_profile_id  = 1
  priority        = 25

  fields = [
    { name = "baseUrl", text_value = "${local.local_url.zilean}/torznab" },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", text_value = "" },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "comet" {
  enable          = true
  name            = "Comet"
  implementation  = "Torznab"
  config_contract = "TorznabSettings"
  protocol        = "torrent"
  app_profile_id  = 1
  priority        = 25

  fields = [
    { name = "baseUrl", text_value = "${local.local_url.comet}/torznab" },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", text_value = "" },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "nzbgeek" {
  enable          = true
  name            = "NZBgeek"
  implementation  = "Newznab"
  config_contract = "NewznabSettings"
  protocol        = "usenet"
  app_profile_id  = 1
  priority        = 25

  redirect = true

  fields = [
    { name = "baseUrl", text_value = "https://api.nzbgeek.info" },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", sensitive_value = var.nzbgeek_api_key },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "nzbfinder" {
  enable          = true
  name            = "NZBFinder"
  implementation  = "Newznab"
  config_contract = "NewznabSettings"
  protocol        = "usenet"
  app_profile_id  = 1
  priority        = 25

  redirect = true

  fields = [
    { name = "baseUrl", text_value = "https://nzbfinder.ws" },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", sensitive_value = data.sops_file.prowlarr_indexers.data["nzbfinder_api_key"] },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}

resource "prowlarr_indexer" "usenet_crawler" {
  enable          = true
  name            = "Usenet-Crawler"
  implementation  = "Newznab"
  config_contract = "NewznabSettings"
  protocol        = "usenet"
  app_profile_id  = 1
  priority        = 25

  redirect = true

  fields = [
    { name = "baseUrl", text_value = "https://www.usenet-crawler.com" },
    { name = "apiPath", text_value = "/api" },
    { name = "apiKey", sensitive_value = data.sops_file.prowlarr_indexers.data["usenet_crawler_api_key"] },
  ]

  lifecycle {
    ignore_changes = [fields]
  }
}
