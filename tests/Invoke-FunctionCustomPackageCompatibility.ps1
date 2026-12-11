#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('function-custom-offline-').FullName
$packages = [Collections.Generic.List[object]]::new()
$global:FunctionCustomTransportAttempts = 0
function Set-TransportTripwires {
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Connect-AzAccount','Connect-MgGraph','Invoke-MgGraphRequest','Send-MtMail','Send-MtTeamsMessage','Install-Module','az') {
    Set-Item "function:global:$command" -Value { $global:FunctionCustomTransportAttempts++; throw 'OFFLINE_TRANSPORT_FORBIDDEN' }
  }
}
Set-TransportTripwires
try {
  Import-Module (Join-Path $repo 'src/Maester.CustomTests.psm1') -Force
  $source = Join-Path $work 'reviewed'
  $null = New-Item -ItemType Directory -Path $source
  @'
BeforeAll { . (Join-Path $PSScriptRoot 'Arithmetic.ps1') }
Describe 'Inert reviewed package' {
  It 'CUSTOM.FIXTURE.1: Arithmetic via a reviewed helper' { Get-FixtureNumber | Should -Be 42 }
}
'@ | Set-Content (Join-Path $source 'Arithmetic.Tests.ps1')
  'function Get-FixtureNumber { 6 * 7 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $tenant = [guid]'11111111-1111-4111-8111-111111111111'
  $subscription = [guid]'22222222-2222-4222-8222-222222222222'
  $approved = New-MaesterCustomPackage $source (Join-Path $work 'approved') FIXTURE https://example.org/synthetic ('a' * 40) $tenant $subscription
  $builder = Join-Path $repo 'scripts/New-MaesterFunctionPackage.ps1'
  $baselineZip = & $builder -ModulePackageDirectory $ModulePackageDirectory
  $packages.Add($baselineZip)
  $customOptions = @{
    ModulePackageDirectory = $ModulePackageDirectory
    EnableCustomTests = $true
    CustomPackageRoot = $approved.Path
    CustomManifestSha256 = $approved.ManifestSha256
  }
  $customZip = & $builder @customOptions
  $packages.Add($customZip)
  $baselineRoot = Join-Path $work 'baseline-app'
  $customRoot = Join-Path $work 'custom-app'
  [IO.Compression.ZipFile]::ExtractToDirectory($baselineZip.Path, $baselineRoot)
  [IO.Compression.ZipFile]::ExtractToDirectory($customZip.Path, $customRoot)
  $timerRelative = 'MaesterTimerTrigger/run.ps1'
  $packagedPackage = Join-Path $customRoot '_maester-custom'
  if ((Test-Path (Join-Path $baselineRoot '_maester-custom')) -or $baselineZip.CustomManifestSha256) { throw 'Baseline ZIP includes a custom package.' }
  # An ambient package and opt-in variable beside the baseline runner do not activate it.
  Copy-Item -LiteralPath $packagedPackage -Destination (Join-Path $baselineRoot '_maester-custom') -Recurse
  $env:MAESTER_CUSTOM_MANIFEST_SHA256 = $approved.ManifestSha256
  $activationStates = foreach ($appRoot in $baselineRoot, $customRoot) {
    $timer = Get-Content -LiteralPath (Join-Path $appRoot $timerRelative) -Raw
    $end = $timer.IndexOf('# Authenticate and connect', [StringComparison]::Ordinal)
    if ($end -lt 0) { throw 'Could not locate the pre-authentication activation boundary.' }
    $activation = Join-Path $appRoot 'MaesterTimerTrigger/OfflineActivation.ps1'
    @($timer.Substring(0, $end), '[bool]$customPackage', '} finally {}') | Set-Content -LiteralPath $activation
    $output = @(& $activation)
    $output[-1]
  }
  if ($activationStates.Count -ne 2 -or $activationStates[0] -ne $false -or $activationStates[1] -ne $true) {
    throw 'Packaged activation did not distinguish default-off and selected content.'
  }

  $moduleRoot = Join-Path $customRoot 'Modules'
  foreach ($module in 'Pester/6.2.0/Pester.psd1', 'Microsoft.Graph.Authentication/2.41.0/Microsoft.Graph.Authentication.psd1', 'Maester/2.2.0/Maester.psd1') {
    Import-Module (Join-Path $moduleRoot $module) -Force
  }
  Set-TransportTripwires
  Import-Module (Join-Path $customRoot 'Maester.CustomTests.psm1') -Force
  $package = Read-MaesterCustomPackage $packagedPackage $approved.ManifestSha256
  Assert-MaesterCustomTarget $package $tenant $tenant $subscription

  $lockedRelative = 'Modules/Maester/2.2.0/maester-tests'
  $locked = Join-Path $customRoot $lockedRelative
  $baseline = Join-Path $baselineRoot $lockedRelative
  $copy = Join-Path $work 'full-composite'
  Copy-Item -LiteralPath $locked -Destination $copy -Recurse
  $inventory = Add-MaesterCustomTests $package $copy
  $lockedCount = @(Get-ChildItem -LiteralPath $locked -File -Recurse -Filter '*.Tests.ps1').Count
  if ($lockedCount -eq 0 -or @(Get-ChildItem -LiteralPath $copy -File -Recurse -Filter '*.Tests.ps1').Count -ne ($lockedCount + 1)) {
    throw 'Locked test inventory was not preserved.'
  }
  foreach ($file in Get-ChildItem -LiteralPath $locked -File -Recurse -Force) {
    $relative = [IO.Path]::GetRelativePath($locked, $file.FullName)
    if ((Get-FileHash -LiteralPath $file.FullName).Hash -cne $inventory[$relative] -or
        (Get-FileHash -LiteralPath (Join-Path $baseline $relative)).Hash -cne $inventory[$relative]) {
      throw 'The built-in tests changed during packaging.'
    }
  }

  # Full real built-in discovery would exercise service hooks. Run only a
  # synthetic built-in and the verified package through the production adapter.
  $synthetic = Join-Path $work 'synthetic-built-in'
  $null = New-Item -ItemType Directory -Path $synthetic
  "Describe 'Offline built-in' { It 'OFFLINE.BUILTIN.1: Inert built-in' { 1 | Should -Be 1 } }" |
    Set-Content (Join-Path $synthetic 'BuiltIn.Tests.ps1')
  $options = @{
    OutputFolder = Join-Path $work 'reports'
    NonInteractive = $true
    SkipGraphConnect = $true
    PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
  }
  $privateBefore = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-function-custom-*' | Sort-Object Name | ForEach-Object Name)
  $assessment = Invoke-MaesterFunctionCustomAssessment $package $synthetic $options
  if ($assessment.Evidence.DiscoveredCount -ne 1 -or $assessment.Evidence.ExecutedCount -ne 1 -or
      $assessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Passed' -or
      -not (Test-Path -LiteralPath $assessment.ReportPath -PathType Leaf)) { throw 'Actual Maester did not execute and report the inert package.' }
  $json = Get-ChildItem -LiteralPath $options.OutputFolder -Filter '*.json' -File | Select-Object -First 1
  $counts = Get-Content -LiteralPath $json.FullName -Raw | ConvertFrom-Json
  if ($counts.PassedCount -ne 2 -or $counts.TotalCount -ne 2) { throw 'Unexpected built-in and custom test accounting.' }

  'function Get-FixtureNumber { 41 }' | Set-Content (Join-Path $source 'Arithmetic.ps1')
  $finding = New-MaesterCustomPackage $source (Join-Path $work 'finding') FIXTURE https://example.org/synthetic ('c' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'finding-reports'
  $policyAssessment = Invoke-MaesterFunctionCustomAssessment (Read-MaesterCustomPackage $finding.Path $finding.ManifestSha256) $synthetic $options
  if ($policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1'] -cne 'Failed' -or
      -not (Test-Path -LiteralPath $policyAssessment.ReportPath -PathType Leaf)) {
    throw 'A normal policy assertion failure did not survive as a reported finding.'
  }

  'function Get-FixtureNumber { throw [IO.IOException]::new("offline synthetic execution error") }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $bad = New-MaesterCustomPackage $source (Join-Path $work 'failure') FIXTURE https://example.org/synthetic ('b' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'failed-reports'
  $failure = $null
  try { $null = Invoke-MaesterFunctionCustomAssessment (Read-MaesterCustomPackage $bad.Path $bad.ManifestSha256) $synthetic $options }
  catch { $failure = $_.Exception.Message }
  if ($failure -cnotin @('custom.assessmentExecutionFailed','custom.assessmentInvalid')) {
    throw "Unexpected failure classification: $failure"
  }
  $privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-function-custom-*' | Sort-Object Name | ForEach-Object Name)
  if (($privateBefore -join ',') -cne ($privateAfter -join ',') -or $global:FunctionCustomTransportAttempts -ne 0) {
    throw 'Offline transport or private staging cleanup failed.'
  }
  [ordered]@{
    Maester = (Get-Module Maester).Version.ToString()
    BuiltInTestsPreserved = $lockedCount
    BaselineActivation = $activationStates[0]
    CustomActivation = $activationStates[1]
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    TransportAttempts = $global:FunctionCustomTransportAttempts
    CleanedPrivateStaging = $true
  } | ConvertTo-Json -Depth 7
}
finally {
  foreach ($packageOutput in $packages) { Remove-Item -LiteralPath $packageOutput.Workspace -Recurse -Force }
  [IO.Directory]::Delete($work, $true)
}
