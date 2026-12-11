data "cloudflare_zone" "minz1" {
  filter = {
    name = "minz1.com"
  }
}

locals {
  zone_id = data.cloudflare_zone.minz1.zone_id

  edge_hosts = toset([
    "admin",
    "arr",
    "atm",
    "auth",
    "bindery",
    "books",
    "fluxer",
    "git",
    "grafana",
    "jellyfin",
    "mc",
    "ntfy",
    "robloxpreview",
    "seerr",
    "terraria",
  ])

  srv_records = {
    factorio = {
      name     = "_factorio._udp.minz1.com"
      comment  = "Factorio Server"
      priority = 10
      weight   = 10
      port     = 34197
      target   = "factorio.minz1.com"
    }
    hytale = {
      name     = "_hytale._udp.minz1.com"
      comment  = null
      priority = 0
      weight   = 0
      port     = 5520
      target   = "hytale.minz1.com"
    }
    minecraft = {
      name     = "_minecraft._tcp.minecraft.minz1.com"
      comment  = null
      priority = 0
      weight   = 0
      port     = 25565
      target   = "atm.minz1.com"
    }
    terraria = {
      name     = "_terraria._tcp.minz1.com"
      comment  = null
      priority = 0
      weight   = 0
      port     = 7777
      target   = "terraria.minz1.com"
    }
  }
}

resource "cloudflare_dns_record" "edge" {
  for_each = local.edge_hosts

  zone_id = local.zone_id
  name    = "${each.key}.minz1.com"
  type    = "A"
  content = vultr_instance.edge.main_ip
  ttl     = 1
  proxied = false
}

resource "cloudflare_dns_record" "srv" {
  for_each = local.srv_records

  zone_id  = local.zone_id
  name     = each.value.name
  type     = "SRV"
  comment  = each.value.comment
  priority = each.value.priority
  ttl      = 1
  proxied  = false
  data = {
    priority = each.value.priority
    weight   = each.value.weight
    port     = each.value.port
    target   = each.value.target
  }
}

resource "cloudflare_dns_record" "ses_mx" {
  zone_id  = local.zone_id
  name     = "send.minz1.com"
  type     = "MX"
  content  = "feedback-smtp.us-east-1.amazonses.com"
  priority = 10
  ttl      = 3600
  proxied  = false
}

resource "cloudflare_dns_record" "ses_spf" {
  zone_id = local.zone_id
  name    = "send.minz1.com"
  type    = "TXT"
  content = "\"v=spf1 include:amazonses.com ~all\""
  ttl     = 3600
  proxied = false
}

resource "cloudflare_dns_record" "resend_dkim" {
  zone_id = local.zone_id
  name    = "resend._domainkey.minz1.com"
  type    = "TXT"
  content = "\"p=MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCtdhpzfsPB0GK4xlNhjyaBHzZStYDNKZhRGxQWMaYXOc3uSc/sjbCADw2zXIxYXLwu9ByKqjrhkSbUdabTuKdi+b/KL5RM9fu4kog5B/g4qvaaefgRgufEYoutzxSaXaTqyOcAwr6GgAM+6/JzoAzAA9S2MbfbJwMYMzZxcR9j2wIDAQAB\""
  ttl     = 3600
  proxied = false
}
