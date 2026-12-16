locals {
  wan_ip_address = "192.168.1.42"
}

resource "routeros_ip_address" "wan" {
  address   = "${local.wan_ip_address}/24"
  interface = "ether8"
}

resource "routeros_ip_route" "default" {
  dst_address = "0.0.0.0/0"
  gateway     = "192.168.1.1"
}

resource "routeros_ip_dns" "set" {
  allow_remote_requests = true
  servers = [
    "2606:4700:4700::1111",
    "1.1.1.1",
    "2606:4700:4700::1001",
    "1.0.0.1",
  ]
}

resource "routeros_system_clock" "set" {
  time_zone_name = "America/New_York"
}

resource "routeros_system_ntp_client" "set" {
  enabled = true
  servers = ["time.cloudflare.com", "time.nist.gov"]
}

resource "routeros_ip_dns_record" "oobm_ax0_lan_axolotl_cloud_A" {
  type    = "A"
  name    = "oobm.ax0.lan.axolotl.cloud"
  address = "10.0.99.10"
  ttl     = "30s"
}

resource "routeros_ip_dns_record" "oobm_ax1_lan_axolotl_cloud_A" {
  type    = "A"
  name    = "oobm.ax1.lan.axolotl.cloud"
  address = "10.0.99.11"
  ttl     = "30s"
}

resource "routeros_ip_dns_record" "oobm_ax2_lan_axolotl_cloud_A" {
  type    = "A"
  name    = "oobm.ax2.lan.axolotl.cloud"
  address = "10.0.99.12"
  ttl     = "30s"
}

resource "routeros_ip_dns_record" "k8s_lan_axolotl_cloud_A_0" {
  type    = "A"
  name    = "k8s.lan.axolotl.cloud"
  address = "10.0.10.10"
  ttl     = "30s"
}

resource "routeros_ip_dns_record" "k8s_lan_axolotl_cloud_A_1" {
  type    = "A"
  name    = "k8s.lan.axolotl.cloud"
  address = "10.0.10.11"
  ttl     = "30s"
}

resource "routeros_ip_dns_record" "k8s_lan_axolotl_cloud_A_2" {
  type    = "A"
  name    = "k8s.lan.axolotl.cloud"
  address = "10.0.10.12"
  ttl     = "30s"
}

# Split-horizon DNS
resource "routeros_ip_dns_record" "axolotl_cloud_FWD" {
  type       = "FWD"
  regexp     = "^[^.]+\\.axolotl\\.cloud$"
  forward_to = "10.0.11.53"
}

resource "routeros_interface_bridge" "bridge1" {
  name           = "bridge1"
  frame_types    = "admit-only-vlan-tagged"
  vlan_filtering = true
}

resource "routeros_interface_bridge_vlan" "common" {
  bridge   = routeros_interface_bridge.bridge1.name
  vlan_ids = [var.vlans.common]
  tagged   = [routeros_interface_bridge.bridge1.name]
}

resource "routeros_interface_vlan" "common" {
  interface = routeros_interface_bridge.bridge1.name
  name      = "COMMON"
  vlan_id   = var.vlans.common
}

resource "routeros_ip_address" "common" {
  address   = "10.0.1.1/24"
  interface = routeros_interface_vlan.common.name
}

resource "routeros_interface_bridge_port" "ether2" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.common
  interface   = "ether2"
  frame_types = "admit-only-untagged-and-priority-tagged"
}

resource "routeros_interface_bridge_port" "ether3" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.common
  interface   = "ether3"
  frame_types = "admit-only-untagged-and-priority-tagged"
}

resource "routeros_interface_bridge_port" "ether4" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.common
  interface   = "ether4"
  frame_types = "admit-only-untagged-and-priority-tagged"
}

resource "routeros_ip_pool" "dhcp_common" {
  name   = "DHCP_COMMON"
  ranges = ["10.0.1.2-10.0.1.254"]
}

resource "routeros_ip_dhcp_server_network" "common" {
  address    = "10.0.1.0/24"
  gateway    = "10.0.1.1"
  dns_server = ["10.0.1.1"]
}

resource "routeros_ip_dhcp_server" "common" {
  address_pool = routeros_ip_pool.dhcp_common.name
  interface    = routeros_interface_vlan.common.name
  name         = "DHCP_COMMON"
}

