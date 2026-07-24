/*
 * registry-harbor-node -- Packer template variables (Phase 0.L.4)
 *
 * Per-engine template: Docker CE + docker compose plugin + the Harbor offline
 * installer (images baked in) + cosign. Two instances clone into the
 * 09-platform tier as the HA Harbor application nodes (registry-1/2, .115/.116;
 * round-robin DNS registry.nexus.lab). Blobs -> MinIO S3; metadata DB + cache ->
 * the registry-pg HA pair via the VIP. ADR-0036.
 */

variable "vm_name" {
  type        = string
  default     = "registry-harbor-node"
  description = "VM display name + output .vmx basename. Per-clone names (registry-1/2) set by terraform/envs/registry-harbor/."
}

variable "output_directory" {
  type        = string
  default     = "H:/VMS/NexusPlatform/_templates/registry-harbor-node"
  description = "Absolute directory for the built template."
}

variable "iso_url" {
  type    = string
  default = "H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso"
  # Local ISO from the lab canon dir (H:/VMS/ISO/, project_iso_directory). The
  # upstream mirror rotates point releases off iso-cd/ into archive within months
  # (13.5.0 already 404s there as of 2026-07), so a remote default breaks replay;
  # the checksum below still pins integrity. For a fresh host, fetch the ISO into
  # H:/VMS/ISO/ once (or override -var iso_url=<url> against the archive mirror).
}

variable "iso_checksum" {
  type        = string
  default     = "sha256:95838884f5ea6c82421dfe6baaa5a639dbbe6756c1e380f9fe7a7cb0c1949d2a"
  description = "ISO checksum (literal sha256). Pins Debian 13.5.0 netinst."
}

variable "harbor_version" {
  type        = string
  default     = "2.14.4"
  description = "Harbor release (offline installer). Latest stable 2.x verified via `gh api repos/goharbor/harbor/releases/latest` (v2.14.4, 2026-05-25); override with `-var harbor_version=X.Y.Z` if newer. The offline installer bundles all component images so apply needs no registry egress."
}

variable "cosign_version" {
  type        = string
  default     = "2.4.3"
  description = "Sigstore cosign release for image signing (baked CLI). Pinned to the 2.x line for stable key-based sign/verify flags (--tlog-upload=false / --insecure-ignore-tlog); cosign v3 changed keyless defaults. Verify the 2.x latest via `gh api repos/sigstore/cosign/releases`."
}

variable "docker_channel" {
  type        = string
  default     = "stable"
  description = "Docker CE apt channel."
}

variable "cpus" {
  type        = number
  default     = 2
  description = "Build-time vCPU (matches the registry-harbor spec, vms.yaml: 2 vCPU)."
}

variable "memory_mb" {
  type        = number
  default     = 4096
  description = "Build-time RAM (MB). Default 4 GB -- the Harbor compose stack (core/portal/jobservice/registry/nginx/trivy) is the heavier tier here."
}

variable "disk_gb" {
  type        = number
  default     = 80
  description = "OS + Harbor component images + logs + trivy DB cache. Right-sized 400->80 GB vs the original single-node local-blob spec: image LAYERS live in MinIO S3 (ADR-0036), so the app node only holds Harbor's own images. Growable VMDK only consumes what it writes."
}

variable "ssh_username" {
  type    = string
  default = "nexusadmin"
}

variable "ssh_password" {
  type      = string
  default   = "nexus-packer-build-only"
  sensitive = true
}

variable "boot_wait" {
  type    = string
  default = "20s"
}

variable "ssh_timeout" {
  type    = string
  default = "45m"
}
