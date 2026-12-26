#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ZipPath,
  [ValidateSet('FC1', 'B1')][string]$Plan = 'FC1',
  [switch]$IncludeExchange,
  [switch]$IncludeTeams,
  [string]$PackageDirectory,
  [switch]$Maester300Candidate,
  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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
$stagingPath = Join-Path ([IO.Path]::GetTempPath()) "func-staging-$([guid]::NewGuid().ToString('N'))"
$temporaryZip = "$zipFullPath.$([guid]::NewGuid().ToString('N')).tmp"
$ownsZip = $false
try {
  $null = New-Item -ItemType Directory -Path $stagingPath
  # This builder never carries an approved custom test package.
  Get-ChildItem -LiteralPath $srcPath -Force | Where-Object Name -NE '_maester-custom' | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $stagingPath -Recurse -Force
  }
  if ((Test-Path -LiteralPath (Join-Path $stagingPath 'ApprovedDrift')) -or
      (Test-Path -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Integrity')) -or
      (Test-Path -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Maester300Assessment.ps1'))) {
    throw 'The Function source tree must not contain pre-staged approved drift or Maester 3.0 content.'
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
    $profile = Get-Item -LiteralPath (Join-Path $PSScriptRoot 'Maester300Integrity.ps1')
    $digest = 'E172D57D5C400C7FC29F83D9ABDD15F17BDE58BCDD3F59E6911DBA0038E8680F'
    if ($profile.LinkType -or (Get-FileHash -LiteralPath $profile.FullName).Hash -cne $digest) {
      throw 'Candidate integrity profile mismatch.'
    }
    $custom = New-Item -ItemType Directory -Path (Join-Path $stagingPath 'MaesterTimerTrigger/Integrity/Custom')
    $staged = Join-Path $custom.FullName 'Integrity.Tests.ps1'
    Copy-Item -LiteralPath $profile.FullName -Destination $staged
    if ((Get-FileHash -LiteralPath $staged).Hash -cne $digest) { throw 'Staged integrity profile mismatch.' }
  }

  $moduleNames = @('Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester', 'Pester', 'DnsClient-PS')
  if ($IncludeExchange) { $moduleNames += @('ExchangeOnlineManagement', 'PackageManagement', 'PowerShellGet') }
  if ($IncludeTeams) { $moduleNames += 'MicrosoftTeams' }

  # The inspectable builder retains the exact lock consumed by the installer.
  if ($PassThru) { $lockBytes = [IO.File]::ReadAllBytes($lockPath) }
  $install = @{
    LockPath = $lockPath
    DestinationRoot = Join-Path $stagingPath 'Modules'
    PackageNames = $moduleNames
  }
  if ($PackageDirectory) { $install.PackageDirectory = $PackageDirectory }
  & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @install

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
  if ($PassThru) { [pscustomobject]@{ LockBytes = $lockBytes } }
  else { Write-Output "Deployment package created: $zipFullPath" }
}
finally {
  if ($ownsZip) { Remove-Item -LiteralPath $temporaryZip -Force -ErrorAction SilentlyContinue }
  foreach ($path in $stagingPath, "$stagingPath.lock.json") {
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
  }
}
