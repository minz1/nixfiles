# Existing bridge (imported once); only the ACL default actions are managed here.
resource "incus_network" "incusbr0" {
  name = "incusbr0"
  config = {
    "security.acls.default.egress.action"  = "reject"
    "security.acls.default.ingress.action" = "reject"
    # network-level logged is a verified no-op on Incus 7.0.1; use the NIC-device override in vms.tf instead
  }
}

locals {
  incus_bridge_subnet = var.fleet.networks.incus_bridge.subnet
  mgmt_subnet         = var.fleet.networks.mgmt.subnet
  edge_subnet         = var.fleet.networks.edge.subnet
  authentik_ip        = local.all_nodes[var.fleet.services.authentik.host].networks.incus_bridge.ip
  services_ip         = local.all_nodes[var.fleet.services["services-caddy"].host].networks.incus_bridge.ip
  pki_ip              = local.all_nodes[var.fleet.services["step-ca"].host].networks.incus_bridge.ip
  admin_ips           = join(",", [for v in values(local.all_nodes) : v.networks.mgmt.ip if contains(v.roles, "admin-client")])
  ports               = { for k, v in var.fleet.services : k => tostring(v.port) }
  edge_public_ip      = split(":", local.all_nodes["minz-vultr-nix-1"].networks.edge.endpoint)[0]

  common_ingress = [
    {
      action           = "allow"
      source           = local.admin_ips
      destination_port = "22"
      protocol         = "tcp"
      description      = "SSH from admin clients"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = "${local.pki_ip}/32"
      destination_port = "80"
      protocol         = "tcp"
      description      = "ACME HTTP-01 challenge"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination_port = tostring(var.fleet.hostPorts["node-exporter"])
      protocol         = "tcp"
      description      = "Prometheus node_exporter"
      state            = "enabled"
    },
    {
      action           = "reject"
      protocol         = "udp"
      destination      = "224.0.0.251"
      destination_port = "5353"
      description      = "Suppress media-0 mDNS multicast (unlogged)"
      state            = "enabled"
    },
    {
      action      = "reject"
      protocol    = "icmp6"
      icmp_type   = "143"
      description = "Suppress MLDv2 multicast listener reports (unlogged)"
      state       = "enabled"
    },
  ]

  # Shared egress rules: bridge-internal traffic, plus each guest's own outbound MLDv2 report (which hits its egress list, not ingress).
  common_egress = [
    {
      action      = "allow"
      destination = local.incus_bridge_subnet
      description = "Bridge-internal traffic"
      state       = "enabled"
    },
    {
      action      = "reject"
      protocol    = "icmp6"
      icmp_type   = "143"
      description = "Suppress MLDv2 multicast listener reports (unlogged)"
      state       = "enabled"
    },
  ]

  ipv4_only_https_egress = [
    {
      action           = "reject"
      destination      = "2000::/3"
      destination_port = "443"
      protocol         = "tcp"
      description      = "Suppress global IPv6 HTTPS attempts from IPv4-only guests (unlogged)"
      state            = "enabled"
    },
  ]

  vm_acl_map = merge({
    "minz-pki-0"       = incus_network_acl.pki.name
    "minz-obs-0"       = incus_network_acl.obs.name
    "minz-authentik-0" = incus_network_acl.authentik.name
    "minz-services-0"  = incus_network_acl.services.name
    "minz-game-0"      = incus_network_acl.game.name
    "minz-attic-0"     = incus_network_acl.attic.name
    "minz-git-0"       = incus_network_acl.forgejo.name
    "minz-unifi-0"     = incus_network_acl.unifi.name
    "minz-broker-0"    = incus_network_acl.broker.name
    }, {
    for n, v in local.all_nodes : n => incus_network_acl.runner.name if contains(v.roles, "ci-runner")
  })

  container_acl_map = {
    "minz-media-0" = incus_network_acl.media.name
  }

  # IPv4 minus private/reserved ranges (0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12,
  # 192.168/16, 224/4, 240/4). Incus evaluates reject before allow, so "internet but not internal"
  # has to be an allow-list. Generated with Python's ipaddress.address_exclude.
  public_ipv4 = [
    "1.0.0.0/8",
    "2.0.0.0/7",
    "4.0.0.0/6",
    "8.0.0.0/7",
    "11.0.0.0/8",
    "12.0.0.0/6",
    "16.0.0.0/4",
    "32.0.0.0/3",
    "64.0.0.0/3",
    "96.0.0.0/6",
    "100.0.0.0/10",
    "100.128.0.0/9",
    "101.0.0.0/8",
    "102.0.0.0/7",
    "104.0.0.0/5",
    "112.0.0.0/5",
    "120.0.0.0/6",
    "124.0.0.0/7",
    "126.0.0.0/8",
    "128.0.0.0/3",
    "160.0.0.0/5",
    "168.0.0.0/8",
    "169.0.0.0/9",
    "169.128.0.0/10",
    "169.192.0.0/11",
    "169.224.0.0/12",
    "169.240.0.0/13",
    "169.248.0.0/14",
    "169.252.0.0/15",
    "169.255.0.0/16",
    "170.0.0.0/7",
    "172.0.0.0/12",
    "172.32.0.0/11",
    "172.64.0.0/10",
    "172.128.0.0/9",
    "173.0.0.0/8",
    "174.0.0.0/7",
    "176.0.0.0/4",
    "192.0.0.0/9",
    "192.128.0.0/11",
    "192.160.0.0/13",
    "192.169.0.0/16",
    "192.170.0.0/15",
    "192.172.0.0/14",
    "192.176.0.0/12",
    "192.192.0.0/10",
    "193.0.0.0/8",
    "194.0.0.0/7",
    "196.0.0.0/6",
    "200.0.0.0/5",
    "208.0.0.0/4",
  ]
}

