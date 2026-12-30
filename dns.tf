data "cloudflare_zone" "milanoid_net" {
  filter = {
    name = local.zone_name
  }
}

locals {
  zone_name = "milanoid.net"

  # Traefik's LoadBalancer answers on both node IPs via klipper-lb, so either
  # reaches the ingress; which one a record uses is historical, not meaningful.
  traefik_ip_hpmini01 = "192.168.1.231"
  traefik_ip_hpmini02 = "192.168.1.232"
}

# ---------------------------------------------------------------------------
# Cluster services behind the Traefik ingress.
#
# All unproxied: Cloudflare cannot proxy an RFC1918 address, and these names are
# only meant to resolve from the LAN/VPN.
# ---------------------------------------------------------------------------

locals {
  # subdomain => ingress node IP + Cloudflare record comment
  traefik_records = {
    "argo"            = { ip = local.traefik_ip_hpmini01, comment = "Argo Workflows" }
    "argocd"          = { ip = local.traefik_ip_hpmini01, comment = null }
    "bazarr"          = { ip = local.traefik_ip_hpmini01, comment = null }
    "chat"            = { ip = local.traefik_ip_hpmini01, comment = "Open WebUI, chat UI for the KServe models, LAN/VPN only (homelab-cluster: apps/base/open-webui)" }
    "dependencytrack" = { ip = local.traefik_ip_hpmini01, comment = "DependencyTrack via Traefik ingress (homelab-cluster: apps/base/dependencytrack)" }
    "grafana"         = { ip = local.traefik_ip_hpmini01, comment = "Internal IP of the Ingress service (Traefik) for Graphana." }
    "homarr"          = { ip = local.traefik_ip_hpmini02, comment = "Homarr" }
    "home-dashboard"  = { ip = local.traefik_ip_hpmini01, comment = "k3s Traefik ingress (homelab-cluster: apps/argocd/home-dashboard)" }
    "llama32-3b-llm"  = { ip = local.traefik_ip_hpmini01, comment = "KServe InferenceService llama32-3b, LAN/VPN only (homelab-cluster: apps/base/llm)" }
    "pihole"          = { ip = local.traefik_ip_hpmini02, comment = null }
    "prometheus"      = { ip = local.traefik_ip_hpmini01, comment = "Prometheus via Traefik ingress" }
    "prowlarr"        = { ip = local.traefik_ip_hpmini01, comment = null }
    "radarr"          = { ip = local.traefik_ip_hpmini01, comment = "radarr via traefik ingress" }
    "rollouts"        = { ip = local.traefik_ip_hpmini01, comment = "Argo Rollouts dashboard via Traefik ingress" }
    "sonarr"          = { ip = local.traefik_ip_hpmini01, comment = "Internal IP for Traefik service Sonarr" }
    "torrent"         = { ip = local.traefik_ip_hpmini01, comment = null }
  }
}

resource "cloudflare_dns_record" "traefik" {
  for_each = local.traefik_records

  zone_id = data.cloudflare_zone.milanoid_net.zone_id
  name    = "${each.key}.${local.zone_name}"
  type    = "A"
  content = each.value.ip
  ttl     = 1 # automatic
  proxied = false
  comment = each.value.comment
}

# ---------------------------------------------------------------------------
# Public hostnames served through Cloudflare tunnels.
#
# Proxied CNAMEs to <tunnel-uuid>.cfargotunnel.com — the tunnel itself is what
# reaches the cluster, so no origin IP is exposed.
# ---------------------------------------------------------------------------

locals {
  # subdomain => cloudflared tunnel UUID + Cloudflare record comment
  tunnel_records = {
    "jf"  = { tunnel_id = "98d4f567-4e8a-4a7d-a415-4a75e0b4889f", comment = null }
    "web" = { tunnel_id = "1adb981b-fce3-4a1c-bdf5-8466327ceac3", comment = "tunnel for webhosting" }
  }
}

resource "cloudflare_dns_record" "tunnel" {
  for_each = local.tunnel_records

  zone_id = data.cloudflare_zone.milanoid_net.zone_id
  name    = "${each.key}.${local.zone_name}"
  type    = "CNAME"
  content = "${each.value.tunnel_id}.cfargotunnel.com"
  ttl     = 1 # automatic; required to be 1 while proxied
  proxied = true
  comment = each.value.comment
}

# ---------------------------------------------------------------------------
# Hosts outside the k3s cluster: the NAS, Proxmox LXCs, and a cloud lab.
# ---------------------------------------------------------------------------

locals {
  # subdomain => address + Cloudflare record comment
  host_records = {
    "*.mercury"           = { ip = "4.208.18.120", comment = "Kubecraft (Kubernetes in the Cloud)" }
    "capa-argo"           = { ip = "127.0.0.1", comment = null }
    "capa-argocd"         = { ip = "127.0.0.1", comment = null }
    "jellyfin"            = { ip = "192.168.1.201", comment = null }
    "nas"                 = { ip = "192.168.1.36", comment = "Synology NAS" }
    "nexus"               = { ip = "192.168.1.204", comment = "Nexus running in LXC@proxmox" }
    "sonar"               = { ip = "192.168.1.203", comment = "sonar running as LXC on Proxmox" }
    "hpmini03"            = { ip = "10.160.0.1", comment = "Proxmox host, private VM bridge (via Tailscale)" }
    "praetorium.hpmini03" = { ip = "10.160.0.240", comment = "Rancher VM on hpmini03 (via Tailscale)" }
  }
}

resource "cloudflare_dns_record" "host" {
  for_each = local.host_records

  zone_id = data.cloudflare_zone.milanoid_net.zone_id
  name    = "${each.key}.${local.zone_name}"
  type    = "A"
  content = each.value.ip
  ttl     = 1 # automatic
  proxied = false
  comment = each.value.comment
}

# ---------------------------------------------------------------------------
# vpn: the WireGuard endpoint on the ASUS router, kept current by ddclient on
# hpmini01 (which reads the router's own address via `ssh asus curl ipify`).
#
# AAAA only, deliberately. The home sits behind O2 CGNAT — the router's WAN is
# 10.226.132.146 and 109.81.174.65 is a shared carrier address — so inbound IPv4
# cannot be made to work by any port forward. An A record here is worse than
# useless: clients resolve it in preference to the AAAA and then black-hole,
# which is exactly how this broke. IPv6 reaches the router directly.
#
# ddclient rewrites `content` whenever the ISP hands out a new prefix, so it is
# deliberately excluded from drift management — OpenTofu owns the TTL, proxy
# setting and comment, but never the address itself. The value committed here is
# only what was current at import time and will go stale; that is fine.
# ---------------------------------------------------------------------------

resource "cloudflare_dns_record" "vpn_aaaa" {
  zone_id = data.cloudflare_zone.milanoid_net.zone_id
  name    = "vpn.${local.zone_name}"
  type    = "AAAA"
  content = "2a00:1028:838a:1248:243f:5ea1:5f5f:4584"
  ttl     = 1 # automatic
  proxied = false
  comment = "Automatically updated by ddclient running on hpmini01."

  lifecycle {
    ignore_changes = [content]
  }
}

# home-dashboard was added standalone in #2; it belongs in the traefik map with
# every other ingress record.
moved {
  from = cloudflare_dns_record.home_dashboard
  to   = cloudflare_dns_record.traefik["home-dashboard"]
}
