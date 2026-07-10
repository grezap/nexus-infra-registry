# nexus-infra-registry — operator handbook

The from-absolute-zero rebuild guide for the registry/platform tier
(`09-platform`), Phase 0.L.4. Canon, not informal. An operator (or future-Greg
after a break) can rebuild this tier with no external knowledge from this
document. Topology + rationale: [ADR-0036](https://github.com/grezap/nexus-platform-plan/blob/main/docs/adr/ADR-0036-harbor-registry-ha.md).

> Coverage: **0.L.4 (Harbor HA)** — 2 stateless Harbor app nodes (round-robin
> DNS) + a dedicated PostgreSQL 17 + Redis master-replica HA datastore
> (keepalived VRRP VIP); MinIO S3 blobs; Trivy + cosign; Vault OIDC SSO.
>
> **CA rollover (2026-07-04/05):** this tier is on the new Vault root — it was
> cold-rebuilt onto the v0.8.1-greenfield Vault PKI root (see CHANGELOG).

---

## §0 Prerequisites

**Build host:** Windows 11 + VMware Workstation Pro 17.5+ (`10.0.70.101`), pwsh,
Packer ≥ 1.11, Terraform ≥ 1.9, `ssh`/`scp` on PATH, the `nexus_gateway_ed25519`
key configured for bare `ssh nexusadmin@<ip>` (see nexus-infra-vmware handbook §0.4).

**Other tiers that MUST already be alive:**

| VM | IP | Verify |
|---|---|---|
| `nexus-gateway` | `192.168.70.1` | `ssh nexusadmin@192.168.70.1 'echo ok'` — dnsmasq (DHCP/DNS), nftables egress/NAT |
| `dc-nexus` | `192.168.70.10` | AD/DNS for `nexus.lab` (+ Vault `auth/ldap` source for OIDC) |
| `vault-1/2/3` | `.121`–`.123` | `vault status` leader elected; PKI `pki_int/` live; `identity/oidc` (OIDC provider) |
| `vault-transit` | `.124` | auto-unseal custodian |
| `minio-1/2/3/4` | `.141`–`.144` | **the S3 blob backend (0.L.1)** — `dig +short minio.nexus.lab` → 4 IPs; `mc admin info` healthy |

> **MinIO (0.L.1) is a hard runtime dependency** — Harbor stores image layers in
> the `harbor` bucket on `minio.nexus.lab:9000`. Power the 4 MinIO VMs on (and
> smoke them) before applying this tier. They are cold-rebuild-proven, so a
> power-on + `smoke-0.L.1.ps1` is enough.

**Cross-repo state this tier reads (provisioned by `nexus-infra-vmware`):**

- **foundation env** — dhcp-host reservations for the 4 registry MACs
  (`:A4`/`:AF`/`:B0`/`:B1` → `.115`–`.118`) + round-robin DNS `registry.nexus.lab`
  (→ `.115`/`.116`) + the `registry-db.nexus.lab` VIP A-record (→ `.119`) —
  `role-overlay-gateway-registry-{reservations,dns}.tf`.
- **security env** — the `registry-server` PKI role + 4 per-host AppRole sidecars
  at `$HOME/.nexus/vault-agent-registry-{registry-1,registry-2,registry-pg-1,registry-pg-2}.json`
  + KV sticky-seeds at `nexus/registry/{harbor-admin,harbor-secret-key,
  pg-superuser-password,pg-replication-password,harbor-db-password,redis-password}`
  + the **Vault OIDC provider** for Harbor SSO (writes `nexus/registry/oidc-client-{id,secret}`)
  — `role-overlay-vault-pki-registry.tf`,
  `role-overlay-vault-agent-registry-{policies,approles}.tf`,
  `role-overlay-vault-registry-creds-seed.tf`, `role-overlay-vault-oidc-registry.tf`.
  The Harbor S3 client reuses the MinIO `app-access-key`/`app-secret-key` KV seeds
  (0.L.1; the `nexus-lakehouse-app` key carries MinIO's built-in `readwrite`
  policy, which covers the new `harbor` bucket).

**Build-host cache:** `H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso` (sha256
`95838884…`). The bake pulls Docker CE (download.docker.com), the Harbor
**offline** installer (github.com/goharbor, ~700 MB, images baked in), cosign,
PostgreSQL (apt.postgresql.org PGDG), and Redis (Debian) over NAT egress.

---

## §1 Phase walkthrough

### §1.1 Build the registry templates

Two engines → two templates ([feedback_per_cluster_state_per_engine_template]):

```powershell
cd packer\registry-pg-node
packer init .; packer build -var "iso_url=H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso" .
# → _templates/registry-pg-node — PostgreSQL 17 (PGDG) + Redis + keepalived;
#   all three services delivered DISABLED. (libicu/libldap bookworm fallback as
#   in the lakehouse-iceberg-pg template.) bake ~7-9 min.

cd ..\registry-harbor-node
packer init .; packer build -var "iso_url=H:/VMS/ISO/debian-13.5.0-amd64-netinst.iso" .
# → _templates/registry-harbor-node — Docker CE + compose plugin + the Harbor
#   2.14.4 offline installer at /opt/harbor (images baked in) + cosign 2.4.3;
#   docker.service DISABLED. bake ~12-16 min (the offline installer is large).
```

### §1.2 Cross-env operator order (run FIRST, in nexus-infra-vmware)

Hard ordering — the cluster apply reads the AppRole sidecars + KV creds + the
OIDC client, and relies on the gateway reservations/DNS:

```powershell
# in nexus-infra-vmware (idempotent — only the new registry null_resources apply)
pwsh -File scripts\foundation.ps1 apply   # registry reservations + registry.nexus.lab/.registry-db DNS
pwsh -File scripts\security.ps1   apply   # registry-server PKI + 4 AppRole sidecars + KV seeds + Vault OIDC provider
```

### §1.3 Power on the MinIO blob backend (0.L.1)

```powershell
# the harbor bucket is created by the apply, but MinIO must be up first
& 'C:/Program Files (x86)/VMware/VMware Workstation/vmrun.exe' start H:\VMS\NexusPlatform\08-spark\minio-1\minio-1.vmx nogui   # x4 (minio-1..4)
pwsh -File ..\nexus-infra-lakehouse\scripts\smoke-0.L.1.ps1   # expect 41/41
```

### §1.4 Apply the registry cluster

```powershell
# in nexus-infra-registry
pwsh -File scripts\registry-harbor.ps1 apply
```

Apply graph (per `terraform/envs/registry-harbor/main.tf`):
1. `module.registry_1/2` + `module.registry_pg_1/2` — clone → dual-NIC → power on;
   the baked firstboot self-selects hostname/role/backplane-IP (and emits
   `NEXUS_PG_ROLE=primary|replica` for the PG pair).
2. `null_resource.registry_nftables_backplane` — per-cluster nftables + `nft -f`
   (backplane trust + Harbor :443 + PG/Redis :5432/:6379 + VRRP + **Docker
   forward-chain accepts** for the compose bridges).
3. `null_resource.registry_vault_agent` (×4) — Vault Agent install + AppRole auth.
4. `null_resource.registry_tls` (×4) — PKI templates → Harbor `harbor.{crt,key}`
   (SAN `registry.nexus.lab`) / PG `server.{crt,key}` (SAN `registry-db.nexus.lab`
   + VIP `.119`) + `ca.crt`.
5. `null_resource.registry_pg_replication` — **connect ethernet1** → PRIMARY PG
   conf/pg_hba/roles + the `registry` DB + Redis master → REPLICA (the
   **`NEXUS-REGISTRY-HBA` block on BOTH nodes** so a promoted standby admits the
   Harbor DB user) `pg_basebackup -R` + Redis replica → keepalived (VRRP VIP `.119`,
   BACKUP+nopreempt, notify_master promotes PG + Redis; notify_backup demotes Redis
   **AND re-seeds the demoted PG as a streaming standby** via the guarded
   `nexus-registry-reseed.sh` — 0.L.4.1 fencing hardening) → verify replication + VIP.
   This makes the nexus-cli `failover-test cluster registry --direction registry-db`
   a real self-healing one-shot (no split-brain).
6. `null_resource.harbor_config` — create the MinIO `harbor` bucket (via minio-1)
   → render `harbor.yml` on **registry-1 (seed)** (HTTPS w/ Vault cert, external
   DB → VIP, external Redis → VIP, S3 → MinIO + `ca_bundle`, Trivy) +
   write the shared HA `secretkey` from KV → `./install.sh --with-trivy` → copy
   `/data/secret` seed → **registry-2** → install registry-2 → configure **Vault
   OIDC SSO** (`auth_mode=oidc_auth`) via the Harbor API.
7. `null_resource.registry_cluster_bootstrap` — **exit gate**: both nodes healthy
   → `docker push registry.nexus.lab/library/smoke:v1` → blob in MinIO `harbor`
   bucket → Trivy scan == Success → cosign sign + verify.

Wall-clock ~18-25 min (4 clones + firstboot + basebackup + 2× Harbor install).

### §1.5 Verify the exit gate

```powershell
pwsh -File scripts\smoke-0.L.4.ps1
# expect: "ALL 0.L.4 SMOKE CHECKS PASSED": reachability, firstboot, identity
# (incl. NEXUS_PG_ROLE), Vault Agent (4), nftables, mTLS SANs (registry.nexus.lab
# + registry-db.nexus.lab + VIP), PG streaming replication + VIP bound on one
# node, Redis master/replica + VIP PING, both Harbor APIs healthy, round-robin
# DNS + VIP DNS, MinIO harbor bucket non-empty, pushed image + Trivy Success +
# cosign signature accessory, auth_mode==oidc_auth. -IncludeChaos adds an
# app-node-loss test (registry-2 down; registry-1 keeps serving shared state).
```

Manual spot-checks: on registry-1
`curl -s --cacert /etc/nexus-registry/tls/ca.crt https://registry-1.nexus.lab/api/v2.0/health`;
`dig +short registry.nexus.lab @192.168.70.1` (2 IPs); on registry-pg-1
`ip -4 -o addr show nic0 | grep 192.168.70.119` (the VIP).

### §1.6 Iterating (selective ops)

Every node + overlay has an `enable_*` toggle (steady-state default `true`):

```powershell
# re-run only the Harbor config overlay (after a harbor.yml change):
pwsh -File scripts\registry-harbor.ps1 apply -Vars "enable_registry_cluster_bootstrap=false"
# bring up only the datastore pair (no Harbor app):
pwsh -File scripts\registry-harbor.ps1 apply -Vars "enable_harbor_config=false,enable_registry_cluster_bootstrap=false"
# skip the exit-gate bootstrap (cluster bring-up only):
pwsh -File scripts\registry-harbor.ps1 apply -Vars "enable_registry_cluster_bootstrap=false"
```

> **Trap** ([feedback_terraform_partial_apply_destroys_resources]): every `-Vars`
> override is the *full* set — vars you don't pass revert to their `true`
> defaults. To pin one overlay off, pass *only* that `false`.

### §1.7 Tear down

```powershell
pwsh -File scripts\registry-harbor.ps1 destroy   # removes the 4 VMs + overlay state
```

Survives teardown: the gateway reservations/DNS, the `registry-server` PKI role +
AppRoles + KV creds + the Vault OIDC provider/client (sticky), both templates. A
subsequent `apply` re-clones from zero, rebuilds the replica via fresh
`pg_basebackup`, recreates the `registry` DB + the `harbor` bucket stays (sticky
in MinIO), and re-runs the push/scan/sign exit gate.

---

## §2 Phase status

| Sub-phase | Cluster | Closed | Smoke |
|---|---|---|---|
| 0.L.4 | Harbor HA (2 app + 2 PG/Redis datastore + VRRP VIP); MinIO S3 blobs; Trivy + cosign; Vault OIDC | 2026-05-25 (live-ratified + cold-rebuild proven) | `smoke-0.L.4.ps1` 41/41 |

---

## §3 Operator runbooks

### §3.1 Cold-rebuild canon (PROVEN 2026-05-25)

Zero operator hot-state between destroy and smoke (MinIO 0.L.1 up; cross-tier
prereqs sticky):

```powershell
pwsh -File scripts\registry-harbor.ps1 cycle   # destroy → from-zero apply → smoke
# → "ALL 0.L.4 SMOKE CHECKS PASSED" (41). The 4 VMs re-clone; the PG standby is
#   rebuilt from a fresh pg_basebackup; Redis re-replicates; both Harbor nodes
#   re-install from the baked offline images (no registry egress); the exit gate
#   re-pushes + Trivy-scans + cosign-signs library/smoke into MinIO s3://harbor.
```

The Vault OIDC provider/client + the `nexus/registry/*` KV creds + the `harbor`
MinIO bucket survive teardown (sticky), so the rebuild reuses them. None of the
seven §3.2 transients recur — all are fixed in source.

### §3.2 Apply-time transient chronology

All diagnosed on the live node before any code change
([feedback_diagnose_before_rewriting]) and fixed in source; the cold rebuild
above hits none of them.

| # | Symptom | Diagnosis | Recovery (now in source) |
|---|---|---|---|
| 1 | `postgresql@17-main` won't start: `FATAL: private key file ".../server.key" has group or world access` | The registry-tls split installed the PG key `0640` owned by `postgres`; PG accepts a db-user-owned key only at `0600` (`0640` is allowed only when root-owned) | `registry-tls-split.sh` installs the key `0600` (root reads it fine for Harbor's nginx too). |
| 2 | PG primary script "rc=0" but never prints `PRIMARY_OK`; Redis stays `inactive` with no journal | A vestigial `sudo tee /etc/redis/redis.conf.d-nexus.conf` **with no input** — in a script piped to `bash -s`, an input-less stdin reader **consumes the rest of the script** (the redis heredoc + `systemctl restart` + `echo PRIMARY_OK`), so bash runs out of input and exits 0 | Removed the vestigial input-less `tee`/`mkdir` lines. Lesson: never leave a stdin-reading command without redirected input in a `bash -s`-piped script. |
| 3 | `./install.sh` fails: Harbor `prepare` → `KeyError: 'job_loggers'` | The hand-written harbor.yml omitted fields Harbor 2.14's `prepare` Jinja templates require | harbor.yml render matches the shipped `harbor.yml.tmpl`: full `jobservice` (`job_loggers`, `logger_sweeper_duration`, `max_job_duration_hours`) + `notification` + full `trivy` + `upload_purging` + `cache` + `proxy`, and **`_version: 2.14.0`** (the X.Y.0 config-schema version, NOT the installer patch 2.14.4). |
| 4 | "Harbor API not healthy within 6 min" though all 8 containers are `(healthy)` | The node's own FQDN `registry-N.nexus.lab` resolves to **127.0.1.1** (the firstboot `/etc/hosts` line), where the health curl fails | Per-node liveness probes (harbor-config, bootstrap, smoke) curl `https://localhost/...` `-k`. The **front door** `registry.nexus.lab` correctly round-robins to the real VMnet11 IPs (used by the OIDC/bootstrap calls). |
| 5 | `curl --cacert /etc/nexus-registry/tls/ca.crt` → `HTTP=000 error setting certificate file` | That cert dir is `0750 root:<group>`; the SSH user `nexusadmin` can't read the CA without sudo | Use the **world-readable** `/etc/ssl/certs/registry-ca.pem` (the TLS split installs it `0644 root:root`) for all nexusadmin `--cacert` calls. |
| 6 | Trivy scan + cosign 404: `artifact library/smoke@sha256:… not found` | `docker inspect --format '{{index .RepoDigests 0}}'` returned the **upstream busybox docker.io** digest, not the `registry.nexus.lab` digest Harbor stored (Harbor re-stores the manifest — e.g. picking the amd64 entry from a multi-arch list — yielding a different digest) | Resolve the digest from **Harbor's API** (`GET …/repositories/smoke/artifacts` → `.digest`) and use it for both the scan and cosign. |
| 7 | (security env) The first from-zero `security apply` aborts in the Vault OIDC overlay (rc=1) though every command works on replay | A first-run MemDB read-after-write race on a fresh Vault identity store returned a transient non-zero that `set -e` aborted on | `role-overlay-vault-oidc-registry.tf` drops `set -e` (all writes are idempotent) and gates on the **OIDC discovery endpoint** serving the issuer (retried), so a benign intermediate non-zero self-heals. |