resource "incus_network_acl" "pki" {
  name        = "pki"
  description = "minz-pki-0: bridge-internal egress + HTTP-01 to WG hosts"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      destination_port = local.ports["step-ca"]
      protocol         = "tcp"
      description      = "step-ca ACME directory"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, [
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = "80"
      protocol         = "tcp"
      description      = "HTTP-01 ACME validation to WG hosts"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
  ])
}

# services-0: serves ntfy HTTPS; mendarr needs HTTPS egress to Discord and LLM APIs.
resource "incus_network_acl" "services" {
  name        = "services"
  description = "minz-services-0: bridge-internal egress + HTTPS for mendarr"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      destination_port = local.ports["services-caddy"]
      protocol         = "tcp"
      description      = "Caddy HTTPS"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, local.ipv4_only_https_egress, [
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "443"
      protocol         = "tcp"
      description      = "HTTPS egress for Discord and LLM APIs (mendarr)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
  ])
}

# obs-0: bridge egress + node_exporter scraping of WG hosts.
resource "incus_network_acl" "obs" {
  name        = "obs"
  description = "minz-obs-0: bridge-internal egress + node_exporter scraping of WG hosts"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      source           = local.edge_subnet
      destination_port = local.ports.grafana
      protocol         = "tcp"
      description      = "Grafana HTTPS+mTLS (proxied by edge Caddy)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination_port = local.ports.loki
      protocol         = "tcp"
      description      = "Loki HTTPS push from fleet Alloy agents"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.edge_subnet
      destination_port = local.ports["metrics-write"]
      protocol         = "tcp"
      description      = "VictoriaMetrics remote_write from edge Alloy (mTLS)"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, local.ipv4_only_https_egress, [
    {
      action           = "allow"
      destination      = "${local.edge_public_ip}/32"
      destination_port = "22"
      protocol         = "tcp"
      description      = "Blackbox SSH banner probe of git.minz1.com via the edge"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = tostring(var.fleet.hostPorts["node-exporter"])
      protocol         = "tcp"
      description      = "node_exporter scraping of WG hosts"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "443"
      protocol         = "tcp"
      description      = "HTTPS egress for Grafana dashboard imports"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "587"
      protocol         = "tcp"
      description      = "SMTP egress for Grafana alert email via Resend"
      state            = "enabled"
    },
    {
      action      = "allow"
      destination = join(",", var.fleet.tunnelEndpoints)
      protocol    = "icmp4"
      icmp_type   = "8"
      description = "Tunnel loss probe: ICMP echo to the WireGuard tunnel endpoints"
      state       = "enabled"
    },
  ])
}

