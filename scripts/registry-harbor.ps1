#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Operator wrapper for the per-cluster registry-harbor env -- Phase 0.L.4.

.DESCRIPTION
  Drives terraform/envs/registry-harbor/ -- the HA Harbor container registry:
  2 stateless Harbor application nodes (registry-1/2; round-robin DNS
  registry.nexus.lab) backed by a dedicated PostgreSQL 17 + Redis master-replica
  HA pair (registry-pg-1/2; keepalived VRRP VIP registry-db.nexus.lab .119).
  Image blobs live in MinIO S3 (0.L.1); Trivy scans on push; cosign signs; Vault
  OIDC provides SSO. ADR-0036.

  Pre-flight (see docs/handbook.md):
    1. nexus-infra-vmware foundation env applied (reservations :A4/:AF/:B0/:B1 ->
       .115-.118; registry.nexus.lab -> .115/.116; registry-db.nexus.lab -> VIP .119).
    2. nexus-infra-vmware security env applied (registry-server PKI role + 4 AppRole
       sidecars + KV seeds nexus/registry/* + Vault OIDC provider/client for Harbor).
    3. packer build packer/registry-pg-node + packer/registry-harbor-node.
    4. MinIO (0.L.1) running (the S3 blob backend; bucket `harbor`).

.PARAMETER Verb
  apply | destroy | smoke | cycle | plan | validate
.PARAMETER Vars
  "key=value" pairs forwarded as -var flags.
.PARAMETER SmokeArgs
  Hashtable forwarded to scripts/smoke-0.L.4.ps1.

.EXAMPLE
  pwsh -File scripts\registry-harbor.ps1 cycle
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, Position = 0)]
    [ValidateSet('apply', 'destroy', 'smoke', 'cycle', 'plan', 'validate')]
    [string]$Verb,

    [string[]]$Vars = @(),

    [hashtable]$SmokeArgs = @{}
)

$ErrorActionPreference = 'Stop'

$repoRoot  = Split-Path -Parent $PSScriptRoot
$envDir    = Join-Path $repoRoot 'terraform\envs\registry-harbor'
$smokePath = Join-Path $repoRoot 'scripts\smoke-0.L.4.ps1'

function Write-Step([string]$title) {
    Write-Host ''
    Write-Host "=== $title ===" -ForegroundColor Cyan
}

function Initialize-TerraformIfNeeded {
    if (-not (Test-Path (Join-Path $envDir '.terraform'))) {
        Write-Host "[registry-harbor] .terraform/ missing -- running ``terraform init``..." -ForegroundColor Yellow
        Push-Location $envDir
        try {
            & terraform init
            if ($LASTEXITCODE -ne 0) { throw "terraform init failed (exit $LASTEXITCODE)" }
        } finally {
            Pop-Location
        }
    }
}

function Invoke-Terraform {
    param([Parameter(Mandatory)][string[]]$TfArgs)
    Initialize-TerraformIfNeeded
    Push-Location $envDir
    try {
        & terraform @TfArgs
        if ($LASTEXITCODE -ne 0) { throw "terraform $($TfArgs[0]) failed (exit $LASTEXITCODE)" }
    } finally {
        Pop-Location
    }
}

function Get-VarFlags {
    $flags = @()
    foreach ($v in $Vars) {
        foreach ($piece in ($v -split ',')) {
            $trimmed = $piece.Trim()
            if ($trimmed) { $flags += @('-var', $trimmed) }
        }
    }
    return $flags
}

function Invoke-Apply {
    Write-Step 'terraform apply -auto-approve  (envs/registry-harbor)'
    $argv = @('apply', '-auto-approve')
    $varFlags = Get-VarFlags
    if ($varFlags.Count -gt 0) { $argv += $varFlags }
    Invoke-Terraform $argv
}

function Invoke-Destroy {
    Write-Step 'terraform destroy -auto-approve  (envs/registry-harbor)'
    Invoke-Terraform @('destroy', '-auto-approve')
}

function Invoke-Smoke {
    Write-Step 'pwsh -File smoke-0.L.4.ps1  (Harbor HA registry gate)'
    if (-not (Test-Path $smokePath)) { throw "smoke script not found: $smokePath" }
    & pwsh -NoProfile -File $smokePath @SmokeArgs
    if ($LASTEXITCODE -ne 0) { throw "smoke gate failed (exit $LASTEXITCODE)" }
}

function Invoke-Plan {
    Write-Step 'terraform plan  (envs/registry-harbor)'
    $argv = @('plan')
    $varFlags = Get-VarFlags
    if ($varFlags.Count -gt 0) { $argv += $varFlags }
    Invoke-Terraform $argv
}

function Invoke-Validate {
    Write-Step 'terraform fmt -check -recursive  (envs/registry-harbor)'
    Invoke-Terraform @('fmt', '-check', '-recursive')
    Write-Step 'terraform validate  (envs/registry-harbor)'
    Invoke-Terraform @('validate')
}

switch ($Verb) {
    'apply'    { Invoke-Apply }
    'destroy'  { Invoke-Destroy }
    'smoke'    { Invoke-Smoke }
    'plan'     { Invoke-Plan }
    'validate' { Invoke-Validate }
    'cycle' {
        Invoke-Destroy
        Invoke-Apply
        Invoke-Smoke
    }
}

Write-Host ''
Write-Host "registry-harbor $Verb complete" -ForegroundColor Green
