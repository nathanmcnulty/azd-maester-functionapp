Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD', 'RUNNER_TEST_FAIL_ARCHIVE') {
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
$useMaester300 = $false
$assessmentEvidence = $null
$publication = [ordered]@{ archive = 'Pending'; archiveBlob = $null; latest = 'Pending'; webApp = 'Disabled'; mail = 'Disabled' }
$maesterInvokeParameters = @{}
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = 'latest'
function Write-Step { param([string] $Message) }
function Invoke-Maester {
  if ($env:RUNNER_TEST_MODE -eq 'throw') { throw 'simulated execution failure' }
  if ($env:RUNNER_TEST_MODE -eq 'result') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'report.html') -Value '<html>security finding</html>'
  }
}
function Get-PlainToken { 'test-token' }
function Compress-GzipFile { param($InputPath, $SourceBytes, $OutputPath) }
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, $SourceBytes, $StorageToken, $ContentType, $AccessTier, $ContentEncoding)
  if ($Container -eq 'archive') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'archive-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_ARCHIVE -eq '1') { throw 'simulated archive upload failure' }
  }
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
  }
}
'@ + "`n" + $runBlock + "`nWrite-Output 'RUNNER_SUCCESS'`n"
    $harnessPath = Join-Path $TestDrive 'runner-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
  }

  It 'exits nonzero and never creates success HTML when Invoke-Maester throws' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'throw'
    $env:RUNNER_TEST_MODE = 'throw'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_FAIL_ARCHIVE = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS|Maester Run Completed'
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Filter '*.html').Count | Should -Be 0
  }

  It 'exits nonzero when Maester produces no report' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'missing'
    $env:RUNNER_TEST_MODE = 'missing'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_FAIL_ARCHIVE = '0'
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
    $env:RUNNER_TEST_FAIL_ARCHIVE = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'report.html') -Raw | Should -Match 'security finding'
  }

  It 'exits nonzero when publishing the archive report fails and never publishes latest' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'archive-fail'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $env:RUNNER_TEST_FAIL_ARCHIVE = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-attempted')) | Should -BeTrue
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted')) | Should -BeFalse
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
  }

  It 'exits nonzero when publishing the latest report fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'upload'
    $env:RUNNER_TEST_MODE = 'result'
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '1'
    $env:RUNNER_TEST_FAIL_ARCHIVE = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted')) | Should -BeTrue
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
  }
}
