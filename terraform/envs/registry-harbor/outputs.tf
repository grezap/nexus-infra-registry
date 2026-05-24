output "registry_topology" {
  description = "Phase 0.L.4 Harbor registry HA cluster topology (ADR-0036)."
  value = {
    harbor_app = {
      registry-1 = { service_ip = "192.168.70.115", backplane_ip = "192.168.10.115", https = 443 }
      registry-2 = { service_ip = "192.168.70.116", backplane_ip = "192.168.10.116", https = 443 }
    }
    datastore = {
      registry-pg-1 = { service_ip = "192.168.70.117", backplane_ip = "192.168.10.117", role = "primary", pg = 5432, redis = 6379 }
      registry-pg-2 = { service_ip = "192.168.70.118", backplane_ip = "192.168.10.118", role = "replica", pg = 5432, redis = 6379 }
    }
    front_door    = "https://registry.nexus.lab (round-robin DNS over .115/.116; stateless app HA, no VIP -- ADR-0031/0025)"
    datastore_vip = "registry-db.nexus.lab 192.168.70.119 (keepalived VRRP; PG primary + Redis master follow it)"
    blob_storage  = "MinIO S3 -> bucket harbor (https://minio.nexus.lab:9000; ADR-0033)"
    metadata_db   = "PostgreSQL 17 -> registry-db.nexus.lab:5432 (db `registry`)"
    cache         = "Redis -> registry-db.nexus.lab:6379"
    auth          = "Vault OIDC SSO (Vault as provider -> AD via auth/ldap); local admin break-glass from Vault KV"
    supply_chain  = "Trivy scan on push + cosign image signing"
  }
}

output "next_step" {
  value = <<-EOT
    Phase 0.L.4 envs/registry-harbor/ state -- 4 VMs (2 Harbor app + 2 PG/Redis datastore) + 1 VRRP VIP.
    Apply order:
      1. nexus-infra-vmware: foundation apply (reservations :A4/:AF/:B0/:B1 -> .115-.118; registry.nexus.lab -> .115/.116; registry-db.nexus.lab -> VIP .119).
      2. nexus-infra-vmware: security apply   (registry-server PKI role + 4 AppRole sidecars + KV seeds nexus/registry/* + Vault OIDC provider/client).
      3. packer build packer/registry-pg-node + packer/registry-harbor-node.
      4. This env:           pwsh -File scripts/registry-harbor.ps1 apply.
      5. Smoke:              pwsh -File scripts/smoke-0.L.4.ps1.
    Requires MinIO (0.L.1) up (the S3 blob backend -- bucket `harbor`).
  EOT
}
