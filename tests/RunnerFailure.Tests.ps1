Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD', 'RUNNER_TEST_EXPIRED') {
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
    $end = $source.IndexOf('if ($approvedDriftRun) {', $source.IndexOf('# Publish to web app', $publishStart))
    if ($start -lt 0 -or $legacyEnd -le $start -or $end -le $publishStart) {
      throw 'Could not isolate the production Maester run and report block.'
    }
    $runBlock = $source.Substring($start, $legacyEnd - $start) + $source.Substring($publishStart, $end - $publishStart)
    $harness = @'
$ErrorActionPreference = 'Continue'
$maesterInvokeParameters = @{}
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$StorageAccountName = $env:RUNNER_TEST_STORAGE
$ExportContainer = 'archive'
$DashboardContainer = 'latest'
$WebAppName = ''
$WebAppResourceGroupName = ''
$driftRequest = $null
$previous = 'fixture-original-drift'
$env:MAESTER_FOLDER_DRIFT = $previous
if ($env:RUNNER_TEST_MODE -eq 'approved-drift') {
  $driftRequest = $true
  $ValidationId = '00000000-0000-0000-0000-000000000002'
  $expiry = if ($env:RUNNER_TEST_EXPIRED -eq '1') { [datetimeoffset]::UtcNow.AddMinutes(-1) } else { [datetimeoffset]::UtcNow.AddMinutes(1) }
  $approvedDriftReceipt = @{ StageRoot = (Join-Path $tempRoot 'stage'); ExpiresAt = $expiry }
  $approvedDriftRun = @{ Root = $tempRoot; OutputParent = $tempRoot }
  $testsPath = $tempRoot
  $WebAppName = 'fixture-never-publish'
  $WebAppResourceGroupName = 'fixture-never-publish'
}
function Write-Step { param([string] $Message) }
function Invoke-MaesterApprovedDrift {
  param($Receipt,$RunRoot,$OutputParent,$TestsPath,$SuitePath,$MaesterInvokeParameters)
  if ($env:MAESTER_FOLDER_DRIFT -cne $Receipt.StageRoot) { throw 'Unbound fixture stage.' }
  $path = Join-Path $OutputParent 'approved-drift.html'
  Set-Content -LiteralPath $path -Value '<html>fixture drift report</html>'
  @{ OutputHtmlPath = $path }
}
function Publish-WebAppContent { throw 'Unapproved Web App publication.' }
function Invoke-Maester {
  if ($null -ne [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')) { throw 'Ambient drift value leaked to ordinary invocation.' }
  if ($env:RUNNER_TEST_MODE -eq 'throw') { throw 'simulated execution failure' }
  if ($env:RUNNER_TEST_MODE -eq 'result') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'report.html') -Value '<html>security finding</html>'
  }
}
function Get-PlainToken { 'test-token' }
function Compress-GzipFile { param($InputPath, $OutputPath) }
function Set-BlobContent {
  param($AccountName, $Container, $BlobName, $SourcePath, $StorageToken, $ContentType, $AccessTier, $ContentEncoding, [switch]$CreateOnly)
  if ($env:RUNNER_TEST_MODE -eq 'approved-drift') {
    if ($Container -ne 'archive' -or $BlobName -ne "maester-approved-drift-$ValidationId.html.gz" -or -not $CreateOnly) {
      throw 'Unexpected approved drift publication route.'
    }
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated archive failure' }
    Set-Content -LiteralPath (Join-Path $tempRoot 'archive-succeeded') -Value 'yes'
  }
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
  }
}
'@ + "`n" + $runBlock + "`n" + @'
if ($env:MAESTER_FOLDER_DRIFT -cne $previous) { throw 'The process drift value was not restored.' }
Write-Output 'RUNNER_SUCCESS'
'@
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
    $env:RUNNER_TEST_STORAGE = ''
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'report.html') -Raw | Should -Match 'security finding'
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
  It 'admits exactly one worker for simultaneous deliveries of an approved request' {
    $ast = [Management.Automation.Language.Parser]::ParseFile($runnerPath, [ref]$null, [ref]$null)
    $claimFunctions = $ast.FindAll({
      param($node)
      $node -is [Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -in 'Set-BlobContent', 'Reserve-ApprovedDriftRun'
    }, $false).Extent.Text -join "`n"
    $script = @'
param($path, $caller)
$ErrorActionPreference = 'Stop'
$StorageAccountName = 'fixture-storage'
$ValidationId = '00000000-0000-0000-0000-000000000002'
$validationInvocationId = $caller
function Get-PlainToken { 'synthetic-token' }
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $InFile, $ContentType)
  if ($Method -ne 'Put' -or $Headers['If-None-Match'] -ne '*' -or
      -not $Uri.EndsWith("/validation/approved-drift-$ValidationId.claim.json")) {
    throw 'Claim must use a create-only write to the exact validation path.'
  }
  $sentAt = [datetimeoffset]::ParseExact($Headers['x-ms-date'], 'R', [Globalization.CultureInfo]::InvariantCulture)
  if ([math]::Abs(([datetimeoffset]::UtcNow - $sentAt).TotalSeconds) -gt 30) { throw 'Claim request timestamp is stale.' }
  $output = [IO.File]::Open($path, [IO.FileMode]::CreateNew, [IO.FileAccess]::Write)
  try {
    $inputStream = [IO.File]::OpenRead($InFile)
    try { $inputStream.CopyTo($output) } finally { $inputStream.Dispose() }
  } finally { $output.Dispose() }
}
'@ + "`n" + $claimFunctions + "`nReserve-ApprovedDriftRun; 'owner'"
    $claimPath = Join-Path $TestDrive 'claim.json'
    $callers = @([guid]::NewGuid().ToString('D'), [guid]::NewGuid().ToString('D'))
    $workers = @()
    try {
      foreach ($caller in $callers) {
        $worker = [PowerShell]::Create()
        $null = $worker.AddScript($script).AddArgument($claimPath).AddArgument($caller)
        $workers += @{ Worker = $worker; Run = $worker.BeginInvoke(); Caller = $caller }
      }
      $winners = @()
      foreach ($entry in $workers) {
        try {
          $result = $entry.Worker.EndInvoke($entry.Run)
          if ($result -contains 'owner') { $winners += $entry.Caller }
        }
        catch {
          $_.Exception.ToString() | Should -Match 'already exists|File exists'
        }
      }
      $winners.Count | Should -Be 1
      (Get-Content -LiteralPath $claimPath -Raw | ConvertFrom-Json).invocationId | Should -Be $winners[0]
    }
    finally {
      foreach ($entry in $workers) { $entry.Worker.Dispose() }
    }
  }

  It 'writes an approved drift report only to a new run-specific archive blob' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'approved-drift'
    $env:RUNNER_TEST_MODE = 'approved-drift'
    $env:RUNNER_TEST_STORAGE = 'fixture-storage'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output) -join "`n" | Should -Match 'RUNNER_SUCCESS'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-succeeded') | Should -BeTrue
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
  }

  It 'rejects expired staged input after taking the process lock and before invocation' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'approved-drift-expired'
    $env:RUNNER_TEST_MODE = 'approved-drift'
    $env:RUNNER_TEST_STORAGE = 'fixture-storage'
    $env:RUNNER_TEST_EXPIRED = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    try {
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      @($output) -join "`n" | Should -Match 'drift.inputFreshness'
      Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'approved-drift.html') | Should -BeFalse
      Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'archive-succeeded') | Should -BeFalse
    }
    finally { $env:RUNNER_TEST_EXPIRED = $null }
  }

  It 'rejects <mode> before a Maester 3.0 runner can load an adapter or reach transport' -ForEach @(
    @{ mode = 'an approved request'; packaged = $false }
    @{ mode = 'an approved package'; packaged = $true }
  ) {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $fixtureRoot = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $timer = Join-Path $fixtureRoot 'MaesterTimerTrigger'
    $validation = Join-Path $fixtureRoot 'MaesterValidationTrigger'
    $null = New-Item -ItemType Directory -Path $timer, $validation
    Copy-Item -LiteralPath (Join-Path $repoRoot 'src/MaesterTimerTrigger/run.ps1'),
      (Join-Path $repoRoot 'src/MaesterTimerTrigger/Invoke-MaesterRun.ps1') -Destination $timer
    Copy-Item -LiteralPath (Join-Path $repoRoot 'src/MaesterValidationTrigger/run.ps1') -Destination $validation
    Set-Content -LiteralPath (Join-Path $timer 'Maester300Assessment.ps1') -Value "throw 'unexpected adapter load'"

    if ($packaged) {
      $null = New-Item -ItemType Directory -Path (Join-Path $fixtureRoot 'ApprovedDrift')
      { & (Join-Path $timer 'run.ps1') -Timer @{ IsPastDue = $false } } |
        Should -Throw '*drift.requiresMaester220*'
    }
    else {
      $requestId = '00000000-0000-0000-0000-000000000002'
      $metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = [guid]::NewGuid().ToString('D') }
      { & (Join-Path $validation 'run.ps1') -ValidationRequest "approved-drift:$requestId" -TriggerMetadata $metadata } |
        Should -Throw '*drift.requiresMaester220*'
    }
  }

  It 'fails an approved drift run when its private archive write fails' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive 'approved-drift-failed-archive'
    $env:RUNNER_TEST_MODE = 'approved-drift'
    $env:RUNNER_TEST_STORAGE = 'fixture-storage'
    $env:RUNNER_TEST_FAIL_UPLOAD = '1'
    New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'drift.archivePublicationFailed'
    @($output) -join "`n" | Should -Not -Match 'RUNNER_SUCCESS'
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted') | Should -BeFalse
  }

}
