locals {
  vps_hosts = {
    hub  = "minz-vultr-nix-0"
    edge = "minz-vultr-nix-1"
  }

  vps_rules = merge(flatten([
    for role, host in local.vps_hosts : [
      for proto in ["tcp", "udp"] : {
        for pair in setproduct(var.fleet.publicFirewall[host][proto], ["v4", "v6"]) :
        "${role}-${proto}-${pair[0]}-${pair[1]}" => {
          role     = role
          protocol = proto
          port     = tostring(pair[0])
          ip_type  = pair[1]
        }
      }
    ]
  ])...)

}

resource "vultr_firewall_group" "host" {
  for_each = local.vps_hosts

  description = each.value
}

resource "vultr_firewall_rule" "host" {
  for_each = local.vps_rules

  firewall_group_id = vultr_firewall_group.host[each.value.role].id
  ip_type           = each.value.ip_type
  protocol          = each.value.protocol
  subnet            = each.value.ip_type == "v4" ? "0.0.0.0" : "::"
  subnet_size       = 0
  port              = each.value.port
  notes             = "nixos firewall of ${local.vps_hosts[each.value.role]}"
}

resource "vultr_instance" "hub" {
  label             = "minz-vultr-nix-0"
  hostname          = "minz-vultr-nix-0"
  region            = "ord"
  plan              = "vc2-1c-2gb"
  os_id             = 2284
  backups           = "disabled"
  firewall_group_id = vultr_firewall_group.host["hub"].id

  depends_on = [vultr_firewall_rule.host]

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [os_id, app_id, image_id, snapshot_id, script_id, iso_id, user_data, ssh_key_ids, user_scheme, activation_email, ddos_protection, enable_ipv6, vpc_ids]
  }
}

resource "vultr_ssh_key" "desktop" {
  name    = "minz-desktop"
  ssh_key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIADAHnr7vDTFOTcVsv66xtu7qBuGZJIdPo7uGsMiZXsZ emerytang@gmail.com minz-desktop 2026-11"
}

resource "vultr_instance" "edge" {
  label             = "minz-vultr-nix-1"
  hostname          = "minz-vultr-0"
  region            = "sjc"
  plan              = "vhp-1c-2gb-amd"
  os_id             = 2284
  enable_ipv6       = true
  ssh_key_ids       = [vultr_ssh_key.desktop.id]
  backups           = "disabled"
  firewall_group_id = vultr_firewall_group.host["edge"].id

  depends_on = [vultr_firewall_rule.host]

  lifecycle {
    prevent_destroy = true
    ignore_changes  = [os_id, app_id, image_id, snapshot_id, script_id, iso_id, user_data, ssh_key_ids, user_scheme, activation_email, ddos_protection, enable_ipv6, vpc_ids]
  }
}
