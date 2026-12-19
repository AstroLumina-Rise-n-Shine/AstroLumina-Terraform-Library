# KVM VM Module
# dmacvicar/libvirt v0.9.x

terraform {
  required_providers {
    libvirt = {
      source = "dmacvicar/libvirt"
    }
  }
}

# libvirt domains have no native tags, so env/role/cluster travel as data:
# merged here, written into the guest at /etc/astrolumina-environment, and
# exposed through the labels output.
locals {
  common_labels = merge(var.tags, {
    Environment = var.environment
  })

  # Static networking must travel as a dedicated NoCloud `network-config`
  # file, not as a `network:` key inside user-data: when the datasource
  # supplies a network config (NoCloud's DHCP fallback), cloud-init ignores
  # the user-data key and the guest keeps the DHCP address instead of the
  # one pinned in Terraform. Matching by driver (not by kernel-assigned
  # name) keeps it valid for enp1s0, enp2s0 or ens3 alike.
  network_config = var.ipv4_address != "" && var.ipv4_gateway != "" ? local.static_network_config : null

  static_network_config = <<-EOF
version: 2
ethernets:
  uplink:
    match:
      driver: virtio_net
    dhcp4: no
    addresses:
      - ${var.ipv4_address}
    routes:
      - to: default
        via: ${var.ipv4_gateway}
    nameservers:
      addresses: [${join(", ", split(",", var.nameservers))}]
EOF
}

# ============================================================
# Cloud-Init Disk (generates config ISO)
# ============================================================
resource "libvirt_cloudinit_disk" "this" {
  name = "${var.vm_name}-cloudinit"

  network_config = local.network_config

  user_data = <<-EOF
#cloud-config
users:
  - name: ${var.ssh_username}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: users, admin, sudo
    home: /home/${var.ssh_username}
    shell: /bin/bash
    ssh_authorized_keys:
      - ${var.ssh_pub_key}
%{if var.ssh_password != ""}
    passwd: "${var.ssh_password}"
%{endif}

ssh_pwauth: ${var.ssh_password != "" ? "true" : "false"}
%{if var.host_share_path != ""}
bootcmd:
  - modprobe 9pnet_virtio
mounts:
  - ["${var.mount_tag}", "${var.guest_mountpoint}", "9p", "trans=virtio,version=9p2000.L,ro", "0", "0"]
%{endif}

packages:
  - openssh-server
  - curl
  - wget
  - git
  - vim
  - net-tools
  - jq
  - ca-certificates
%{if var.tailscale_auth_key != "" && var.project_dns != ""}
  - dnsmasq
%{endif}

# Environment labels: always written, so every VM carries its env/role/
# cluster at a known path. The conditional entries below append to the SAME
# list (a second write_files key would silently win and drop one of them --
# cloud-config allows it only once).
write_files:
  - path: /etc/astrolumina-environment
    permissions: '0644'
    content: |
      ${join("\n      ", [for k, v in local.common_labels : "${k}=${v}"])}
%{if var.tailscale_auth_key != "" && var.project_dns != ""}
# Split-DNS helper: serves <zone> -> this node's own Tailscale IP.
# The IP is resolved at first boot (after 'tailscale up'), so VM rebuilds
# that get a new tailnet IP keep working with no manual DNS edits.
  - path: /etc/dnsmasq.d/tailnet-base.conf
    permissions: '0644'
    content: |
      interface=tailscale0
      bind-interfaces
  - path: /usr/local/sbin/tailnet-dns-apply.sh
    permissions: '0755'
    content: |
      #!/bin/bash
      # Wait for the node's Tailscale IPv4, then point the zone at it.
      ZONE="$1"
      TS_IP=""
      for _ in $(seq 1 60); do
        TS_IP=$(tailscale ip -4 2>/dev/null | head -n 1)
        case "$TS_IP" in 100.*) break ;; *) TS_IP="" ;; esac
        sleep 5
      done
      if [ -z "$TS_IP" ]; then
        echo "tailnet-dns-apply: no Tailscale IPv4 yet, giving up" >&2
        exit 1
      fi
      echo "address=/$${ZONE}/$${TS_IP}" > /etc/dnsmasq.d/tailnet-zone.conf
      systemctl enable --now dnsmasq
      systemctl restart dnsmasq
%{endif}
%{if var.tailscale_auth_key != ""}
# Tailnet pod-routing fix: Calico marks pod traffic with fwmark 0x80000,
# which collides with Tailscale's policy rules (they send fwmark 0x80000
# to main/default instead of table 52), so replies to tailnet clients go
# out the LAN and blackhole. This unit steers tailnet-bound traffic to
# table 52 ahead of those rules (pref 5200). Proven on worker-01: HTTPS
# over the tailnet went from hanging SYNs to 200 in ~10ms. Idempotent and
# harmless without Calico (empty table 52 simply does not match).
  - path: /etc/systemd/system/tailnet-pod-routing.service
    permissions: '0644'
    content: |
      [Unit]
      Description=Steer tailnet-bound traffic to Tailscale table 52 (fix Calico fwmark vs Tailscale policy routing)
      After=network-online.target tailscaled.service
      Wants=network-online.target

      [Service]
      Type=oneshot
      RemainAfterExit=yes
      ExecStart=/bin/sh -c 'ip rule show | grep -q "to 100.64.0.0/10 lookup 52" || ip rule add to 100.64.0.0/10 lookup 52 pref 5200; ip -6 rule show | grep -q "fd7a:115c:a1e0::/48 lookup 52" || ip -6 rule add to fd7a:115c:a1e0::/48 lookup 52 pref 5200'

      [Install]
      WantedBy=multi-user.target