resource "routeros_interface_bridge_port" "sfp-sfpplus1" {
  bridge      = routeros_interface_bridge.bridge1.name
  interface   = "sfp-sfpplus1"
  frame_types = "admit-only-vlan-tagged"
}

resource "routeros_interface_bridge_vlan" "cluster" {
  bridge   = routeros_interface_bridge.bridge1.name
  vlan_ids = [var.vlans.cluster]
  tagged = [
    routeros_interface_bridge.bridge1.name,
    routeros_interface_bridge_port.sfp-sfpplus1.interface,
  ]
}

resource "routeros_interface_vlan" "cluster" {
  interface = routeros_interface_bridge.bridge1.name
  name      = "CLUSTER"
  vlan_id   = var.vlans.cluster
}

resource "routeros_ip_address" "cluster" {
  address   = "10.0.10.1/24"
  interface = routeros_interface_vlan.cluster.name
}

resource "routeros_interface_bridge_vlan" "mgmt" {
  bridge   = routeros_interface_bridge.bridge1.name
  vlan_ids = [var.vlans.mgmt]
  tagged = [
    routeros_interface_bridge.bridge1.name,
    routeros_interface_bridge_port.sfp-sfpplus1.interface,
  ]
}

resource "routeros_interface_vlan" "mgmt" {
  interface = routeros_interface_bridge.bridge1.name
  name      = "MGMT"
  vlan_id   = var.vlans.mgmt
}

resource "routeros_ip_address" "mgmt" {
  address   = "10.0.0.1/24"
  interface = routeros_interface_vlan.mgmt.name
}

# Split-horizon bridging prevents direct L2 traffic between the three NanoKVM
# ports while allowing each port to reach bridge1 (the router, horizon=none).
# Disables hardware offload only on ether5-7, where all allowed traffic goes to
# the router CPU anyway; ether2-4 and sfp-sfpplus1 stay hardware-offloaded.
resource "routeros_interface_bridge_port" "ether5" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.oobm
  interface   = "ether5"
  frame_types = "admit-only-untagged-and-priority-tagged"
  horizon     = "1"
}

resource "routeros_interface_bridge_port" "ether6" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.oobm
  interface   = "ether6"
  frame_types = "admit-only-untagged-and-priority-tagged"
  horizon     = "1"
}

resource "routeros_interface_bridge_port" "ether7" {
  bridge      = routeros_interface_bridge.bridge1.name
  pvid        = var.vlans.oobm
  interface   = "ether7"
  frame_types = "admit-only-untagged-and-priority-tagged"
  horizon     = "1"
}

resource "routeros_interface_bridge_vlan" "oobm" {
  bridge   = routeros_interface_bridge.bridge1.name
  vlan_ids = [var.vlans.oobm]
  tagged   = [routeros_interface_bridge.bridge1.name]
}

resource "routeros_interface_vlan" "oobm" {
  interface = routeros_interface_bridge.bridge1.name
  name      = "OOBM"
  vlan_id   = var.vlans.oobm
}

resource "routeros_ip_address" "oobm" {
  address   = "10.0.99.1/24"
  interface = routeros_interface_vlan.oobm.name
}

resource "routeros_ip_pool" "dhcp_oobm" {
  name   = "DHCP_OOBM"
  ranges = ["10.0.99.10-10.0.99.99"]
}

resource "routeros_ip_dhcp_server_network" "oobm" {
  address    = "10.0.99.0/24"
  gateway    = "10.0.99.1"
  dns_server = ["10.0.99.1"]
}

resource "routeros_ip_dhcp_server" "oobm" {
  address_pool = routeros_ip_pool.dhcp_oobm.name
  interface    = routeros_interface_vlan.oobm.name
  name         = "DHCP_OOBM"
}

resource "routeros_ip_firewall_nat" "wan-srcnat-masq" {
  action        = "masquerade"
  chain         = "srcnat"
  out_interface = routeros_ip_address.wan.interface
}

resource "routeros_ip_firewall_nat" "wan-dstnat-443-tcp" {
  action       = "dst-nat"
  chain        = "dstnat"
  in_interface = routeros_ip_address.wan.interface
  port         = "443"
  protocol     = "tcp"
  to_addresses = "10.0.11.20"
}

resource "routeros_ip_firewall_filter" "rule-0010" {
  action           = "fasttrack-connection"
  chain            = "forward"
  connection_state = "established,related"
  hw_offload       = true
  comment          = "fast-track for established,related"
}

