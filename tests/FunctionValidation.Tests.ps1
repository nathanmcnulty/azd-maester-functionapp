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

  It 'fails BEFORE triggering when the configured Web App does not have private Easy Auth, excludes /index.html, names an unrelated group, or omits expected/hosted security group' -TestCases @(
    @{ Mode = 'webapp-unauthenticated';        Pattern = 'not protected by private Easy Auth' }
    @{ Mode = 'webapp-excluded-path';          Pattern = 'excludedPaths \(/index\.html\)' }
    @{ Mode = 'webapp-wrong-group';            Pattern = 'did not match expected security group' }
    @{ Mode = 'webapp-missing-expected-group'; Pattern = 'independently configured security group GUID' }
    @{ Mode = 'webapp-missing-host-group';     Pattern = 'hosted Function App .* is missing SECURITY_GROUP_OBJECT_ID' }
  ) {
    param($Mode, $Pattern)
    $env:VALIDATION_TEST_MODE = $Mode
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    $text = @($output) -join "`n"
    $text | Should -Match $Pattern
    $text | Should -Match '\[TriggerCalled=False\]'
  }

  It 'rejects double-gzipped or uncompressed stored archive blobs in validation readback' -TestCases @(
    @{ Mode = 'double-gzip-archive';  Pattern = 'remained gzip-compressed after a single decode' }
    @{ Mode = 'uncompressed-archive'; Pattern = 'not gzip-compressed in storage' }
  ) {
    param($Mode, $Pattern)
    $env:VALIDATION_TEST_MODE = $Mode
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match $Pattern
  }

  It 'fails when assessment.workloads is missing from a Maester 3.0.0 receipt' {
    $env:VALIDATION_TEST_MODE = 'missing-workloads'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'missing assessment\.workloads'
  }

  It 'requires executed shipped controls for expected optional workloads and passes when present' {
    $env:VALIDATION_TEST_MODE = 'expected-workload-missing'
    $bad = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($bad) -join "`n" | Should -Match "expected workload 'ExchangeOnline'"

    $env:VALIDATION_TEST_MODE = 'expected-workload-present'
    $ok = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($ok | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
  }

  It 'validates a rolled-back Maester 2.2.0 baseline and rejects active 3.0.0 receipts, active 3.0.0 adapters, mismatched retained ZIP SHA, and unchanged ETag even with fresh Last-Modified' {
    $env:VALIDATION_TEST_MODE = 'legacy-220'
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
    $result.MaesterVersion | Should -BeExactly '2.2.0'

    foreach ($badCase in @(
      @{ Mode = 'legacy-220-still-300-receipt';         Pattern = 'Legacy Maester 2\.2\.0 validation rejected receipt' }
      @{ Mode = 'legacy-220-still-300-adapter';         Pattern = 'Maester 3\.0\.0 adapter is still active' }
      @{ Mode = 'legacy-220-wrong-zip-sha';             Pattern = 'active SitePackages ZIP .* disagreed with expected retained baseline' }
      @{ Mode = 'legacy-220-stale-latest';              Pattern = 'ETag was unchanged' }
      @{ Mode = 'legacy-220-unchanged-etag-fresh-time'; Pattern = 'ETag was unchanged' }
    )) {
      $env:VALIDATION_TEST_MODE = $badCase.Mode
      $env:VALIDATION_TEST_WEBAPP = $null
      $bad = & pwsh -NoProfile -File $harness 2>&1
      $LASTEXITCODE | Should -Be 1
      @($bad) -join "`n" | Should -Match $badCase.Pattern
    }
  }

  It 'validates raw stored single-gzip HTTP representation over real loopback and rejects double-gzipped or uncompressed payloads even with Content-Encoding gzip' {
    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/FunctionValidation.Core.psm1') -Force
    $html = '<html><body>loopback-gzip-verified-report</body></html>'
    $plainBytes = [Text.Encoding]::UTF8.GetBytes($html)
    $expectedHash = Get-BytesSha256Hex -Bytes $plainBytes

    $ms = [IO.MemoryStream]::new()
    $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
    try { $gz.Write($plainBytes, 0, $plainBytes.Length) } finally { $gz.Dispose() }
    $gzipBytes = $ms.ToArray()
    $ms.Dispose()

    $ms2 = [IO.MemoryStream]::new()
    $gz2 = [IO.Compression.GzipStream]::new($ms2, [IO.Compression.CompressionMode]::Compress)
    try { $gz2.Write($gzipBytes, 0, $gzipBytes.Length) } finally { $gz2.Dispose() }
    $doubleGzipBytes = $ms2.ToArray()
    $ms2.Dispose()

    # Pick an ephemeral loopback port using TcpListener.
    $tcp = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $tcp.Start()
    $port = $tcp.LocalEndpoint.Port
    $tcp.Stop()

    $listener = [Net.HttpListener]::new()
    $prefix = "http://127.0.0.1:$port/"
    $listener.Prefixes.Add($prefix)
    $listener.Start()
    try {
      $cases = @(
        @{ Name = 'single-with-header'; Payload = $gzipBytes;       AddHeader = $true;  ExpectError = $null }
        @{ Name = 'single-raw-gzip';    Payload = $gzipBytes;       AddHeader = $false; ExpectError = $null }
        @{ Name = 'double-with-header'; Payload = $doubleGzipBytes; AddHeader = $true;  ExpectError = '*remained gzip-compressed after a single decode*' }
        @{ Name = 'plain-with-header';  Payload = $plainBytes;      AddHeader = $true;  ExpectError = '*not gzip-compressed in storage*' }
      )
      foreach ($case in $cases) {
        $ctxTask = $listener.GetContextAsync()
        $url = "$prefix$($case.Name)"
        $modulePath = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/FunctionValidation.Core.psm1'
        $clientJob = Start-ThreadJob -ScriptBlock {
          param($u, $m)
          Import-Module $m -Force
          Invoke-RawHttpGet -Uri $u
        } -ArgumentList $url, $modulePath
        if (-not $ctxTask.Wait(5000)) { throw "Loopback listener timed out waiting for $($case.Name) request." }
        $ctx = $ctxTask.Result
        $ctx.Response.StatusCode = 200
        $ctx.Response.ContentType = 'application/gzip'
        if ($case.AddHeader) {
          $ctx.Response.AddHeader('Content-Encoding', 'gzip')
        }
        $ctx.Response.ContentLength64 = $case.Payload.Length
        $ctx.Response.OutputStream.Write($case.Payload, 0, $case.Payload.Length)
        $ctx.Response.OutputStream.Close()

        $rawResp = Receive-Job -Job $clientJob -Wait -AutoRemoveJob
        if ($case.ExpectError) {
          { Resolve-MaesterArchiveBytes -Bytes $rawResp.Bytes -RequireGzipStored } | Should -Throw $case.ExpectError
        }
        else {
          $decodedBytes = Resolve-MaesterArchiveBytes -Bytes $rawResp.Bytes -RequireGzipStored
          (Get-BytesSha256Hex -Bytes $decodedBytes) | Should -BeExactly $expectedHash
        }
      }
    }
    finally {
      $listener.Stop()
      $listener.Close()
    }
  }
}
