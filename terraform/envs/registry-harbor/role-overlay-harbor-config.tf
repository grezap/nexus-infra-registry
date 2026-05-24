/*
 * role-overlay-harbor-config.tf -- Phase 0.L.4
 *
 * Brings up the HA Harbor application tier on registry-1 (seed) + registry-2:
 *   0. connect backplane; ensure the `harbor` blob bucket exists in MinIO
 *      (created on minio-1 via its admin mc alias; nexus-lakehouse-app carries
 *      the readwrite policy that covers it).
 *   1. SEED (registry-1): start docker -> write the shared HA secretkey (Vault KV)
 *      -> render /opt/harbor/harbor.yml (HTTPS w/ Vault PKI cert, external DB ->
 *      registry-db VIP, external Redis -> VIP, S3 storage -> MinIO + ca_bundle,
 *      Trivy) -> ./install.sh --with-trivy -> wait API healthy.
 *   2. Copy /data/secret seed -> registry-2 (Harbor HA requires identical secrets
 *      across app nodes -- secretkey + CSRF + registry http.secret + jobservice).
 *   3. JOIN (registry-2): start docker -> render harbor.yml -> restore /data/secret
 *      -> ./install.sh --with-trivy -> wait API healthy.
 *   4. Configure Vault OIDC SSO via the Harbor API (auth_mode=oidc_auth) on the
 *      front door; the local admin (Vault KV) stays as break-glass.
 *
 * harbor.yml is rendered ON the node from KV (secrets never transit the build host
 * except the one-time /data/secret HA copy). Blobs in MinIO S3; DB/cache via VIP.
 *
 * Selective ops: var.enable_harbor_config.
 */

resource "null_resource" "harbor_config" {
  count = var.enable_harbor_config ? 1 : 0

  triggers = {
    tls_ids      = join(",", [for k, r in null_resource.registry_tls : r.id if can(regex("^registry-[12]$", k))])
    pg_repl_id   = length(null_resource.registry_pg_replication) > 0 ? null_resource.registry_pg_replication[0].id : "disabled"
    harbor_cfg_v = "1"
    ssh_user     = var.registry_node_user
  }

  depends_on = [null_resource.registry_tls, null_resource.registry_pg_replication]

  provisioner "local-exec" {
    when        = create
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $sshUser    = '${var.registry_node_user}'
      $vmrunPath  = '${var.vmrun_path}'
      $vmOutRoot  = '${var.vm_output_dir_root}'
      $seedIp     = '${var.registry_app_ips[0]}'
      $joinIp     = '${var.registry_app_ips[1]}'
      $minioIp    = '${var.minio_bootstrap_node_ip}'
      $regDns     = '${var.registry_dns_name}'
      $dbDns      = '${var.registry_db_dns_name}'
      $harborDb   = '${var.harbor_db_name}'
      $harborUser = '${var.harbor_db_user}'
      $s3Endpoint = '${var.minio_s3_endpoint}'
      $s3Bucket   = '${var.harbor_blob_bucket}'
      $s3Region   = '${var.minio_region}'
      $oidcIssuer = '${var.vault_oidc_issuer}'
      $kvOidcId   = '${var.kv_oidc_client_id_path}'
      $kvAdmin    = '${var.kv_harbor_admin_path}'
      $kvSecret   = '${var.kv_harbor_secret_key_path}'
      $kvHarborDb = '${var.kv_harbor_db_password_path}'
      $kvRedis    = '${var.kv_redis_password_path}'
      $kvOidc     = '${var.kv_oidc_client_secret_path}'
      $kvS3Ak     = '${var.kv_minio_app_access_key_path}'
      $kvS3Sk     = '${var.kv_minio_app_secret_key_path}'
      $kvMinioRu  = '${var.kv_minio_root_user_path}'
      $kvMinioRp  = '${var.kv_minio_root_password_path}'
      $harborVer  = '2.14.0'  # harbor.yml _version = the X.Y.0 config-schema version (matches the shipped harbor.yml.tmpl), NOT the installer patch 2.14.4
      $sshOpts    = @('-o','ConnectTimeout=10','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')

      # ── 0. Connect backplane on both app nodes (NO-CARRIER auto-fix) ─────
      foreach ($n in @(@{h='registry-1';ip=$seedIp}, @{h='registry-2';ip=$joinIp})) {
        $vmx = Join-Path $vmOutRoot ("09-platform\{0}\{0}.vmx" -f $n.h)
        & $vmrunPath connectNamedDevice $vmx ethernet1 2>&1 | Out-Null
      }
      Start-Sleep -Seconds 2

      # ── 0b. Create the `harbor` bucket in MinIO (on minio-1) ────────────
      $bucketScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
RU=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvMinioRu)
RP=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvMinioRp)
[ -n "`$RU" ] && [ -n "`$RP" ] || { echo "ERROR: empty MinIO root creds from KV" >&2; exit 1; }
sudo mc alias set nexuslocal https://localhost:9000 "`$RU" "`$RP" >/dev/null
sudo mc mb --ignore-existing nexuslocal/$s3Bucket
echo "BUCKET_OK `$(sudo mc ls nexuslocal/ | grep -c $s3Bucket)"
"@
      Write-Host "[harbor-config] ensuring MinIO bucket '$s3Bucket' exists (via minio-1)"
      $out = ($bucketScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$minioIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'BUCKET_OK') { Write-Host $out.Trim(); throw "[harbor-config] MinIO bucket creation failed (rc=$LASTEXITCODE)" }
      Write-Host "[harbor-config] MinIO bucket '$s3Bucket' present"

      # ── render script (runs on each app node; reads KV on-node) ─────────
      $renderScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
ADMINPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvAdmin)
SECRETKEY=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvSecret)
HARBORDBPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvHarborDb)
REDISPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvRedis)
S3AK=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvS3Ak)
S3SK=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvS3Sk)
[ -n "`$ADMINPW" ] && [ -n "`$SECRETKEY" ] && [ -n "`$HARBORDBPW" ] && [ -n "`$REDISPW" ] && [ -n "`$S3AK" ] && [ -n "`$S3SK" ] || { echo "ERROR: empty Harbor creds from KV" >&2; exit 1; }
sudo systemctl enable --now docker
sudo mkdir -p /data /var/log/harbor /data/secret/keys
echo -n "`$SECRETKEY" | sudo tee /data/secret/keys/secretkey >/dev/null
sudo chmod 0600 /data/secret/keys/secretkey
sudo tee /opt/harbor/harbor.yml >/dev/null <<EOF
hostname: $regDns
external_url: https://$regDns
https:
  port: 443
  certificate: /etc/nexus-registry/tls/harbor.crt
  private_key: /etc/nexus-registry/tls/harbor.key
harbor_admin_password: `$ADMINPW
data_volume: /data
storage_service:
  ca_bundle: /etc/nexus-registry/tls/ca.crt
  s3:
    accesskey: `$S3AK
    secretkey: `$S3SK
    region: $s3Region
    regionendpoint: $s3Endpoint
    bucket: $s3Bucket
    secure: true
    v4auth: true
    forcepathstyle: true
external_database:
  harbor:
    host: $dbDns
    port: 5432
    db_name: $harborDb
    username: $harborUser
    password: `$HARBORDBPW
    ssl_mode: require
    max_idle_conns: 50
    max_open_conns: 100