resource "routeros_ip_firewall_filter" "rule-0020" {
  action           = "accept"
  chain            = "forward"
  connection_state = "established,related"
  comment          = "accept established,related"
}

resource "routeros_ip_firewall_filter" "rule-0030" {
  action           = "drop"
  chain            = "forward"
  connection_state = "invalid"
  comment          = "drop invalid"
}

resource "routeros_ip_firewall_filter" "rule-0040" {
  action               = "drop"
  chain                = "forward"
  connection_state     = "new"
  connection_nat_state = "!dstnat"
  in_interface         = routeros_ip_address.wan.interface
  comment              = "drop access to clients behind NAT from WAN"
}

resource "routeros_ip_firewall_addr_list" "oobm-updates" {
  list    = "OOBM_UPDATES"
  address = "cdn.sipeed.com"
  comment = "NanoKVM update host"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0010" {
  action            = "accept"
  chain             = "forward"
  in_interface_list = routeros_interface_list.netmgmt.name
  out_interface     = routeros_interface_vlan.oobm.name
  dst_address       = "10.0.99.0/24"
  protocol          = "tcp"
  dst_port          = "443"
  comment           = "accept HTTPS to OOBM from NETMGMT"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0020" {
  action        = "accept"
  chain         = "forward"
  in_interface  = routeros_interface_veth.cloudflared.name
  src_address   = "172.31.255.2"
  out_interface = routeros_interface_vlan.oobm.name
  dst_address   = "10.0.99.0/24"
  protocol      = "tcp"
  dst_port      = "443"
  comment       = "accept HTTPS to OOBM from Cloudflare One"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0030" {
  action        = "accept"
  chain         = "forward"
  in_interface  = routeros_interface_vlan.cluster.name
  src_address   = "10.0.10.0/24"
  out_interface = routeros_interface_vlan.oobm.name
  dst_address   = "10.0.99.0/24"
  protocol      = "tcp"
  dst_port      = "443"
  comment       = "accept HTTPS to OOBM from Kubernetes nodes"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0040" {
  action        = "drop"
  chain         = "forward"
  out_interface = routeros_interface_vlan.oobm.name
  comment       = "drop everything else to OOBM"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0050" {
  action        = "accept"
  chain         = "forward"
  in_interface  = routeros_interface_vlan.oobm.name
  out_interface = routeros_ip_address.wan.interface
  protocol      = "udp"
  dst_port      = "123"
  comment       = "accept NTP from OOBM to WAN"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0060" {
  action           = "accept"
  chain            = "forward"
  in_interface     = routeros_interface_vlan.oobm.name
  out_interface    = routeros_ip_address.wan.interface
  dst_address_list = routeros_ip_firewall_addr_list.oobm-updates.list
  protocol         = "tcp"
  dst_port         = "443"
  comment          = "accept HTTPS from OOBM to NanoKVM update host"
}

resource "routeros_ip_firewall_filter" "oobm-forward-rule-0070" {
  action       = "drop"
  chain        = "forward"
  in_interface = routeros_interface_vlan.oobm.name
  comment      = "drop everything else from OOBM"
}

resource "routeros_ip_firewall_filter" "wan-input-rule-0010" {
  action           = "accept"
  chain            = "input"
  connection_state = "established,related,untracked"
  comment          = "accept established,related,untracked"
}

resource "routeros_ip_firewall_filter" "wan-input-rule-0020" {
  action           = "drop"
  chain            = "input"
  connection_state = "invalid"
  comment          = "drop invalid"
}

resource "routeros_ip_firewall_filter" "wan-input-rule-0030" {
  action       = "accept"
  chain        = "input"
  in_interface = routeros_ip_address.wan.interface
  protocol     = "icmp"
  comment      = "accept ICMP from WAN"
}

resource "routeros_ip_firewall_filter" "wan-input-rule-0031" {
  action       = "accept"
  chain        = "input"
  in_interface = routeros_ip_address.wan.interface
  protocol     = "icmpv6"
  comment      = "accept ICMPv6 from WAN"
}

resource "routeros_ip_firewall_filter" "wan-input-rule-0040" {
  action       = "drop"
  chain        = "input"
  in_interface = routeros_ip_address.wan.interface
  comment      = "drop everything else"
}

