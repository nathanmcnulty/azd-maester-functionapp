Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD', 'RUNNER_TEST_HEALTH_MODULE') {
      [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
  }
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $runnerPath = Join-Path $repoRoot 'src/MaesterTimerTrigger/Invoke-MaesterRun.ps1'
    $source = Get-Content -LiteralPath $runnerPath -Raw
    $start = $source.IndexOf('Write-Step "Running Invoke-Maester')
    $publishStart = $source.IndexOf("Write-Step 'Maester run completed", $start)
    $legacyEnd = $source.LastIndexOf("}", $publishStart)
    $end = $source.IndexOf('# Publish to web app', $publishStart)
    if ($start -lt 0 -or $legacyEnd -le $start -or $end -le $publishStart) {
      throw 'Could not isolate the production Maester run and report block.'
    }
    $runBlock = $source.Substring($start, $legacyEnd - $start) + $source.Substring($publishStart, $end - $publishStart)
    $harness = @'
$ErrorActionPreference = 'Continue'
$maesterInvokeParameters = @{}
Import-Module $env:RUNNER_TEST_HEALTH_MODULE -ErrorAction Stop
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$testsPath = Join-Path $tempRoot 'suite'
$junitPath = Join-Path $tempRoot 'pester-junit.xml'
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = 'latest'
function Write-Step { param([string] $Message) }
function Invoke-Maester {
  $mode = $env:RUNNER_TEST_MODE
  if ($mode -eq 'throw') { throw 'simulated execution failure' }
  if ($mode -eq 'missing') { return }
  if ($mode -eq 'emitted') { Write-Error 'simulated emitted execution diagnostic' -ErrorAction Continue }
  $report = Join-Path $tempRoot 'assessment.html'
  Set-Content -LiteralPath $report -Value '<html>security finding</html>'
  $marker = [pscustomobject]@{ FullyQualifiedErrorId = 'PesterAssertionFailed' }
  $records = @($marker)
  if ($mode -eq 'authorization') {
    $records += [pscustomobject]@{ FullyQualifiedErrorId = 'Authorization_RequestDenied' }
  }
  $rows = @(
    [pscustomobject]@{
      Id = 'MT.1068'; Result = 'Failed'; ErrorRecord = $records
      ScriptBlockFile = Join-Path $testsPath 'Maester/Entra/Test-MtTenantCreationRestricted.Tests.ps1'
    }
    if ($mode -ne 'incomplete') {
      [pscustomobject]@{
        Id = 'MT.1069'; Result = 'Passed'; ErrorRecord = @()
        ScriptBlockFile = Join-Path $testsPath 'Maester/Entra/Test-MtSecurityGroupCreationRestricted.Tests.ps1'
      }
    }
  )
  $errors = if ($mode -eq 'junit-error') { 1 } else { 0 }
  Set-Content -LiteralPath $junitPath -Value ('<testsuites tests="{0}" errors="{1}" failures="1" disabled="0"/>' -f $rows.Count, $errors)
  [pscustomobject]@{
    CurrentVersion = '2.2.0'; EndOfJson = 'EndOfJson'; Tests = $rows
    PassedCount = $rows.Count - 1; FailedCount = 1; InvestigateCount = 0
    SkippedCount = 0; NotRunCount = 0; ErrorCount = 0; TotalCount = $rows.Count
    OutputFiles = [pscustomobject]@{ OutputHtmlFile = $report }
  }
}
function Get-PlainToken { 'test-token' }
function Compress-GzipFile { param($InputPath, $OutputPath) }
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
  if ($Container -eq 'archive') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'archive-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq 'archive') { throw 'simulated archive failure' }
  }
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
    Copy-Item -LiteralPath $SourcePath -Destination (Join-Path $tempRoot 'latest-content')
  }
}
'@ + "`n" + $runBlock + "`nWrite-Output 'RUNNER_SUCCESS'`n"
    $env:RUNNER_TEST_HEALTH_MODULE = Join-Path $repoRoot 'src/Maester.AssessmentHealth.psm1'
    $harnessPath = Join-Path $TestDrive 'runner-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
  }

  It 'exits nonzero and never creates success HTML when Invoke-Maester throws' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'throw'
    $env:RUNNER_TEST_MODE = 'throw'
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS|Maester Run Completed'
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.html').Count | Should -Be 0
  }

  It 'exits nonzero when Maester produces no report' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'missing'
    $env:RUNNER_TEST_MODE = 'missing'
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS|Maester Run Completed'
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.html').Count | Should -Be 0
  }

  It 'preserves genuine test findings as a successful runner result' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'finding'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-content') -Raw | Should -Match 'security finding'
  }

  It 'exits nonzero when publishing the latest report fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'upload'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted')) | Should -BeTrue
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
  }

  It 'keeps the existing latest report and skips archive publication for <Mode>' -ForEach @(
    @{ Mode = 'emitted'; Cause = 'assessment.invocationErrors' }
    @{ Mode = 'authorization'; Cause = 'assessment.unclassifiedFailure' }
    @{ Mode = 'incomplete'; Cause = 'assessment.coreNotExecuted' }
    @{ Mode = 'junit-error'; Cause = 'assessment.junitErrors' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $Mode
    $env:RUNNER_TEST_MODE = $Mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $lastGood = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-content'
    Set-Content -LiteralPath $lastGood -NoNewline -Value 'last good report'
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match ([regex]::Escape($Cause))
    ($output -join "`n") | Should -Not -Match 'RUNNER_SUCCESS'
    Test-Path (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-attempted') | Should -BeFalse
    Get-Content -LiteralPath $lastGood -Raw | Should -BeExactly 'last good report'
  }

  It 'keeps the existing latest report when the archive upload fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'archive-failure'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = 'archive'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $lastGood = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-content'
    Set-Content -LiteralPath $lastGood -NoNewline -Value 'last good report'
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match 'simulated archive failure'
    Test-Path (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
    Get-Content -LiteralPath $lastGood -Raw | Should -BeExactly 'last good report'
  }

}
