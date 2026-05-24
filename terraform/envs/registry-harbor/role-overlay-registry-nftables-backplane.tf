/*
 * role-overlay-registry-nftables-backplane.tf -- Phase 0.L.4
 *
 * Pushes the per-cluster nftables ruleset to all 4 registry-tier nodes (2 Harbor
 * app + 2 PG/Redis datastore) + `nft -f`. Single combined ruleset (opening a port
 * a node doesn't listen on is harmless):
 *   - trust the VMnet10 backplane (PG streaming replication + Redis replication
 *     between the 2 datastore nodes);
 *   - VMnet11: Harbor HTTPS :443 (app nodes); PG :5432 + Redis :6379 from the 4
 *     registry IPs (Harbor app reaches the datastore VIP over VMnet11; PG peers);
 *     VRRP (IP protocol 112) between the 2 datastore nodes for keepalived unicast;
 *   - Docker forward-chain accepts (docker0 + compose `br*` bridges) so Harbor's
 *     intra-container + published-port traffic survives the inet forward drop
 *     (per ADR-0018/0019 + memory/feedback_nftables_flush_ruleset_wipes_docker.md).
 *
 * Per memory/feedback_cluster_template_nftables_backplane.md (VMnet10 rule) +
 * feedback_nftables_runtime_add_after_drop.md (atomic `nft -f`). If docker is
 * already running when this re-applies, it restarts docker afterward (nft -f wipes
 * Docker's iptables-nft chains).
 */

locals {
  registry_all_nodes = {
    "registry-1"    = "192.168.70.115"
    "registry-2"    = "192.168.70.116"
    "registry-pg-1" = "192.168.70.117"
    "registry-pg-2" = "192.168.70.118"
  }
}

resource "null_resource" "registry_nftables_backplane" {
  count = var.enable_registry_nftables_backplane ? 1 : 0

  triggers = {
    node_ips     = join(",", values(local.registry_all_nodes))
    nftables_v   = "1"
    ssh_user     = var.registry_node_user
    boot_timeout = var.registry_cluster_timeout_minutes
  }

  depends_on = [
    module.registry_1, module.registry_2,
    module.registry_pg_1, module.registry_pg_2,
  ]

  provisioner "local-exec" {
    when        = create
    interpreter = ["pwsh", "-NoProfile", "-Command"]
    command     = <<-PWSH
      $nodes       = @{ ${join("; ", [for h, ip in local.registry_all_nodes : "'${h}' = '${ip}'"])} }
      $sshUser     = '${var.registry_node_user}'
      $bootTimeout = ${var.registry_cluster_timeout_minutes}
      $sshOpts     = @('-o','ConnectTimeout=10','-o','BatchMode=yes','-o','StrictHostKeyChecking=no')

      $ruleset = @'
#!/usr/sbin/nft -f
flush ruleset
table inet filter {
    chain input {
        type filter hook input priority 0; policy drop;
        iif "lo" accept
        ct state { established, related } accept
        ct state invalid drop
        ip protocol icmp   accept
        ip6 nexthdr icmpv6 accept
        ip protocol vrrp accept comment "keepalived VRRP unicast (registry-db datastore VIP)"
        iifname "nic0" ip saddr 192.168.70.0/24 tcp dport 22   accept comment "SSH from VMnet11"
        iifname "nic0" ip saddr 192.168.70.0/24 tcp dport 9100 accept comment "node_exporter from VMnet11"
        iifname "nic1" ip saddr 192.168.10.0/24 accept comment "trusted datastore backplane (VMnet10) -- PG + Redis replication"
        iifname "nic0" ip saddr 192.168.70.0/24 tcp dport 443 accept comment "Harbor HTTPS from VMnet11 (app nodes; round-robin registry.nexus.lab)"
        iifname "nic0" ip saddr { 192.168.70.115, 192.168.70.116, 192.168.70.117, 192.168.70.118 } tcp dport { 5432, 6379 } accept comment "PG + Redis from the 4 registry IPs (Harbor app -> datastore VIP; PG/Redis peers)"
        counter drop
    }
    chain forward {
        type filter hook forward priority 0; policy drop;
        ct state { established, related } accept
        iifname "docker0" accept comment "Docker default bridge (in)"
        oifname "docker0" accept comment "Docker default bridge (out)"
        iifname "br*" accept comment "Docker compose bridges (in) -- Harbor intra-container"
        oifname "br*" accept comment "Docker compose bridges (out) -- Harbor published-port DNAT"
    }
    chain output  { type filter hook output priority 0; policy accept; }
}
'@
      $rulesetB64 = [Convert]::ToBase64String([System.Text.UTF8Encoding]::new($false).GetBytes(($ruleset -replace "`r`n","`n")))

      foreach ($entry in $nodes.GetEnumerator()) {
        $hostName = $entry.Key
        $ip       = $entry.Value
        Write-Host "[registry-nftables $hostName] waiting for SSH + firstboot marker..."
        $deadline = (Get-Date).AddMinutes($bootTimeout)
        $booted = $false
        while ((Get-Date) -lt $deadline) {
          $probe = (ssh @sshOpts "$sshUser@$ip" "test -f /var/lib/registry-node-firstboot-done && echo READY" 2>&1 | Out-String).Trim()
          if ($probe -match 'READY') { $booted = $true; break }
          Start-Sleep -Seconds 15
        }
        if (-not $booted) { throw "[registry-nftables $hostName] SSH + firstboot marker never ready after $bootTimeout min" }

        $apply = @"
set -euo pipefail
echo '$rulesetB64' | base64 -d | sudo tee /etc/nftables.conf > /dev/null
sudo nft -f /etc/nftables.conf
sudo systemctl enable nftables >/dev/null 2>&1 || true
# nft -f atomically wipes Docker's iptables-nft chains; if docker is already up
# (selective re-apply on a live Harbor node), restart it to reinstate them.
if systemctl is-active --quiet docker; then sudo systemctl restart docker; fi
echo NFT_OK
"@
        $out = ($apply -replace "`r`n","`n") | ssh @sshOpts "$sshUser@$ip" "tr -d '\r' | bash -s" 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0 -or $out -notmatch 'NFT_OK') { Write-Host $out.Trim(); throw "[registry-nftables $hostName] nft -f failed (rc=$LASTEXITCODE)" }
        Write-Host "[registry-nftables $hostName] ruleset applied"
      }
    PWSH
  }
}