resource "routeros_ip_firewall_filter" "oobm-input-rule-0010" {
  action       = "accept"
  chain        = "input"
  in_interface = routeros_interface_vlan.oobm.name
  dst_address  = "10.0.99.1"
  protocol     = "udp"
  dst_port     = "53"
  comment      = "accept DNS (UDP) from OOBM"
}

resource "routeros_ip_firewall_filter" "oobm-input-rule-0020" {
  action       = "accept"
  chain        = "input"
  in_interface = routeros_interface_vlan.oobm.name
  dst_address  = "10.0.99.1"
  protocol     = "tcp"
  dst_port     = "53"
  comment      = "accept DNS (TCP) from OOBM"
}

resource "routeros_ip_firewall_filter" "oobm-input-rule-0030" {
  action       = "accept"
  chain        = "input"
  in_interface = routeros_interface_vlan.oobm.name
  protocol     = "udp"
  src_port     = "68"
  dst_port     = "67"
  comment      = "accept DHCP from OOBM"
}

resource "routeros_ip_firewall_filter" "oobm-input-rule-0040" {
  action       = "drop"
  chain        = "input"
  in_interface = routeros_interface_vlan.oobm.name
  comment      = "drop everything else from OOBM"
}

# Keep firewall filter rules in evaluation order across applies, since OpenTofu
# creates independent filter resources concurrently.
resource "routeros_move_items" "firewall-filter" {
  resource_path = "/ip/firewall/filter"
  sequence = [
    routeros_ip_firewall_filter.rule-0010.id,
    routeros_ip_firewall_filter.rule-0020.id,
    routeros_ip_firewall_filter.rule-0030.id,
    routeros_ip_firewall_filter.rule-0040.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0010.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0020.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0030.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0040.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0050.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0060.id,
    routeros_ip_firewall_filter.oobm-forward-rule-0070.id,
    routeros_ip_firewall_filter.wan-input-rule-0010.id,
    routeros_ip_firewall_filter.wan-input-rule-0020.id,
    routeros_ip_firewall_filter.wan-input-rule-0030.id,
    routeros_ip_firewall_filter.wan-input-rule-0031.id,
    routeros_ip_firewall_filter.wan-input-rule-0040.id,
    routeros_ip_firewall_filter.oobm-input-rule-0010.id,
    routeros_ip_firewall_filter.oobm-input-rule-0020.id,
    routeros_ip_firewall_filter.oobm-input-rule-0030.id,
    routeros_ip_firewall_filter.oobm-input-rule-0040.id,
  ]
}

# RouterOS enables IPv6 link-local addresses and a default interface=all ND
# entry automatically. Override ND on OOBM so the router does not advertise
# itself or DNS over IPv6, and drop all IPv6 traffic on OOBM so hosts cannot
# bypass the IPv4 rules via link-local addresses or future IPv6 routing.
resource "routeros_ipv6_neighbor_discovery" "oobm" {
  interface             = routeros_interface_vlan.oobm.name
  ra_lifetime           = "none"
  advertise_dns         = false
  advertise_mac_address = false
  comment               = "do not advertise router or DNS on OOBM"
}

resource "routeros_ipv6_firewall_filter" "oobm-ipv6-forward-to" {
  action        = "drop"
  chain         = "forward"
  out_interface = routeros_interface_vlan.oobm.name
  comment       = "drop IPv6 to OOBM"
}

resource "routeros_ipv6_firewall_filter" "oobm-ipv6-forward-from" {
  action       = "drop"
  chain        = "forward"
  in_interface = routeros_interface_vlan.oobm.name
  comment      = "drop IPv6 from OOBM"
}

resource "routeros_ipv6_firewall_filter" "oobm-ipv6-input" {
  action       = "drop"
  chain        = "input"
  in_interface = routeros_interface_vlan.oobm.name
  comment      = "drop IPv6 from OOBM to router"
}

resource "routeros_ipv6_firewall_filter" "oobm-ipv6-output" {
  action        = "drop"
  chain         = "output"
  out_interface = routeros_interface_vlan.oobm.name
  comment       = "drop IPv6 from router to OOBM"
}

resource "routeros_interface_list" "netmgmt" {
  name = "NETMGMT"
}

resource "routeros_interface_list_member" "netmgmt-common" {
  list      = routeros_interface_list.netmgmt.name
  interface = routeros_interface_vlan.common.name
}

resource "routeros_interface_list_member" "netmgmt-mgmt" {
  list      = routeros_interface_list.netmgmt.name
  interface = routeros_interface_vlan.mgmt.name
}

