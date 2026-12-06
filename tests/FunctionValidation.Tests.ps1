Describe 'Function validation result correlation' {
  AfterAll {
    [Environment]::SetEnvironmentVariable('VALIDATION_TEST_MODE', $null, 'Process')
    [Environment]::SetEnvironmentVariable('VALIDATION_TEST_WEBAPP', $null, 'Process')
  }
  BeforeAll { $harness = Join-Path $PSScriptRoot 'fixtures/FunctionValidationHarness.ps1' }
  BeforeEach { [Environment]::SetEnvironmentVariable('VALIDATION_TEST_WEBAPP', $null, 'Process') }

  It 'passes only when this request receives a succeeded receipt and all readbacks match the receipt digest with valid x-ms-date headers' {
    $env:VALIDATION_TEST_MODE = 'success'
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
    $result.ExecutionComplete | Should -BeTrue
    ([guid]$result.InvocationId) | Should -Not -Be ([guid]::Empty)
    $result.MaesterVersion | Should -BeExactly '3.0.0'
    $result.ReportSha256 | Should -Match '^[0-9a-f]{64}$'
    $result.ArchiveBlob | Should -Match '^maester-report-.*\.html\.gz$'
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

  It 'refuses to reuse a pre-existing request receipt' {
    $env:VALIDATION_TEST_MODE = 'collision'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'already exists'
  }

  It 'fails when the archive readback digest disagrees with the receipt' {
    $env:VALIDATION_TEST_MODE = 'archive-mismatch'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'Archive readback .* disagreed with receipt digest'
  }

  It 'fails when the latest.html readback digest disagrees with the receipt' {
    $env:VALIDATION_TEST_MODE = 'latest-mismatch'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'Latest report readback SHA-256 .* disagreed with receipt digest'
  }

  It 'fails when the Web App index.html readback digest disagrees with the receipt' {
    $env:VALIDATION_TEST_MODE = 'webapp-mismatch'
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'Web App .* readback SHA-256 .* disagreed with receipt digest'
  }
}
