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
    $metadata = @{ sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = [guid]::NewGuid().ToString('D') } }
    { & $trigger -ValidationRequest 'approved-drift:33333333-3333-4333-8333-333333333333' -TriggerMetadata $metadata } |
      Should -Throw '*drift.approvedPackageMissing*'
  }

  It 'fails on a reported invocation error' {
    $env:VALIDATION_TEST_MODE = 'failed'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'Validation invocation .* failed'
  }

  It 'does not accept another invocation receipt' {
    $env:VALIDATION_TEST_MODE = 'stale'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'mismatched invocation identity'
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
