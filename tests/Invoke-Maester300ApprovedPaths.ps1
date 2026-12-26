#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Archives')]
param(
  [Parameter(Mandatory, ParameterSetName = 'Archives')][string]$ModulePackageDirectory,
  [Parameter(Mandatory, ParameterSetName = 'Installed')][switch]$UseInstalledModules
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$isFunction = Test-Path -LiteralPath (Join-Path $repo 'src/Maester.CustomTests.psm1')
$moduleScripts = Join-Path $repo $(if ($isFunction) { 'src' } else { 'scripts' })
$driftScripts = if ($isFunction) { Join-Path $moduleScripts 'MaesterDrift' } else { $moduleScripts }
$scratch = [IO.Directory]::CreateTempSubdirectory('maester300-approved-').FullName
$previousModules = $env:PSModulePath
$previousDrift = $env:MAESTER_FOLDER_DRIFT
try {
  if (-not $UseInstalledModules) {
    $modules = Join-Path $scratch 'modules'
    $install = @{
      LockPath = Join-Path $repo 'runtime-packages.lock.json'
      DestinationRoot = $modules
      PackageDirectory = $ModulePackageDirectory
      PackageNames = @('Maester','Pester','Microsoft.Graph.Authentication')
    }
    & (Join-Path $repo 'scripts/Install-LockedModules.ps1') @install
    $env:PSModulePath = $modules
  }
  Import-Module Pester -RequiredVersion 6.3.0
  Import-Module Maester -RequiredVersion 3.0.0
  Import-Module (Join-Path $moduleScripts 'Maester.CustomTests.psm1')
  Import-Module (Join-Path $driftScripts 'Maester.DriftInputs.psm1')
  Import-Module (Join-Path $driftScripts 'Maester.DriftRun.psm1')

  $tenant = '11111111-1111-4111-8111-111111111111'
  $subscription = '22222222-2222-4222-8222-222222222222'
  $runId = '33333333-3333-4333-8333-333333333333'
  $customSource = (New-Item -ItemType Directory -Path (Join-Path $scratch 'custom-source')).FullName
  @'
Describe 'Approved Maester 3 fixture' {
  It 'CUSTOM.DEMO.1: Synthetic arithmetic' { 21 + 21 | Should -Be 42 }
}
'@ | Set-Content -LiteralPath (Join-Path $customSource 'Example.Tests.ps1')
  $destination = Join-Path $scratch 'approved'
  $approval = New-MaesterCustomPackage $customSource $destination DEMO https://example.org/reviewed ('a' * 40) $tenant $subscription
  $package = Read-MaesterCustomPackage $destination $approval.ManifestSha256
  if ($package.Manifest.SchemaVersion -ne 2 -or $package.Manifest.Maester -cne '3.0.0') {
    throw 'The approval did not bind the reviewed v3 package.'
  }

  $testRoot = (New-Item -ItemType Directory -Path (Join-Path $scratch 'custom-run')).FullName
  $inventory = Add-MaesterCustomTests $package $testRoot
  $witness = Join-Path $scratch 'custom-engine.xml'
  $pester = @{ TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $witness } }
  # Select just the inert approved check in an offline test. Production uses the
  # broad built-in catalog with the host's permission-controlled exclusions.
  $arguments = @{
    Path = $testRoot; Config = @{}; TestId = 'CUSTOM.DEMO.1'; ExcludeTestId = 'MT.1060','MT.1060.*'
    OutputFolder = (Join-Path $scratch 'custom-output')
    PesterConfiguration = $pester; SkipGraphConnect = $true; SkipPack = $true; SkipVersionCheck = $true
    DisableTelemetry = $true; PassThru = $true; NonInteractive = $true
  }
  $env:MAESTER_FOLDER_DRIFT = Join-Path $scratch 'unapproved-ambient-root'
  $result = Maester\Invoke-Maester @arguments
  Assert-MaesterCustomComposite $testRoot $inventory
  $evidence = Get-MaesterCustomEvidence $package @($result) $testRoot
  if ($evidence.Cases['CUSTOM.DEMO.1'] -cne 'Passed' -or $evidence.ExecutedCount -ne 1 -or
      -not (Test-Path -LiteralPath $witness -PathType Leaf) -or $result.ErrorCount) {
    throw 'The approved Pester case did not run with independent Pester evidence.'
  }

  function Write-Manifest($Path, $Object) {
    $Object | ConvertTo-Json -Depth 18 -Compress | Set-Content -LiteralPath $Path -Encoding utf8
    (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant()
  }
  function Get-DataEvidence($Path) {
    @{ sha256 = (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant(); length = (Get-Item -LiteralPath $Path).Length }
  }
  $inputRoot = (New-Item -ItemType Directory -Path (Join-Path $scratch 'inputs')).FullName
  $hostName = if ($isFunction) { 'functionapp' } else { 'containerappjob' }
  Set-Content -LiteralPath (Join-Path $inputRoot 'fixture-case.baseline.json') -Value '{"enabled":true}'
  Set-Content -LiteralPath (Join-Path $inputRoot 'fixture-case.current.json') -Value '{"enabled":false}'
  $baselineFile = Get-DataEvidence (Join-Path $inputRoot 'fixture-case.baseline.json')
  $currentFile = Get-DataEvidence (Join-Path $inputRoot 'fixture-case.current.json')
  $schema = @{ type = 'object'; properties = @{ enabled = @{ type = 'boolean' } }; required = @('enabled'); additionalProperties = $false }
  $base = @{
    schemaVersion = '2.0'; maesterVersion = '3.0.0'; host = $hostName; tenantId = $tenant; environment = 'fixture'
    revision = 'a' * 40; approvalReference = 'offline-review'; normalizationRevision = 'fixture.v1'
    cases = @($baselineFile + @{ id = 'fixture-case'; schemaRevision = 'fixture.v1'; schema = $schema; excludeProperties = @() })
  }
  $baselineHash = Write-Manifest (Join-Path $inputRoot 'baseline-manifest.json') $base
  $currentHash = Write-Manifest (Join-Path $inputRoot 'current-manifest.json') @{
    schemaVersion = '2.0'; maesterVersion = '3.0.0'; host = $hostName; tenantId = $tenant; environment = 'fixture'
    runId = $runId; baselineManifestSha256 = $baselineHash; producerId = 'offline-review'; producerRevision = 'b' * 40
    normalizationRevision = 'fixture.v1'; capturedAt = [datetimeoffset]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    cases = @($currentFile + @{ id = 'fixture-case' })
  }
  if (-not $UseInstalledModules) {
    function Assert-FunctionZip($Path, $ManifestEntry, $ManifestSha256) {
      $zip = [IO.Compression.ZipFile]::OpenRead($Path)
      try {
        if (-not $zip.GetEntry('Modules/Maester/3.0.0/Maester.psd1') -or
            @($zip.Entries | Where-Object FullName -Like 'Modules/Maester/2.*').Count) {
          throw 'The approved ZIP did not contain the exact Maester 3.0.0 runtime.'
        }
        $stream = $zip.GetEntry($ManifestEntry).Open()
        try {
          if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant() -cne $ManifestSha256) {
            throw 'The approved ZIP changed its bound manifest.'
          }
        } finally { $stream.Dispose() }
      } finally { $zip.Dispose() }
    }

    $customOptions = @{
      ModulePackageDirectory = $ModulePackageDirectory; EnableCustomTests = $true; CustomPackageRoot = $destination
      CustomManifestSha256 = $approval.ManifestSha256; TemporaryRoot = $scratch
    }
    $customZip = & (Join-Path $repo 'scripts/New-MaesterFunctionPackage.ps1') @customOptions
    Assert-FunctionZip $customZip.Path '_maester-custom/manifest.json' $approval.ManifestSha256

    $approvalPath = Join-Path $scratch 'approval.json'
    $approvalSha = Write-Manifest $approvalPath @{
      schemaVersion = '2.0'; maesterVersion = '3.0.0'; tenantId = $tenant; environment = 'fixture'
      functionAppName = 'fixture-app'; runId = $runId; baselineManifestSha256 = $baselineHash
      currentManifestSha256 = $currentHash; producerId = 'offline-review'; producerRevision = 'b' * 40; maxAgeMinutes = 30
    }
    $driftOptions = @{
      SubscriptionId = $subscription; ResourceGroupName = 'fixture-rg'; FunctionAppName = 'fixture-app'
      ApprovedDriftApprovalPath = $approvalPath; ApprovedDriftApprovalSha256 = $approvalSha
      ApprovedDriftInputRoot = $inputRoot; ApprovedDriftModulePackageDirectory = $ModulePackageDirectory
      ApprovedDriftOutputPath = Join-Path $scratch 'approved-drift.zip'
    }
    $null = & (Join-Path $repo 'scripts/Deploy-FunctionCode.ps1') @driftOptions
    Assert-FunctionZip $driftOptions.ApprovedDriftOutputPath 'ApprovedDrift/approval.json' $approvalSha
  }

  $run = New-MaesterDriftRunRoot
  try {
    $binding = @{
      TenantId = $tenant; Environment = 'fixture'; RunId = $runId; ProducerId = 'offline-review'
      ProducerRevision = 'b' * 40; ExpectedBaselineManifestSha256 = $baselineHash; ExpectedCurrentManifestSha256 = $currentHash
    }
    $receipt = Initialize-MaesterDriftInput @binding -InputRoot $inputRoot -StagingParent $run.StagingParent
    $staged = $receipt.StageRoot
    $drift = Invoke-MaesterApprovedDrift -Receipt $receipt -RunRoot $run.Root -OutputParent $run.OutputParent -Assessment {
      param($inputReceipt, $output)
      $prior = $env:MAESTER_FOLDER_DRIFT
      try {
        $env:MAESTER_FOLDER_DRIFT = $null
        $driftOptions = @{
          Path = $testRoot; Config = @{}; DriftRoot = $inputReceipt.StageRoot; TestId = 'MT.1060'
          SkipGraphConnect = $true; SkipPack = $true; SkipVersionCheck = $true; DisableTelemetry = $true
          NonInteractive = $true; PassThru = $true; OutputFolder = $output; OutputFolderFileName = 'assessment'
        }
        @{ Result = (Maester\Invoke-Maester @driftOptions) }
      } finally { $env:MAESTER_FOLDER_DRIFT = $prior }
    }
    if ((Test-Path -LiteralPath $staged) -or
        ($drift.Result.Tests | Where-Object Id -CEQ 'MT.1060.fixture-case.4').Result -cne 'Failed') {
      throw 'The native drift check did not report the intended mismatch or clean its staged inputs.'
    }
  } finally {
    Remove-DriftOwnedDirectory -Path $run.Root -Parent $run.Parent -LeafPattern ('^' + [regex]::Escape($run.Leaf) + '\z')
  }
  Write-Output 'Verified actual Maester 3.0.0 custom Pester and approved native drift results offline.'
} finally {
  $env:PSModulePath = $previousModules
  $env:MAESTER_FOLDER_DRIFT = $previousDrift
  [IO.Directory]::Delete($scratch, $true)
}
