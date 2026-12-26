#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$PackageDirectory,
  [string]$ScratchDirectory = [IO.Path]::GetTempPath()
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$PackageDirectory = (Resolve-Path -LiteralPath $PackageDirectory).Path
$work = Join-Path (Resolve-Path -LiteralPath $ScratchDirectory).Path "maester-function-$([guid]::NewGuid().ToString('N'))"
if (-not $IsLinux -or $PSVersionTable.PSVersion.Major -ne 7 -or $PSVersionTable.PSVersion.Minor -ne 6 -or [Environment]::Version.Major -ne 10) {
  throw 'Use the Linux PowerShell 7.6 worker family (.NET 10) for this offline qualification.'
}
$env:TMPDIR = $work
$null = New-Item -ItemType Directory -Path $work
try {
  foreach ($version in '3.0.0', '2.2.0') {
    $candidate = $version -eq '3.0.0'
    $zip = Join-Path $work "$version.zip"
    $app = Join-Path $work "app-$version"
    & "$repo/scripts/New-FunctionPackage.ps1" -ZipPath $zip -Plan B1 -PackageDirectory $PackageDirectory `
      -IncludeExchange -IncludeTeams -Maester300Candidate:$candidate
    Write-Output "Maester $version ZIP SHA-256: $((Get-FileHash -LiteralPath $zip).Hash)"
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $app)
    $hostConfig = Get-Content -LiteralPath "$app/host.json" -Raw | ConvertFrom-Json
    if ($hostConfig.functionTimeout -cne '00:30:00' -or $hostConfig.managedDependency.enabled -ne $false -or
        (Import-PowerShellDataFile "$app/requirements.psd1").Count -ne 0 -or
        (Test-Path "$app/MaesterTimerTrigger/Maester300Assessment.ps1") -ne $candidate -or
        (Test-Path "$app/MaesterTimerTrigger/Integrity/Custom/Integrity.Tests.ps1") -ne $candidate -or
        @(Get-ChildItem -Directory "$app/Modules/Maester").Name -cne $version) {
      throw 'Unexpected deployment ZIP layout or dependency configuration.'
    }

    if ($candidate) {
      & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File "$PSScriptRoot/fixtures/Test-Function300Selection.ps1" -App $app -Workspace $work
      if ($LASTEXITCODE -ne 0) { throw 'Offline workload selection failed.' }
    }
    $scenarios = if ($candidate) {
      'EngineManual','EngineDropChild','EngineParent','EngineInstance','EngineEmpty','EngineDropSingleton','EngineWrongFile'
      'EngineCase','EngineCaseFailure','EnginePesterId','EngineRun','EngineOutcome','EngineLicense','EnginePrerequisite'
      'EngineTenantTyped', 'EngineTenantJson', 'EngineTenantBoth'
      'Finding', 'CandidateCoreMissing', 'CandidateWorkloadMissing', 'CandidateWorkloadSkipped', 'CandidateCoverageConflict', 'CandidateCatalogConflict', 'CandidateAzureCoverage'
      'CandidateAuthorizationLabelledFailed', 'CandidateEmittedError', 'CandidateIncompleteJUnit', 'CandidateJUnitErrorNode', 'CandidateDiscoveryFailure', 'CandidateNativeDiagnostic', 'CandidateArchiveFailure', 'CandidateSubstitutedHtml'
      'CandidateExchangeConnectionFailure', 'CandidateComplianceConnectionFailure', 'CandidateTeamsConnectionFailure'
      'CandidateStaleEngine', 'CandidateStaleJson', 'CandidateStaleHtml', 'CandidateEngineNotRun'
      'OneRow', 'BothOneRowPassedInsteadOfFailed', 'ReorderedJson', 'RuntimeError', 'UploadFailure', 'EmptyHtml'
      'MismatchedJson', 'MismatchedFormat', 'MismatchedId', 'IdCase', 'IdNul',
      'CandidateMatchingInvalidSkip', 'CandidateJsonAuthorizationLabelledFailed', 'CandidateUnknownResult',
      'ReasonCase', 'ReasonNul', 'NullVsEmptyReason', 'MismatchedTime', 'TypedRankTwoTests'
      foreach ($source in 'Json', 'Typed') {
        foreach ($mutation in 'ArrayRoot', 'ScalarRoot', 'NullRoot', 'ArraySelection', 'ScalarSelection',
            'NullSelection', 'ScalarTests', 'NullTests', 'ArrayRow', 'ScalarRow', 'NullRow',
            'BooleanResult', 'ArrayFormat', 'ArrayReasonCode', 'ArraySchemaVersion', 'ArrayCatalogVersion',
            'ArrayExecutedAt', 'StringDryRun', 'StringTotalCount', 'BooleanErrorCount', 'MissingReasonCode',
            'NulSchemaVersion', 'NulCatalogVersion', 'NulFormat', 'NulResult', 'FormatCase', 'ResultCase',
            'DuplicateId', 'NoExecutedRows', 'ForgedErrorCount', 'OneRowPassedInsteadOfFailed',
            'OneRowMissingFailedCount', 'OneRowStringFailedCount') {
          "$source$mutation"
        }
        foreach ($count in 'FailedCount', 'InvestigateCount', 'SkippedCount', 'NotRunCount', 'ErrorCount', 'TotalCount') {
          "${source}OneRowWrong$count"
        }
      }
    }
    else {
      'Rollback', 'LegacyEmittedError', 'LegacyAuthorization', 'LegacyStructuredError', 'LegacyIncomplete'
      'LegacyIdentityMissingBinding', 'LegacyIdentityForeignArmPrincipal', 'LegacyIdentityForeignGraphClient', 'LegacyIdentityTenantOnly'
      'LegacyIdentityForeignArmAudience', 'LegacyIdentityForeignSubscription', 'LegacyIdentityForeignGraphTenant', 'LegacyIdentityDelegatedGraph'
      'LegacyRecommendationEmpty', 'LegacyRecommendationComplete', 'LegacyRecommendationFirstDenied',
      'LegacyRecommendationLateDenied', 'LegacyRecommendationLicenseDenied', 'LegacyRecommendationMalformed',
      'LegacyRecommendationForeignContinuation', 'LegacyRecommendationRepeatedPage'
      'LegacyMdiEmpty', 'LegacyMdiFinding', 'LegacyMdiLateDenied', 'LegacyMdiMalformed', 'LegacyMdiTransport', 'LegacyMdiDuplicateStatus', 'LegacyMdiFutureOnly'
    }
    foreach ($scenario in $scenarios) {
      $workspace = Join-Path $work $scenario
      $null = New-Item -ItemType Directory -Path $workspace
      $env:TMPDIR = $workspace
      $env:HOME = $workspace
      $env:XDG_CACHE_HOME = "$workspace/cache"
      $env:XDG_CONFIG_HOME = "$workspace/config"
      $env:XDG_DATA_HOME = "$workspace/data"
      & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File "$PSScriptRoot/fixtures/Invoke-OfflineFunction.ps1" `
        -App $app -Workspace $workspace -Scenario $scenario
      if ($LASTEXITCODE -ne 0) { throw "Offline Function scenario $scenario failed." }
      $env:TMPDIR = $work
    }
    Remove-Item -LiteralPath $app, $zip -Recurse -Force
  }
}
finally {
  Remove-Item -LiteralPath $work -Recurse -Force
}
