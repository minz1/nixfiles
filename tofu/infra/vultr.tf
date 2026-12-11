locals {
  vultr_rules = {
    ssh-v6         = { ip_type = "v6", protocol = "tcp", port = "22", notes = "" }
    http-v6        = { ip_type = "v6", protocol = "tcp", port = "80", notes = "" }
    https-v6       = { ip_type = "v6", protocol = "tcp", port = "443", notes = "" }
    ssh-v4         = { ip_type = "v4", protocol = "tcp", port = "22", notes = "" }
    http-v4        = { ip_type = "v4", protocol = "tcp", port = "80", notes = "" }
    https-v4       = { ip_type = "v4", protocol = "tcp", port = "443", notes = "" }
    wireguard-v4   = { ip_type = "v4", protocol = "udp", port = "51820", notes = "Wireguard" }
    wireguard-v6   = { ip_type = "v6", protocol = "udp", port = "51820", notes = "Wireguard" }
    minecraft      = { ip_type = "v4", protocol = "tcp", port = "25565", notes = "Minecraft" }
    bedrock        = { ip_type = "v4", protocol = "udp", port = "19132", notes = "Bedrock (UDP)" }
    monifactory    = { ip_type = "v4", protocol = "tcp", port = "25566", notes = "Monifactory" }
    factorio       = { ip_type = "v4", protocol = "udp", port = "34197", notes = "Factorio" }
    terraria       = { ip_type = "v4", protocol = "tcp", port = "7777", notes = "Terraria" }
    hytale         = { ip_type = "v4", protocol = "udp", port = "5520", notes = "Hytale" }
    wireguard-edge = { ip_type = "v4", protocol = "udp", port = "51821", notes = "" }
    fluxer-tcp     = { ip_type = "v4", protocol = "tcp", port = "7881", notes = "Fluxer" }
    fluxer-udp     = { ip_type = "v4", protocol = "udp", port = "7882", notes = "Fluxer" }
  }
}

resource "vultr_firewall_group" "shared" {
  description = "minz-firewall-1"
}

resource "vultr_firewall_rule" "shared" {
  for_each = local.vultr_rules

  firewall_group_id = vultr_firewall_group.shared.id
  ip_type           = each.value.ip_type
  protocol          = each.value.protocol
  subnet            = each.value.ip_type == "v4" ? "0.0.0.0" : "::"
  subnet_size       = 0
  port              = each.value.port
  notes             = each.value.notes
}

resource "vultr_instance" "hub" {
  label             = "minz-vultr-nix-0"
  hostname          = "minz-vultr-nix-0"
  region            = "ord"
  plan              = "vc2-1c-2gb"
  os_id             = 2284
  backups           = "disabled"
  firewall_group_id = vultr_firewall_group.shared.id

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [os_id, app_id, image_id, snapshot_id, script_id, iso_id, user_data, ssh_key_ids, user_scheme, activation_email, ddos_protection, enable_ipv6, vpc_ids]
  }
}

resource "vultr_instance" "edge" {
  label             = "minz-vultr-nix-1"
  hostname          = "minz-vultr-0"
  region            = "ord"
  plan              = "vhp-1c-2gb-amd"
  os_id             = 2284
  backups           = "disabled"
  firewall_group_id = vultr_firewall_group.shared.id

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [os_id, app_id, image_id, snapshot_id, script_id, iso_id, user_data, ssh_key_ids, user_scheme, activation_email, ddos_protection, enable_ipv6, vpc_ids]
  }
}
