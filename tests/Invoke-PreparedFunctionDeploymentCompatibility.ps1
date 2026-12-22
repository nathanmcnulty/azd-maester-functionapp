#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)
$ErrorActionPreference = 'Stop'

$repo = Split-Path $PSScriptRoot -Parent
$revision = & git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Could not identify prepared deployment source revision.' }
$work = [IO.Directory]::CreateTempSubdirectory('prepared-function-test-').FullName
$saved = @{}
foreach ($key in 'PATH','TEMP','TMP','TMPDIR','FIXTURE_MODE','FIXTURE_CASE') {
  $saved[$key] = [Environment]::GetEnvironmentVariable($key)
}
try {
  $callerRoot = Join-Path $work 'caller'
  $bin = Join-Path $work 'bin'
  $null = New-Item -ItemType Directory -Path $callerRoot, $bin
  $prepared = & "$repo/scripts/Build-FunctionPackage.ps1" -OutputDirectory (Join-Path $callerRoot 'approved') `
    -SourceRevision $revision -PackageDirectory $ModulePackageDirectory -Plan B1
  $flex = & "$repo/scripts/Build-FunctionPackage.ps1" -OutputDirectory (Join-Path $callerRoot 'flex') `
    -SourceRevision $revision -PackageDirectory $ModulePackageDirectory -Plan FC1
  $stub = Join-Path $bin 'az-stub.ps1'
  Set-Content -LiteralPath $stub -Value @'
$sub = '11111111-1111-4111-8111-111111111111'
$tenant = '22222222-2222-4222-8222-222222222222'
$principal = '33333333-3333-4333-8333-333333333333'
$scope = "/subscriptions/$sub/resourceGroups/rg-test/providers/Microsoft.Web"
$plan = "$scope/serverfarms/plan"
if ($args[0] -ceq 'rest') {
  @{ id = "/subscriptions/$sub"; subscriptionId = $sub; tenantId = $tenant; displayName = 'Offline'; state = 'Enabled' } | ConvertTo-Json -Compress
  exit 0
}
switch ($args[0..1] -join ' ') {
  'functionapp show' {
    if ($env:FIXTURE_MODE -eq 'StaleSnapshot') {
      $snapshot = @(Get-ChildItem -LiteralPath $env:TMPDIR -Filter 'function.zip' -File -Recurse)
      if ($snapshot.Count -ne 1) { exit 8 }
      [IO.File]::AppendAllText($snapshot[0].FullName, 'offline stale snapshot')
    }
    if ($env:FIXTURE_MODE -eq 'Stale') {
      $countPath = Join-Path $env:FIXTURE_CASE 'site-read'
      if (Test-Path -LiteralPath $countPath) { $principal = '44444444-4444-4444-8444-444444444444' }
      Set-Content -LiteralPath $countPath -Value 'read'
    }
    @{
      id = "$scope/sites/func-test"; planId = $plan
      kind = if ($env:FIXTURE_MODE -eq 'WindowsSite') { 'functionapp' } else { 'functionapp,linux' }
      identity = @{ type = 'SystemAssigned'; tenantId = $tenant; principalId = $principal }
    } | ConvertTo-Json -Depth 3 -Compress
    exit 0
  }
  'appservice plan' {
    if ($args[2] -cne 'show' -or $args[4] -cne $plan) { exit 8 }
    @{
      id = $plan
      sku = if ($env:FIXTURE_MODE -in 'TargetPlan','FlexSuccess') { 'FC1' } else { 'B1' }
      linux = $env:FIXTURE_MODE -ne 'WindowsPlan'
    } | ConvertTo-Json -Compress
    exit 0
  }
}
if (($args[0..3] -join ' ') -ceq 'functionapp config appsettings list') {
  if ($env:FIXTURE_MODE -eq 'UnconfirmedSetting') { '[]' }
  else { '["func-test:' + $sub + ':' + $tenant + ':' + $principal + '"]' }
  exit 0
}
if (($args[0..3] -join ' ') -ceq 'functionapp config appsettings set' -and $env:FIXTURE_MODE -eq 'UnconfirmedSetting') {
  Add-Content -LiteralPath (Join-Path $env:FIXTURE_CASE 'settings-write') -Value 'write'
  exit 19
}
if (($args[0..3] -join ' ') -cne 'functionapp deployment source config-zip') {
  Add-Content -LiteralPath (Join-Path $env:FIXTURE_CASE 'unexpected') -Value ($args -join ' ')
  exit 9
}
$zipPath = $args[[array]::IndexOf($args,'--src') + 1]
Add-Content -LiteralPath (Join-Path $env:FIXTURE_CASE 'dispatch') -Value $zipPath
(Get-FileHash -LiteralPath $zipPath).Hash | Set-Content -LiteralPath (Join-Path $env:FIXTURE_CASE 'submitted-sha')
Copy-Item -LiteralPath "$zipPath.submission-intent.json" -Destination (Join-Path $env:FIXTURE_CASE 'observed-intent.json')
if ($env:FIXTURE_MODE -eq 'Cancel') { Start-Sleep -Seconds 300 }
exit 0
'@
  $launcher = Join-Path $bin 'az'
  $quotedEngine = "'" + ([Environment]::ProcessPath).Replace("'", "'\''") + "'"
  $quotedStub = "'" + $stub.Replace("'", "'\''") + "'"
  Set-Content -LiteralPath $launcher -Value ('#!/bin/sh' + "`n" + 'exec ' + $quotedEngine + ' -NoProfile -NonInteractive -File ' + $quotedStub + ' "$@"')
  & chmod +x $launcher
  if ($LASTEXITCODE -ne 0) { throw 'Could not set the fixture CLI executable.' }
  $env:PATH = "$bin$([IO.Path]::PathSeparator)$($saved.PATH)"

  $base = @{
    SubscriptionId = '11111111-1111-4111-8111-111111111111'; TenantId = '22222222-2222-4222-8222-222222222222'
    ResourceGroupName = 'rg-test'; FunctionAppName = 'func-test'; ExpectedPrincipalId = '33333333-3333-4333-8333-333333333333'
    Plan = 'B1'; PreparedPackageDirectory = $prepared.OutputDirectory; PreparedPackageSha256 = $prepared.ZipSha256
    PreparedSourceRevision = $revision; PreparedModulePackageDirectory = $ModulePackageDirectory
    DeploymentTimeoutSeconds = 5
  }
  foreach ($mode in 'Success','FlexSuccess','Cancel','Stale','StaleSnapshot','WrongDigest','WrongManifest','WrongRevision','WrongPlan','TargetPlan','WindowsSite','WindowsPlan','UnconfirmedSetting') {
    $casePath = Join-Path $work $mode
    $env:FIXTURE_CASE = $casePath
    $env:FIXTURE_MODE = $mode
    $env:TEMP = Join-Path $casePath 'TEMP'
    $env:TMP = Join-Path $casePath 'TMP'
    $env:TMPDIR = Join-Path $casePath 'TMPDIR'
    $null = New-Item -ItemType Directory -Path $env:TEMP, $env:TMP, $env:TMPDIR
    $arguments = $base.Clone()
    $reviewed = $prepared
    if ($mode -eq 'FlexSuccess') {
      $reviewed = $flex
      $arguments.Plan = 'FC1'
      $arguments.PreparedPackageDirectory = $flex.OutputDirectory
      $arguments.PreparedPackageSha256 = $flex.ZipSha256
    }
    $callerZip = Join-Path $reviewed.OutputDirectory 'function.zip'
    $callerManifest = Join-Path $reviewed.OutputDirectory 'manifest.json'
    $manifestBytes = [IO.File]::ReadAllBytes($callerManifest)
    switch ($mode) {
      'WrongDigest' { $arguments.PreparedPackageSha256 = '0' * 64 }
      'WrongManifest' { [IO.File]::AppendAllText($callerManifest, ' ') }
      'WrongRevision' { $arguments.PreparedSourceRevision = '0' * 40 }
      'WrongPlan' { $arguments.Plan = 'FC1' }
    }
    $expectedError = switch ($mode) {
      'Cancel' { 'local deadline' }
      'Stale' { 'identity does not match' }
      'StaleSnapshot' { 'verified prepared ZIP changed before submission' }
      'WrongDigest' { 'approved SHA-256' }
      'WrongManifest' { 'manifest differs' }
      'WrongRevision' { 'checkout does not match' }
      'WrongPlan' { 'manifest differs' }
      'TargetPlan' { 'differs from the approved package plan' }
      'WindowsSite' { 'requires a Linux Function app' }
      'WindowsPlan' { 'requires a Linux hosting plan' }
      'UnconfirmedSetting' { 'identity binding was not confirmed' }
    }
    try {
      $manifestBefore = (Get-FileHash -LiteralPath $callerManifest).Hash
      $failure = $null
      try { & "$repo/scripts/Deploy-FunctionCode.ps1" @arguments }
      catch { $failure = $_.Exception.Message }
      if (($expectedError -and (-not $failure -or -not $failure.Contains($expectedError))) -or (-not $expectedError -and $failure)) {
        throw "Unexpected prepared deployment result for $mode. $failure"
      }
      if ((Get-FileHash -LiteralPath $callerManifest).Hash -cne $manifestBefore -or
          (Get-FileHash -LiteralPath $callerZip).Hash -ine $reviewed.ZipSha256 -or
          @(Get-ChildItem -LiteralPath $reviewed.OutputDirectory -Force).Count -ne 2 -or
          (Test-Path -LiteralPath (Join-Path $casePath 'unexpected'))) {
        throw "Caller artifacts changed or an unexpected provider operation occurred for $mode."
      }
      $dispatch = Join-Path $casePath 'dispatch'
      if ($mode -in 'Success','FlexSuccess','Cancel') {
        $paths = @(Get-Content -LiteralPath $dispatch)
        $intent = Get-Content -LiteralPath (Join-Path $casePath 'observed-intent.json') -Raw | ConvertFrom-Json
        if ($paths.Count -ne 1 -or $paths[0] -ceq $callerZip -or
            (Get-Content -LiteralPath (Join-Path $casePath 'submitted-sha')) -ine $reviewed.ZipSha256 -or
            $intent.sha256 -cne $reviewed.ZipSha256 -or $intent.manifestSha256 -cne $reviewed.ManifestSha256 -or
            $intent.sourceRevision -cne $revision -or $intent.plan -cne $arguments.Plan) {
          throw "Dispatch did not consume the approved snapshot and its intent for $mode."
        }
        if ((Test-Path -LiteralPath $paths[0]) -ne ($mode -eq 'Cancel') -or
            (Test-Path -LiteralPath "$($paths[0]).submission-intent.json") -ne ($mode -eq 'Cancel')) {
          throw "Transport cleanup does not match deployment certainty for $mode."
        }
      }
      elseif (Test-Path -LiteralPath $dispatch) { throw "Unexpected ZIP submission for $mode." }
      if ($mode -eq 'UnconfirmedSetting') {
        $settings = @(Get-ChildItem -LiteralPath $env:TMPDIR -File -Recurse -Filter '*.worker-identity-intent.json')
        if ($settings.Count -ne 1 -or
            @(Get-Content -LiteralPath (Join-Path $casePath 'settings-write')).Count -ne 1 -or
            @(Get-ChildItem -LiteralPath $env:TMPDIR -File -Recurse -Filter '*.submission-intent.json').Count -ne 0 -or
            (Get-FileHash -LiteralPath (Join-Path $settings[0].DirectoryName 'function.zip')).Hash -ine $reviewed.ZipSha256) {
          throw 'An uncertain settings write did not retain exactly its own intent and prepared snapshot.'
        }
      }
      if (@(Get-ChildItem -LiteralPath $env:TEMP, $env:TMP -Force).Count -ne 0 -or
          ($mode -notin 'Cancel','UnconfirmedSetting' -and @(Get-ChildItem -LiteralPath $env:TMPDIR -Force).Count)) {
        throw "Temporary staging was not removed from the correct root for $mode."
      }
      "Prepared deployment $mode passed."
    }
    finally {
      if ($mode -eq 'WrongManifest') { [IO.File]::WriteAllBytes($callerManifest, $manifestBytes) }
    }
  }
}
finally {
  foreach ($key in $saved.Keys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
  Remove-Item -LiteralPath $work -Recurse -Force
}