%{endif}

runcmd:
   - echo '${var.ssh_username}:${var.ssh_password}' | chpasswd
   - systemctl enable ssh
   - systemctl start ssh
   - apt update && apt upgrade -y
%{if var.tailscale_auth_key != ""}
   # Install Tailscale and join the tailnet with a stable hostname (survives VM rebuilds)
   - curl -fsSL https://tailscale.com/install.sh | sh
   - tailscale up --authkey='${var.tailscale_auth_key}' --hostname=${var.vm_name} --accept-dns
   # Steer tailnet-bound pod replies to table 52 (Calico fwmark fix above)
   - systemctl enable --now tailnet-pod-routing.service
%{endif}
%{if var.tailscale_auth_key != "" && var.project_dns != ""}
   # Point the split-DNS zone at this node's current Tailscale IP
   - /usr/local/sbin/tailnet-dns-apply.sh ${var.project_dns}
%{endif}
EOF

  meta_data = yamlencode({
    instance-id    = var.vm_name
    local-hostname = var.vm_name
  })
}

# ============================================================
# Cloud-Init ISO Volume
# ============================================================
resource "libvirt_volume" "cloudinit_iso" {
  name = "${var.vm_name}-cloudinit.iso"
  pool = var.disk_pool

  create = {
    content = {
      url = libvirt_cloudinit_disk.this.path
    }
  }
}

# ============================================================
# OS Disk (copy from base image)
# ============================================================
resource "libvirt_volume" "os_disk" {
  name     = var.vm_name
  pool     = var.disk_pool
  capacity = var.disk_gb * 1024 * 1024 * 1024

  target = {
    format = {
      type = "qcow2"
    }
  }

  backing_store = var.base_image_path != "" ? {
    path = var.base_image_path
    format = {
      type = "qcow2"
    }
  } : null

  lifecycle {
    create_before_destroy = true
  }
}

# ============================================================
# VM Domain
# ============================================================
resource "libvirt_domain" "this" {
  name        = var.vm_name
  memory      = var.memory_mb
  memory_unit = "MiB"
  vcpu        = var.vcpu
  type        = "kvm"
  running     = var.running

  cpu = {
    mode = "host-passthrough"
  }

  os = {
    type         = "hvm"
    type_arch    = "x86_64"
    type_machine = "q35"
    boot_devices = [
      { dev = "hd" },
      { dev = "cdrom" }
    ]
  }

  devices = {
    disks = [
      {
        source = {
          volume = {
            pool   = var.disk_pool
            volume = libvirt_volume.os_disk.name
          }
        }
        target = {
          dev = "vda"
          bus = "virtio"
        }
        driver = {
          type = "qcow2"
        }
      },
      {
        device = "cdrom"
        source = {
          volume = {
            pool   = var.disk_pool
            volume = libvirt_volume.cloudinit_iso.name
          }
        }
        target = {
          dev = "sda"
          bus = "sata"
        }
      }
    ]

    interfaces = [
      {
        type  = "network"
        model = { type = "virtio" }
        source = {
          network = { network = var.network_name }
        }
        mac = var.mac_address != "" ? { address = var.mac_address } : null
      }
    ]

    # Optional 9p share of a host directory (e.g. the Kubernetes manifests
    # repo). The guest mount tag in target.dir must match the cloud-init
    # mounts entry above. Empty list when sharing is disabled.
    filesystems = var.host_share_path != "" ? [
      {
        source = {
          mount = { dir = var.host_share_path }
        }
        target      = { dir = var.mount_tag }
        access_mode = "passthrough"
        read_only   = true
      }
    ] : []

    graphics = [
      {
        vnc = {
          auto_port = true
          listen    = "0.0.0.0"
        }
      }
    ]

    consoles = [
      {
        type = "pty"
      }
    ]
  }
}

# ============================================================
# Data Source for IP Addresses (only when running)
# ============================================================
data "libvirt_domain_interface_addresses" "this" {
  count  = var.running ? 1 : 0
  domain = var.vm_name
  source = "lease"

  depends_on = [libvirt_domain.this]
}

# ============================================================
# Outputs
# ============================================================
output "vm_name" {
  description = "VM name"
  value       = var.vm_name
}

output "ip_address" {
  description = "IP address of the VM"
  value       = var.running ? try(data.libvirt_domain_interface_addresses.this[0].interfaces[0].addrs[0].addr, "N/A") : "VM stopped"
}

output "vcpu" {
  description = "Number of CPUs"
  value       = var.vcpu
}

output "memory_mb" {
  description = "Memory in MB"
  value       = var.memory_mb
}

output "disk_gb" {
  description = "Disk size in GB"
  value       = var.disk_gb
}

output "environment" {
  description = "Deployment environment this VM belongs to (also written into the guest at /etc/astrolumina-environment)"
  value       = var.environment
}

output "labels" {
  description = "Effective env/role/cluster labels (caller tags merged with Environment)"
  value       = local.common_labels
}
