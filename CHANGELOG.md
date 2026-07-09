# Changelog

All notable changes to `nexus-infra-registry` are documented here. Format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the project versions per
NexusPlatform sub-phase tags.

## [Unreleased]

### Added — 0.L.4.1 registry-db datastore failover re-seed fencing (2026-07-08; for nexus-cli RegistryAdapter registry-db failover)
- **`role-overlay-registry-pg-replication.tf` (trigger `pg_repl_v` 1→2)** — makes the datastore VRRP
  cutover of `.119` a SAFE self-healing one-shot (it re-mastered Redis but left the demoted PG a second
  primary → split-brain). Three changes, mirroring the lakehouse 0.L.2.1 iceberg-pg fencing:
  - **`NEXUS-REGISTRY-HBA` block now written on the REPLICA too** (was primary-only) — a *promoted*
    standby now admits the Harbor DB user (`pg_hba.conf` is in `/etc`, not `PGDATA`, so `pg_basebackup`
    never carried it), reloaded.
  - **`/usr/local/sbin/nexus-registry-reseed.sh <src-backplane>`** on both nodes — a guarded fence +
    `pg_basebackup -R` re-seed (refuses if the node holds the VIP / the source isn't a primary / it is
    already a streaming standby).
  - **`demote.sh` (keepalived notify_backup)** now re-points Redis **and** runs the guarded reseed
    (detached) → the demoted old primary re-attaches as a streaming standby automatically.
- **Live-applied 2026-07-08** via `terraform apply -target=null_resource.registry_pg_replication`
  (1 replaced). The apply also **fixed a pre-existing split-brain** (both nodes primary; the VIP was on
  pg-2 which lacked the HBA block; both held identical Harbor data — 1 project / 2 artifacts — so the
  re-seed was loss-free) → 1 primary + 1 streaming standby. nexus-cli then drove **2 failover drills both
  directions all GREEN** (no split-brain; Redis re-attached; the `harbor` role admitted over TLS on the
  promoted node). See nexus-cli `docs/verification/0.L.4.1-registry-db-failover-reseed.md`.

### Changed — 2026-06-26 — v0.8.5 cold-rebuild (CA rollover to the new Vault root)

> The registry tier was re-certed to the **new** Vault root via a from-zero
> cold-rebuild, folded into the `nexus-cli` v0.8.5 RegistryAdapter build. The tier
> was operationally broken beforehand: Harbor app down, PostgreSQL replication dead
> (both nodes primary), and the Vault Agents still on the old root.

- **vmrun_path x86 → non-x86 fix.** Corrected the default in
  `terraform/envs/registry-harbor/variables.tf` and `terraform/modules/vm/variables.tf`
  (and the `modules/vm/README.md` table) from
  `C:/Program Files (x86)/VMware/VMware Workstation/vmrun.exe` to
  `C:/Program Files/VMware/VMware Workstation/vmrun.exe` — the VMware Workstation
  relocation trap. The env state held the stale x86 path in `clone_vm`; the destroy
  provisioner errored non-terminating on the missing x86 binary, then `Remove-Item`
  cleaned the (powered-off) dirs (the kafka/foundation pattern). The from-zero apply
  baked the corrected path.
- **Rebuild sequence.** Powered MinIO up first (Harbor's `s3://harbor` blob backend);
  graceful in-guest power-off of the 4 registry VMs; `registry-harbor.ps1 destroy`
  (24 destroyed); `registry-harbor.ps1 apply` with `TF_CLI_ARGS_apply=-parallelism=3`;
  `smoke-0.L.4.ps1` ALL CHECKS PASSED. Vault Agents re-bootstrapped to the new root from
  the Jun-19 AppRole sidecars; certs new-root; the bootstrap exit gate passed (docker
  push + Trivy scan Success + cosign sign/verify + 27 objects in MinIO `s3://harbor`).
- **Cross-tier transient — MinIO root-password KV drift.** The first apply failed at the
  harbor-config MinIO bucket step with `mc: The request signature we calculated does not
  match` — the v0.8.1 Vault greenfield had rotated KV `nexus/lakehouse/minio/root-password`
  to an orphaned value while the running MinIO kept its build-time root. Resolved by
  reconciling KV to the running MinIO's actual root (a new KV-v2 version; old retained for
  rollback; Greg-consented; data-preserving — no MinIO restart). Also pre-reconciled the
  MinIO `nexus-lakehouse-app` IAM key to current KV (Harbor's S3 credential). Re-ran the
  apply → Apply complete; both Harbor nodes healthy + Vault OIDC SSO configured.
- **Result.** Both Harbor and MinIO now on the new Vault root (cross-tier CA split
  resolved). The tier is the live-verification target for the `nexus-cli` v0.8.5
  RegistryAdapter (243/243 tests; AOT 28.04 MB).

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
