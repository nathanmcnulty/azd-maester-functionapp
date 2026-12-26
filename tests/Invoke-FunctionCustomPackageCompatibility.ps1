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
  $baselineZip = & $builder -LegacyMaester -ModulePackageDirectory $ModulePackageDirectory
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
  $timerRelative = 'MaesterTimerTrigger/Invoke-MaesterRun.ps1'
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
    $releaseMonitor = '[Threading.Monitor]::Exit($assessmentLock)'
    if ($timer.LastIndexOf($releaseMonitor, [StringComparison]::Ordinal) -le $end) {
      throw 'Could not locate the worker identity lock release.'
    }
    @($timer.Substring(0, $end), '[bool]$customPackage', "} finally { $releaseMonitor }") | Set-Content -LiteralPath $activation
    $output = @(& $activation)
    $output[-1]
  }
  if ($activationStates.Count -ne 2 -or $activationStates[0] -ne $false -or $activationStates[1] -ne $true) {
    throw 'Packaged activation did not distinguish default-off and selected content.'
  }

  $mixedAdapter = Join-Path $customRoot 'MaesterTimerTrigger/Maester300Assessment.ps1'
  Copy-Item -LiteralPath (Join-Path $repo 'scripts/Maester300Assessment.ps1') -Destination $mixedAdapter
  try {
    $mixedFailure = $null
    try { & (Join-Path $customRoot 'MaesterTimerTrigger/OfflineActivation.ps1') | Out-Null }
    catch { $mixedFailure = $_.Exception.Message }
    if ($mixedFailure -cne 'custom.qualificationBuildNotSupported') {
      throw 'The offline 3.0.0 qualification build did not reject a custom ZIP stamp before authentication.'
    }
  }
  finally { Remove-Item -LiteralPath $mixedAdapter -Force }

  $ambientRoot = Join-Path $work 'ambient-modules'
  $ambientMaester = Join-Path $ambientRoot 'Maester/2.2.0'
  $null = New-Item -ItemType Directory -Path (Join-Path $ambientMaester 'maester-tests')
  New-ModuleManifest -Path (Join-Path $ambientMaester 'Maester.psd1') -ModuleVersion '2.2.0'
  '# This file must never be selected.' | Set-Content (Join-Path $ambientMaester 'maester-tests/Ambient.Tests.ps1')
  $savedModulePath = $env:PSModulePath
  try {
    $env:PSModulePath = $ambientRoot + [IO.Path]::PathSeparator + $savedModulePath
    $discoverable = Get-Module -Name Maester -ListAvailable |
      Where-Object Version -EQ ([version]'2.2.0') | Select-Object -First 1
    if ($discoverable.ModuleBase -cne $ambientMaester) { throw 'Same-version ambient Maester was not first in module discovery.' }

    # Exercise the packaged timer's actual bundled import and test path selection without authenticating.
    $baselineTimer = Get-Content -LiteralPath (Join-Path $baselineRoot $timerRelative) -Raw
    $import = [regex]::Match($baselineTimer, "(?m)^.*Import-LockedModule -Name 'Maester' -Version '2\.2\.0'.*$")
    $selectionStart = $baselineTimer.IndexOf('$moduleRoot = $maesterModule.ModuleBase', [StringComparison]::Ordinal)
    $selectionEnd = $baselineTimer.IndexOf('if ($driftRequest)', $selectionStart)
    if (-not $import.Success -or $selectionStart -le 0 -or $selectionEnd -le $selectionStart) {
      throw 'Could not isolate the packaged timer import and test selection.'
    }
    $discovery = Join-Path $baselineRoot 'MaesterTimerTrigger/OfflineDiscovery.ps1'
    $prefix = Get-Content -LiteralPath (Join-Path $baselineRoot 'MaesterTimerTrigger/OfflineActivation.ps1') -Raw
    @(
      $prefix
      "Import-LockedModule -Name 'Microsoft.Graph.Authentication' -Version '2.42.0'"
      "Import-LockedModule -Name 'Pester' -Version '6.3.0'"
      $import.Value
      $baselineTimer.Substring($selectionStart, $selectionEnd - $selectionStart)
      '$testsPath'
    ) | Set-Content -LiteralPath $discovery
    $sourceSelection = @(& $discovery)[-1]
    if ($sourceSelection -cne (Join-Path $baselineRoot 'Modules/Maester/2.2.0/maester-tests')) {
      throw "Default-off runner did not select the bundled locked Maester tests: $sourceSelection"
    }
  }
  finally { $env:PSModulePath = $savedModulePath }

  Get-Module Maester | Where-Object ModuleBase -EQ (Join-Path $baselineRoot 'Modules/Maester/2.2.0') | Remove-Module
  $moduleRoot = Join-Path $customRoot 'Modules'
  foreach ($module in 'Pester/6.3.0/Pester.psd1', 'Microsoft.Graph.Authentication/2.42.0/Microsoft.Graph.Authentication.psd1', 'Maester/2.2.0/Maester.psd1') {
    Import-Module (Join-Path $moduleRoot $module) -Force
  }
  $runtimeMaester = (Get-Command Invoke-Maester -ErrorAction Stop).Module
  if ($runtimeMaester.ModuleBase -cne (Join-Path $moduleRoot 'Maester/2.2.0') -or $runtimeMaester.Version -ne [version]'2.2.0') {
    throw 'The real compatibility assessment would not use the selected packed Maester module.'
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
  $drift = Join-Path $synthetic 'Maester/Drift'
  $null = New-Item -ItemType Directory -Path $drift -Force
  "BeforeDiscovery { throw 'Drift discovery must remain disabled in the composite suite.' }" |
    Set-Content -LiteralPath (Join-Path $drift 'MT1060Drift.tests.ps1')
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
  if ($failure -cne 'custom.assessmentExecutionFailed') {
    throw "Unexpected failure classification: $failure"
  }
  'function Get-FixtureNumber { Write-Error "offline synthetic nonterminating error" -ErrorAction Continue; 42 }' |
    Set-Content (Join-Path $source 'Arithmetic.ps1')
  $nonterminating = New-MaesterCustomPackage $source (Join-Path $work 'nonterminating') FIXTURE https://example.org/synthetic ('d' * 40) $tenant $subscription
  $options.OutputFolder = Join-Path $work 'nonterminating-reports'
  $nonterminatingFailure = $null
  try {
    $null = Invoke-MaesterFunctionCustomAssessment (Read-MaesterCustomPackage $nonterminating.Path $nonterminating.ManifestSha256) $synthetic $options
  }
  catch { $nonterminatingFailure = $_.Exception.Message }
  if ($nonterminatingFailure -cne 'custom.assessmentExecutionFailed') {
    throw "Nonterminating test error escaped rejection: $nonterminatingFailure"
  }
  # Exercise discovery and execution errors without disclosing their paths or payloads.
  $entra = Join-Path $synthetic 'Maester/Entra'
  $null = New-Item -ItemType Directory -Path $entra
  $discoveryPath = Join-Path $entra 'Test-ConditionalAccessWhatIf.Tests.ps1'
  "BeforeDiscovery { throw 'private discovery marker' }" |
    Set-Content -LiteralPath $discoveryPath
  @'
AfterAll { throw 'private container marker' }
Describe 'Private block marker' {
  It 'OFFLINE.BUILTIN.2: Passing test with failing teardown' { 1 | Should -Be 1 }
  AfterAll { throw 'private block marker' }
}
'@ | Set-Content -LiteralPath (Join-Path $synthetic 'PrivateExecution.Tests.ps1')
  $options.OutputFolder = Join-Path $work 'lifecycle-reports'
  $lifecycleOutput = @(& {
    try { $null = Invoke-MaesterFunctionCustomAssessment $package $synthetic $options }
    catch { $_.Exception.Message }
  } 6>&1)
  $lifecycleFailure = $lifecycleOutput[-1]
  $lifecycleMessages = @($lifecycleOutput | Where-Object { $_ -is [Management.Automation.InformationRecord] } |
    ForEach-Object { [string]$_.MessageData })
  $expectedLifecycleMessages = @(
    'custom.junitDiagnostic state=positive errors=3 discoveryCases=1 nonDiscoveryErrors=2 eidsca=0 caWhatIf=1 entraRecommendations=0 entraConnect=0 defenderMdi=0 aiAgent=0 xspm=0 custom=0 other=0'
  )
  if ($lifecycleFailure -cne 'custom.assessmentInvalid.junitErrors' -or
      ($lifecycleMessages -join "`n") -cne ($expectedLifecycleMessages -join "`n")) {
    throw 'Locked lifecycle failure did not produce the expected bounded diagnostics and rejection.'
  }
  Remove-Item -LiteralPath $discoveryPath, (Join-Path $synthetic 'PrivateExecution.Tests.ps1')
  $lockedCompatibility = & (Join-Path $PSScriptRoot 'fixtures/Test-LockedAssessmentCompatibility.ps1') $package $locked $work
  $privateAfter = @(Get-ChildItem ([IO.Path]::GetTempPath()) -Directory -Filter 'maester-function-custom-*' | Sort-Object Name | ForEach-Object Name)
  if (($privateBefore -join ',') -cne ($privateAfter -join ',') -or $global:FunctionCustomTransportAttempts -ne 0) {
    throw 'Offline transport or private staging cleanup failed.'
  }
  $reportIsolation = & (Join-Path $PSScriptRoot 'fixtures/Test-CustomValidationPublication.ps1') `
    -BaselineApp $baselineRoot -CustomApp $customRoot -SyntheticTests $synthetic -Tenant $tenant -Subscription $subscription
  $expectedPublication = @('OrdinaryTimer', 'OrdinaryValidation', 'CustomTimer', 'CustomValidation', 'CustomTenantOnlyValidation', 'ArchiveFailure')
  $expectedReplay = @('ReceiptUploadFailure', 'ReceiptResponseLost', 'ClaimResponseLost')
  $expectedDiagnostic = @('AssessmentInvalid')
  if (($reportIsolation -join ',') -cne (($expectedPublication + $expectedReplay + $expectedDiagnostic) -join ',')) {
    throw 'Publication and replay checks did not complete all cases.'
  }
  if ($global:FunctionCustomTransportAttempts -ne 0) { throw 'Unplanned transport during publication checks.' }
  [ordered]@{
    Maester = $runtimeMaester.Version.ToString()
    BuiltInTestsPreserved = $lockedCount
    BaselineActivation = $activationStates[0]
    AmbientSameVersionModuleIgnored = $true
    CustomActivation = $activationStates[1]
    QualificationCustomStampRejected = $true
    Passed = $counts.PassedCount
    Custom = $assessment.Evidence
    PolicyFinding = $policyAssessment.Evidence.Cases['CUSTOM.FIXTURE.1']
    ExecutionFailure = $failure
    NonterminatingFailure = $nonterminatingFailure
    LifecycleFailure = $lifecycleFailure
    LifecycleDiagnostics = $lifecycleMessages
    LockedTestCompatibility = $lockedCompatibility
    ReportIsolation = $expectedPublication
    ReplayControls = @('CustomValidation', 'CustomTenantOnlyValidation', 'ArchiveFailure') + $expectedReplay
    DiagnosticReceipt = $expectedDiagnostic[0]
    TransportAttempts = $global:FunctionCustomTransportAttempts
    CleanedPrivateStaging = $true
  } | ConvertTo-Json -Depth 7
}
finally {
  foreach ($packageOutput in $packages) { Remove-Item -LiteralPath $packageOutput.Workspace -Recurse -Force }
  [IO.Directory]::Delete($work, $true)
}
