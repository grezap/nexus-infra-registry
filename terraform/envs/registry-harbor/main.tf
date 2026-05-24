# nexus-infra-registry / terraform / envs / registry-harbor / main.tf
#
# Per-cluster Terraform state for the Harbor registry HA cluster (Phase 0.L.4):
#   - registry-1 (.115) + registry-2 (.116)  Harbor app HA pair (stateless;
#     round-robin DNS registry.nexus.lab; blobs->MinIO S3, DB/cache->the VIP)
#   - registry-pg-1 (.117) PRIMARY + registry-pg-2 (.118) REPLICA  PostgreSQL 17
#     master-replica + co-located Redis; keepalived VRRP VIP registry-db.nexus.lab
#     (.119) fronts the current primary (ADR-0036, the 0.L.2 PG-HA pattern reused)
#
# Cross-env prerequisites (run in nexus-infra-vmware FIRST):
#   1. foundation env applied (reservations :A4/:AF/:B0/:B1 -> .115-.118;
#      registry.nexus.lab -> .115/.116; registry-db.nexus.lab -> VIP .119).
#   2. security env applied (registry-server PKI role + 4 AppRole sidecars + KV
#      seeds nexus/registry/* + the Vault OIDC provider/client for Harbor SSO).
#   3. Packer templates built (registry-harbor-node + registry-pg-node).
#   4. MinIO (0.L.1) up (the S3 blob backend) -- bucket `harbor` is created by the
#      harbor-config overlay using the seeded MinIO app key.
#
# Apply order:
#   modules (4) -> nftables-backplane -> vault-agents (4) -> tls (4)
#   -> pg-replication (PG primary/replica + Redis master/replica + keepalived VIP)
#   -> harbor-config (render harbor.yml + S3 + external DB/Redis + OIDC + install)
#   -> registry-cluster-bootstrap (push + Trivy + cosign + HA; exit gate)

terraform {
  required_version = ">= 1.9.0"
  required_providers {
    null = {
      source  = "hashicorp/null"
      version = ">= 3.2.0"
    }
  }
}

# ─── Harbor application HA pair ────────────────────────────────────────────
module "registry_1" {
  source = "../../modules/vm"
  count  = var.enable_registry_1 ? 1 : 0

  vm_name           = "registry-1"
  template_vmx_path = "${var.template_root}/registry-harbor-node/registry-harbor-node.vmx"
  vm_output_dir     = "${var.vm_output_dir_root}/09-platform/registry-1"
  vmrun_path        = var.vmrun_path

  vnet           = var.vnet_primary
  mac_address    = var.mac_registry_1_primary
  vnet_secondary = var.vnet_secondary
  mac_secondary  = var.mac_registry_1_secondary
}

module "registry_2" {
  source = "../../modules/vm"
  count  = var.enable_registry_2 ? 1 : 0

  vm_name           = "registry-2"
  template_vmx_path = "${var.template_root}/registry-harbor-node/registry-harbor-node.vmx"
  vm_output_dir     = "${var.vm_output_dir_root}/09-platform/registry-2"
  vmrun_path        = var.vmrun_path

  vnet           = var.vnet_primary
  mac_address    = var.mac_registry_2_primary
  vnet_secondary = var.vnet_secondary
  mac_secondary  = var.mac_registry_2_secondary
}

# ─── Registry datastore HA pair (PostgreSQL + Redis) ──────────────────────
module "registry_pg_1" {
  source = "../../modules/vm"
  count  = var.enable_registry_pg_1 ? 1 : 0

  vm_name           = "registry-pg-1"
  template_vmx_path = "${var.template_root}/registry-pg-node/registry-pg-node.vmx"
  vm_output_dir     = "${var.vm_output_dir_root}/09-platform/registry-pg-1"
  vmrun_path        = var.vmrun_path

  vnet           = var.vnet_primary
  mac_address    = var.mac_registry_pg_1_primary
  vnet_secondary = var.vnet_secondary
  mac_secondary  = var.mac_registry_pg_1_secondary
}

module "registry_pg_2" {
  source = "../../modules/vm"
  count  = var.enable_registry_pg_2 ? 1 : 0

  vm_name           = "registry-pg-2"
  template_vmx_path = "${var.template_root}/registry-pg-node/registry-pg-node.vmx"
  vm_output_dir     = "${var.vm_output_dir_root}/09-platform/registry-pg-2"
  vmrun_path        = var.vmrun_path

  vnet           = var.vnet_primary
  mac_address    = var.mac_registry_pg_2_primary
  vnet_secondary = var.vnet_secondary
  mac_secondary  = var.mac_registry_pg_2_secondary
}