# game-0: Minecraft server + RCON for whitelist sync from edge.
resource "incus_network_acl" "game" {
  name        = "game"
  description = "minz-game-0: Minecraft + RCON from edge; 443 egress"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      source           = local.edge_subnet
      destination_port = local.ports.minecraft
      protocol         = "tcp"
      description      = "Minecraft from Velocity (wg1 edge)"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.mgmt_subnet
      destination_port = local.ports.minecraft
      protocol         = "tcp"
      description      = "Minecraft direct access from mgmt WireGuard"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.authentik_ip
      destination_port = local.ports["game-caddy"]
      protocol         = "tcp"
      description      = "whitelist-sync webhook from Authentik"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = "${local.all_nodes["minz-vultr-nix-1"].networks.edge.ip}/32,${local.all_nodes["minz-vultr-nix-1"].networks.mgmt.ip}/32"
      destination_port = local.ports["game-caddy"]
      protocol         = "tcp"
      description      = "Whitelist pull from the edge (mTLS)"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, [
    {
      action           = "allow"
      protocol         = "tcp"
      destination_port = "443"
      description      = "HTTPS egress via Caddy forward proxy (allowlisted hosts only)"
      state            = "enabled"
    },
    {
      # unlogged reject, matched before the logged default — ~215k/day of Minecraft LAN discovery noise
      action           = "reject"
      protocol         = "udp"
      destination_port = "4445"
      description      = "Suppress Minecraft LAN discovery multicast (unlogged)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
  ])
}

# runner-0: CI job runner — needs real internet (nix builds, gitleaks, git.minz1.com).
resource "incus_network_acl" "runner" {
  name        = "runner"
  description = "minz-runner-0: bridge-internal egress + full HTTP/HTTPS egress (git.minz1.com, nix builds, apt)"

  ingress = local.common_ingress

  egress = concat(local.common_egress, local.ipv4_only_https_egress, [
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "443"
      protocol         = "tcp"
      description      = "HTTPS egress for nix builds (cache.nixos.org) and CI tool fetches"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "80"
      protocol         = "tcp"
      description      = "HTTP egress for apt (Ubuntu's default archive mirrors)"
      state            = "enabled"
    },
  ])
}

resource "incus_network_acl" "attic" {
  name        = "attic"
  description = "minz-attic-0: HTTPS cache ingress, bridge-internal egress"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      destination_port = local.ports.attic
      protocol         = "tcp"
      description      = "Caddy HTTPS (Attic cache)"
      state            = "enabled"
    },
  ])

  egress = local.common_egress
}

# authentik-0: serves HTTPS (OIDC/forward-auth) and LDAPS; sends SMTP via Resend.
resource "incus_network_acl" "authentik" {
  name        = "authentik"
  description = "minz-authentik-0: bridge-internal egress + SMTP for email"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      destination_port = local.ports.authentik
      protocol         = "tcp"
      description      = "Authentik HTTPS"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = join(",", [local.incus_bridge_subnet, local.mgmt_subnet, local.edge_subnet])
      destination_port = local.ports["authentik-oidc"]
      protocol         = "tcp"
      description      = "OIDC backchannel for fleet hosts"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination_port = local.ports["authentik-ldaps"]
      protocol         = "tcp"
      description      = "Authentik LDAPS"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, [
    {
      action           = "allow"
      destination      = "0.0.0.0/0,::/0"
      destination_port = "443"
      protocol         = "tcp"
      description      = "HTTPS egress for external APIs (Mojang UUID lookup, OAuth JWKS)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0,::/0"
      destination_port = "465,587"
      protocol         = "tcp"
      description      = "SMTP egress for Resend email delivery"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
  ])
}

