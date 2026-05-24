/*
 * role-overlay-registry-pg-replication.tf -- Phase 0.L.4
 *
 * Stands up the dedicated registry datastore: a PostgreSQL master-replica HA pair
 * with co-located Redis, fronted by a keepalived VRRP VIP (registry-db.nexus.lab
 * .119). The two Harbor app nodes reach DB :5432 + cache :6379 via the VIP.
 *   0. connect ethernet1 backplane on both (NO-CARRIER auto-fix; PG + Redis
 *      replication ride VMnet10).
 *   1. PRIMARY (registry-pg-1): conf.d drop-in (wal_level=replica, ssl) + pg_hba
 *      (replication over backplane + harbor over VMnet11 TLS) + roles (repluser,
 *      harbor) + the `registry` DB; Redis master (requirepass, bind 0.0.0.0).
 *   2. REPLICA (registry-pg-2): stop + wipe PGDATA + pg_basebackup -R from the
 *      primary's backplane IP + start as a hot standby; Redis replica of primary.
 *   3. keepalived on both (VRRP VIP .119, unicast, state BACKUP + nopreempt;
 *      notify_master promotes PG + promotes Redis to master; notify_backup demotes
 *      Redis to a replica of the peer).
 *   4. verify pg_stat_replication shows the standby streaming + VIP bound on one.
 *
 * Hex KV passwords (openssl rand -hex) are inline-safe in SQL (no quoting traps).
 * All creds read on-node via the local Vault Agent token; never transit the host.
 * Redis holds only Harbor's cache + job queue (non-authoritative); a cold cache
 * after failover is acceptable -- Harbor rebuilds it.
 *
 * Selective ops: var.enable_registry_pg_replication.
 */

