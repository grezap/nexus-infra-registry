# Changelog

All notable changes to `nexus-infra-registry` are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project versions per
NexusPlatform sub-phase tags.

## [Unreleased]

## [0.1.0] - 2026-05-26 — Phase 0.L.4 Harbor HA SEALED + released as part of 0.L close-out

> **Phase 0.L.4 SEALED 2026-05-25** — live-ratified + cold-rebuild-proven
> (`smoke-0.L.4.ps1` 41/41 GREEN; 7 apply-time transients fixed in source,
> handbook §3.2). Tagged at the 0.L close-out (2026-05-26) alongside
> `nexus-infra-lakehouse v0.1.0` and `nexus-infra-analytics v0.2.0`.

### Added — Phase 0.L.4 (Harbor registry HA)

- **New repo / tier `09-platform`.** High-availability Harbor container registry
  (ADR-0036): 2 stateless Harbor application nodes (`registry-1/2`, round-robin
  DNS `registry.nexus.lab`) + a dedicated PostgreSQL 17 + Redis master-replica HA
  datastore (`registry-pg-1/2`, keepalived VRRP VIP `registry-db.nexus.lab .119`).
- **Image blobs in MinIO S3** (0.L.1) — the Harbor `registry` component stores
  layers in the `harbor` bucket; the app nodes are stateless for blobs.
- **Per-engine Packer templates:** `registry-harbor-node` (Docker CE + the Harbor
  offline installer + cosign) and `registry-pg-node` (PostgreSQL 17 PGDG + Redis +
  keepalived). Both deliver their services DISABLED at bake.
- **Per-cluster Terraform env `registry-harbor`** with overlays: nftables
  backplane, Vault Agents, mTLS (per-host Vault PKI), PG+Redis replication +
  keepalived VIP, harbor-config (render `harbor.yml`, S3 + external DB/Redis +
  Vault OIDC, `install.sh --with-trivy`), and the cluster-bootstrap exit gate.
- **Trivy** vulnerability scanning + **cosign** image signing.
- **Vault OIDC SSO** — Vault as the OIDC provider, Harbor as the client (AD-backed
  via Vault `auth/ldap`); local admin break-glass from Vault KV.
- Operator wrapper `scripts/registry-harbor.ps1` + exit-gate `scripts/smoke-0.L.4.ps1`.
- `docs/handbook.md` from-zero rebuild guide.
