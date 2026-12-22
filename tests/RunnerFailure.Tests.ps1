Describe 'Maester runner result boundary' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_MODE', 'RUNNER_TEST_STORAGE', 'RUNNER_TEST_FAIL_UPLOAD', 'RUNNER_TEST_HEALTH_MODULE', 'RUNNER_TEST_EXPIRED') {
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
Import-Module $env:RUNNER_TEST_HEALTH_MODULE -ErrorAction Stop
Import-Module $env:RUNNER_TEST_HEALTH_MODULE -ErrorAction Stop
$tempRoot = $env:RUNNER_TEST_TEMP_ROOT
$testsPath = Join-Path $tempRoot 'suite'
$junitPath = Join-Path $tempRoot 'pester-junit.xml'
$testsPath = Join-Path $tempRoot 'suite'
$junitPath = Join-Path $tempRoot 'pester-junit.xml'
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
  $result = New-FixtureAssessment -Report $path
  @{ OutputHtmlPath = $path; Result = $result; JunitPath = $junitPath }
}
function Publish-WebAppContent { throw 'Unapproved Web App publication.' }
function Invoke-Maester {
  [CmdletBinding()]
  param([string]$MailRecipient, [string]$MailUserId)
  if ($MailRecipient -or $MailUserId) { throw 'Mail was enabled before assessment verification.' }
  if ($null -ne [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')) { throw 'Ambient drift value leaked to ordinary invocation.' }
  $mode = $env:RUNNER_TEST_MODE
  if ($mode -eq 'throw') { throw 'simulated execution failure' }
  if ($mode -eq 'missing') { return }
  if ($mode -eq 'emitted') { Write-Error 'simulated emitted execution diagnostic' -ErrorAction Continue }
  $report = Join-Path $tempRoot 'assessment.html'
  Set-Content -LiteralPath $report -Value '<html>security finding</html>'
  $script:sentinelAssessment = New-FixtureAssessment -Report $report -Mode $mode
  $script:sentinelAssessment
}
function New-FixtureAssessment {
  param($Report, [string]$Mode)
  $marker = [pscustomobject]@{ FullyQualifiedErrorId = 'PesterAssertionFailed' }
  $records = @($marker)
  if ($mode -in 'authorization', 'mail-unhealthy') {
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
if ($env:RUNNER_TEST_MODE -in 'mail', 'mail-unhealthy', 'mail-provider-failure') { $MailRecipient = 'fixture@example.invalid' }
function Send-MtMail {
  [CmdletBinding()]
  param($MaesterResults, $Recipient, $UserId)
  if ($Recipient -cne $MailRecipient -or $UserId -cne $MailRecipient -or
      -not [object]::ReferenceEquals($MaesterResults, $script:sentinelAssessment)) {
    throw 'Unexpected mail envelope.'
  }
  Add-Content -LiteralPath (Join-Path $tempRoot 'mail-attempted') -Value $Recipient
  if ($env:RUNNER_TEST_MODE -ceq 'mail-provider-failure') { Write-Error 'synthetic mail provider failure' }
}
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
  if ($Container -eq 'archive' -and $env:RUNNER_TEST_MODE -ne 'approved-drift') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'archive-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq 'archive') { throw 'simulated archive failure' }
  }
  if ($BlobName -eq 'latest.html') {
    Set-Content -LiteralPath (Join-Path $tempRoot 'latest-attempted') -Value 'yes'
    if ($env:RUNNER_TEST_FAIL_UPLOAD -eq '1') { throw 'simulated upload failure' }
    Copy-Item -LiteralPath $SourcePath -Destination (Join-Path $tempRoot 'latest-content')
  }
}
'@ + "`n" + $runBlock + "`n" + @'
if ($env:MAESTER_FOLDER_DRIFT -cne $previous) { throw 'The process drift value was not restored.' }
Write-Output 'RUNNER_SUCCESS'
'@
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

  It 'handles report and optional mail publication in mode <mode>' -ForEach @(
    @{ mode = 'ordinary'; expectedExit = 0; sends = 0; errorText = '' }
    @{ mode = 'mail'; expectedExit = 0; sends = 1; errorText = '' }
    @{ mode = 'mail-unhealthy'; expectedExit = 1; sends = 0; errorText = 'assessment.unclassifiedFailure' }
    @{ mode = 'mail-provider-failure'; expectedExit = 1; sends = 1; errorText = 'synthetic mail provider failure' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive $mode
    $env:RUNNER_TEST_MODE = $mode
    $env:RUNNER_TEST_STORAGE = 'test-account'
    $env:RUNNER_TEST_FAIL_UPLOAD = '0'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $output = & pwsh -NoProfile -File $harnessPath 2>&1
    $LASTEXITCODE | Should -Be $expectedExit
    $mailLog = Join-Path $env:RUNNER_TEST_TEMP_ROOT 'mail-attempted'
    @(Get-Content -LiteralPath $mailLog -ErrorAction Ignore).Count | Should -Be $sends
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'latest-attempted')) | Should -Be ($expectedExit -eq 0)
    if ($errorText) { $output -join "`n" | Should -Match ([regex]::Escape($errorText)) }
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