# git-0: public Forgejo, reached only through the edge (HTTPS mTLS + SSH with PROXY v2, which trusts its peer).
resource "incus_network_acl" "forgejo" {
  name        = "forgejo"
  description = "minz-git-0: Forgejo HTTPS + SSH from the edge only"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      source           = local.edge_subnet
      destination_port = local.ports.git
      protocol         = "tcp"
      description      = "Forgejo HTTPS+mTLS (proxied by edge Caddy)"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.edge_subnet
      destination_port = local.ports["git-ssh"]
      protocol         = "tcp"
      description      = "Forgejo SSH with PROXY v2 (edge caddy-l4)"
      state            = "enabled"
    },
  ])

  # No bridge-wide rule: git-0 serves the internet and runs CI-facing code, so it reaches only what it needs.
  # DNS/DHCP/RA to the bridge gateway are allowed implicitly by Incus.
  egress = [
    {
      action      = "reject"
      protocol    = "icmp6"
      icmp_type   = "143"
      description = "Suppress MLDv2 multicast listener reports (unlogged)"
      state       = "enabled"
    },
    {
      action           = "allow"
      destination      = local.all_nodes["minz-home-nix-0"].networks.incus_bridge.ip
      destination_port = "123"
      protocol         = "udp"
      description      = "NTP from the Incus host"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.all_nodes[var.fleet.services["step-ca"].host].networks.incus_bridge.ip
      destination_port = local.ports["step-ca"]
      protocol         = "tcp"
      description      = "ACME for the internal cert (step-ca)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.all_nodes[var.fleet.services.loki.host].networks.incus_bridge.ip
      destination_port = local.ports.loki
      protocol         = "tcp"
      description      = "Alloy log push to Loki"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.all_nodes[var.fleet.services.attic.host].networks.incus_bridge.ip
      destination_port = local.ports.attic
      protocol         = "tcp"
      description      = "Nix substituter (Attic)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.authentik_ip}/32"
      destination_port = local.ports["authentik-oidc"]
      protocol         = "tcp"
      description      = "OIDC and opkssh to minz-authentik-0 over incusbr0"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.all_nodes[var.fleet.services["crowdsec-lapi"].host].networks.edge.ip}/32"
      destination_port = local.ports["crowdsec-lapi"]
      protocol         = "tcp"
      description      = "CrowdSec agent to the edge LAPI over wg1"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0,::/0"
      destination_port = "465,587"
      protocol         = "tcp"
      description      = "SMTP egress for Resend email delivery"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
  ]
}

# media-0: broad internet egress (debrid, indexers, metadata) but no reach into the fleet beyond
# the bridge and RustFS; all ingress goes through Caddy.
resource "incus_network_acl" "media" {
  name        = "media"
  description = "minz-media-0: internet egress + Caddy-only ingress"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      destination_port = local.ports["media-caddy"]
      protocol         = "tcp"
      description      = "Caddy HTTPS"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.services_ip
      destination_port = join(",", [local.ports["decypharr-ui"], local.ports["jellyfin-api"], local.ports["mendarr-agent"]])
      protocol         = "tcp"
      description      = "mendarr on services-0 via Caddy: decypharr, jellyfin, mendarr-agent"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = local.admin_ips
      destination_port = local.ports["decypharr-ui"]
      protocol         = "tcp"
      description      = "decypharr UI via Caddy, admin clients over WireGuard only"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, [
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
    {
      action      = "allow"
      destination = join(",", local.public_ipv4)
      description = "Public IPv4 internet"
      state       = "enabled"
    },
    {
      action      = "allow"
      destination = "2000::/3"
      description = "Public IPv6 internet"
      state       = "enabled"
    },
  ])
}

