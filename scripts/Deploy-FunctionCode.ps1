[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $true)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $true)]
  [string]$FunctionAppName,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [ValidateSet('FC1', 'B1', 'Y1')]
  [string]$Plan = 'FC1',

  [switch]$EnableCustomTests,
  [string]$CustomPackageRoot,
  [string]$CustomManifestSha256
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$packageOptions = @{ Plan = $Plan; IncludeExchange = $IncludeExchange; IncludeTeams = $IncludeTeams }
foreach ($name in 'EnableCustomTests', 'CustomPackageRoot', 'CustomManifestSha256') {
  if ($PSBoundParameters.ContainsKey($name)) { $packageOptions[$name] = $PSBoundParameters[$name] }
}
$package = & (Join-Path $PSScriptRoot 'New-MaesterFunctionPackage.ps1') @packageOptions
$zipPath = $package.Path
Write-Host "Deployment package SHA-256: $($package.Sha256)"

try {
  Write-Host "Deploying function code to '$FunctionAppName'..."
  $maxRetries = 3
  $deployed = $false
  for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
    Write-Host "Zip deploy attempt $attempt of $maxRetries..."
    $deployOutput = & az functionapp deployment source config-zip `
      --subscription $SubscriptionId `
      --resource-group $ResourceGroupName `
      --name $FunctionAppName `
      --src $zipPath `
      --timeout 300 `
      --output none `
      --only-show-errors 2>&1
    foreach ($line in $deployOutput) {
      $text = if ($line -is [System.Management.Automation.ErrorRecord]) { $line.Exception.Message } else { "$line" }
      if ($text -match '^WARNING:\s*(.+)') {
        Write-Host "Deployment status: $($Matches[1])"
      } elseif ($text) {
        Write-Host $text
      }
    }
    if ($LASTEXITCODE -eq 0) {
      $deployed = $true
      break
    }
    if ($attempt -lt $maxRetries) {
      Write-Host "Zip deploy attempt $attempt failed (SCM timeout). Retrying in 30 seconds..."
      Start-Sleep -Seconds 30
    }
  }
  if (-not $deployed) {
    throw "Function app zip deployment failed for '$FunctionAppName' after $maxRetries attempts."
  }

  Write-Host "Function code deployed successfully to '$FunctionAppName'."
}
finally {
  Remove-Item -LiteralPath $package.Workspace -Recurse -Force -ErrorAction SilentlyContinue
}