resource "null_resource" "registry_pg_replication" {
  count = var.enable_registry_pg_replication ? 1 : 0

  triggers = {
    tls_pg_ids = join(",", [for k, r in null_resource.registry_tls : r.id if can(regex("registry-pg", k))])
    pg_repl_v  = "1"
    ssh_user   = var.registry_node_user
  }

  depends_on = [null_resource.registry_tls]

  provisioner "local-exec" {
    when        = create
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $sshUser    = '${var.registry_node_user}'
      $vmrunPath  = '${var.vmrun_path}'
      $vmOutRoot  = '${var.vm_output_dir_root}'
      $primaryIp  = '${var.registry_pg_primary_ip}'
      $replicaIp  = '${var.registry_pg_replica_ip}'
      $primaryBp  = '${var.registry_pg_primary_backplane}'
      $replicaBp  = '${var.registry_pg_replica_backplane}'
      $vip        = '${var.registry_db_vip}'
      $kvSuper    = '${var.kv_pg_superuser_password_path}'
      $kvRepl     = '${var.kv_pg_replication_password_path}'
      $kvHarbor   = '${var.kv_harbor_db_password_path}'
      $kvRedis    = '${var.kv_redis_password_path}'
      $harborDb   = '${var.harbor_db_name}'
      $harborUser = '${var.harbor_db_user}'
      $sshOpts    = @('-o','ConnectTimeout=10','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')

      # ── 0. Connect the VMnet10 backplane (NO-CARRIER auto-fix) ───────────
      foreach ($n in @(@{h='registry-pg-1';ip=$primaryIp;bp=$primaryBp}, @{h='registry-pg-2';ip=$replicaIp;bp=$replicaBp})) {
        $vmx = Join-Path $vmOutRoot ("09-platform\{0}\{0}.vmx" -f $n.h)
        & $vmrunPath connectNamedDevice $vmx ethernet1 2>&1 | Out-Null
      }
      Start-Sleep -Seconds 3
      foreach ($n in @(@{ip=$primaryIp;bp=$primaryBp}, @{ip=$replicaIp;bp=$replicaBp})) {
        ssh @sshOpts "$sshUser@$($n.ip)" 'sudo systemctl restart systemd-networkd' 2>&1 | Out-Null
        $deadline = (Get-Date).AddMinutes(2); $up = $false
        while ((Get-Date) -lt $deadline) {
          $has = (ssh @sshOpts "$sshUser@$($n.ip)" "ip -4 -o addr show nic1 2>/dev/null | grep -c '$($n.bp)'" 2>&1 | Out-String).Trim()
          if ($has -match '(?m)^[1-9]') { $up = $true; break }
          Start-Sleep -Seconds 5
        }
        if (-not $up) { throw "[registry-pg] backplane nic1 never came up on $($n.ip)" }
      }
      Write-Host "[registry-pg] backplane up on both datastore nodes"

      # ── 1. PRIMARY setup (PG + Redis master) ────────────────────────────
      $primaryScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
SUPERPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvSuper)
REPLPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvRepl)
HARBORPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvHarbor)
REDISPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvRedis)
[ -n "`$SUPERPW" ] && [ -n "`$REPLPW" ] && [ -n "`$HARBORPW" ] && [ -n "`$REDISPW" ] || { echo "ERROR: empty datastore creds from KV" >&2; exit 1; }
PGVER=17
CONF=/etc/postgresql/`$PGVER/main
sudo mkdir -p `$CONF/conf.d
sudo tee `$CONF/conf.d/nexus-registry.conf >/dev/null <<EOF
listen_addresses = '*'
wal_level = replica
max_wal_senders = 10
max_replication_slots = 10
hot_standby = on
password_encryption = scram-sha-256
ssl = on
ssl_cert_file = '/etc/nexus-registry-pg/tls/server.crt'
ssl_key_file = '/etc/nexus-registry-pg/tls/server.key'
ssl_ca_file = '/etc/nexus-registry-pg/tls/ca.crt'
EOF
grep -q "include_dir = 'conf.d'" `$CONF/postgresql.conf || echo "include_dir = 'conf.d'" | sudo tee -a `$CONF/postgresql.conf >/dev/null
if ! sudo grep -q 'NEXUS-REGISTRY-HBA' `$CONF/pg_hba.conf; then
  sudo tee -a `$CONF/pg_hba.conf >/dev/null <<EOF
# NEXUS-REGISTRY-HBA
host    replication   repluser   192.168.10.0/24   scram-sha-256
hostssl $harborDb     $harborUser 192.168.70.0/24  scram-sha-256
hostssl all           postgres   192.168.70.0/24   scram-sha-256
EOF
fi
sudo pg_ctlcluster `$PGVER main start 2>/dev/null || sudo systemctl start postgresql@`$PGVER-main || true
sudo systemctl enable postgresql@`$PGVER-main >/dev/null 2>&1 || true
for i in `$(seq 1 30); do sudo -u postgres pg_isready -q && break; sleep 2; done
sudo -u postgres psql -c "ALTER USER postgres WITH PASSWORD '`$SUPERPW'"
if sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='repluser'" | grep -q 1; then
  sudo -u postgres psql -c "ALTER ROLE repluser WITH REPLICATION LOGIN PASSWORD '`$REPLPW'"
else
  sudo -u postgres psql -c "CREATE ROLE repluser WITH REPLICATION LOGIN PASSWORD '`$REPLPW'"
fi
if sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='$harborUser'" | grep -q 1; then
  sudo -u postgres psql -c "ALTER ROLE $harborUser WITH LOGIN PASSWORD '`$HARBORPW'"
else
  sudo -u postgres psql -c "CREATE ROLE $harborUser WITH LOGIN PASSWORD '`$HARBORPW'"
fi
sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='$harborDb'" | grep -q 1 || sudo -u postgres psql -c "CREATE DATABASE $harborDb OWNER $harborUser"
sudo pg_ctlcluster `$PGVER main reload 2>/dev/null || sudo systemctl reload postgresql@`$PGVER-main || true