### §3.3 Datastore VRRP failover (one-shot via nexus-cli; 0.L.4.1)

A genuine datastore failover moves the VIP `.119` to the peer, which promotes its
PG (standby → primary) + Redis (replica → master); Harbor keeps serving (it talks
to the VIP). **As of 0.L.4.1 (2026-07-08) recovery is automatic + self-healing** —
run it as a one-shot from nexus-cli:

```
nexus failover-test cluster registry --direction registry-db --yes
```

The adapter stops keepalived on the VIP holder → the peer promotes → the adapter
**fences + `pg_basebackup` re-seeds the demoted old primary as a streaming standby**
(`/usr/local/sbin/nexus-registry-reseed.sh`, guarded so it can never wipe a live
primary) → restarts keepalived (its `notify_backup demote.sh` re-points the old
Redis to the new master + is a no-op reseed). No split-brain; re-run to fail back.
The keepalived `demote.sh` also self-heals an *unattended* PG crash. Both blockers
that made this a manual DR runbook before (the primary-only `pg_hba` + the
Redis-only demote) are fixed in the overlay above. Live-verified 2026-07-08 (2 drills
both directions GREEN); see nexus-cli `docs/verification/0.L.4.1-registry-db-failover-reseed.md`
+ handbook §3.6.2 playbook. `smoke-0.L.4.ps1 -IncludeChaos` still tests app-node loss
(cleanly reversible) as the smoke-gate scenario.
