#Requires -Version 7.6
[CmdletBinding()]
param(
  [switch]$IncludeExchange,
  [switch]$IncludeTeams,
  [ValidateSet('FC1', 'B1')][string]$Plan = 'FC1',
  [string]$ModulePackageDirectory,
  [switch]$EnableCustomTests,
  [switch]$LegacyMaester,
  [string]$CustomPackageRoot,
  [string]$CustomManifestSha256,
  [string]$TemporaryRoot
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($EnableCustomTests -and (-not $CustomPackageRoot -or -not $CustomManifestSha256)) {
  throw 'Custom tests require both an approved local package and its separately reviewed manifest SHA-256.'
}
if (-not $EnableCustomTests -and ($PSBoundParameters.ContainsKey('CustomPackageRoot') -or $PSBoundParameters.ContainsKey('CustomManifestSha256'))) {
  throw 'Custom package arguments require explicit -EnableCustomTests.'
}

$projectRoot = Split-Path $PSScriptRoot -Parent
$srcPath = Join-Path $projectRoot 'src'
& (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -SourcePath $srcPath
foreach ($file in 'host.json', 'requirements.psd1', 'profile.ps1',
    'MaesterTimerTrigger/function.json', 'MaesterTimerTrigger/run.ps1', 'MaesterTimerTrigger/Invoke-MaesterRun.ps1',
    'MaesterValidationTrigger/function.json', 'MaesterValidationTrigger/run.ps1', 'Maester.AssessmentHealth.psm1',
    'MaesterTimerTrigger/Repair-Maester22MdiDiscovery.ps1',
    'MaesterTimerTrigger/Repair-Maester22RecommendationDiscovery.ps1', 'MaesterTimerTrigger/Repair-Maester22WhatIfDiscovery.ps1') {
  if (-not (Test-Path -LiteralPath (Join-Path $srcPath $file) -PathType Leaf)) {
    throw "Required function app file is missing: $file"
  }
}

$custom = $null
if ($EnableCustomTests) {
  Import-Module (Join-Path $srcPath 'Maester.CustomTests.psm1') -Force
  $custom = Read-MaesterCustomPackage $CustomPackageRoot $CustomManifestSha256
  if ($custom.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }
}

$workspace = if (-not $TemporaryRoot) {
  [IO.Directory]::CreateTempSubdirectory('maester-function-package-').FullName
} else {
  $parent = (Resolve-Path -LiteralPath $TemporaryRoot -ErrorAction Stop).ProviderPath
  $path = Join-Path $parent "maester-function-package-$([guid]::NewGuid().ToString('N'))"
  if ($IsWindows) {
    [IO.Directory]::CreateDirectory($path).FullName
  } else {
    $ownerAccess = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute
    [IO.Directory]::CreateDirectory($path, $ownerAccess).FullName
  }
}
try {
  $stagingPath = Join-Path $workspace 'app'
  $null = New-Item -ItemType Directory -Path $stagingPath
  # The reserved package directory can only be supplied by explicit approval.
  Get-ChildItem -LiteralPath $srcPath -Force | Where-Object Name -NE '_maester-custom' | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $stagingPath -Recurse -Force
  }

  if ((Test-Path -LiteralPath (Join-Path $stagingPath 'ApprovedDrift')) -or
      (Test-Path -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Maester300Assessment.ps1'))) {
    throw 'The Function source tree must not contain pre-staged approved drift or Maester 3.0 content.'
  }

  $hostJsonPath = Join-Path $stagingPath 'host.json'
  $hostJson = Get-Content -LiteralPath $hostJsonPath -Raw | ConvertFrom-Json
  $hostJson.managedDependency = [pscustomobject]@{ enabled = $false }
  $hostJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $hostJsonPath -Encoding utf8
  Set-Content -LiteralPath (Join-Path $stagingPath 'requirements.psd1') -Value '@{}' -Encoding utf8

  $moduleNames = @('Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester', 'Pester', 'DnsClient-PS')
  if ($IncludeExchange) { $moduleNames += @('ExchangeOnlineManagement', 'PackageManagement', 'PowerShellGet') }
  if ($IncludeTeams) { $moduleNames += 'MicrosoftTeams' }
  $moduleOptions = @{
    LockPath = Join-Path $projectRoot 'runtime-packages.lock.json'
    DestinationRoot = Join-Path $stagingPath 'Modules'
    PackageNames = $moduleNames
  }
  if ($custom -or $LegacyMaester) {
    $moduleOptions.LockPath = Join-Path $workspace 'legacy-runtime.lock.json'
    & (Join-Path $PSScriptRoot 'New-FunctionLegacyRuntimeLock.ps1') -OutputPath $moduleOptions.LockPath
  }
  if ($ModulePackageDirectory) { $moduleOptions.PackageDirectory = $ModulePackageDirectory }
  & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @moduleOptions
  if (-not $?) { throw 'Locked module installer did not complete.' }

  if ($custom) {
    $customRoot = Join-Path $stagingPath '_maester-custom'
    $null = New-Item -ItemType Directory -Path $customRoot
    [IO.File]::WriteAllBytes((Join-Path $customRoot 'manifest.json'), $custom.ManifestBytes)
    [IO.File]::WriteAllBytes((Join-Path $customRoot 'package.zip'), $custom.ArchiveBytes)
    $timerPath = Join-Path $stagingPath 'MaesterTimerTrigger/Invoke-MaesterRun.ps1'
    $timer = [IO.File]::ReadAllText($timerPath)
    $marker = '(?m)^\$approvedCustomManifestSha256 = \$null(?=\r?$)'
    if ([regex]::Matches($timer, $marker).Count -ne 1) { throw 'custom.activationMarkerMismatch' }
    $activation = '$approvedCustomManifestSha256 = ' + "'$($custom.ManifestSha256)'"
    [IO.File]::WriteAllText($timerPath, [regex]::Replace($timer, $marker, { param($match) $activation }))
  }

  $zipPath = Join-Path $workspace 'function-app.zip'
  $zipOptions = [IO.FileStreamOptions]::new()
  $zipOptions.Mode = [IO.FileMode]::CreateNew
  $zipOptions.Access = [IO.FileAccess]::ReadWrite
  if (-not $IsWindows) {
    $zipOptions.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
  }
  $zipStream = [IO.File]::Open($zipPath, $zipOptions)
  try { & (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -StagingPath $stagingPath -Stream $zipStream -Plan $Plan }
  finally { $zipStream.Dispose() }
  Remove-Item -LiteralPath $stagingPath -Recurse -Force
  [pscustomobject]@{
    Path = $zipPath
    Workspace = $workspace
    Sha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    CustomManifestSha256 = if ($custom) { $custom.ManifestSha256 } else { $null }
  }
}
catch {
  Remove-Item -LiteralPath $workspace -Recurse -Force
  throw
}
