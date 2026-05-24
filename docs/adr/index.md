# ADR index — nexus-infra-registry

This repo's architectural decisions are **shared ADRs** owned by
[`nexus-platform-plan`](https://github.com/grezap/nexus-platform-plan/tree/main/docs/adr)
(the registry tier touches cross-tier canon: networking, Vault PKI/OIDC, vms.yaml).

| ID | Title | Status |
|---|---|---|
| [0025](https://github.com/grezap/nexus-platform-plan/blob/main/docs/adr/ADR-0025-ha-promise-covers-lb-tier.md) | HA promise covers the load-balancer tier | accepted |
| [0031](https://github.com/grezap/nexus-platform-plan/blob/main/docs/adr/ADR-0031-analytics-client-front-door-round-robin-dns.md) | Client front door — round-robin DNS, no VRRP VIP | accepted |
| [0033](https://github.com/grezap/nexus-platform-plan/blob/main/docs/adr/ADR-0033-minio-distributed-erasure-coded-object-storage.md) | Phase 0.L.1: MinIO distributed EC object storage (the S3 blob backend) | accepted |
| [0036](https://github.com/grezap/nexus-platform-plan/blob/main/docs/adr/ADR-0036-harbor-registry-ha.md) | Phase 0.L.4: Harbor registry HA — 2 app nodes + dedicated PG/Redis HA, MinIO S3 blobs, Vault OIDC | accepted |

Per-repo notes, transient chronologies, and the from-zero rebuild guide live in
[`docs/handbook.md`](../handbook.md).