resource "incus_network_acl" "unifi" {
  name        = "unifi"
  description = "minz-unifi-0: bridge-internal egress, RustFS backups, HTTPS for AP firmware, admin UI from mgmt"

  ingress = concat(local.common_ingress, [
    {
      action           = "allow"
      source           = local.admin_ips
      destination_port = local.ports.unifi
      protocol         = "tcp"
      description      = "UniFi web UI from admin clients over WireGuard"
      state            = "enabled"
    },
  ])

  egress = concat(local.common_egress, local.ipv4_only_https_egress, [
    {
      action           = "allow"
      destination      = local.mgmt_subnet
      destination_port = local.ports.rustfs
      protocol         = "tcp"
      description      = "restic backups to RustFS on vultr-nix-0"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "0.0.0.0/0"
      destination_port = "443"
      protocol         = "tcp"
      description      = "HTTPS egress for Ubiquiti AP firmware updates"
      state            = "enabled"
    },
  ])
}

resource "incus_network_acl" "broker" {
  name        = "broker"
  description = "minz-broker-0: approval UI for admin clients and the phone, no bridge-wide rule"

  ingress = [
    {
      action           = "allow"
      source           = local.admin_ips
      destination_port = "22"
      protocol         = "tcp"
      description      = "SSH from admin clients"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = join(",", [local.admin_ips, local.all_nodes["minz-iphone"].networks.mgmt.ip])
      destination_port = local.ports["broker-ui"]
      protocol         = "tcp"
      description      = "Approval UI over WireGuard"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = "${local.all_nodes[var.fleet.services.loki.host].networks.incus_bridge.ip}/32"
      destination_port = local.ports["broker-ui"]
      protocol         = "tcp"
      description      = "Blackbox health probe from minz-obs-0"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = "${local.pki_ip}/32"
      destination_port = "80"
      protocol         = "tcp"
      description      = "ACME HTTP-01 challenge for the internal cert"
      state            = "enabled"
    },
    {
      action           = "allow"
      source           = "${local.all_nodes[var.fleet.services.loki.host].networks.incus_bridge.ip}/32"
      destination_port = tostring(var.fleet.hostPorts["node-exporter"])
      protocol         = "tcp"
      description      = "node_exporter scraping from minz-obs-0"
      state            = "enabled"
    },
    {
      action      = "reject"
      protocol    = "icmp6"
      icmp_type   = "143"
      description = "Suppress MLDv2 multicast listener reports (unlogged)"
      state       = "enabled"
    },
  ]

  egress = concat(local.ipv4_only_https_egress, [
    {
      action      = "reject"
      protocol    = "icmp6"
      icmp_type   = "143"
      description = "Suppress MLDv2 multicast listener reports (unlogged)"
      state       = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.all_nodes["minz-home-nix-0"].networks.incus_bridge.ip}/32"
      destination_port = "123"
      protocol         = "udp"
      description      = "NTP from the Incus host"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.pki_ip}/32"
      destination_port = local.ports["step-ca"]
      protocol         = "tcp"
      description      = "ACME for the internal cert (step-ca)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.authentik_ip}/32"
      destination_port = local.ports["authentik-oidc"]
      protocol         = "tcp"
      description      = "OIDC backchannel"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.services_ip}/32"
      destination_port = local.ports["services-caddy"]
      protocol         = "tcp"
      description      = "ntfy publish"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.all_nodes[var.fleet.services.loki.host].networks.incus_bridge.ip}/32"
      destination_port = local.ports.loki
      protocol         = "tcp"
      description      = "Alloy log push to Loki"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = "${local.all_nodes[var.fleet.services.attic.host].networks.incus_bridge.ip}/32"
      destination_port = local.ports.attic
      protocol         = "tcp"
      description      = "Nix substituter (Attic)"
      state            = "enabled"
    },
    {
      action           = "allow"
      destination      = join(",", local.public_ipv4)
      destination_port = "443"
      protocol         = "tcp"
      description      = "ACME and the challenge DNS API"
      state            = "enabled"
    },
  ])
}
