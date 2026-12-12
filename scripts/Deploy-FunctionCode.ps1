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

Import-Module (Join-Path $PSScriptRoot 'FunctionValidation.Core.psm1') -Force

function Get-RetainedPackageVersion {
  param([Parameter(Mandatory)][string]$Path)

  try {
    $stream = [IO.File]::OpenRead($Path)
    try { Get-MaesterFunctionPackageVersion -ZipStream $stream }
    finally { $stream.Dispose() }
  }
  catch {
    throw "Retained Function package '$Path' is missing or is not a valid Maester 2.2.0 or 3.0.0 ZIP."
  }
}

$isCallerPackage = -not [string]::IsNullOrWhiteSpace($PackagePath)
$shouldDeleteZip = $false
$zipPath = $null
$buildZipPath = $null
$resolvedRetain = $null
$retainParent = $null
$previousPackagePath = $null
$previousPackageSha256 = $null
$baselinePackagePath = $null
$baselinePackageSha256 = $null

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

      # Durably persist the original non-3.0.0 baseline BEFORE config-zip runs, so activation
      # failures, timeouts, metadata-recording failures, or retries NEVER relabel a 3.0.0 candidate
      # as the prior baseline.
      $retainStem = [IO.Path]::GetFileNameWithoutExtension($resolvedRetain)
      $retainExt = [IO.Path]::GetExtension($resolvedRetain)
      $baselineJournalPath = Join-Path $retainParent "$retainStem.baseline.json"
      if (Test-Path -LiteralPath $baselineJournalPath) {
        $journal = Get-Content -LiteralPath $baselineJournalPath -Raw | ConvertFrom-Json -AsHashtable
        $baselinePackagePath = [string]$journal['baselinePackagePath']
        $baselinePackageSha256 = ([string]$journal['baselinePackageSha256']).ToLowerInvariant()
        if (-not $baselinePackagePath -or $baselinePackageSha256 -cnotmatch '^[a-f0-9]{64}\z' -or
            -not (Test-Path -LiteralPath $baselinePackagePath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $baselinePackagePath -Algorithm SHA256).Hash -ine $baselinePackageSha256 -or
            (Get-RetainedPackageVersion -Path $baselinePackagePath) -ne '2.2.0') {
          throw "Baseline package journal '$baselineJournalPath' does not identify an intact retained Maester 2.2.0 ZIP."
        }
      }
      elseif ((Test-Path -LiteralPath $resolvedRetain -PathType Leaf) -and
          (Get-RetainedPackageVersion -Path $resolvedRetain) -eq '2.2.0') {
        $baselinePackageSha256 = (Get-FileHash -LiteralPath $resolvedRetain -Algorithm SHA256).Hash.ToLowerInvariant()
        $baseShort = $baselinePackageSha256.Substring(0, 8)
        $baselinePackagePath = Join-Path $retainParent "$retainStem.baseline-$baseShort$retainExt"
        $tempSuffix = [guid]::NewGuid().ToString('N')
        $tmpBaseCopy = "$baselinePackagePath.$tempSuffix.tmp"
        $tmpJournal = "$baselineJournalPath.$tempSuffix.tmp"
        try {
          if (-not (Test-Path -LiteralPath $baselinePackagePath -PathType Leaf)) {
            Copy-Item -LiteralPath $resolvedRetain -Destination $tmpBaseCopy
            if ((Get-FileHash -LiteralPath $tmpBaseCopy -Algorithm SHA256).Hash -ine $baselinePackageSha256) {
              throw 'The retained ZIP changed while it was being copied.'
            }
            [IO.File]::Move($tmpBaseCopy, $baselinePackagePath)
          }
          if ((Get-FileHash -LiteralPath $baselinePackagePath -Algorithm SHA256).Hash -ine $baselinePackageSha256 -or
              (Get-RetainedPackageVersion -Path $baselinePackagePath) -ne '2.2.0') {
            throw "Existing baseline ZIP '$baselinePackagePath' is not the expected Maester 2.2.0 package."
          }
          [ordered]@{
            baselinePackagePath   = $baselinePackagePath
            baselinePackageSha256 = $baselinePackageSha256
            recordedAt            = (Get-Date).ToUniversalTime().ToString('o')
          } | ConvertTo-Json | Set-Content -LiteralPath $tmpJournal -Encoding utf8
          [IO.File]::Move($tmpJournal, $baselineJournalPath)
        }
        finally {
          Remove-Item -LiteralPath $tmpBaseCopy, $tmpJournal -Force -ErrorAction SilentlyContinue
        }
        Write-Host "Recorded baseline package at '$baselinePackagePath' (SHA-256: $baselinePackageSha256)."
      }

      $buildZipPath = "$resolvedRetain.build-$([guid]::NewGuid().ToString('N')).zip"
      & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $buildZipPath | Out-Null
      $zipPath = $buildZipPath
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

  # Rotate any prior retained ZIP and promote the newly built ZIP ONLY AFTER config-zip succeeds,
  # so a failed deployment never overwrites the last known-good retained package.
  if ($resolvedRetain -and $buildZipPath) {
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
      [IO.File]::Copy($resolvedRetain, $candidate)
      $previousPackagePath = $candidate
      Write-Host "Preserved previous retained package at '$previousPackagePath' (SHA-256: $previousPackageSha256)."
    }
    [IO.File]::Move($buildZipPath, $resolvedRetain, $true)
    $buildZipPath = $null
    $zipPath = $resolvedRetain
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
      BaselinePackagePath   = $baselinePackagePath
      BaselinePackageSha256 = $baselinePackageSha256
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
