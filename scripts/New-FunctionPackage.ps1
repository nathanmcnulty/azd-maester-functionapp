#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ZipPath,
  [ValidateSet('FC1', 'B1')][string]$Plan = 'FC1',
  [switch]$IncludeExchange,
  [switch]$IncludeTeams,
  [string]$PackageDirectory,
  [switch]$Maester300Candidate
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ViewerFile([string]$Root, [string]$RelativePath) {
  # Walk the fixed path one component at a time. A normal leaf can hide a
  # linked parent. Never derive a filesystem path from the component lock.
  $item = Get-Item -LiteralPath $Root -Force
  foreach ($part in $RelativePath.Split('/')) {
    if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw "Expected an ordinary directory in Function viewer path: $RelativePath"
    }
    $item = Get-Item -LiteralPath (Join-Path $item.FullName $part) -Force
  }
  if ($item -isnot [IO.FileInfo] -or $item.LinkType -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (-not $IsWindows -and $item.UnixStat.ItemType -ne 'File')) {
    throw "Expected an ordinary unlinked Function viewer file: $RelativePath"
  }
  return $item.FullName
}

function Get-LockedViewerModules([string]$Root) {
  $lock = Get-ViewerFile $Root 'azd-components.lock.json'
  $manifest = Get-Content -LiteralPath $lock -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
  $viewer = @($manifest.components | Where-Object { $_.id -is [string] -and $_.id -ceq 'maester-caddy-viewer' })
  if ($viewer.Count -ne 1) { throw 'Expected one locked Caddy viewer component.' }
  foreach ($name in 'Maester.ViewerContent.psm1', 'Maester.ViewerProjection.psm1') {
    $relative = "viewer/vendor/Azd.MaesterCaddyViewer/scripts/$name"
    $pin = @($viewer[0].files | Where-Object { $_.target -is [string] -and $_.target -ceq $relative })
    if ($pin.Count -ne 1 -or $pin[0].sha256 -isnot [string] -or $pin[0].sha256 -notmatch '\A[0-9a-f]{64}\z') {
      throw "Expected one SHA-256 pin for Function viewer module: $relative"
    }
    $path = Get-ViewerFile $Root $relative
    # Retain the verified bytes so staging doesn't reopen a mutable input.
    $bytes = [IO.File]::ReadAllBytes($path)
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $pin[0].sha256) {
      throw "Mismatched locked Function viewer module: $relative"
    }
    $executable = -not $IsWindows -and ([IO.File]::GetUnixFileMode($path) -band [IO.UnixFileMode]::UserExecute)
    [pscustomobject]@{ Name = $name; Bytes = $bytes; Sha256 = $pin[0].sha256; Executable = $executable }
  }
}

