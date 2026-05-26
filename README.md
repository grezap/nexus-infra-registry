# nexus-infra-registry

NexusPlatform **registry/platform tier** (`09-platform`) — Phase 0.L.4. A
**high-availability Harbor** container registry: 2 stateless Harbor application
nodes (round-robin DNS) backed by a dedicated **PostgreSQL + Redis master-replica
HA pair** (keepalived VRRP VIP), with **image layers in MinIO S3** (the 0.L.1
object store), **Trivy** vulnerability scanning, **cosign** image signing, and
**Vault OIDC** single sign-on. Part of the
[NexusPlatform](https://github.com/grezap) portfolio; built on the per-cluster
Terraform state + per-engine Packer template canon.

> Status: **Phase 0.L.4 (Harbor HA) SEALED 2026-05-25 — `v0.1.0` tagged 2026-05-26** as part of the 0.L close-out. Live-ratified + cold-rebuild-proven (`smoke-0.L.4.ps1` 41/41 GREEN; 7 apply-time transients fixed in source, handbook §3.2; ADR-0036).

## Topology (ADR-0036)

| Role | Nodes | VMnet11 | Notes |
|---|---|---|---|
| Harbor app (HA) | registry-1 / registry-2 | .115 / .116 | stateless Harbor compose stack (core/portal/jobservice/registry/nginx/Trivy); round-robin DNS `registry.nexus.lab` |
| Datastore (HA) | registry-pg-1 / registry-pg-2 | .117 / .118 | PostgreSQL 17 master-replica + co-located Redis; keepalived VRRP VIP `registry-db.nexus.lab` |
| Datastore VIP | — | .119 | floats to the current PG/Redis primary |

- **HA without a SPOF in the LB tier (ADR-0025):** the two Harbor nodes are equal
  stateless front doors reached by **round-robin DNS** (the ADR-0031 no-VIP
  pattern). All state is external — **blobs in MinIO S3**, metadata in PostgreSQL,
  cache/job-queue in Redis — so either app node can be lost and pushes/pulls keep
  working.
- **Datastore HA** mirrors the proven 0.L.2 pattern: PG streaming replication +
  keepalived VRRP VIP (BACKUP + nopreempt + promote hook), with Redis
  master/replica following the same VIP. The Harbor nodes point at
  `registry-db.nexus.lab:5432` (DB) and `:6379` (cache).
- **mTLS** via per-host Vault PKI (`registry-server` role); Harbor's nginx serves
  HTTPS :443 with a Vault-issued cert (SANs `registry.nexus.lab`, both hostnames,
  IPs); the fleet already trusts the nexus CA.
- **Auth = Vault OIDC SSO.** Vault is configured as an OIDC provider; Harbor is an
  OIDC client, so login is delegated to Vault (which authenticates against AD via
  its `auth/ldap`). A local Harbor admin (password sticky-seeded in Vault KV) is
  the break-glass account.
- **Trivy** scans every push (`./install.sh --with-trivy`); **cosign** signs
  images and Harbor surfaces the signature.

## Cross-tier prerequisites (run in `nexus-infra-vmware` FIRST)

1. **foundation** env apply — dhcp-host reservations for the 4 registry MACs
   (`:A4`/`:AF`/`:B0`/`:B1` → `.115`–`.118`) + round-robin DNS `registry.nexus.lab`
   (→ .115/.116) + `registry-db.nexus.lab` (→ VIP .119).
2. **security** env apply — `registry-server` PKI role + 4 per-host AppRole
   sidecars + KV sticky-seeds at `nexus/registry/*` (harbor-admin, pg-superuser,
   pg-replication, oidc-client-secret, harbor-secret-key) + the Vault OIDC
   provider/client for Harbor SSO.

The 6 foundation VMs (`nexus-gateway`, `dc-nexus`, `vault-1/2/3`,
`vault-transit`) **and the 4 MinIO VMs (0.L.1)** must be running (MinIO is the S3
blob backend).

## Quick start (0.L.4)

```powershell
# 1. cross-tier prereqs (in nexus-infra-vmware)
pwsh -File scripts\foundation.ps1 apply
pwsh -File scripts\security.ps1   apply

# 2. build both templates
cd packer\registry-pg-node;     packer init .; packer build -var "iso_url=H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso" .
cd ..\registry-harbor-node;     packer init .; packer build -var "iso_url=H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso" .

# 3. power on the MinIO blob backend (0.L.1) if it is stopped, then bring up + verify
pwsh -File scripts\registry-harbor.ps1 apply
pwsh -File scripts\smoke-0.L.4.ps1
```

Selective ops: every node + overlay has an `enable_*` toggle (see
`docs/handbook.md` §1.5).

## Repo layout

```
packer/_shared/ansible/roles/      shared roles (incl. registry_firstboot)
packer/registry-harbor-node/       Harbor app per-engine template (Docker + Harbor + cosign)
packer/registry-pg-node/           datastore per-engine template (PG17 + Redis + keepalived)
terraform/modules/vm/              reusable vmrun clone driver
terraform/envs/registry-harbor/    per-cluster state + overlays
scripts/registry-harbor.ps1        operator wrapper (apply/destroy/smoke/cycle)
scripts/smoke-0.L.4.ps1            Harbor HA exit-gate smoke
docs/handbook.md                   from-zero rebuild guide + runbooks
docs/adr/                          repo-local ADR index (shared ADRs in nexus-platform-plan)
```

## Links

- Master plan + canon: [`nexus-platform-plan`](https://github.com/grezap/nexus-platform-plan)
- Operator handbook: [`docs/handbook.md`](docs/handbook.md)
- Shared ADR-0036 (registry HA): `nexus-platform-plan/docs/adr/`
- Sibling lakehouse tier: [`nexus-infra-lakehouse`](https://github.com/grezap/nexus-infra-lakehouse)

License: MIT © Greg Zapantis
