<#
.SYNOPSIS
  Deploys the lab of the video "Run AI Agents on AKS": a model in Microsoft Foundry, a container registry, an AKS cluster and a small Python agent that calls the model without a key.

.DESCRIPTION
  1. Checks the tools, the sign-in and the quota of the model.
  2. Deploys bicep/main.bicep: the model, the registry, the cluster with Container Insights, the managed identity, its trust and its role.
  3. Builds the image in the registry (az acr build: Docker is not needed on your computer).
  4. Applies the Kubernetes manifests in k8s/ and waits until the agent answers a question.
  Runs in Windows PowerShell 5.1 and in PowerShell 7 (pwsh) on Windows, macOS and Linux. Safe to run again.

.EXAMPLE
  ./deploy.ps1

.EXAMPLE
  ./deploy.ps1 -ResourceGroup my-group -Location swedencentral

.PARAMETER SubscriptionId
  The subscription to use. Without it, the one that az account show prints.
.PARAMETER Prefix
  Starts the names of the resources: 2 to 12 lowercase letters and digits, a letter first.
.PARAMETER Capacity
  Capacity of the model deployment, in thousands of tokens a minute.
.PARAMETER NodeSize
  The virtual machine size of the cluster node.
#>
[CmdletBinding()]
param(
  [string]$SubscriptionId,
  [string]$ResourceGroup = 'rg-i2a-aks-agent',
  [string]$Location = 'eastus2',
  [ValidatePattern('^[a-z][a-z0-9]{1,11}$')]
  [string]$Prefix = 'i2aagent',
  [string]$Model = 'gpt-5-mini',
  [string]$ModelVersion = '2025-08-07',
  [int]$Capacity = 20,
  [string]$NodeSize = 'Standard_D2s_v5'
)

$ErrorActionPreference = 'Stop'
$env:PYTHONIOENCODING = 'utf-8' # the build log has characters that some Windows consoles cannot print

function Say($message) { Write-Host "==> $message" -ForegroundColor Cyan }

# Runs a program, keeps what it printed, and does not stop the script (Windows PowerShell 5.1 turns anything a native program writes to stderr into an error when $ErrorActionPreference is 'Stop').
function Invoke-Capture([string]$Program, [string[]]$Arguments) {
  $previous = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $text = (& $Program @Arguments 2>&1 | ForEach-Object { "$_" }) -join "`n"
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = $text.Trim() }
  } finally { $ErrorActionPreference = $previous }
}
function Assert-Ok($result, $what) { if ($result.Code -ne 0) { throw "$what failed (exit code $($result.Code)):`n$($result.Text)" } }

# ---------- 1. Checks ----------
if (-not (Get-Command az -ErrorAction SilentlyContinue)) { throw 'Azure CLI was not found. Install it (https://aka.ms/installazurecli), run az login, and run this script again.' }
if (-not (Get-Command kubectl -ErrorAction SilentlyContinue)) { throw 'kubectl was not found. Install it with: az aks install-cli (then open a new terminal), and run this script again.' }
if ((Invoke-Capture 'az' @('account', 'show')).Code -ne 0) { throw 'You are not signed in to Azure CLI. Run az login, and run this script again.' }
if ($SubscriptionId) { Assert-Ok (Invoke-Capture 'az' @('account', 'set', '--subscription', $SubscriptionId)) 'az account set' }
Say "Subscription: $((Invoke-Capture 'az' @('account', 'show', '--query', 'name', '--output', 'tsv')).Text)"

foreach ($provider in 'Microsoft.CognitiveServices', 'Microsoft.ContainerRegistry', 'Microsoft.ContainerService', 'Microsoft.ManagedIdentity', 'Microsoft.OperationalInsights', 'Microsoft.OperationsManagement', 'Microsoft.Insights') {
  if ((Invoke-Capture 'az' @('provider', 'show', '--namespace', $provider, '--query', 'registrationState', '--output', 'tsv')).Text -ne 'Registered') {
    Say "Registering the resource provider $provider (once per subscription, a minute or two)"
    Assert-Ok (Invoke-Capture 'az' @('provider', 'register', '--namespace', $provider, '--wait')) "Registering $provider"
  }
}

$exists = (Invoke-Capture 'az' @('group', 'exists', '--name', $ResourceGroup)).Text -eq 'true'
if (-not $exists) {
  $usage = Invoke-Capture 'az' @('cognitiveservices', 'usage', 'list', '--location', $Location, '--output', 'json', '--only-show-errors')
  if ($usage.Code -eq 0 -and $usage.Text.StartsWith('[')) {
    $row = $usage.Text | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object { $_.name.value -like "*.GlobalStandard.$Model" } | Select-Object -First 1
    if ($row -and ($row.limit - $row.currentValue) -lt $Capacity) { throw "Not enough quota for $Model in ${Location}: $($row.limit - $row.currentValue) left, $Capacity needed. Use -Capacity or -Location." }
  }
}