external_redis:
  host: $${dbDns}:6379
  password: `$REDISPW
  registry_db_index: 1
  jobservice_db_index: 2
  trivy_db_index: 5
  idle_timeout_seconds: 30
trivy:
  ignore_unfixed: false
  skip_update: false
  skip_java_db_update: false
  offline_scan: false
  security_check: vuln
  insecure: false
  timeout: 5m0s
jobservice:
  max_job_workers: 10
  max_job_duration_hours: 24
  job_loggers:
    - STD_OUTPUT
    - FILE
  logger_sweeper_duration: 1
notification:
  webhook_job_max_retry: 3
  webhook_job_http_client_timeout: 3
log:
  level: info
  local:
    rotate_count: 50
    rotate_size: 200M
    location: /var/log/harbor
upload_purging:
  enabled: true
  age: 168h
  interval: 24h
  dryrun: false
cache:
  enabled: false
  expire_hours: 24
proxy:
  http_proxy:
  https_proxy:
  no_proxy:
  components:
    - core
    - jobservice
    - trivy
_version: $harborVer
EOF
echo RENDER_OK
"@

      $installScript = @"
set -euo pipefail
cd /opt/harbor
sudo ./install.sh --with-trivy 2>&1 | tail -25
echo INSTALL_OK
"@

      # ── 1. SEED (registry-1): render -> install -> health ───────────────
      Write-Host "[harbor-config registry-1] rendering harbor.yml + secretkey"
      $out = ($renderScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$seedIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'RENDER_OK') { Write-Host $out.Trim(); throw "[harbor-config registry-1] render failed (rc=$LASTEXITCODE)" }
      Write-Host "[harbor-config registry-1] running ./install.sh --with-trivy (offline; a few minutes)"
      $out = ($installScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$seedIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'INSTALL_OK') { Write-Host $out.Trim(); throw "[harbor-config registry-1] install.sh failed (rc=$LASTEXITCODE)" }
      $healthy = $false; $deadline = (Get-Date).AddMinutes(6)
      while ((Get-Date) -lt $deadline) {
        # Per-node liveness via localhost: the node's own FQDN registry-1.nexus.lab
        # resolves to 127.0.1.1 (firstboot /etc/hosts), so curl -k localhost is the
        # robust on-node probe (transient §3.2). The front door registry.nexus.lab
        # correctly round-robins to the real VMnet11 IPs (used by OIDC/bootstrap).
        $h = (ssh @sshOpts "$sshUser@$seedIp" "curl -fsS -k --max-time 8 https://localhost/api/v2.0/health 2>/dev/null" 2>&1 | Out-String)
        if ($h -match '"status":"healthy"' -and $h -notmatch '"status":"unhealthy"') { $healthy = $true; break }
        Start-Sleep -Seconds 10
      }
      if (-not $healthy) {
        $diag = (ssh @sshOpts "$sshUser@$seedIp" "sudo docker ps --format '{{.Names}} {{.Status}}' | head -20" 2>&1 | Out-String)
        Write-Host "--- registry-1 docker ps ---`n$diag"
        throw "[harbor-config registry-1] Harbor API not healthy within 6 min"
      }
      Write-Host "[harbor-config registry-1] Harbor healthy (seed)"

      # ── 2. Copy /data/secret seed -> registry-2 (HA secret coherence) ───
      Write-Host "[harbor-config] copying /data/secret registry-1 -> registry-2 (HA secret coherence)"
      $secretTar = (ssh @sshOpts "$sshUser@$seedIp" "sudo tar czf - -C /data secret 2>/dev/null | base64 -w0" 2>&1 | Out-String).Trim()
      if (-not $secretTar) { throw "[harbor-config] failed to capture /data/secret from registry-1" }

      # ── 3. JOIN (registry-2): render -> restore secret -> install -> health
      Write-Host "[harbor-config registry-2] rendering harbor.yml + secretkey"
      $out = ($renderScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$joinIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'RENDER_OK') { Write-Host $out.Trim(); throw "[harbor-config registry-2] render failed (rc=$LASTEXITCODE)" }
      $restore = @"