# ── Redis MASTER ──
echo "`$REDISPW" | sudo tee /etc/nexus-registry-pg/redis-password >/dev/null
sudo chmod 0640 /etc/nexus-registry-pg/redis-password
sudo chown root:postgres /etc/nexus-registry-pg/redis-password
sudo tee /etc/redis/nexus-registry-redis.conf >/dev/null <<EOF
bind 0.0.0.0 -::1
protected-mode no
port 6379
requirepass `$REDISPW
masterauth `$REDISPW
appendonly no
save ""
EOF
# Append an include of our drop-in to the stock redis.conf (idempotent).
grep -q 'nexus-registry-redis.conf' /etc/redis/redis.conf || echo "include /etc/redis/nexus-registry-redis.conf" | sudo tee -a /etc/redis/redis.conf >/dev/null
sudo systemctl enable redis-server >/dev/null 2>&1 || true
sudo systemctl restart redis-server
sleep 2
redis-cli -a "`$REDISPW" --no-auth-warning replicaof no one >/dev/null 2>&1 || true
echo PRIMARY_OK
"@
      Write-Host "[registry-pg] configuring PRIMARY (registry-pg-1: PG + Redis master)"
      $out = ($primaryScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$primaryIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'PRIMARY_OK') { Write-Host $out.Trim(); throw "[registry-pg] primary setup failed (rc=$LASTEXITCODE)" }

      # ── 2. REPLICA setup (pg_basebackup + Redis replica) ────────────────
      $replicaScript = @"
set -euo pipefail
export VAULT_ADDR=`$(grep -oP 'address\s*=\s*"\K[^"]+' /etc/vault-agent/00-base.hcl)
export VAULT_CACERT=/etc/vault-agent/ca-bundle.crt
TOKEN=`$(sudo cat /var/run/nexus-vault-agent/token)
REPLPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvRepl)
REDISPW=`$(VAULT_TOKEN=`$TOKEN /usr/local/bin/vault kv get -field=value $kvRedis)
[ -n "`$REPLPW" ] && [ -n "`$REDISPW" ] || { echo "ERROR: empty replica creds from KV" >&2; exit 1; }
PGVER=17
CONF=/etc/postgresql/`$PGVER/main
DATA=/var/lib/postgresql/`$PGVER/main
sudo mkdir -p `$CONF/conf.d
sudo tee `$CONF/conf.d/nexus-registry.conf >/dev/null <<EOF
listen_addresses = '*'
wal_level = replica
hot_standby = on
password_encryption = scram-sha-256
ssl = on
ssl_cert_file = '/etc/nexus-registry-pg/tls/server.crt'
ssl_key_file = '/etc/nexus-registry-pg/tls/server.key'
ssl_ca_file = '/etc/nexus-registry-pg/tls/ca.crt'
EOF
grep -q "include_dir = 'conf.d'" `$CONF/postgresql.conf || echo "include_dir = 'conf.d'" | sudo tee -a `$CONF/postgresql.conf >/dev/null
echo "$${primaryBp}:5432:replication:repluser:`$REPLPW" | sudo tee /var/lib/postgresql/.pgpass >/dev/null
sudo chown postgres:postgres /var/lib/postgresql/.pgpass
sudo chmod 0600 /var/lib/postgresql/.pgpass

# ── Redis REPLICA (config; keepalived notify scripts drive role) ──
echo "`$REDISPW" | sudo tee /etc/nexus-registry-pg/redis-password >/dev/null
sudo chmod 0640 /etc/nexus-registry-pg/redis-password
sudo chown root:postgres /etc/nexus-registry-pg/redis-password
sudo tee /etc/redis/nexus-registry-redis.conf >/dev/null <<EOF
bind 0.0.0.0 -::1
protected-mode no
port 6379
requirepass `$REDISPW
masterauth `$REDISPW
appendonly no
save ""
replicaof $primaryBp 6379
EOF
grep -q 'nexus-registry-redis.conf' /etc/redis/redis.conf || echo "include /etc/redis/nexus-registry-redis.conf" | sudo tee -a /etc/redis/redis.conf >/dev/null
sudo systemctl enable redis-server >/dev/null 2>&1 || true
sudo systemctl restart redis-server