# ---------- 2. The Azure resources ----------
Say "Creating the resource group $ResourceGroup in $Location"
Assert-Ok (Invoke-Capture 'az' @('group', 'create', '--name', $ResourceGroup, '--location', $Location, '--output', 'none')) 'az group create'

Say 'Deploying the model, the registry, the cluster and the identity (5 to 10 minutes)'
$deployArgs = @('deployment', 'group', 'create', '--resource-group', $ResourceGroup, '--name', 'aks-agent', '--template-file', (Join-Path (Join-Path $PSScriptRoot 'bicep') 'main.bicep'),
  '--parameters', "prefix=$Prefix", "modelName=$Model", "modelVersion=$ModelVersion", "capacity=$Capacity", "nodeSize=$NodeSize", '--output', 'none', '--only-show-errors')
$deployment = Invoke-Capture 'az' $deployArgs
if ($deployment.Code -ne 0 -and $deployment.Text -match 'soft-?delet|FlagMustBeSetForRestore') {
  throw "A deleted Foundry resource still holds the name. Run ./cleanup.ps1 -ResourceGroup $ResourceGroup, which purges it, and run this script again."
}
Assert-Ok $deployment 'The deployment'
$shown = Invoke-Capture 'az' @('deployment', 'group', 'show', '--resource-group', $ResourceGroup, '--name', 'aks-agent', '--query', 'properties.outputs', '--output', 'json', '--only-show-errors')
Assert-Ok $shown 'Reading the deployment'
$out = $shown.Text | ConvertFrom-Json
$registry = $out.registryName.value
$cluster = $out.clusterName.value

# ---------- 3. The image ----------
Say "Building the image in the registry $registry"
Assert-Ok (Invoke-Capture 'az' @('acr', 'build', '--registry', $registry, '--image', 'agent:v1', (Join-Path $PSScriptRoot 'app'), '--only-show-errors')) 'az acr build'

# ---------- 4. Kubernetes ----------
Say "Connecting kubectl to the cluster $cluster"
$credentials = @('aks', 'get-credentials', '--resource-group', $ResourceGroup, '--name', $cluster, '--overwrite-existing', '--only-show-errors')
if ($env:KUBECONFIG) { $credentials += @('--file', $env:KUBECONFIG) }
Assert-Ok (Invoke-Capture 'az' $credentials) 'az aks get-credentials'

Say 'Applying the manifests'
$manifest = (Get-Content -Raw (Join-Path (Join-Path $PSScriptRoot 'k8s') 'agent.yaml')) -replace '<CLIENT_ID>', $out.identityClientId.value -replace '<REGISTRY>', $registry -replace '<FOUNDRY>', $out.foundryName.value -replace 'value: gpt-5-mini', "value: $Model"
$filled = Join-Path ([IO.Path]::GetTempPath()) "agent-$([guid]::NewGuid().ToString('N')).yaml"
try {
  [IO.File]::WriteAllText($filled, $manifest)
  Assert-Ok (Invoke-Capture 'kubectl' @('--context', $cluster, 'apply', '-f', $filled)) 'kubectl apply'
} finally { Remove-Item $filled -ErrorAction SilentlyContinue }
Assert-Ok (Invoke-Capture 'kubectl' @('--context', $cluster, 'apply', '-f', (Join-Path (Join-Path $PSScriptRoot 'k8s') 'hpa.yaml'))) 'kubectl apply (autoscaler)'
Assert-Ok (Invoke-Capture 'kubectl' @('--context', $cluster, 'rollout', 'status', 'deployment/agent', '--namespace', 'agents', '--timeout', '300s')) 'Starting the agent'

Say 'Waiting until the agent answers (a new role can take five minutes to work)'
$answer = $null
foreach ($try in 1..32) {
  $ip = (Invoke-Capture 'kubectl' @('--context', $cluster, 'get', 'service', 'agent', '--namespace', 'agents', '--output', 'jsonpath={.status.loadBalancer.ingress[0].ip}')).Text
  if ($ip -match '^\d+\.\d+\.\d+\.\d+$') {
    try {
      $answer = Invoke-RestMethod -Method Post -Uri "http://$ip/ask" -ContentType 'application/json' -Body '{"question":"What time is it in Tokyo, and which pod are you running on?"}' -TimeoutSec 60
      break
    } catch { Write-Verbose "Try ${try}: $($_.Exception.Message)" }
  }
  Start-Sleep -Seconds 15
}
if (-not $answer) { throw 'The agent did not answer in time. Read its log: kubectl logs -n agents deployment/agent' }

Say "The agent answered: $($answer.answer)"
Write-Host ''
Write-Host "  Open the agent      http://$ip"
Write-Host '  Watch the pods      kubectl get pods -n agents --watch'
Write-Host '  Make it scale       kubectl apply -f k8s/load.yaml'
Write-Host '  Remove the public address when you finish testing: it has no sign-in, so anyone who finds it can spend your tokens.'
Write-Host '                      kubectl delete service agent -n agents'
Write-Host "  Remove everything   ./cleanup.ps1 -ResourceGroup $ResourceGroup"
