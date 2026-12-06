[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$PackageDirectory,
  [string]$ScratchDirectory = [IO.Path]::GetTempPath()
)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$PackageDirectory = (Resolve-Path -LiteralPath $PackageDirectory).Path
$work = Join-Path (Resolve-Path -LiteralPath $ScratchDirectory).Path "maester-function-$([guid]::NewGuid().ToString('N'))"
if (-not $IsLinux -or $PSVersionTable.PSVersion.Major -ne 7 -or $PSVersionTable.PSVersion.Minor -ne 4 -or [Environment]::Version.Major -ne 8) {
  throw 'Use the Linux PowerShell 7.4 worker family (.NET 8) for this offline qualification.'
}
$env:TMPDIR = $work
$null = New-Item -ItemType Directory -Path $work
try {
  foreach ($plan in 'FC1', 'Y1') {
    $planZip = Join-Path $work "3.0.0-$plan.zip"
    $planApp = Join-Path $work "app-3.0.0-$plan"
    & "$repo/scripts/New-FunctionPackage.ps1" -ZipPath $planZip -Plan $plan -PackageDirectory $PackageDirectory
    $planDigest = (Get-FileHash -LiteralPath $planZip).Hash
    Write-Output "Maester 3.0.0 $plan default ZIP SHA-256: $planDigest"
    [IO.Compression.ZipFile]::ExtractToDirectory($planZip, $planApp)
    $planHost = Get-Content -LiteralPath "$planApp/host.json" -Raw | ConvertFrom-Json
    $expectedTimeout = if ($plan -eq 'Y1') { '00:10:00' } else { '00:30:00' }
    if ($planHost.functionTimeout -cne $expectedTimeout -or $planHost.managedDependency.enabled -ne $false -or
        (Import-PowerShellDataFile "$planApp/requirements.psd1").Count -ne 0 -or
        -not (Test-Path "$planApp/MaesterTimerTrigger/Maester300Assessment.ps1") -or
        @(Get-ChildItem -Directory "$planApp/Modules/Maester").Name -cne '3.0.0') {
      throw "Unexpected default $plan deployment ZIP layout or dependency configuration."
    }
    Remove-Item -LiteralPath $planApp, $planZip -Recurse -Force
  }

  foreach ($version in '3.0.0', '2.2.0') {
    $isPromoted = $version -eq '3.0.0'
    $zip = Join-Path $work "$version.zip"
    $app = Join-Path $work "app-$version"
    if ($isPromoted) {
      & "$repo/scripts/New-FunctionPackage.ps1" -ZipPath $zip -Plan B1 -PackageDirectory $PackageDirectory `
        -IncludeExchange -IncludeTeams
    }
    else {
      & "$repo/scripts/New-FunctionPackage.ps1" -ZipPath $zip -Plan B1 -PackageDirectory $PackageDirectory `
        -IncludeExchange -IncludeTeams -Maester220Baseline
    }
    Write-Output "Maester $version B1 ZIP SHA-256: $((Get-FileHash -LiteralPath $zip).Hash)"
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $app)
    $hostConfig = Get-Content -LiteralPath "$app/host.json" -Raw | ConvertFrom-Json
    if ($hostConfig.functionTimeout -cne '00:30:00' -or $hostConfig.managedDependency.enabled -ne $false -or
        (Import-PowerShellDataFile "$app/requirements.psd1").Count -ne 0 -or
        (Test-Path "$app/MaesterTimerTrigger/Maester300Assessment.ps1") -ne $isPromoted -or
        @(Get-ChildItem -Directory "$app/Modules/Maester").Name -cne $version) {
      throw 'Unexpected deployment ZIP layout or dependency configuration.'
    }

    $scenarios = if ($isPromoted) {
      'Finding', 'MailNotification', 'MailSuppressedOnError', 'MailSuppressedOnUploadFailure',
      'OneRow', 'BothOneRowPassedInsteadOfFailed', 'ReorderedJson', 'RuntimeError', 'UploadFailure', 'EmptyHtml'
      'MismatchedJson', 'MismatchedFormat', 'MismatchedId', 'IdCase', 'IdNul',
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
    else { 'Rollback' }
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
