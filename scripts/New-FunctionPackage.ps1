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

function Set-FunctionFlexArchivePermissions {
  param([Parameter(Mandatory)][string]$Path)

  # Flex mounts the ZIP under another identity. Make the archive entries readable
  # while preserving source and staging permissions.
  $archive = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Update)
  try {
    foreach ($entry in $archive.Entries) {
      $mode = $entry.ExternalAttributes -shr 16
      $permissions = [IO.UnixFileMode]'GroupRead,OtherRead'
      if ($entry.FullName.EndsWith('/') -or ($mode -band [int][IO.UnixFileMode]::UserExecute)) {
        $permissions = $permissions -bor [IO.UnixFileMode]'GroupExecute,OtherExecute'
      }
      $entry.ExternalAttributes = $entry.ExternalAttributes -bor ([int]$permissions -shl 16)
    }
  } finally {
    $archive.Dispose()
  }
}

$projectRoot = Split-Path $PSScriptRoot -Parent
$srcPath = Join-Path $projectRoot 'src'
foreach ($file in 'host.json', 'requirements.psd1', 'profile.ps1', 'Maester.AssessmentHealth.psm1',
    'MaesterTimerTrigger/function.json', 'MaesterTimerTrigger/run.ps1', 'MaesterTimerTrigger/Invoke-MaesterRun.ps1',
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
try {
  $null = New-Item -ItemType Directory -Path $stagingPath
  # This builder never carries an approved custom test package.
  Get-ChildItem -LiteralPath $srcPath -Force | Where-Object Name -NE '_maester-custom' | ForEach-Object {
    Copy-Item -LiteralPath $_.FullName -Destination $stagingPath -Recurse -Force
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

  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::CreateFromDirectory($stagingPath, $temporaryZip)
  if ($Plan -eq 'FC1' -and ($IsLinux -or $IsMacOS)) {
    Set-FunctionFlexArchivePermissions -Path $temporaryZip
  }
  [IO.File]::Move($temporaryZip, $zipFullPath)
  Write-Output "Deployment package created: $zipFullPath"
}
finally {
  foreach ($path in $stagingPath, "$stagingPath.lock.json", $temporaryZip) {
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
  }
}
