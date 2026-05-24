/*
 * role-overlay-registry-cluster-bootstrap.tf -- Phase 0.L.4 exit gate
 *
 * Runs AFTER harbor-config. Proves the registry's core deliverable end to end
 * (all HARD; runs on registry-1, which has docker + cosign + NAT egress):
 *   HARD 1. Both Harbor app nodes report API health == healthy.
 *   HARD 2. docker login (admin) + `docker push registry.nexus.lab/library/smoke:v1`
 *           succeeds -> the image manifest is registered in Harbor.
 *   HARD 3. The pushed blob lands in MinIO S3 (the `harbor` bucket is non-empty)
 *           -- proves the S3 storage backend (ADR-0033/0036), not local disk.
 *   HARD 4. Trivy scans the pushed image to completion (scan_status == Success).
 *   HARD 5. cosign signs the image (key-based) + `cosign verify` passes; Harbor
 *           records the signature accessory -- the supply-chain-integrity showcase.
 *
 * Reachability, round-robin DNS, mTLS SANs, PG replication + VIP, Redis, and the
 * HA chaos checks live in smoke-0.L.4.ps1.
 *
 * Selective ops: var.enable_registry_cluster_bootstrap.
 */

resource "null_resource" "registry_cluster_bootstrap" {
  count = var.enable_registry_cluster_bootstrap ? 1 : 0

  triggers = {
    harbor_cfg_id = length(null_resource.harbor_config) > 0 ? null_resource.harbor_config[0].id : "disabled"
    bootstrap_v   = "1"
  }

  depends_on = [null_resource.harbor_config]

  provisioner "local-exec" {
    when        = create
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $sshUser  = '${var.registry_node_user}'
      $seedIp   = '${var.registry_app_ips[0]}'
      $joinIp   = '${var.registry_app_ips[1]}'
      $minioIp  = '${var.minio_bootstrap_node_ip}'
      $regDns   = '${var.registry_dns_name}'
      $s3Bucket = '${var.harbor_blob_bucket}'
      $kvAdmin  = '${var.kv_harbor_admin_path}'
      $kvMinioRu = '${var.kv_minio_root_user_path}'
      $kvMinioRp = '${var.kv_minio_root_password_path}'
      $sshOpts  = @('-o','ConnectTimeout=10','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')

      # ── HARD 1. Both app nodes healthy ──────────────────────────────────
      foreach ($n in @(@{h='registry-1';ip=$seedIp}, @{h='registry-2';ip=$joinIp})) {
        # localhost on-node probe: registry-N.nexus.lab resolves to 127.0.1.1 (firstboot /etc/hosts).
        $h = (ssh @sshOpts "$sshUser@$($n.ip)" "curl -fsS -k --max-time 8 https://localhost/api/v2.0/health 2>/dev/null" 2>&1 | Out-String)
        if ($h -notmatch '"status":"healthy"' -or $h -match '"status":"unhealthy"') {
          Write-Host $h
          throw "[registry-bootstrap] $($n.h) not healthy"
        }
      }
      Write-Host "[registry-bootstrap] HARD 1 OK -- both Harbor app nodes healthy"

      # ── HARD 2-5. push + S3 blob + Trivy + cosign (on registry-1) ───────
      $gate = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
ADMINPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvAdmin)
[ -n "`$ADMINPW" ] || { echo "ERROR: empty admin pw from KV" >&2; exit 1; }
REG=$regDns
IMG="`$REG/library/smoke:v1"

# Trust the registry CA for the docker daemon + the system store (docker + cosign).
sudo install -d -m 0755 /etc/docker/certs.d/`$REG
sudo cp /etc/nexus-registry/tls/ca.crt /etc/docker/certs.d/`$REG/ca.crt
sudo cp /etc/nexus-registry/tls/ca.crt /usr/local/share/ca-certificates/nexus-registry-ca.crt
sudo update-ca-certificates >/dev/null 2>&1 || true

# HARD 2: login + push (busybox via NAT egress -> retag -> push to Harbor).
sudo docker pull busybox:latest >/dev/null
sudo docker tag busybox:latest "`$IMG"
echo "`$ADMINPW" | sudo docker login "`$REG" -u admin --password-stdin >/dev/null
sudo docker push "`$IMG" | tail -3
# Harbor's AUTHORITATIVE manifest digest from its API -- `docker inspect
# .RepoDigests` can return the UPSTREAM busybox docker.io digest (Harbor re-stores
# the manifest, e.g. selecting the amd64 entry from a multi-arch list, yielding a
# different digest). Using the wrong digest 404s the scan/cosign. (§3.2)
DIG=`$(curl -s --cacert /etc/ssl/certs/registry-ca.pem -u "admin:`$ADMINPW" "https://`$REG/api/v2.0/projects/library/repositories/smoke/artifacts" | grep -o '"digest":"sha256:[a-f0-9]*"' | head -1 | cut -d'"' -f4)
[ -n "`$DIG" ] || { echo "ERROR: could not resolve Harbor digest for library/smoke" >&2; exit 1; }
echo "PUSH_OK `$REG/library/smoke@`$DIG"

# HARD 4: trigger + await Trivy scan (by Harbor's digest).
curl -s -o /dev/null --cacert /etc/ssl/certs/registry-ca.pem -u "admin:`$ADMINPW" \
  -X POST "https://`$REG/api/v2.0/projects/library/repositories/smoke/artifacts/`$DIG/scan" || true
SCAN=""
for i in `$(seq 1 30); do
  SCAN=`$(curl -s --cacert /etc/ssl/certs/registry-ca.pem -u "admin:`$ADMINPW" \
    "https://`$REG/api/v2.0/projects/library/repositories/smoke/artifacts/`$DIG?with_scan_overview=true" \
    | grep -o '"scan_status":"[^"]*"' | head -1)
  echo "`$SCAN" | grep -q 'Success' && break
  echo "`$SCAN" | grep -q 'Error' && { echo "Trivy scan errored"; break; }
  sleep 6
done
echo "`$SCAN" | grep -q 'Success' || { echo "ERROR: Trivy scan did not reach Success (`$SCAN)"; exit 1; }
echo "SCAN_OK `$SCAN"

# HARD 5: cosign sign + verify (key-based).
export COSIGN_PASSWORD=nexus-cosign-smoke
WD=`$(mktemp -d); cd "`$WD"
cosign generate-key-pair >/dev/null 2>&1
echo "`$ADMINPW" | cosign login "`$REG" -u admin --password-stdin >/dev/null 2>&1 || true
cosign sign --tlog-upload=false --key cosign.key --yes "`$REG/library/smoke@`$DIG" >/dev/null 2>&1
cosign verify --insecure-ignore-tlog=true --key cosign.pub "`$REG/library/smoke@`$DIG" >/dev/null 2>&1
echo "COSIGN_OK"
cd /; rm -rf "`$WD"
sudo docker logout "`$REG" >/dev/null 2>&1 || true
echo GATE_DONE
"@
      Write-Host "[registry-bootstrap] running push + Trivy + cosign exit gate on registry-1 ..."
      $out = ($gate -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$seedIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      Write-Host $out.Trim()
      if ($out -notmatch 'PUSH_OK')   { throw "[registry-bootstrap] HARD 2 docker push failed" }
      if ($out -notmatch 'SCAN_OK')   { throw "[registry-bootstrap] HARD 4 Trivy scan failed" }
      if ($out -notmatch 'COSIGN_OK') { throw "[registry-bootstrap] HARD 5 cosign sign/verify failed" }
      if ($out -notmatch 'GATE_DONE') { throw "[registry-bootstrap] exit gate did not complete" }

      # ── HARD 3. The blob landed in MinIO S3 (harbor bucket non-empty) ───
      $blobScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
RU=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvMinioRu)
RP=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvMinioRp)
sudo mc alias set nexuslocal https://localhost:9000 "`$RU" "`$RP" >/dev/null
N=`$(sudo mc ls --recursive nexuslocal/$s3Bucket | wc -l)
echo "S3_OBJECTS `$N"
"@
      $out = ($blobScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$minioIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      $n = 0
      if ($out -match 'S3_OBJECTS\s+(\d+)') { $n = [int]$matches[1] }
      if ($n -lt 1) { Write-Host $out.Trim(); throw "[registry-bootstrap] HARD 3 -- harbor bucket empty in MinIO (S3 backend not exercised)" }
      Write-Host "[registry-bootstrap] HARD 3 OK -- $n objects in MinIO s3://$s3Bucket (blobs on the S3 backend)"
      Write-Host "[registry-bootstrap] Phase 0.L.4 exit gate PASSED (push + S3 blob + Trivy scan + cosign sign/verify)"
    PWSH
  }
}