function Assert-StagedViewerModules([string]$Root, $Modules) {
  foreach ($module in $Modules) {
    $path = Get-ViewerFile $Root "MaesterViewer/vendor/$($module.Name)"
    if ((Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash -ine $module.Sha256) {
      throw "Mismatched staged Function viewer module: $($module.Name)"
    }
  }
  if (@(Get-ChildItem -LiteralPath (Join-Path $Root 'MaesterViewer/vendor') -Force).Count -ne $Modules.Count) {
    throw 'Unexpected staged Function viewer files.'
  }
}

$projectRoot = Split-Path $PSScriptRoot -Parent
$srcPath = Join-Path $projectRoot 'src'
& (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -SourcePath $srcPath
foreach ($file in 'host.json', 'requirements.psd1', 'profile.ps1', 'Maester.AssessmentHealth.psm1',
    'MaesterTimerTrigger/function.json', 'MaesterTimerTrigger/run.ps1', 'MaesterTimerTrigger/Invoke-MaesterRun.ps1',
    'MaesterTimerTrigger/Repair-Maester22MdiDiscovery.ps1',
    'MaesterTimerTrigger/Repair-Maester22RecommendationDiscovery.ps1',
    'MaesterTimerTrigger/Repair-Maester22WhatIfDiscovery.ps1',
    'MaesterValidationTrigger/function.json', 'MaesterValidationTrigger/run.ps1') {
  if (-not (Test-Path -LiteralPath (Join-Path $srcPath $file) -PathType Leaf)) {
    throw "Required Function source file is missing: $file"
  }
}
if ($Maester300Candidate -and -not $PackageDirectory) {
  throw 'The Maester 3.0.0 qualification build requires local package archives.'
}
$zipFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ZipPath)
if (Test-Path -LiteralPath $zipFullPath) { throw "ZIP destination already exists: $zipFullPath" }
$viewerModules = @()
if (Test-Path -LiteralPath (Join-Path $srcPath 'MaesterViewer/Publish-FunctionCaddyProjection.ps1') -PathType Leaf) {
  $viewerModules = @(Get-LockedViewerModules $projectRoot)
}
$stagingPath = [IO.Directory]::CreateTempSubdirectory('func-staging-').FullName
$temporaryZip = "$zipFullPath.$([guid]::NewGuid().ToString('N')).tmp"
$ownsZip = $false
try {
  # This builder never carries an approved custom test package.
  Get-ChildItem -LiteralPath $srcPath -Force | Where-Object Name -NE '_maester-custom' | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $stagingPath -Recurse -Force
  }
  if ((Test-Path -LiteralPath (Join-Path $stagingPath 'ApprovedDrift')) -or
      (Test-Path -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Maester300Assessment.ps1'))) {
    throw 'The Function source tree must not contain pre-staged approved drift or Maester 3.0 content.'
  }
  if ($viewerModules.Count) {
    $viewerVendorPath = Join-Path $stagingPath 'MaesterViewer/vendor'
    $null = New-Item -ItemType Directory -Path $viewerVendorPath
    foreach ($module in $viewerModules) {
      $destination = Join-Path $viewerVendorPath $module.Name
      [IO.File]::WriteAllBytes($destination, $module.Bytes)
      if ($module.Executable) { [IO.File]::SetUnixFileMode($destination, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute') }
    }
    Assert-StagedViewerModules $stagingPath $viewerModules
  }

  $hostJsonPath = Join-Path $stagingPath 'host.json'
  $hostJson = Get-Content -LiteralPath $hostJsonPath -Raw | ConvertFrom-Json
  $hostJson.managedDependency = [pscustomobject]@{ enabled = $false }
  $hostJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $hostJsonPath -Encoding utf8
  Set-Content -LiteralPath (Join-Path $stagingPath 'requirements.psd1') -Value '@{}' -Encoding utf8

  $lockPath = Join-Path $projectRoot 'runtime-packages.lock.json'
  if ($Maester300Candidate) {
    $lock = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
    $maester = $lock.packages | Where-Object name -CEQ 'Maester'
    $maester.version = '3.0.0'
    $maester.sha256 = '56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10'
    $lockPath = "$stagingPath.lock.json"
    $lock | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $lockPath
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'Maester300Assessment.ps1') -Destination (Join-Path $stagingPath 'MaesterTimerTrigger')
  }

  $moduleNames = @('Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester', 'Pester', 'DnsClient-PS')
  if ($IncludeExchange) { $moduleNames += @('ExchangeOnlineManagement', 'PackageManagement', 'PowerShellGet') }
  if ($IncludeTeams) { $moduleNames += 'MicrosoftTeams' }

  $install = @{
    LockPath = $lockPath
    DestinationRoot = Join-Path $stagingPath 'Modules'
    PackageNames = $moduleNames
  }
  if ($PackageDirectory) { $install.PackageDirectory = $PackageDirectory }
  & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @install

  # The installer also has access to staging. Recheck before opening the ZIP.
  if ($viewerModules.Count) { Assert-StagedViewerModules $stagingPath $viewerModules }

  $options = [IO.FileStreamOptions]::new()
  $options.Mode = [IO.FileMode]::CreateNew
  $options.Access = [IO.FileAccess]::ReadWrite
  if (-not $IsWindows) {
    $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
  }
  $stream = [IO.File]::Open($temporaryZip, $options)
  $ownsZip = $true
  try { & (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -StagingPath $stagingPath -Stream $stream -Plan $Plan }
  finally { $stream.Dispose() }
  [IO.File]::Move($temporaryZip, $zipFullPath)
  $ownsZip = $false
  Write-Output "Deployment package created: $zipFullPath"
}
finally {
  if ($ownsZip) { Remove-Item -LiteralPath $temporaryZip -Force -ErrorAction SilentlyContinue }
  foreach ($path in $stagingPath, "$stagingPath.lock.json") {
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
  }
}
