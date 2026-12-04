# Proxmox VM Module (qm_vm)
# Provider: bpg/proxmox (Proxmox VE 9.x compatible)
# Docs: https://registry.terraform.io/providers/bpg/proxmox/latest/docs/resources/virtual_environment_vm
#
# Design notes:
# * Talks to the Proxmox VE API directly — no libvirt/virsh needed.
# * Clones a cloud-init ready template, resolved by name through the API.
# * Two networking modes supported:
#   - DHCP (default): omit ipv4_address + ipv4_gateway; relies on external DHCP
#     server on the bridge (vmbr0).
#   - Static: provide ipv4_address + ipv4_gateway; cloud-init configures the
#     interface directly at first boot, bypassing any lease table.
# * mac_address is OPTIONAL. When supplied it is passed through; when omitted
#   Proxmox generates one.
# * Cloud-init user-data is uploaded as a Proxmox snippet and referenced via
#   initialization.user_data_file_id, so the guest gets the full AstroLumina
#   bootstrap (user, SSH key, environment file, Tailscale, split DNS) without
#   out-of-band file copies.
# * The QEMU guest agent is installed by cloud-init; agent IP waits are disabled
#   because every VM has a known static address.

terraform {
  required_version = ">= 1.6"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = ">= 0.125.1, < 1.0"
    }
  }
}

locals {
  common_labels = merge(var.tags, {
    Environment = var.environment
  })

  ssh_pub_key_line = trim(var.ssh_pub_key, " \n\r\t")

  use_dhcp = var.ipv4_address == ""

  # Proxmox tags must match [a-z0-9_][a-z0-9_+.-]*. Sanitize the label pairs
  # instead of forwarding arbitrary caller input to the API.
  vm_tags = distinct(concat(
    ["astrolumina"],
    [for k, v in local.common_labels : replace(lower("${k}-${v}"), "/[^a-z0-9_.+-]/", "-")],
  ))

  resolved_ip = var.ipv4_address != "" ? split("/", var.ipv4_address)[0] : try(
    [for ip in flatten(proxmox_virtual_environment_vm.this.ipv4_addresses) : ip if !startswith(ip, "127.")][0],
    "pending",
  )

  # Cloud-init user-data. Kept inline so the snippet resource has no local file
  # dependency and the whole VM definition stays in one place.
  user_data = <<-EOF
#cloud-config
package_update: true
package_upgrade: true
packages:
  - qemu-guest-agent

users:
  - name: ${var.ssh_username}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [adm, sudo]
    home: /home/${var.ssh_username}
    shell: /bin/bash
    ssh_authorized_keys:
      - ${local.ssh_pub_key_line}
%{if var.ssh_password != ""}
    passwd: "${var.ssh_password}"
%{endif}

ssh_pwauth: ${var.ssh_password != "" ? "true" : "false"}

write_files:
  - path: /etc/astrolumina-environment
    permissions: '0644'
    content: |
%{for k, v in local.common_labels}      ${k}=${v}
%{endfor}
%{if var.tailscale_auth_key != "" && var.project_dns != ""}
  - path: /etc/dnsmasq.d/tailnet-base.conf
    permissions: '0644'
    content: |
      interface=tailscale0
      bind-interfaces
  - path: /usr/local/sbin/tailnet-dns-apply.sh
    permissions: '0755'
    content: |
      #!/bin/bash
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
%{if var.ssh_password != ""}
  - echo '${var.ssh_username}:${var.ssh_password}' | chpasswd
%{endif}
  - systemctl enable --now ssh
  - systemctl enable --now qemu-guest-agent
%{if var.tailscale_auth_key != ""}
  - curl -fsSL https://tailscale.com/install.sh | sh
  - tailscale up --authkey='${var.tailscale_auth_key}' --hostname=${var.vm_name} --accept-dns
  - systemctl enable --now tailnet-pod-routing.service
%{endif}
%{if var.tailscale_auth_key != "" && var.project_dns != ""}
  - /usr/local/sbin/tailnet-dns-apply.sh ${var.project_dns}
%{endif}
EOF
}

# Resolve the template name to its VMID. bpg/proxmox clone blocks require a
# numeric vm_id; this keeps the caller contract name-based and avoids hardcoded
# 9000/9001 template IDs.
data "proxmox_virtual_environment_vms" "template" {
  node_name = var.pm_node

  filter {
    name   = "name"
    values = [var.pm_template]
  }

  filter {
    name   = "template"
    values = ["true"]
  }
}

# ============================================================
# Cloud-init snippet
# ============================================================
resource "proxmox_virtual_environment_file" "user_data" {
  content_type = "snippets"
  datastore_id = var.pm_storage
  node_name    = var.pm_node

  source_raw {
    data      = local.user_data
    file_name = "user_data_${var.vm_name}.yml"
  }
}

# ============================================================
# VM definition
# ============================================================
resource "proxmox_virtual_environment_vm" "this" {
  name        = var.vm_name
  description = <<-EOF
AstroLumina RKE2 ${var.environment} node — generated by modules/qm_vm
Environment : ${var.environment}
Tags        : ${join(", ", [for k, v in local.common_labels : "${k}=${v}"])}
EOF

  node_name       = var.pm_node
  tags            = local.vm_tags
  started         = var.running
  on_boot         = var.running
  stop_on_destroy = true
  scsi_hardware   = "virtio-scsi-single"
  boot_order      = ["scsi0"]

  # The guest agent is installed by cloud-init. IP waits are disabled because
  # the module always knows the static address (or deliberately leaves DHCP
  # addressing to the network) and waiting would only slow down apply.
  agent {
    enabled = true
    timeout = "5m"

    wait_for_ip {
      disabled = true
    }
  }

  clone {
    vm_id = try(data.proxmox_virtual_environment_vms.template.vms[0].vm_id, 0)
    full  = true
  }

  cpu {
    cores   = var.vcpu
    sockets = 1
    type    = "host"
  }

  memory {
    dedicated = var.memory_mb
  }

  # Resize the cloned template disk. The template disk is qcow2 on a dir
  # storage, so the format is pinned to avoid an unnecessary conversion.
  disk {
    datastore_id = var.pm_storage
    interface    = "scsi0"
    size         = var.disk_gb
    file_format  = "qcow2"
  }

  initialization {
    datastore_id = var.pm_storage
    interface    = "ide2"
    upgrade      = false

    ip_config {
      ipv4 {
        address = local.use_dhcp ? "dhcp" : var.ipv4_address
        gateway = local.use_dhcp ? null : var.ipv4_gateway
      }
    }

    dns {
      servers = [for s in split(",", var.nameservers) : trimspace(s) if trimspace(s) != ""]
    }

    user_data_file_id = proxmox_virtual_environment_file.user_data.id
  }

  network_device {
    bridge      = var.pm_network_bridge
    model       = "virtio"
    mac_address = var.mac_address != "" ? var.mac_address : null
    firewall    = false
  }

  lifecycle {
    precondition {
      condition     = length(data.proxmox_virtual_environment_vms.template.vms) == 1
      error_message = "Expected exactly one template named '${var.pm_template}' on node '${var.pm_node}', found ${length(data.proxmox_virtual_environment_vms.template.vms)}. Create it with: ./tf.sh remote <env> --ubuntu-version=<version> init-pve --auto-create-template"
    }
  }
}
