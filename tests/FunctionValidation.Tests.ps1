Describe 'Function validation result correlation' {
  AfterAll { [Environment]::SetEnvironmentVariable('VALIDATION_TEST_MODE', $null, 'Process') }
  BeforeAll { $harness = Join-Path $PSScriptRoot 'fixtures/FunctionValidationHarness.ps1' }

  It 'passes only when this request receives a succeeded invocation receipt' {
    $env:VALIDATION_TEST_MODE = 'success'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
    $result.ExecutionComplete | Should -BeTrue
    ([guid]$result.InvocationId) | Should -Not -Be ([guid]::Empty)
  }

  It 'submits the exact approved request and requires an approved-drift receipt' {
    $env:VALIDATION_TEST_MODE = 'approved'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationId | Should -Be '33333333-3333-4333-8333-333333333333'
  }

  It 'rejects an approved request with <TenantInput> despite an ambient tenant' -ForEach @(
    @{ TenantInput = 'an omitted tenant'; Mode = 'approved-tenant-omitted' }
    @{ TenantInput = 'a null tenant'; Mode = 'approved-tenant-null' }
    @{ TenantInput = 'an empty tenant'; Mode = 'approved-tenant-empty' }
    @{ TenantInput = 'a whitespace-only tenant'; Mode = 'approved-tenant-whitespace' }
  ) {
    $env:VALIDATION_TEST_MODE = $Mode
    $output = & pwsh -NoProfile -File $harness 2>&1
    $message = @($output) -join "`n"
    $message | Should -Not -Match 'tenant-context-requested|host-key-requested|trigger-post-attempted'
    $message | Should -Match 'Approved drift validation requires .*the expected tenant'
    $LASTEXITCODE | Should -Be 1
  }

  It 'rejects an ordinary success receipt for an approved request' {
    $env:VALIDATION_TEST_MODE = 'approved-ordinary'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'does not establish approved drift completion'
  }

  It 'does not replay an approved trigger POST after an uncertain response' {
    $env:VALIDATION_TEST_MODE = 'approved-uncertain'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'simulated 404'
    @($output) -join "`n" | Should -Not -Match 'Unexpected replay'
  }

  It 'accepts a correlated terminal receipt after one acknowledged dispatch' {
    $env:VALIDATION_TEST_MODE = 'single-success'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output | Where-Object { $_ -ceq 'trigger-post-attempted' }).Count | Should -Be 1
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
    @($output) -join "`n" | Should -Match ("Submitting Function validation request '{0}' once" -f $result.ValidationId)
  }

  It 'does not resend or report success for <Outcome>' -ForEach @(
    @{ Mode = 'single-response-lost'; Outcome = 'no confirmed HTTP response' }
    @{ Mode = 'single-unexpected-status'; Outcome = 'HTTP 200' }
    @{ Mode = 'single-http-307'; Outcome = 'HTTP 307' }
    @{ Mode = 'single-http-404'; Outcome = 'HTTP 404' }
    @{ Mode = 'single-http-503'; Outcome = 'HTTP 503' }
  ) {
    $env:VALIDATION_TEST_MODE = $Mode
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output | Where-Object { $_ -ceq 'trigger-post-attempted' }).Count | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match "POST for request '[a-f0-9-]{36}' returned $Outcome"
    $message | Should -Match 'Reconcile the private claim and receipt'
    $message | Should -Not -Match 'receipt-read-attempted|private body|ValidationPassed'
  }

  It 'fails closed on a disabled subscription before a single-attempt dispatch' {
    $env:VALIDATION_TEST_MODE = 'single-disabled'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match 'must match the approved tenant and be Enabled'
    $message | Should -Not -Match 'trigger-post-attempted'
  }

  It 'polls only the receipt after one accepted POST without completion' {
    $env:VALIDATION_TEST_MODE = 'single-missing'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output | Where-Object { $_ -ceq 'trigger-post-attempted' }).Count | Should -Be 1
    @($output | Where-Object { $_ -ceq 'receipt-read-attempted' }).Count | Should -BeGreaterThan 1
    @($output) -join "`n" | Should -Match 'has no completed receipt'
  }

  It 'preserves the existing ordinary retry after a startup 404' {
    $env:VALIDATION_TEST_MODE = 'legacy-retry'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    @($output | Where-Object { $_ -ceq 'trigger-post-attempted' }).Count | Should -Be 2
  }

  It 'refuses an approved request when ARM returns <Mode>' -ForEach @(
    @{ Mode = 'approved-disabled' }
    @{ Mode = 'approved-foreign-tenant' }
    @{ Mode = 'approved-foreign-subscription' }
    @{ Mode = 'approved-missing-state' }
  ) {
    $env:VALIDATION_TEST_MODE = $Mode
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'must match the approved tenant and be Enabled'
  }

  It 'rejects approved mode at the actual trigger before authentication when no package is present' {
    $trigger = Join-Path (Split-Path $PSScriptRoot -Parent) 'src/MaesterValidationTrigger/run.ps1'
    $metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = [guid]::NewGuid().ToString('D') }
    { & $trigger -ValidationRequest 'approved-drift:33333333-3333-4333-8333-333333333333' -TriggerMetadata $metadata } |
      Should -Throw '*drift.approvedPackageMissing*'
  }

  It 'fails on a correlated error and identifies the worker invocation in the logs' {
    $env:VALIDATION_TEST_MODE = 'failed'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match "Validation invocation for request '[a-f0-9-]{36}' failed\."
    $message | Should -Match "worker logs for invocation '42418907-3b78-4c2a-8b29-26659755af4c'"
    $message | Should -Not -Match 'ValidationPassed'
  }

  It 'does not accept another invocation receipt' {
    $env:VALIDATION_TEST_MODE = 'stale'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match 'mismatched invocation identity'
    $message | Should -Not -Match 'worker logs for invocation'
  }

  It 'fails closed when the current invocation has no completion receipt' {
    $env:VALIDATION_TEST_MODE = 'missing'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'has no completed receipt'
  }

  It 'checks receipt access before requesting a host key in <Mode> mode' -ForEach @(
    @{ Mode = 'forbidden' }
    @{ Mode = 'approved-forbidden' }
  ) {
    $env:VALIDATION_TEST_MODE = $Mode
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match 'Read access to validation receipts is required'
    $message | Should -Not -Match 'host-key-requested|trigger-post-attempted|synthetic storage response'
  }

  It 'refuses to reuse a pre-existing request receipt' {
    $env:VALIDATION_TEST_MODE = 'collision'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $message = @($output) -join "`n"
    $message | Should -Match 'already exists'
    $message | Should -Not -Match 'host-key-requested|trigger-post-attempted'
  }
}