# ── PG standby via pg_basebackup ──
if sudo test -f `$DATA/standby.signal; then
  if sudo -u postgres psql -tAc "SELECT status FROM pg_stat_wal_receiver" 2>/dev/null | grep -qi streaming; then
    echo "REPLICA_OK (already standby + streaming)"; exit 0
  fi
  sudo pg_ctlcluster `$PGVER main restart 2>/dev/null || sudo systemctl restart postgresql@`$PGVER-main || true
  echo "REPLICA_OK (already standby; .pgpass refreshed + restarted)"; exit 0
fi
sudo pg_ctlcluster `$PGVER main stop 2>/dev/null || sudo systemctl stop postgresql@`$PGVER-main || true
sudo rm -rf `$DATA
sudo install -d -m 0700 -o postgres -g postgres `$DATA
sudo -u postgres env PGPASSWORD="`$REPLPW" pg_basebackup -h $primaryBp -p 5432 -U repluser -D `$DATA -Fp -Xs -P -R
sudo pg_ctlcluster `$PGVER main start 2>/dev/null || sudo systemctl start postgresql@`$PGVER-main
sudo systemctl enable postgresql@`$PGVER-main >/dev/null 2>&1 || true
for i in `$(seq 1 30); do sudo -u postgres psql -tAc "SELECT pg_is_in_recovery()" 2>/dev/null | grep -qi t && break; sleep 2; done
echo REPLICA_OK
"@
      Write-Host "[registry-pg] configuring REPLICA (registry-pg-2: pg_basebackup + Redis replica)"
      $out = ($replicaScript -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$replicaIp" "tr -d '\r' | bash -s" 2>&1 | Out-String
      if ($LASTEXITCODE -ne 0 -or $out -notmatch 'REPLICA_OK') { Write-Host $out.Trim(); throw "[registry-pg] replica setup failed (rc=$LASTEXITCODE)" }

      # ── 3. keepalived on both (VRRP VIP, state BACKUP + nopreempt) ──────
      foreach ($n in @(@{ip=$primaryIp;src=$primaryIp;peer=$replicaIp;peerbp=$replicaBp;prio=110}, @{ip=$replicaIp;src=$replicaIp;peer=$primaryIp;peerbp=$primaryBp;prio=100})) {
        $promote = @"
#!/bin/bash
# nexus-registry-promote.sh -- this node just became the VIP holder (MASTER).
# 1. promote PG if it is a standby (failover).
if sudo -u postgres psql -tAc "SELECT pg_is_in_recovery()" 2>/dev/null | grep -qi t; then
  /usr/bin/pg_ctlcluster 17 main promote
fi
# 2. promote Redis to master.
RPW=`$(sudo cat /etc/nexus-registry-pg/redis-password 2>/dev/null)
/usr/bin/redis-cli -a "`$RPW" --no-auth-warning replicaof no one >/dev/null 2>&1 || true
"@
        $demote = @"
#!/bin/bash
# nexus-registry-demote.sh -- this node is now BACKUP (lost the VIP).
# Make its Redis a replica of the peer (the current VIP holder / new master).
RPW=`$(sudo cat /etc/nexus-registry-pg/redis-password 2>/dev/null)
/usr/bin/redis-cli -a "`$RPW" --no-auth-warning replicaof $($n.peerbp) 6379 >/dev/null 2>&1 || true
"@
        $promoteB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes(($promote -replace "`r`n","`n")))
        $demoteB64  = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes(($demote  -replace "`r`n","`n")))
        $kaConf = @"
global_defs {
  script_user root
}
vrrp_script chk_pg {
  script "/usr/local/sbin/nexus-registry-pg-check.sh"
  interval 5
  fall 2
  rise 2
}
vrrp_instance VI_REGISTRY_DB {
  state BACKUP
  nopreempt
  interface nic0
  virtual_router_id 73
  priority $($n.prio)
  advert_int 1
  unicast_src_ip $($n.src)
  unicast_peer {
    $($n.peer)
  }
  authentication {
    auth_type PASS
    auth_pass regdbvrp
  }
  virtual_ipaddress {
    $vip/24 dev nic0
  }
  notify_master "/etc/keepalived/nexus-registry-promote.sh"
  notify_backup "/etc/keepalived/nexus-registry-demote.sh"
  track_script {
    chk_pg
  }
}
"@
        $kaB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes(($kaConf -replace "`r`n","`n")))
        $kaStage = @"
