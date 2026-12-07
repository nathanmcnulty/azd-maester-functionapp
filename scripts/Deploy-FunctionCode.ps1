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

  [Parameter(Mandatory = $false)]
  [string]$PackagePath,

  [Parameter(Mandatory = $false)]
  [string]$ExpectedPackageSha256,

  [Parameter(Mandatory = $false)]
  [string]$RetainPackagePath,

  [Parameter(Mandatory = $false)]
  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$isCallerPackage = -not [string]::IsNullOrWhiteSpace($PackagePath)
$shouldDeleteZip = $false
$zipPath = $null
$buildZipPath = $null
$previousPackagePath = $null
$previousPackageSha256 = $null

try {
  if ($isCallerPackage) {
    $zipPath = (Resolve-Path -LiteralPath $PackagePath -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
      throw "Specified deployment package does not exist: $PackagePath"
    }
  }
  else {
    if (-not [string]::IsNullOrWhiteSpace($RetainPackagePath)) {
      $resolvedRetain = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RetainPackagePath)
      $retainParent = Split-Path -Path $resolvedRetain -Parent
      if (-not [string]::IsNullOrWhiteSpace($retainParent) -and -not (Test-Path -LiteralPath $retainParent -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $retainParent -Force
      }
      $buildZipPath = "$resolvedRetain.build-$([guid]::NewGuid().ToString('N')).zip"
      & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $buildZipPath | Out-Null

      $builtHash = (Get-FileHash -LiteralPath $buildZipPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
      if (-not [string]::IsNullOrWhiteSpace($ExpectedPackageSha256) -and
          -not [StringComparer]::OrdinalIgnoreCase.Equals($builtHash, $ExpectedPackageSha256.Trim())) {
        throw "Deployment ZIP SHA-256 ($builtHash) did not match expected ($($ExpectedPackageSha256.Trim()))."
      }

      if (Test-Path -LiteralPath $resolvedRetain -PathType Leaf) {
        $previousPackageSha256 = (Get-FileHash -LiteralPath $resolvedRetain -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
        $stem = [IO.Path]::GetFileNameWithoutExtension($resolvedRetain)
        $ext = [IO.Path]::GetExtension($resolvedRetain)
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
        $shortHash = $previousPackageSha256.Substring(0, 8)
        $candidate = Join-Path $retainParent "$stem.prev-$stamp-$shortHash$ext"
        $suffix = 1
        while (Test-Path -LiteralPath $candidate) {
          $candidate = Join-Path $retainParent "$stem.prev-$stamp-$shortHash-$suffix$ext"
          $suffix++
        }
        [IO.File]::Move($resolvedRetain, $candidate)
        $previousPackagePath = $candidate
        Write-Host "Preserved previous retained package at '$previousPackagePath' (SHA-256: $previousPackageSha256)."
      }

      [IO.File]::Move($buildZipPath, $resolvedRetain)
      $buildZipPath = $null
      $zipPath = $resolvedRetain
    }
    else {
      $shouldDeleteZip = $true
      $zipPath = Join-Path ([IO.Path]::GetTempPath()) "function-app-deploy-$([guid]::NewGuid().ToString('N')).zip"
      & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $zipPath | Out-Null
    }
  }

  $packageSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
  if (-not [string]::IsNullOrWhiteSpace($ExpectedPackageSha256) -and
      -not [StringComparer]::OrdinalIgnoreCase.Equals($packageSha256, $ExpectedPackageSha256.Trim())) {
    throw "Deployment ZIP SHA-256 ($packageSha256) did not match expected ($($ExpectedPackageSha256.Trim()))."
  }

  Write-Host "Deploying function code to '$FunctionAppName' (ZIP SHA-256: $packageSha256)..."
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
      }
      elseif ($text) {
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

  Write-Host "Function code deployed successfully to '$FunctionAppName' (ZIP SHA-256: $packageSha256)."
  if ($PassThru) {
    return [pscustomobject]@{
      FunctionAppName       = $FunctionAppName
      PackagePath           = if ($shouldDeleteZip) { $null } else { $zipPath }
      PackageSha256         = $packageSha256
      Retained              = (-not $shouldDeleteZip)
      PreviousPackagePath   = $previousPackagePath
      PreviousPackageSha256 = $previousPackageSha256
    }
  }
}
finally {
  if ($buildZipPath -and (Test-Path -LiteralPath $buildZipPath)) {
    Remove-Item -LiteralPath $buildZipPath -Force -ErrorAction SilentlyContinue
  }
  if ($shouldDeleteZip -and $zipPath) {
    try {
      Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
    }
    catch {
      Write-Verbose "Could not remove temporary deployment artifacts."
    }
  }
}
