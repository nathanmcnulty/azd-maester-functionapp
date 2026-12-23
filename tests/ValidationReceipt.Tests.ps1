BeforeAll {
  Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/FunctionValidation.Core.psm1') -Force
}

Describe 'Current invocation receipt' {
  BeforeEach {
    $script:id = [guid]::NewGuid()
    $script:receipt = [pscustomobject]@{
      schemaVersion = 1
      validationId = $script:id.ToString('D')
      invocationId = [guid]::NewGuid().ToString('D')
      status = 'Succeeded'
    }
  }

  It 'accepts a completed run with this request and an invocation identity' {
    Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id | Should -BeTrue
  }
  It 'rejects a stale or unrelated request receipt' {
    $script:receipt.validationId = [guid]::NewGuid().ToString('D')
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*mismatched invocation identity*'
  }
  It 'rejects a missing invocation identity' {
    $script:receipt.invocationId = $null
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*mismatched invocation identity*'
  }
  It 'rejects a singleton array for <Field> as a completed approved drift receipt' -ForEach @(
    'schemaVersion', 'validationId', 'invocationId', 'status', 'assessmentMode' | ForEach-Object { @{ Field = $_ } }
  ) {
    $script:receipt | Add-Member -NotePropertyName assessmentMode -NotePropertyValue ApprovedDrift
    $script:receipt.$Field = @($script:receipt.$Field)
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireApprovedDrift } | Should -Throw
  }
  It 'rejects a failed run' {
    $script:receipt.status = 'Failed'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*failed*'
  }
  It 'rejects an unknown completion state' {
    $script:receipt.status = 'Running'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*unknown status*'
  }
}

Describe 'Candidate report readback' {
  BeforeEach {
    $request = [guid]::NewGuid()
    $content = [Text.Encoding]::UTF8.GetBytes('<p>complete report</p>')
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($content)).ToLowerInvariant()
    $calls = [Collections.Generic.List[string]]::new()
    $receipt = [pscustomobject]@{
      schemaVersion = 1; validationId = $request.ToString('D'); invocationId = [guid]::NewGuid().ToString('D')
      status = 'Succeeded'; assessmentMode = 'Maester300Candidate'
      report = [pscustomobject]@{
        sha256 = $hash; storageAccountName = 'fixturestorage'; archiveBlob = "maester-report-2026-12-23-145920-$($request.ToString('N')).html.gz"
        webAppName = 'fixture-web'
        core = [pscustomobject]@{ 'MT.1068' = 'Failed'; 'MT.1069' = 'Passed' }
        workloads = [pscustomobject]@{ Teams = 1 }
      }
    }
    $argsForReadback = @{
      Receipt = $receipt; ValidationId = $request; StorageAccountName = 'fixturestorage'; ExpectedWebAppName = 'fixture-web'; ExpectedWorkloads = @('Teams')
    }
  }

  It 'reads the exact unique archive, latest and configured Web App and verifies their bytes' {
    $archive = [IO.MemoryStream]::new()
    $gzip = [IO.Compression.GzipStream]::new($archive, [IO.Compression.CompressionMode]::Compress, $true)
    try { $gzip.Write($content) } finally { $gzip.Dispose() }
    $archiveBytes = $archive.ToArray()
    $archive.Dispose()
    Assert-MaesterCandidateReportReadback @argsForReadback -ReadBytes {
      param($destination, $uri)
      $calls.Add($uri)
      if ($destination -ceq 'archive') { return ,$archiveBytes }
      return ,$content
    } | Should -BeExactly $hash
    $calls.ToArray() | Should -Be @(
      "https://fixturestorage.blob.core.windows.net/archive/$($receipt.report.archiveBlob)"
      'https://fixturestorage.blob.core.windows.net/latest/latest.html'
      'https://fixture-web.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html'
    )
  }

  It 'fails on changed bytes or a missing object at <Destination>' -ForEach @(
    @{ Destination = 'archive'; Missing = $false }
    @{ Destination = 'latest'; Missing = $false }
    @{ Destination = 'webApp'; Missing = $false }
    @{ Destination = 'latest'; Missing = $true }
  ) {
    {
      Assert-MaesterCandidateReportReadback @argsForReadback -ReadBytes {
        param($name, $uri)
        if ($name -ceq $Destination) {
          if ($Missing) { throw 'synthetic readback 404' }
          return ,[Text.Encoding]::UTF8.GetBytes('different report')
        }
        return ,$content
      }
    } | Should -Throw $(if ($Missing) { '*synthetic readback 404*' } else { "*reportReadbackMismatch:$Destination*" })
  }

  It 'rejects incomplete or conflicting coverage before any reads' -ForEach @(
    @{ Change = 'missing core' }
    @{ Change = 'skipped core' }
    @{ Change = 'foreign core' }
    @{ Change = 'missing workload' }
    @{ Change = 'zero workload' }
    @{ Change = 'foreign workload' }
  ) {
    switch ($Change) {
      'missing core' { $receipt.report.core = $null }
      'skipped core' { $receipt.report.core.'MT.1068' = 'Skipped' }
      'foreign core' { $receipt.report.core = [pscustomobject]@{ 'MT.1068' = 'Passed'; 'MT.9999' = 'Passed' } }
      'missing workload' { $receipt.report.workloads = [pscustomobject]@{} }
      'zero workload' { $receipt.report.workloads.Teams = 0 }
      'foreign workload' { $receipt.report.workloads = [pscustomobject]@{ Azure = 1 } }
    }
    { Assert-MaesterCandidateReportReadback @argsForReadback -ReadBytes { throw 'unexpected transport' } } |
      Should -Throw '*candidateCoverageInvalid*'
  }

  It 'rejects malformed or conflicting <Field> before any reads' -ForEach @(
    @{ Field = 'sha256'; Value = $null }
    @{ Field = 'archiveBlob'; Value = '../latest.html' }
    @{ Field = 'storageAccountName'; Value = 'foreignstorage' }
    @{ Field = 'archiveBlob'; Value = 'maester-report-2026-12-23-145920-1234567890abcdef1234567890abcdef.html.gz' }
    @{ Field = 'webAppName'; Value = 'foreign-web' }
    @{ Field = 'webAppName'; Value = @('fixture-web') }
  ) {
    $receipt.report.$Field = $Value
    { Assert-MaesterCandidateReportReadback @argsForReadback -ReadBytes { throw 'unexpected transport' } } |
      Should -Throw '*candidateReceiptInvalid*'
  }
}

