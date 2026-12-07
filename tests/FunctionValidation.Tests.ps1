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

  It 'fails when the configured Web App does not have private Easy Auth enabled' {
    $env:VALIDATION_TEST_MODE = 'webapp-unauthenticated'
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 1
    @($output) -join "`n" | Should -Match 'not protected by private Easy Auth'
  }

  It 'succeeds when Invoke-WebRequest already decoded a Content-Encoding gzip archive response' {
    $env:VALIDATION_TEST_MODE = 'already-decoded-archive'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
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

  It 'validates a rolled-back Maester 2.2.0 baseline receipt with fresh x-ms-date headers via -LegacyMaester220' {
    $env:VALIDATION_TEST_MODE = 'legacy-220'
    $env:VALIDATION_TEST_WEBAPP = 'web-test'
    $output = & pwsh -NoProfile -File $harness 2>&1
    $LASTEXITCODE | Should -Be 0
    $result = @($output | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $result.ValidationPassed | Should -BeTrue
    $result.MaesterVersion | Should -BeExactly '2.2.0'
  }

  It 'performs exactly one archive decode over real loopback HTTP with and without Content-Encoding gzip' {
    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/FunctionValidation.Core.psm1') -Force
    $html = '<html><body>loopback-gzip-verified-report</body></html>'
    $plainBytes = [Text.Encoding]::UTF8.GetBytes($html)
    $expectedHash = Get-BytesSha256Hex -Bytes $plainBytes

    $ms = [IO.MemoryStream]::new()
    $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
    try { $gz.Write($plainBytes, 0, $plainBytes.Length) } finally { $gz.Dispose() }
    $gzipBytes = $ms.ToArray()
    $ms.Dispose()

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
      foreach ($mode in 'with-header', 'raw-gzip') {
        $ctxTask = $listener.GetContextAsync()
        $url = "$prefix$mode"
        $clientJob = Start-ThreadJob -ScriptBlock {
          param($u)
          Invoke-WebRequest -Method GET -Uri $u -UseBasicParsing -ErrorAction Stop
        } -ArgumentList $url
        if (-not $ctxTask.Wait(5000)) { throw "Loopback listener timed out waiting for $mode request." }
        $ctx = $ctxTask.Result
        $ctx.Response.StatusCode = 200
        $ctx.Response.ContentType = 'application/gzip'
        if ($mode -eq 'with-header') {
          $ctx.Response.AddHeader('Content-Encoding', 'gzip')
        }
        $ctx.Response.ContentLength64 = $gzipBytes.Length
        $ctx.Response.OutputStream.Write($gzipBytes, 0, $gzipBytes.Length)
        $ctx.Response.OutputStream.Close()

        $resp = Receive-Job -Job $clientJob -Wait -AutoRemoveJob
        $stream = [IO.MemoryStream]::new()
        try {
          if ($resp.RawContentStream.CanSeek) { $resp.RawContentStream.Position = 0 }
          $resp.RawContentStream.CopyTo($stream)
          $respBytes = $stream.ToArray()
        }
        finally { $stream.Dispose() }

        $decodedBytes = Resolve-MaesterArchiveBytes -Bytes $respBytes
        (Get-BytesSha256Hex -Bytes $decodedBytes) | Should -BeExactly $expectedHash
      }

      # Double-gzipped payload must be rejected (exactly one decode).
      $ms2 = [IO.MemoryStream]::new()
      $gz2 = [IO.Compression.GzipStream]::new($ms2, [IO.Compression.CompressionMode]::Compress)
      try { $gz2.Write($gzipBytes, 0, $gzipBytes.Length) } finally { $gz2.Dispose() }
      $doubleGzipBytes = $ms2.ToArray()
      $ms2.Dispose()
      { Resolve-MaesterArchiveBytes -Bytes $doubleGzipBytes } | Should -Throw '*remained gzip-compressed after a single decode*'
    }
    finally {
      $listener.Stop()
      $listener.Close()
    }
  }
}
