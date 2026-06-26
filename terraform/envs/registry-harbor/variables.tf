/*
 * variables.tf -- envs/registry-harbor (Phase 0.L.4)
 *
 * Per-VM enable toggles default true (steady state); opt-out is the explicit
 * override (memory/feedback_terraform_partial_apply_destroys_resources.md).
 */

# ─── Shared paths ─────────────────────────────────────────────────────────
variable "template_root" {
  type    = string
  default = "H:\\VMS\\NexusPlatform\\_templates"
}
variable "vm_output_dir_root" {
  type    = string
  default = "H:\\VMS\\NexusPlatform"
}
variable "vmrun_path" {
  type = string
  # Non-(x86) path: a VMware Workstation upgrade relocated vmrun.exe out of
  # Program Files (x86); the old x86 default broke clone/power_on + left the
  # stale path in clone_vm state (feedback_vmrun_path_moved_nonx86 /
  # feedback_stale_vmrun_path_in_clone_vm_state). Corrected default baked at the
  # v0.8.5 registry cold-rebuild (CA rollover to the new Vault root).
  default = "C:/Program Files/VMware/VMware Workstation/vmrun.exe"
}
variable "vnet_primary" {
  type    = string
  default = "VMnet11"
}
variable "vnet_secondary" {
  type    = string
  default = "VMnet10"
}

# ─── Per-VM toggles (4 nodes) ─────────────────────────────────────────────
variable "enable_registry_1" {
  type    = bool
  default = true
}
variable "enable_registry_2" {
  type    = bool
  default = true
}
variable "enable_registry_pg_1" {
  type    = bool
  default = true
}
variable "enable_registry_pg_2" {
  type    = bool
  default = true
}

# ─── Per-VM MACs ──────────────────────────────────────────────────────────
# registry-1 reuses the canon :A4 reservation; registry-2/pg-1/pg-2 use :AF/:B0/:B1
# (the high-water after the 0.L.3 zookeeper-3 :AE; the :A5-:A9 gap stays reserved
# for 0.L.5 SR shared-data). Secondary NIC = :01: variant. MUST match
# nexus-infra-vmware foundation env's mac_registry_*_primary.
variable "mac_registry_1_primary" {
  type    = string
  default = "00:50:56:3F:00:A4"
}
variable "mac_registry_1_secondary" {
  type    = string
  default = "00:50:56:3F:01:A4"
}
variable "mac_registry_2_primary" {
  type    = string
  default = "00:50:56:3F:00:AF"
}
variable "mac_registry_2_secondary" {
  type    = string
  default = "00:50:56:3F:01:AF"
}
variable "mac_registry_pg_1_primary" {
  type    = string
  default = "00:50:56:3F:00:B0"
}
variable "mac_registry_pg_1_secondary" {
  type    = string
  default = "00:50:56:3F:01:B0"
}
variable "mac_registry_pg_2_primary" {
  type    = string
  default = "00:50:56:3F:00:B1"
}
variable "mac_registry_pg_2_secondary" {
  type    = string
  default = "00:50:56:3F:01:B1"
}

# ─── Per-overlay toggles ──────────────────────────────────────────────────
variable "enable_registry_nftables_backplane" {
  type    = bool
  default = true
}
variable "enable_registry_vault_agents" {
  type    = bool
  default = true
}
variable "enable_registry_1_vault_agent" {
  type    = bool
  default = true
}
variable "enable_registry_2_vault_agent" {
  type    = bool
  default = true
}
variable "enable_registry_pg_1_vault_agent" {
  type    = bool
  default = true
}
variable "enable_registry_pg_2_vault_agent" {
  type    = bool
  default = true
}
variable "enable_registry_tls" {
  type    = bool
  default = true
}
variable "enable_registry_pg_replication" {
  type    = bool
  default = true
}
variable "enable_harbor_config" {
  type    = bool
  default = true
}
variable "enable_registry_cluster_bootstrap" {
  type    = bool
  default = true
}

# ─── Operator + cross-env coupling vars ───────────────────────────────────
variable "registry_node_user" {
  type    = string
  default = "nexusadmin"
}
variable "registry_cluster_timeout_minutes" {
  type    = number
  default = 25
}
variable "vault_agent_version" {
  type    = string
  default = "1.18.5"
}
variable "vault_agent_registry_creds_dir" {
  type    = string
  default = "$HOME/.nexus"
}
variable "vault_pki_ca_bundle_path" {
  type    = string
  default = "$HOME/.nexus/vault-ca-bundle.crt"
}
variable "vault_pki_registry_role_name" {
  type    = string
  default = "registry-server"
}

