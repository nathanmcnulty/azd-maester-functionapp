[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ZipPath,
  [ValidateSet('FC1', 'B1', 'Y1')][string]$Plan = 'FC1',
  [switch]$IncludeExchange,
  [switch]$IncludeTeams,
  [string]$PackageDirectory,
  [switch]$Maester220Baseline
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$srcPath = Join-Path $projectRoot 'src'
foreach ($file in 'host.json', 'requirements.psd1', 'profile.ps1',
    'MaesterTimerTrigger/function.json', 'MaesterTimerTrigger/run.ps1',
    'MaesterTimerTrigger/Invoke-MaesterRun.ps1',
    'MaesterTimerTrigger/Maester300Assessment.ps1',
    'MaesterValidationTrigger/function.json', 'MaesterValidationTrigger/run.ps1') {
  if (-not (Test-Path -LiteralPath (Join-Path $srcPath $file) -PathType Leaf)) {
    throw "Required Function source file is missing: $file"
  }
}
if ($Maester220Baseline -and -not $PackageDirectory) {
  throw 'The offline Maester 2.2.0 legacy-branch compatibility build requires local package archives. For real hosted rollback, deploy the retained previously validated 2.2.0 ZIP bytes.'
}
$zipFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ZipPath)
if (Test-Path -LiteralPath $zipFullPath) { throw "ZIP destination already exists: $zipFullPath" }
$zipParent = Split-Path -Path $zipFullPath -Parent
if (-not [string]::IsNullOrWhiteSpace($zipParent) -and -not (Test-Path -LiteralPath $zipParent -PathType Container)) {
  $null = New-Item -ItemType Directory -Path $zipParent -Force
}
$stagingPath = Join-Path ([IO.Path]::GetTempPath()) "func-staging-$([guid]::NewGuid().ToString('N'))"
$temporaryZip = "$zipFullPath.$([guid]::NewGuid().ToString('N')).tmp"
try {
  Copy-Item -LiteralPath $srcPath -Destination $stagingPath -Recurse -Force
  $hostJsonPath = Join-Path $stagingPath 'host.json'
  $hostJson = Get-Content -LiteralPath $hostJsonPath -Raw | ConvertFrom-Json
  $hostJson.functionTimeout = if ($Plan -eq 'Y1') { '00:10:00' } else { '00:30:00' }
  $hostJson.managedDependency = [pscustomobject]@{ enabled = $false }
  $hostJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $hostJsonPath -Encoding utf8
  Set-Content -LiteralPath (Join-Path $stagingPath 'requirements.psd1') -Value '@{}' -Encoding utf8

  $lockPath = Join-Path $projectRoot 'runtime-packages.lock.json'
  if ($Maester220Baseline) {
    # Offline legacy-branch compatibility test helper only; real rollback must use retained 2.2.0 ZIP bytes.
    $lock = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
    $maester = $lock.packages | Where-Object name -CEQ 'Maester'
    $maester.version = '2.2.0'
    $maester.sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
    $lockPath = "$stagingPath.lock.json"
    $lock | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $lockPath
    Remove-Item -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Maester300Assessment.ps1') -Force
  }

  $moduleNames = @('Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester', 'Pester', 'DnsClient-PS')
  if ($IncludeExchange) { $moduleNames += @('ExchangeOnlineManagement', 'PackageManagement', 'PowerShellGet') }
  if ($IncludeTeams) { $moduleNames += 'MicrosoftTeams' }

  $install = @{
    LockPath        = $lockPath
    DestinationRoot = Join-Path $stagingPath 'Modules'
    PackageNames    = $moduleNames
  }
  if ($PackageDirectory) { $install.PackageDirectory = $PackageDirectory }
  & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @install

  Add-Type -AssemblyName System.IO.Compression.FileSystem
  [IO.Compression.ZipFile]::CreateFromDirectory($stagingPath, $temporaryZip)
  [IO.File]::Move($temporaryZip, $zipFullPath)
  $zipHash = (Get-FileHash -LiteralPath $zipFullPath -Algorithm SHA256).Hash.ToLowerInvariant()
  Write-Output "Deployment package created: $zipFullPath (SHA-256: $zipHash)"
}
finally {
  foreach ($path in $stagingPath, "$stagingPath.lock.json", $temporaryZip) {
    Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
  }
}
