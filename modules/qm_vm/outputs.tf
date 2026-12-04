output "vm_id" {
  description = "Proxmox VM ID"
  value       = proxmox_virtual_environment_vm.this.vm_id
}

output "vm_name" {
  description = "VM name"
  value       = var.vm_name
}

output "ip_address" {
  description = "Primary IPv4 address of the VM"
  value       = local.resolved_ip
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
  description = "Deployment environment this VM belongs to"
  value       = var.environment
}

output "labels" {
  description = "Effective env/role/cluster labels (caller tags merged with Environment)"
  value       = local.common_labels
}

output "mac_address" {
  description = "Effective MAC address (auto-generated when not supplied)"
  value       = try(proxmox_virtual_environment_vm.this.mac_addresses[0], var.mac_address)
}