# ─── KV creds (sticky-seeded by the security env) ─────────────────────────
variable "kv_harbor_admin_path" {
  type    = string
  default = "nexus/registry/harbor-admin"
}
variable "kv_harbor_secret_key_path" {
  type    = string
  default = "nexus/registry/harbor-secret-key"
}
variable "kv_pg_superuser_password_path" {
  type    = string
  default = "nexus/registry/pg-superuser-password"
}
variable "kv_pg_replication_password_path" {
  type    = string
  default = "nexus/registry/pg-replication-password"
}
variable "kv_harbor_db_password_path" {
  type    = string
  default = "nexus/registry/harbor-db-password"
}
variable "kv_redis_password_path" {
  type    = string
  default = "nexus/registry/redis-password"
}
variable "kv_oidc_client_secret_path" {
  type    = string
  default = "nexus/registry/oidc-client-secret"
}
variable "kv_oidc_client_id_path" {
  description = "Vault writes the generated OIDC client_id here (the security env's OIDC overlay); Harbor's oidc_client_id must match it, not a fixed name."
  type        = string
  default     = "nexus/registry/oidc-client-id"
}
variable "kv_minio_app_access_key_path" {
  type    = string
  default = "nexus/lakehouse/minio/app-access-key"
}
variable "kv_minio_app_secret_key_path" {
  type    = string
  default = "nexus/lakehouse/minio/app-secret-key"
}
# Read on minio-1 (its Vault Agent policy covers nexus/lakehouse/minio/*) to set
# the admin `nexuslocal` mc alias + create the `harbor` blob bucket. The
# nexus-lakehouse-app key (above) carries MinIO's built-in `readwrite` policy
# (s3:* on all buckets), so it covers the new `harbor` bucket -- no dedicated key.
variable "kv_minio_root_user_path" {
  type    = string
  default = "nexus/lakehouse/minio/root-user"
}
variable "kv_minio_root_password_path" {
  type    = string
  default = "nexus/lakehouse/minio/root-password"
}
variable "minio_bootstrap_node_ip" {
  description = "A reachable MinIO node (0.L.1) used once to create the `harbor` bucket via its admin mc alias."
  type        = string
  default     = "192.168.70.141"
}

# ─── Topology ─────────────────────────────────────────────────────────────
variable "registry_dns_name" {
  description = "Round-robin front door the OCI clients use; resolves to both Harbor app nodes."
  type        = string
  default     = "registry.nexus.lab"
}
variable "registry_app_ips" {
  type    = list(string)
  default = ["192.168.70.115", "192.168.70.116"]
}
variable "registry_app_backplane_ips" {
  type    = list(string)
  default = ["192.168.10.115", "192.168.10.116"]
}
variable "registry_pg_primary_ip" {
  type    = string
  default = "192.168.70.117"
}
variable "registry_pg_replica_ip" {
  type    = string
  default = "192.168.70.118"
}
variable "registry_pg_primary_backplane" {
  type    = string
  default = "192.168.10.117"
}
variable "registry_pg_replica_backplane" {
  type    = string
  default = "192.168.10.118"
}
variable "registry_db_vip" {
  description = "keepalived VRRP VIP fronting the current PG/Redis primary."
  type        = string
  default     = "192.168.70.119"
}
variable "registry_db_dns_name" {
  type    = string
  default = "registry-db.nexus.lab"
}
variable "harbor_db_name" {
  type    = string
  default = "registry"
}
variable "harbor_db_user" {
  type    = string
  default = "harbor"
}

# ─── MinIO S3 blob backend (0.L.1) ────────────────────────────────────────
variable "minio_s3_endpoint" {
  type    = string
  default = "https://minio.nexus.lab:9000"
}
variable "harbor_blob_bucket" {
  type    = string
  default = "harbor"
}
variable "minio_region" {
  type    = string
  default = "us-east-1"
}

# ─── Vault OIDC SSO ───────────────────────────────────────────────────────
variable "vault_oidc_issuer" {
  description = "Vault OIDC provider issuer (Harbor's oidc_endpoint); Harbor discovers from <issuer>/.well-known/openid-configuration. The client_id is read from Vault KV (it is Vault-generated)."
  type        = string
  default     = "https://vault-1.nexus.lab:8200/v1/identity/oidc/provider/nexus-registry"
}
