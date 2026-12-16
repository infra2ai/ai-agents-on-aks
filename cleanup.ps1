<#
.SYNOPSIS
  Removes the lab of the video "Run AI Agents on AKS": it deletes the resource group, then purges the Foundry resource that Azure keeps for 48 hours after a delete.

.DESCRIPTION
  A deleted Foundry resource is "soft-deleted": its name stays reserved and its quota stays used until it is purged. This script deletes the resource group (everything in it) and purges
  the deleted Foundry resource of that group, so the lab can be deployed again at once. Runs in Windows PowerShell 5.1 and in PowerShell 7 (pwsh) on Windows, macOS and Linux. Safe to run again.

.EXAMPLE
  ./cleanup.ps1

.PARAMETER ResourceGroup
  The resource group given to deploy.ps1.
.PARAMETER KeepDeleted
  Delete, but do not purge (Azure keeps the deleted resource for 48 hours and you can restore it).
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

if ((Invoke-AzCapture @('group', 'exists', '--name', $ResourceGroup)).Text -eq 'true') {
  Say "Deleting the resource group $ResourceGroup (5 to 10 minutes: the cluster goes first)"
  $delete = Invoke-AzCapture @('group', 'delete', '--name', $ResourceGroup, '--yes')
  if ($delete.Code -ne 0) { throw "az group delete failed:`n$($delete.Text)" }
} else {
  Say "No resource group ${ResourceGroup}: nothing to delete there"
}

if (-not $KeepDeleted) {
  $deleted = Invoke-AzCapture @('cognitiveservices', 'account', 'list-deleted', '--output', 'json')
  if ($deleted.Code -eq 0 -and $deleted.Text.StartsWith('[')) {
    foreach ($d in ($deleted.Text | ConvertFrom-Json)) {
      if ($d.id -match "/resourceGroups/$ResourceGroup/deletedAccounts/(?<name>[^/]+)$" -or $d.id -match "/resourcegroups/$ResourceGroup/deletedaccounts/(?<name>[^/]+)$") {
        Say "Purging the deleted Foundry resource $($Matches['name'])"
        $purge = Invoke-AzCapture @('cognitiveservices', 'account', 'purge', '--location', $d.location, '--resource-group', $ResourceGroup, '--name', $Matches['name'])
        if ($purge.Code -ne 0) { Write-Warning "Could not purge $($Matches['name']): $($purge.Text)" }
      }
    }
  }
}

Say 'Done.'