Describe 'PowerShell worker validation metadata through the Function wrapper' {
  BeforeAll {
    $app = Join-Path $TestDrive 'worker-app'
    $null = New-Item -ItemType Directory -Path $app
    $source = Join-Path $PSScriptRoot '../src'
    Copy-Item -LiteralPath (Join-Path $source 'MaesterValidationTrigger'),
      (Join-Path $source 'MaesterTimerTrigger') -Destination $app -Recurse
    Copy-Item -LiteralPath (Join-Path $source 'Maester.AssessmentHealth.psm1') -Destination $app
    $trigger = Join-Path $app 'MaesterValidationTrigger/run.ps1'
    $request = '33333333-3333-4333-8333-333333333333'
    $invocation = '42418907-3b78-4c2a-8b29-26659755af4c'
    $bindingMetadata = @{
      Id = 'cb829194-a967-4b65-8f7f-9a6308626610'
      sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = 'ddc1b9f6-d728-420d-a721-33a4df528651' }
    }

    function Connect-AzAccount { $attempts.Auth++; throw 'Unexpected Azure sign-in.' }
    function Connect-MgGraph { $attempts.Auth++; throw 'Unexpected Graph sign-in.' }
    function Get-AzAccessToken {
      param($ResourceUrl, [switch]$AsSecureString)
      $attempts.Token++
      $ResourceUrl | Should -BeExactly 'https://storage.azure.com/'
      @{ Token = ConvertTo-SecureString 'offline' -AsPlainText -Force }
    }
    function Invoke-RestMethod {
      [CmdletBinding()]
      param($Method, $Uri, $Headers, $InFile, $ContentType)
      $attempts.Publication++
      $Method | Should -BeExactly 'Put'
      $Uri | Should -BeExactly "https://offline.blob.core.windows.net/validation/$request.json"
      $ContentType | Should -BeExactly 'application/json'
      $attempts.Receipt = Get-Content -LiteralPath $InFile -Raw | ConvertFrom-Json
    }
  }

  BeforeEach {
    $originalStorage = $env:STORAGE_ACCOUNT_NAME
    $env:STORAGE_ACCOUNT_NAME = 'offline'
    $attempts = @{ Auth = 0; Token = 0; Publication = 0; Receipt = $null }
  }

  AfterEach {
    $env:STORAGE_ACCOUNT_NAME = $originalStorage
  }

  It 'correlates the failed receipt to the worker invocation for <Dispatch> dispatch' -ForEach @(
    @{ Dispatch = 'manual'; Queue = $false }
    @{ Dispatch = 'queue'; Queue = $true }
    @{ Dispatch = 'normalized'; Queue = $false }
  ) {
    $metadata = @{
      FunctionName = 'MaesterValidationTrigger'
      FunctionDirectory = (Split-Path -Parent $trigger)
      InvocationId = $invocation
    }
    if ($Queue) { $metadata += $bindingMetadata }
    if ($Dispatch -eq 'normalized') { $metadata.InvocationId = ([guid]$invocation).ToString('B') }

    { & $trigger -ValidationRequest $request -TriggerMetadata $metadata } |
      Should -Throw "*Required locked module 'Az.Accounts/5.5.3' is missing from the function package.*"
    $attempts.Auth | Should -Be 0
    $attempts.Token | Should -Be 1
    $attempts.Publication | Should -Be 1
    $attempts.Receipt.validationId | Should -BeExactly $request
    $attempts.Receipt.invocationId | Should -BeExactly $invocation
    $attempts.Receipt.status | Should -BeExactly 'Failed'
  }

  It 'rejects <Scenario> before authentication or publication' -ForEach @(
    @{ Scenario = 'missing worker metadata'; Change = { $null } }
    @{ Scenario = 'a missing function name'; Change = { $metadata.Remove('FunctionName'); $metadata } }
    @{ Scenario = 'the timer function name'; Change = { $metadata.FunctionName = 'MaesterTimerTrigger'; $metadata } }
    @{ Scenario = 'incorrect function name casing'; Change = { $metadata.FunctionName = 'maestervalidationtrigger'; $metadata } }
    @{ Scenario = 'a missing native ID'; Change = { $metadata.Remove('InvocationId'); $metadata } }
    @{ Scenario = 'a malformed native ID'; Change = { $metadata.InvocationId = 'invalid'; $metadata } }
    @{ Scenario = 'a non-string native ID'; Change = { $metadata.InvocationId = [guid]$invocation; $metadata } }
    @{ Scenario = 'an empty native GUID'; Change = { $metadata.InvocationId = [guid]::Empty.ToString('D'); $metadata } }
  ) {
    $metadata = $bindingMetadata + @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = $invocation }
    $invalidMetadata = & $Change

    { & $trigger -ValidationRequest $request -TriggerMetadata $invalidMetadata } |
      Should -Throw '*Validation invocation metadata is missing or invalid.*'
    $attempts.Auth | Should -Be 0
    $attempts.Token | Should -Be 0
    $attempts.Publication | Should -Be 0
  }
}