resource "routeros_tool_mac_server" "set" {
  allowed_interface_list = routeros_interface_list.netmgmt.name
}

resource "routeros_tool_mac_server_winbox" "set" {
  allowed_interface_list = routeros_interface_list.netmgmt.name
}

resource "routeros_ip_neighbor_discovery_settings" "set" {
  discover_interface_list = routeros_interface_list.netmgmt.name
}

resource "routeros_ip_service" "ftp" {
  numbers  = "ftp"
  port     = 21
  disabled = true
}

resource "routeros_ip_service" "telnet" {
  numbers  = "telnet"
  port     = 23
  disabled = true
}

resource "routeros_tool_bandwidth_server" "set" {
  enabled = false
}

resource "routeros_ip_ssh_server" "set" {
  strong_crypto = true
}

resource "routeros_routing_bgp_template" "default" {
  name      = "default"
  as        = "64512"
  router_id = "10.0.10.1"
}

resource "routeros_routing_bgp_connection" "axolotl-0" {
  name           = "axolotl-0"
  as             = routeros_routing_bgp_template.default.as
  router_id      = routeros_routing_bgp_template.default.router_id
  keepalive_time = "3s"
  hold_time      = "9s"
  templates      = [routeros_routing_bgp_template.default.name]
  local {
    role = "ebgp"
  }
  remote {
    address = "10.0.10.10/32"
  }
}

resource "routeros_routing_bgp_connection" "axolotl-1" {
  name           = "axolotl-1"
  as             = routeros_routing_bgp_template.default.as
  router_id      = routeros_routing_bgp_template.default.router_id
  keepalive_time = "3s"
  hold_time      = "9s"
  templates      = [routeros_routing_bgp_template.default.name]
  local {
    role = "ebgp"
  }
  remote {
    address = "10.0.10.11/32"
  }
}

resource "routeros_routing_bgp_connection" "axolotl-2" {
  name           = "axolotl-2"
  as             = routeros_routing_bgp_template.default.as
  router_id      = routeros_routing_bgp_template.default.router_id
  keepalive_time = "3s"
  hold_time      = "9s"
  templates      = [routeros_routing_bgp_template.default.name]
  local {
    role = "ebgp"
  }
  remote {
    address = "10.0.10.12/32"
  }
}

# Mount disks by filesystem label: the USB stick's slot (usb1, usb2, ...) can change across power
# cycles, but its partition is labeled "containers".
resource "routeros_disk_settings" "set" {
  default_mount_point_template = "[fs-label]"
}

resource "routeros_container_config" "config" {
  registry_url = "https://registry-1.docker.io"
  tmpdir       = "containers/tmp"
}

resource "routeros_interface_veth" "cloudflared" {
  name    = "veth-cloudflared"
  address = "172.31.255.2/30"
  gateway = "172.31.255.1"
}

resource "routeros_ip_address" "cloudflared" {
  address   = "172.31.255.1/30"
  interface = routeros_interface_veth.cloudflared.name
}

resource "routeros_container_envs" "cloudflared-token" {
  name  = "cloudflared"
  key   = "TUNNEL_TOKEN"
  value = var.cloudflared_tunnel_token
}

resource "routeros_container" "cloudflared" {
  remote_image  = "cloudflare/cloudflared:2026.12.0-arm64"
  interface     = routeros_interface_veth.cloudflared.name
  envlist       = routeros_container_envs.cloudflared-token.name
  cmd           = "tunnel run"
  root_dir      = "containers/cloudflared"
  hostname      = "cloudflared"
  dns           = "172.31.255.1"
  logging       = true
  start_on_boot = true
  running       = true

  depends_on = [
    routeros_container_config.config,
    routeros_ip_address.cloudflared,
  ]
}

# RouterOS doesn't restart a stopped container. cloudflared exits if it can't reach Cloudflare
# at boot (e.g. WAN still coming up after a power outage), so start it whenever it isn't running.
resource "routeros_system_scheduler" "cloudflared-watchdog" {
  name       = "cloudflared-watchdog"
  start_time = "startup"
  interval   = "1m"
  on_event   = ":do { /container start [find where interface=\"${routeros_interface_veth.cloudflared.name}\"] } on-error={}"
}

resource "routeros_ip_cloud" "set" {
  ddns_enabled         = "yes"
  ddns_update_interval = "1m"
}