set -euo pipefail
# keepalived's track_script must call the VERSIONED pg_isready binary, NOT the
# /usr/bin/pg_isready pg_wrapper symlink (fails under keepalived's exec context).
sudo tee /usr/local/sbin/nexus-registry-pg-check.sh >/dev/null <<'EOS'
#!/bin/bash
exec /usr/lib/postgresql/17/bin/pg_isready -q -h 127.0.0.1 -p 5432
EOS
sudo chmod 0755 /usr/local/sbin/nexus-registry-pg-check.sh
echo '$promoteB64' | base64 -d | sudo tee /etc/keepalived/nexus-registry-promote.sh >/dev/null
sudo chmod 0755 /etc/keepalived/nexus-registry-promote.sh
echo '$demoteB64' | base64 -d | sudo tee /etc/keepalived/nexus-registry-demote.sh >/dev/null
sudo chmod 0755 /etc/keepalived/nexus-registry-demote.sh
echo '$kaB64' | base64 -d | sudo tee /etc/keepalived/keepalived.conf >/dev/null
sudo systemctl enable keepalived >/dev/null 2>&1 || true
sudo systemctl restart keepalived
echo KA_OK
"@
        $out = ($kaStage -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$($n.ip)" "tr -d '\r' | bash -s" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or $out -notmatch 'KA_OK') { Write-Host $out.Trim(); throw "[registry-pg] keepalived setup failed on $($n.ip) (rc=$LASTEXITCODE)" }
      }

      # ── 4. Verify replication + VIP (retry -- the standby connects async) ─
      $rep = "0"
      $vdeadline = (Get-Date).AddMinutes(4)
      while ((Get-Date) -lt $vdeadline) {
        $rep = (ssh @sshOpts "$sshUser@$primaryIp" "sudo -u postgres psql -tAc 'SELECT count(*) FROM pg_stat_replication'" 2>&1 | Out-String).Trim()
        if ($rep -match '(?m)^[1-9]') { break }
        Start-Sleep -Seconds 5
      }
      if ($rep -notmatch '(?m)^[1-9]') {
        $diag = (ssh @sshOpts "$sshUser@$replicaIp" "sudo journalctl -u postgresql@17-main --no-pager -n 15" 2>&1 | Out-String)
        Write-Host "pg_stat_replication=$rep`n--- replica PG log ---`n$diag"
        throw "[registry-pg] primary shows no streaming standby"
      }
      $vipUp = $false
      $vdeadline2 = (Get-Date).AddMinutes(2)
      while ((Get-Date) -lt $vdeadline2) {
        $cnt = 0
        foreach ($pgip in @($primaryIp, $replicaIp)) {
          $h = (ssh @sshOpts "$sshUser@$pgip" "ip -4 -o addr show nic0 | grep -c '$vip'" 2>&1 | Out-String).Trim()
          if ($h -match '(?m)^[1-9]') { $cnt++ }
        }
        if ($cnt -eq 1) { $vipUp = $true; break }
        Start-Sleep -Seconds 5
      }
      if (-not $vipUp) {
        $kj = (ssh @sshOpts "$sshUser@$primaryIp" "sudo journalctl -u keepalived --no-pager -n 15" 2>&1 | Out-String)
        Write-Host "--- keepalived (registry-pg-1) ---`n$kj"
        throw "[registry-pg] VRRP VIP $vip not bound on exactly one PG node"
      }
      Write-Host "[registry-pg] datastore HA up -- streaming standby count=$rep; VIP $vip bound; Redis master/replica configured"
    PWSH
  }

  provisioner "local-exec" {
    when        = destroy
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $sshUser = '${self.triggers.ssh_user}'
      $sshOpts = @('-o','ConnectTimeout=5','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')
      foreach ($ip in @('192.168.70.117','192.168.70.118')) {
        ssh @sshOpts "$sshUser@$ip" "sudo systemctl disable --now keepalived 2>/dev/null; sudo systemctl disable --now redis-server 2>/dev/null; sudo systemctl disable --now postgresql@17-main 2>/dev/null; sudo rm -f /etc/keepalived/keepalived.conf /etc/keepalived/nexus-registry-promote.sh /etc/keepalived/nexus-registry-demote.sh /etc/postgresql/17/main/conf.d/nexus-registry.conf /etc/redis/nexus-registry-redis.conf" 2>$null
      }
      exit 0
    PWSH
  }
}