Describe 'Candidate wire receipt and manual readback opt-in' {
  It 'rejects duplicate or ambiguous raw receipt objects' -ForEach @(
    '[{"status":"Succeeded"}]'
    '{"report":{"sha256":"first","SHA256":"second"}}'
    '{"report":{"sha256":"first","sha\u0032\u0035\u0036":"second"}}'
  ) {
    { ConvertFrom-MaesterCandidateReceipt -Json $_ } | Should -Throw '*candidateReceiptInvalid*'
  }
}

Describe 'Actual validation command candidate file readback' {
  It 'uses one dispatch and never accepts <Case> as verified' -ForEach @(
    @{ Case = 'invalid digest'; Verify = $true; Missing = $false; Mismatch = $true }
    @{ Case = 'a missing destination'; Verify = $true; Missing = $true; Mismatch = $false }
    @{ Case = 'a candidate receipt without the explicit reader'; Verify = $false; Missing = $false; Mismatch = $false }
    @{ Case = 'a good result as failed'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Case = 'a foreign Web App ARM binding'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Case = 'a foreign storage ARM binding'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Case = 'missing receipt coverage'; Verify = $true; Missing = $false; Mismatch = $false }
  ) {
    $fixture = @{
      Subscription = '11111111-1111-4111-8111-111111111111'
      Tenant = '22222222-2222-4222-8222-222222222222'
      Bytes = [Text.Encoding]::UTF8.GetBytes('<p>offline report</p>')
      RequestId = $null
      WebReads = 0
      Posts = 0
      Missing = $Missing
      Mismatch = $Mismatch; Case = $Case
    }
    $fixture.Sha = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($fixture.Bytes)).ToLowerInvariant()
    $global:CandidateValidationFixture = $fixture
    $originalAz = (Get-Command az -CommandType Function -ErrorAction SilentlyContinue).ScriptBlock
    function global:az {
      $f = $global:CandidateValidationFixture
      $global:LASTEXITCODE = 0
      if ($args[0] -ceq 'rest') {
        return @{ id = "/subscriptions/$($f.Subscription)"; subscriptionId = $f.Subscription; tenantId = $f.Tenant; displayName = 'Fixture'; state = 'Enabled' } | ConvertTo-Json
      }
      if ($args -contains 'https://management.azure.com/') { return 'fixture-arm' }
      if ($args -contains 'https://storage.azure.com/') { return 'fixture-blob' }
      throw 'Unexpected Azure CLI command.'
    }
    function New-FixtureReceipt {
      $f = $global:CandidateValidationFixture
      $constructed = [pscustomobject]@{
        schemaVersion = 1; validationId = $f.RequestId.ToString('D'); invocationId = [guid]::NewGuid().ToString('D')
        status = 'Succeeded'; assessmentMode = 'Maester300Candidate'
        report = [pscustomobject]@{ sha256 = $f.Sha; storageAccountName = 'fixturestorage'
          archiveBlob = "maester-report-2026-12-23-145920-$($f.RequestId.ToString('N')).html.gz"; webAppName = 'fixture-web'
          core = [pscustomobject]@{ 'MT.1068' = 'Passed'; 'MT.1069' = 'Passed' }
          workloads = [pscustomobject]@{ Teams = 1 } }

      }
      if ($f.Case -ceq 'missing receipt coverage') { $constructed.report.PSObject.Properties.Remove('core') }
      return $constructed
    }
    Mock Invoke-RestMethod {
      $f = $global:CandidateValidationFixture
      switch -Wildcard (([uri]$Uri).AbsolutePath) {
        '*/host/default/listkeys' { return @{ masterKey = 'fixture-key' } }
        '*/Microsoft.Web/sites/fixture-web' {
          $id = if ($f.Case -ceq 'a foreign Web App ARM binding') { ([uri]$Uri).AbsolutePath.Replace('fixture-rg','foreign-rg') }
                else { ([uri]$Uri).AbsolutePath }
          return [pscustomobject]@{ name = 'fixture-web'; kind = 'app'; id = $id }
        }
        '*/Microsoft.Web/sites/fixture-func' { return [pscustomobject]@{ name = 'fixture-func'; kind = 'functionapp'; id = ([uri]$Uri).AbsolutePath } }
        '*/Microsoft.Storage/storageAccounts/*' {
          $id = if ($f.Case -ceq 'a foreign storage ARM binding') { ([uri]$Uri).AbsolutePath.Replace('fixture-rg','foreign-rg') }
                else { ([uri]$Uri).AbsolutePath }
          return [pscustomobject]@{ name = 'fixturestorage'; id = $id }
        }
        '/subscriptions/*' { return [pscustomobject]@{ subscriptionId = $f.Subscription; tenantId = $f.Tenant; state = 'Enabled' } }
        '/validation/*' { return New-FixtureReceipt }
        default { throw 'Unexpected REST fixture call.' }
      }
    }
    Mock Invoke-WebRequest {
      $f = $global:CandidateValidationFixture
      if ($Method -eq 'HEAD') {
        $missingReceipt = [Exception]::new('Unused receipt')
        $missingReceipt | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{ StatusCode = 404 })
        throw $missingReceipt
      }
      if ($Method -eq 'POST') {
        $f.Posts++
        $f.RequestId = [guid](ConvertFrom-Json $Body).input
        if ($MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0) { throw 'Dispatch retry options changed.' }
        return [pscustomobject]@{ StatusCode = 202 }
      }
      if (([uri]$Uri).AbsolutePath -like '/validation/*') {
        return [pscustomobject]@{ StatusCode = 200; Content = (New-FixtureReceipt | ConvertTo-Json -Depth 6) }
      }
      if (-not $OutFile -or $MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0) { throw 'Unsafe readback options.' }
      $f.WebReads++
      $isWeb = ([uri]$Uri).Host -ceq 'fixture-web.scm.azurewebsites.net'
      if ($Headers.Authorization -cne $(if ($isWeb) { 'Bearer fixture-arm' } else { 'Bearer fixture-blob' })) {
        throw 'Mismatched destination credential.'
      }
      if ($isWeb -and $f.Missing) { return [pscustomobject]@{ StatusCode = 404 } }
      if ($isWeb -and $f.Mismatch) { [IO.File]::WriteAllText($OutFile, '<p>wrong report</p>') }
      else { [IO.File]::WriteAllBytes($OutFile, $f.Bytes) }
      return [pscustomobject]@{ StatusCode = 200 }
    }
    $entry = Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Invoke-FunctionValidation.ps1'
    $parameters = @{
      SubscriptionId = $fixture.Subscription; TenantId = $fixture.Tenant; ResourceGroupName = 'fixture-rg'
      StorageAccountName = 'fixturestorage'; FunctionAppName = 'fixture-func'; SingleAttempt = $true; PassThru = $true
    }
    if ($Verify) { $parameters.VerifyMaester300Report = $true; $parameters.CandidateWebAppName = 'fixture-web'; $parameters.CandidateWorkloads = @('Teams') }
    try {
      if ($Case -clike 'a foreign * ARM binding') {
        { & $entry @parameters } | Should -Throw '*invalidReadbackTarget*'
        $fixture.Posts | Should -Be 0
        $fixture.WebReads | Should -Be 0
        return
      }
      if ($Case -ceq 'missing receipt coverage') {
        { & $entry @parameters } | Should -Throw '*candidateCoverageInvalid*'
        $fixture.Posts | Should -Be 1
        $fixture.WebReads | Should -Be 0
        return
      }
      if (-not $Verify) { { & $entry @parameters } | Should -Throw '*require explicit digest readback*' }
      elseif ($Missing -or $Mismatch) { { & $entry @parameters } | Should -Throw '*Candidate report readback failed*' }
      else { (& $entry @parameters).ReportSha256 | Should -BeExactly $fixture.Sha }
      $fixture.Posts | Should -Be 1
      $fixture.WebReads | Should -Be $(if ($Verify) { 3 } else { 0 })
    } finally {
      if ($originalAz) { Set-Item function:global:az $originalAz }
      else { Remove-Item function:global:az -ErrorAction SilentlyContinue }
      Remove-Variable CandidateValidationFixture -Scope Global
    }
  }
}
