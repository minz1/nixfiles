data "cloudflare_zone" "minz1" {
  filter = {
    name = "minz1.com"
  }
}

locals {
  zone_id = data.cloudflare_zone.minz1.zone_id

  edge_hosts = setunion(
    [for fqdn in values(var.fleet.contracts.publicHosts) : trimsuffix(fqdn, ".minz1.com")],
    ["git", "mc", "atm"],
  )

  srv_records = {
    minecraft = {
      name     = "_minecraft._tcp.minecraft.minz1.com"
      comment  = null
      priority = 0
      weight   = 0
      port     = 25565
      target   = "atm.minz1.com"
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

locals {
  internal_hosts = var.fleet.contracts.internalHosts
  acme_zones     = { for k, v in local.internal_hosts : k => v.acmeDelegation if v.acmeDelegation != null }

  acme_nameservers = merge([
    for k, v in local.acme_zones : {
      for ns in v.nameservers : "${k}-${ns}" => { zone = v.zone, ns = ns }
    }
  ]...)

  internal_caa = merge([
    for k, v in local.internal_hosts : {
      "${k}-issue" = {
        name  = v.fqdn
        tag   = "issue"
        value = "letsencrypt.org;validationmethods=dns-01;accounturi=${v.acmeAccount}"
      }
      "${k}-issuewild" = {
        name  = v.fqdn
        tag   = "issuewild"
        value = ";"
      }
    } if v.acmeAccount != null
  ]...)
}

resource "cloudflare_dns_record" "internal" {
  for_each = local.internal_hosts

  zone_id = local.zone_id
  name    = each.value.fqdn
  type    = "A"
  content = local.all_nodes[each.value.host].networks.incus_bridge.ip
  ttl     = 300
  proxied = false
}

resource "cloudflare_dns_record" "internal_acme" {
  for_each = local.acme_zones

  zone_id = local.zone_id
  name    = "_acme-challenge.${local.internal_hosts[each.key].fqdn}"
  type    = "CNAME"
  content = "_acme-challenge.${each.value.zone}"
  ttl     = 300
  proxied = false
}

resource "cloudflare_dns_record" "internal_caa" {
  for_each = local.internal_caa

  zone_id = local.zone_id
  name    = each.value.name
  type    = "CAA"
  ttl     = 300
  proxied = false
  data = {
    flags = 0
    tag   = each.value.tag
    value = each.value.value
  }
}

resource "cloudflare_dns_record" "acme_zone_ns" {
  for_each = local.acme_nameservers

  zone_id = local.zone_id
  name    = each.value.zone
  type    = "NS"
  content = each.value.ns
  ttl     = 3600
  proxied = false
}

resource "cloudflare_dns_record" "acme_zone_ds" {
  for_each = local.acme_zones

  zone_id = local.zone_id
  name    = each.value.zone
  type    = "DS"
  ttl     = 3600
  proxied = false
  data = {
    key_tag     = tonumber(split(" ", each.value.ds)[0])
    algorithm   = tonumber(split(" ", each.value.ds)[1])
    digest_type = tonumber(split(" ", each.value.ds)[2])
    digest      = upper(split(" ", each.value.ds)[3])
  }

  depends_on = [cloudflare_dns_record.acme_zone_ns]
}
