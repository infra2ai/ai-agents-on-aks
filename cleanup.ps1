<#
.SYNOPSIS
  Removes the lab of the video "Run AI Agents on AKS": it deletes the resource group, and also removes what Azure would keep after a delete: the Log Analytics workspace (14 days) and the Foundry resource (48 hours).

.DESCRIPTION
  A deleted Foundry resource is "soft-deleted": its name stays reserved and its quota stays used until it is purged. This script deletes the Log Analytics workspaces of the group
  permanently, then the resource group (everything in it), and purges the deleted Foundry resource of that group, so the lab can be deployed again at once. Runs in Windows PowerShell 5.1 and in PowerShell 7 (pwsh) on Windows, macOS and Linux. Safe to run again.

.EXAMPLE
  ./cleanup.ps1

.PARAMETER ResourceGroup
  The resource group given to deploy.ps1.
.PARAMETER KeepDeleted
  Delete, but keep what Azure keeps: the workspace (14 days) and the Foundry resource (48 hours) can then be restored.
#>
[CmdletBinding()]
param(
  [string]$SubscriptionId,
  [string]$ResourceGroup = 'rg-i2a-aks-agent',
  [switch]$KeepDeleted
)

$ErrorActionPreference = 'Stop'

function Say($message) { Write-Host "==> $message" -ForegroundColor Cyan }

# Runs az, keeps what it printed, and does not stop the script (Windows PowerShell 5.1 turns anything a native program writes to stderr into an error when $ErrorActionPreference is 'Stop').
function Invoke-AzCapture([string[]]$AzArgs) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $text = (& az @AzArgs 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text.Trim() }
  } finally { $ErrorActionPreference = $previous }
}

if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI was not found. Install it (https://aka.ms/installazurecli), run az login, and run this script again.' }
if ((Invoke-AzCapture @('account', 'show')).Code -ne 0) { throw 'You are not signed in to Azure CLI. Run az login, and run this script again.' }
if ($SubscriptionId) { $set = Invoke-AzCapture @('account', 'set', '--subscription', $SubscriptionId); if ($set.Code -ne 0) { throw "az account set failed:`n$($set.Text)" } }

$failed = @()
$exists = Invoke-AzCapture @('group', 'exists', '--name', $ResourceGroup, '--only-show-errors')
if ($exists.Code -ne 0) { throw "az group exists failed, so nothing was removed:`n$($exists.Text)" }

if ($exists.Text -eq 'true') {
  # Azure keeps a deleted Log Analytics workspace for 14 days, unless it is deleted with --force before its group goes.
  if (-not $KeepDeleted) {
    $workspaces = Invoke-AzCapture @('monitor', 'log-analytics', 'workspace', 'list', '--resource-group', $ResourceGroup, '--query', '[].name', '--output', 'tsv', '--only-show-errors')
    if ($workspaces.Code -ne 0) { throw "Listing the workspaces failed, so nothing was removed:`n$($workspaces.Text)" }
    foreach ($name in ($workspaces.Text -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
      Say "Deleting the Log Analytics workspace $name permanently"
      $gone = Invoke-AzCapture @('monitor', 'log-analytics', 'workspace', 'delete', '--resource-group', $ResourceGroup, '--workspace-name', $name, '--force', 'true', '--yes', '--only-show-errors')
      if ($gone.Code -ne 0) { Write-Warning "Could not delete the workspace ${name}: $($gone.Text)"; $failed += $name }
    }
  }
  Say "Deleting the resource group $ResourceGroup (5 to 10 minutes: the cluster goes first)"
  $delete = Invoke-AzCapture @('group', 'delete', '--name', $ResourceGroup, '--yes')
  if ($delete.Code -ne 0) { throw "az group delete failed:`n$($delete.Text)" }
} else {
  Say "No resource group ${ResourceGroup}: nothing to delete there"
}

if (-not $KeepDeleted) {
  $deleted = Invoke-AzCapture @('cognitiveservices', 'account', 'list-deleted', '--output', 'json', '--only-show-errors')
  if ($deleted.Code -ne 0) { throw "Listing the deleted Foundry resources failed, so none was purged. Run this script again:`n$($deleted.Text)" }
  $group = [regex]::Escape($ResourceGroup)
  foreach ($d in ($deleted.Text | ConvertFrom-Json)) {
    if ($d.id -match "/resourceGroups/$group/deletedAccounts/(?<name>[^/]+)$") { # -match ignores the case
      $name = $Matches['name']
      Say "Purging the deleted Foundry resource $name"
      $purge = Invoke-AzCapture @('cognitiveservices', 'account', 'purge', '--location', $d.location, '--resource-group', $ResourceGroup, '--name', $name)
      if ($purge.Code -ne 0) { Write-Warning "Could not purge ${name}: $($purge.Text)"; $failed += $name }
    }
  }
}

if ($failed) { throw "Not everything was removed: $($failed -join ', '). Read the warnings above." }
Say 'Done.'
