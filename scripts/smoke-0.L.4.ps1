#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Smoke gate for Phase 0.L.4 -- HA Harbor registry (2 app nodes + dedicated PG/Redis
  HA datastore), MinIO S3 blobs, Trivy, cosign, Vault OIDC. ADR-0036.

.DESCRIPTION
  All checks run via SSH to the nodes (on-node curl/psql/redis-cli/mc where the
  Vault CA + creds are available). Pass -IncludeChaos to add an app-node-loss test
  (stops registry-2's Harbor stack; registry-1 must keep serving the shared state).
#>
[CmdletBinding()]
param(
    [switch]$IncludeChaos
)

$ErrorActionPreference = 'Continue'
$sshUser = 'nexusadmin'
$sshOpts = @('-o', 'ConnectTimeout=10', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=no')

$script:fail = 0
function Check([string]$label, [bool]$ok) {
    if ($ok) { Write-Host "[OK]   $label" } else { Write-Host "[FAIL] $label" -ForegroundColor Red; $script:fail++ }
}
function Rssh([string]$ip, [string]$cmd) {
    return (ssh @sshOpts "$sshUser@$ip" $cmd 2>&1 | Out-String).Trim()
}

$appNodes = [ordered]@{ 'registry-1' = '192.168.70.115'; 'registry-2' = '192.168.70.116' }
$pgNodes  = [ordered]@{ 'registry-pg-1' = '192.168.70.117'; 'registry-pg-2' = '192.168.70.118' }
$primaryIp = '192.168.70.117'; $replicaIp = '192.168.70.118'
$vip = '192.168.70.119'; $minioIp = '192.168.70.141'; $regDns = 'registry.nexus.lab'
$allNodes = @(); $appNodes.GetEnumerator() | ForEach-Object { $allNodes += $_ }; $pgNodes.GetEnumerator() | ForEach-Object { $allNodes += $_ }

# Fetch the Harbor admin pw once (read on registry-1 via its Vault Agent).
$adminPw = (Rssh $appNodes['registry-1'] "export VAULT_ADDR=`$(grep -oP 'address\s*=\s*`"\K[^`"]+' /etc/vault-agent/00-base.hcl); export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt; VAULT_TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token) /usr/local/bin/vault kv get -field=value nexus/registry/harbor-admin")

Write-Host "`n=== Per-node SSH reachability ==="
foreach ($n in $allNodes) { Check "$($n.Value) : SSH echo probe" ((Rssh $n.Value "echo ok") -match 'ok') }

Write-Host "`n=== registry-node firstboot completion ==="
foreach ($n in $allNodes) { Check "$($n.Value) : firstboot-done marker present" ((Rssh $n.Value "test -f /var/lib/registry-node-firstboot-done && echo Y") -match 'Y') }

Write-Host "`n=== Node-identity mapping ==="
foreach ($n in $appNodes.GetEnumerator()) {
    Check "$($n.Value) : hostname == $($n.Key)" ((Rssh $n.Value "hostname") -match "^$($n.Key)$")
    Check "$($n.Value) : NEXUS_ROLE == registry-harbor" ((Rssh $n.Value "sudo grep -oP '^NEXUS_ROLE=\K.*' /etc/nexus-registry/node-identity.env") -match '^registry-harbor$')
}
foreach ($n in $pgNodes.GetEnumerator()) {
    Check "$($n.Value) : hostname == $($n.Key)" ((Rssh $n.Value "hostname") -match "^$($n.Key)$")
    Check "$($n.Value) : NEXUS_ROLE == registry-pg" ((Rssh $n.Value "sudo grep -oP '^NEXUS_ROLE=\K.*' /etc/nexus-registry-pg/node-identity.env") -match '^registry-pg$')
    $expPg = if ($n.Key -eq 'registry-pg-1') { 'primary' } else { 'replica' }
    Check "$($n.Value) : NEXUS_PG_ROLE == $expPg" ((Rssh $n.Value "sudo grep -oP '^NEXUS_PG_ROLE=\K.*' /etc/nexus-registry-pg/node-identity.env") -match "^$expPg$")
}

Write-Host "`n=== Vault Agent active (all 4 nodes) ==="
foreach ($n in $allNodes) { Check "$($n.Value) : nexus-vault-agent.service active" ((Rssh $n.Value "systemctl is-active nexus-vault-agent.service") -match '^active$') }

Write-Host "`n=== nftables (VMnet10 backplane trust) ==="
foreach ($n in $allNodes) { Check "$($n.Value) : VMnet10 backplane trust rule present" ((Rssh $n.Value "sudo nft list ruleset 2>/dev/null | grep -c '192.168.10.0/24'") -match '(?m)^[1-9]') }

Write-Host "`n=== mTLS certs (per-host Vault PKI; role-specific SANs) ==="
foreach ($n in $appNodes.GetEnumerator()) {
    $sans = (Rssh $n.Value "sudo openssl x509 -in /etc/nexus-registry/tls/harbor.crt -noout -ext subjectAltName 2>/dev/null")
    Check "$($n.Value) : harbor cert SAN carries registry.nexus.lab" ($sans -match 'registry\.nexus\.lab')
}
foreach ($n in $pgNodes.GetEnumerator()) {
    $sans = (Rssh $n.Value "sudo openssl x509 -in /etc/nexus-registry-pg/tls/server.crt -noout -ext subjectAltName 2>/dev/null")
    Check "$($n.Value) : pg cert SAN carries registry-db.nexus.lab + VIP $vip" (($sans -match 'registry-db\.nexus\.lab') -and ($sans -match [regex]::Escape($vip)))
}

Write-Host "`n=== PostgreSQL master-replica HA ==="
$rep = (Rssh $primaryIp "sudo -u postgres psql -tAc 'SELECT count(*) FROM pg_stat_replication'")
Check "primary shows 1 streaming standby (got $rep)" ($rep -match '(?m)^1')
Check "replica is in recovery (hot standby)" ((Rssh $replicaIp "sudo -u postgres psql -tAc 'SELECT pg_is_in_recovery()'") -match '(?i)^t')
Check "harbor 'registry' DB exists on primary" ((Rssh $primaryIp "sudo -u postgres psql -tAc `"SELECT 1 FROM pg_database WHERE datname='registry'`"") -match '(?m)^1')

Write-Host "`n=== keepalived VRRP VIP (registry-db.nexus.lab) ==="
$vipCount = 0
foreach ($n in $pgNodes.GetEnumerator()) { if ((Rssh $n.Value "ip -4 -o addr show nic0 | grep -c '$vip'") -match '(?m)^[1-9]') { $vipCount++ } }
Check "VIP $vip bound on exactly one PG node (got $vipCount)" ($vipCount -eq 1)

Write-Host "`n=== Redis HA (master/replica) + VIP reachability ==="
$rpw1 = (Rssh $primaryIp "sudo cat /etc/nexus-registry-pg/redis-password")
$mRole = (Rssh $primaryIp "redis-cli -a '$rpw1' --no-auth-warning info replication 2>/dev/null | tr -d '\r' | grep -oP '^role:\K.*'")
Check "registry-pg-1 Redis role == master" ($mRole -match '^master$')
$sRole = (Rssh $replicaIp "rpw=`$(sudo cat /etc/nexus-registry-pg/redis-password); redis-cli -a `"`$rpw`" --no-auth-warning info replication 2>/dev/null | tr -d '\r' | grep -oP '^role:\K.*'")
Check "registry-pg-2 Redis role == slave" ($sRole -match '^slave$')
$ping = (Rssh $primaryIp "redis-cli -h registry-db.nexus.lab -a '$rpw1' --no-auth-warning ping 2>/dev/null")
Check "Redis answers PING via the VIP (registry-db.nexus.lab:6379)" ($ping -match '(?i)PONG')

Write-Host "`n=== Harbor API health (both app nodes) ==="
# Per-node liveness via localhost (the node FQDN registry-N.nexus.lab resolves to
# 127.0.1.1 via firstboot /etc/hosts; the front door registry.nexus.lab round-robins
# to the real IPs and is checked under DNS below).
foreach ($n in $appNodes.GetEnumerator()) {
    $h = (Rssh $n.Value "curl -fsS -k --max-time 8 https://localhost/api/v2.0/health 2>/dev/null")
    Check "$($n.Key) : Harbor API status == healthy" (($h -match '"status":"healthy"') -and ($h -notmatch '"status":"unhealthy"'))
}

Write-Host "`n=== Round-robin DNS + datastore VIP DNS ==="
$dns = (Rssh '192.168.70.1' "dig +short $regDns @127.0.0.1")
Check "$regDns resolves to both app IPs (.115 + .116)" (($dns -match '192.168.70.115') -and ($dns -match '192.168.70.116'))
$dbdns = (Rssh '192.168.70.1' "dig +short registry-db.nexus.lab @127.0.0.1")
Check "registry-db.nexus.lab resolves to the VIP $vip" ($dbdns -match [regex]::Escape($vip))

Write-Host "`n=== MinIO S3 blob backend (harbor bucket non-empty) ==="
$mn = (Rssh $minioIp "export VAULT_ADDR=`$(grep -oP 'address\s*=\s*`"\K[^`"]+' /etc/vault-agent/00-base.hcl); export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt; TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token); RU=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value nexus/lakehouse/minio/root-user); RP=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value nexus/lakehouse/minio/root-password); sudo mc alias set nexuslocal https://localhost:9000 `"`$RU`" `"`$RP`" >/dev/null; sudo mc ls --recursive nexuslocal/harbor | wc -l")
Check "MinIO s3://harbor has blobs (push landed on the S3 backend; got $mn objects)" ($mn -match '(?m)^[1-9]')

Write-Host "`n=== Harbor content: pushed image + Trivy scan + cosign signature ==="
if ($adminPw) {
    $api = "https://$regDns/api/v2.0"
    $artifacts = (Rssh $appNodes['registry-1'] "curl -fsS --cacert /etc/ssl/certs/registry-ca.pem -u 'admin:$adminPw' '$api/projects/library/repositories/smoke/artifacts?with_scan_overview=true&with_accessory=true' 2>/dev/null")
    Check "library/smoke:v1 artifact present (bootstrap push)" ($artifacts -match '"tags"' -or $artifacts -match 'sha256:')
    Check "Trivy scan overview == Success" ($artifacts -match '"scan_status":"Success"')
    Check "cosign signature accessory present" (($artifacts -match '"accessories"') -and ($artifacts -match 'signature\.cosign|SIGNATURE|"type":"signature') )
    $cfg = (Rssh $appNodes['registry-1'] "curl -fsS --cacert /etc/ssl/certs/registry-ca.pem -u 'admin:$adminPw' '$api/configurations' 2>/dev/null")
    # Harbor returns auth_mode as an object: {"editable":...,"value":"oidc_auth"}
    Check "auth_mode == oidc_auth (Vault OIDC SSO)" ($cfg -match '"auth_mode"\s*:\s*\{[^}]*oidc_auth')
} else {
    Check "Harbor admin pw fetched from Vault KV" $false
}

if ($IncludeChaos) {
    Write-Host "`n=== CHAOS: app-node loss (registry-2 down; registry-1 keeps serving shared state) ==="
    Write-Host "[chaos] stopping registry-2 Harbor stack..."
    Rssh $appNodes['registry-2'] "cd /opt/harbor && sudo docker compose stop" | Out-Null
    # Force registry.nexus.lab -> registry-1 on registry-1 so the pull targets the live node.
    Rssh $appNodes['registry-1'] "echo '192.168.70.115 registry.nexus.lab' | sudo tee -a /etc/hosts >/dev/null" | Out-Null
    $pull = (Rssh $appNodes['registry-1'] "echo '$adminPw' | sudo docker login $regDns -u admin --password-stdin >/dev/null 2>&1; sudo docker rmi $regDns/library/smoke:v1 >/dev/null 2>&1; sudo docker pull $regDns/library/smoke:v1 >/dev/null 2>&1 && echo PULL_OK")
    Check "registry-1 serves pull from shared state while registry-2 is down" ($pull -match 'PULL_OK')
    Rssh $appNodes['registry-1'] "sudo sed -i '/192.168.70.115 registry.nexus.lab/d' /etc/hosts; sudo docker logout $regDns >/dev/null 2>&1" | Out-Null
    Write-Host "[chaos] restarting registry-2 Harbor stack..."
    Rssh $appNodes['registry-2'] "cd /opt/harbor && sudo docker compose start" | Out-Null
}

Write-Host "`n===================================================="
if ($script:fail -eq 0) {
    Write-Host "ALL 0.L.4 SMOKE CHECKS PASSED"
    exit 0
} else {
    Write-Host "0.L.4 SMOKE: $script:fail CHECK(S) FAILED" -ForegroundColor Red
    exit 1
}