set -euo pipefail
echo '$secretTar' | base64 -d | sudo tar xzf - -C /data
echo RESTORE_OK
"@
      $out = ($restore -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$joinIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'RESTORE_OK') { Write-Host $out.Trim(); throw "[harbor-config registry-2] /data/secret restore failed (rc=$LASTEXITCODE)" }
      Write-Host "[harbor-config registry-2] running ./install.sh --with-trivy"
      $out = ($installScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$joinIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'INSTALL_OK') { Write-Host $out.Trim(); throw "[harbor-config registry-2] install.sh failed (rc=$LASTEXITCODE)" }
      $healthy = $false; $deadline = (Get-Date).AddMinutes(6)
      while ((Get-Date) -lt $deadline) {
        $h = (ssh @sshOpts "$sshUser@$joinIp" "curl -fsS -k --max-time 8 https://localhost/api/v2.0/health 2>/dev/null" 2>&1 | Out-String)
        if ($h -match '"status":"healthy"' -and $h -notmatch '"status":"unhealthy"') { $healthy = $true; break }
        Start-Sleep -Seconds 10
      }
      if (-not $healthy) {
        $diag = (ssh @sshOpts "$sshUser@$joinIp" "sudo docker ps --format '{{.Names}} {{.Status}}' | head -20" 2>&1 | Out-String)
        Write-Host "--- registry-2 docker ps ---`n$diag"
        throw "[harbor-config registry-2] Harbor API not healthy within 6 min"
      }
      Write-Host "[harbor-config registry-2] Harbor healthy (join)"

      # ── 4. Configure Vault OIDC SSO via the Harbor API (front door) ─────
      Write-Host "[harbor-config] configuring Vault OIDC SSO (auth_mode=oidc_auth)"
      $oidcScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
ADMINPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvAdmin)
OIDCSEC=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvOidc)
OIDCID=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvOidcId)
[ -n "`$ADMINPW" ] && [ -n "`$OIDCSEC" ] && [ -n "`$OIDCID" ] || { echo "ERROR: empty admin/oidc creds from KV" >&2; exit 1; }
BODY=`$(cat <<JSON
{
  "auth_mode": "oidc_auth",
  "oidc_name": "nexus-vault",
  "oidc_endpoint": "$oidcIssuer",
  "oidc_client_id": "`$OIDCID",
  "oidc_client_secret": "`$OIDCSEC",
  "oidc_scope": "openid,profile,email,groups",
  "oidc_groups_claim": "groups",
  "oidc_user_claim": "preferred_username",
  "oidc_auto_onboard": true,
  "oidc_verify_cert": false
}
JSON
)
HTTP=`$(curl -s -o /tmp/oidc-resp -w '%%{http_code}' --cacert /etc/ssl/certs/registry-ca.pem \
  -u "admin:`$ADMINPW" -X PUT "https://$regDns/api/v2.0/configurations" \
  -H 'Content-Type: application/json' -d "`$BODY")
if [ "`$HTTP" != "200" ]; then echo "ERROR: configurations PUT returned `$HTTP"; cat /tmp/oidc-resp; exit 1; fi
MODE=`$(curl -s --cacert /etc/ssl/certs/registry-ca.pem -u "admin:`$ADMINPW" "https://$regDns/api/v2.0/configurations" | grep -o '"auth_mode":[^,]*' | head -1)
echo "OIDC_OK `$MODE"
"@
      $out = ($oidcScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$seedIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'OIDC_OK') { Write-Host $out.Trim(); throw "[harbor-config] OIDC configuration failed (rc=$LASTEXITCODE)" }
      Write-Host "[harbor-config] HA Harbor up on both nodes; Vault OIDC SSO configured"
    PWSH
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $sshUser = '${self.triggers.ssh_user}'
      $sshOpts = @('-o','ConnectTimeout=5','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')
      foreach ($ip in @('192.168.70.115','192.168.70.116')) {
        ssh @sshOpts "$sshUser@$ip" "cd /opt/harbor && sudo docker compose down 2>/dev/null; sudo rm -rf /data/secret /data/database /opt/harbor/harbor.yml /opt/harbor/docker-compose.yml /opt/harbor/common" 2>$null
      }
      exit 0
    PWSH
  }
}
