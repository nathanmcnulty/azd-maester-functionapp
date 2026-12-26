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
    @{ Preflight = $false; Case = 'invalid digest'; Verify = $true; Missing = $false; Mismatch = $true }
    @{ Preflight = $false; Case = 'a missing destination'; Verify = $true; Missing = $true; Mismatch = $false }
    @{ Preflight = $false; Case = 'a candidate receipt without the explicit reader'; Verify = $false; Missing = $false; Mismatch = $false }
    @{ Preflight = $false; Case = 'a good result as failed'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Preflight = $false; Case = 'a foreign Web App ARM binding'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Preflight = $false; Case = 'a foreign storage ARM binding'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Preflight = $false; Case = 'stale Blob dates after receipt polling'; Verify = $true; Missing = $false; Mismatch = $false }
    @{ Preflight = $false; Case = 'storage only'; Verify = $true; Missing = $false; Mismatch = $false }
    foreach ($bad in 'missing group input','empty group input','array group input','unexpected group input','orphan group',
        'foreign function','wrong storage','array storage','wrong web','wrong group','partial web','foreign settings',
        'duplicate setting','unreadable settings','unrequested viewer','public blobs','HTTP site','auth target','disabled',
        'auth file','AAD disabled','missing auth flag','array flag','other redirect','application bypass',
        'mis-cased storage','partial settings response','string flag','no HTTPS','anonymous','route bypass','foreign issuer','extra audience','other provider',
        'custom provider','identities','extra groups','group scalar','wrong allowed group',
        'late function','late web','late storage','late auth','late settings') {
      @{ Case = $bad; Verify = $true; Missing = $false; Mismatch = $false; Preflight = $true }
    }
    @{ Preflight = $false; Case = 'missing receipt coverage'; Verify = $true; Missing = $false; Mismatch = $false }
  ) {
    $fixture = @{
      Subscription = '11111111-1111-4111-8111-111111111111'
      Tenant = '22222222-2222-4222-8222-222222222222'
      Bytes = [Text.Encoding]::UTF8.GetBytes('<p>offline report</p>')
      RequestId = $null
      WebReads = 0; KeysRead = 0; SettingsReads = 0; AuthReads = 0
      Posts = 0
      BlobReads = @()
      Verify = $Verify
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
      if ($f.Case -ceq 'storage only') { $constructed.report.webAppName = $null }
      if ($f.Case -ceq 'missing receipt coverage') { $constructed.report.PSObject.Properties.Remove('core') }
      return $constructed
    }
    function New-HostedResponse($Uri, $Method) {
      $f = $global:CandidateValidationFixture
      $id = ([uri]$Uri).AbsolutePath
      $site = "/subscriptions/$($f.Subscription)/resourceGroups/fixture-rg/providers/Microsoft.Web/sites"
      $storage = "/subscriptions/$($f.Subscription)/resourceGroups/fixture-rg/providers/Microsoft.Storage/storageAccounts"
      $item = @{ id = $id }
      $case = $f.Case
      $late = $f.KeysRead -gt 0
      if ($id -ceq "$site/fixture-func/config/appsettings/list") {
        if ($Method -ne 'POST') { throw 'Expected settings list.' }
        $f.SettingsReads++
        $item.id = "$site/fixture-func/config/appsettings"
        $item.properties = @{
          STORAGE_ACCOUNT_NAME = 'fixturestorage'; WEB_APP_NAME = 'fixture-web'; WEB_APP_RESOURCE_GROUP_NAME = 'fixture-rg'
          Unrelated = 'private fixture payload'
        }
        $settings = $item.properties
        switch ($case) {
          'storage only' { $settings.WEB_APP_NAME = ''; $settings.WEB_APP_RESOURCE_GROUP_NAME = '' }
          'mis-cased storage' { $settings.Remove('STORAGE_ACCOUNT_NAME'); $settings.storage_account_name = 'fixturestorage' }
          'wrong storage' { $settings.STORAGE_ACCOUNT_NAME = 'foreign' }
          'array storage' { $settings.STORAGE_ACCOUNT_NAME = @('fixturestorage') }
          'wrong web' { $settings.WEB_APP_NAME = 'other' }
          'wrong group' { $settings.WEB_APP_RESOURCE_GROUP_NAME = 'other' }
          'partial web' { $settings.Remove('WEB_APP_NAME') }
          'foreign settings' { $item.id += '/other' }
          'late settings' { if ($late) { $settings.STORAGE_ACCOUNT_NAME = 'changed' } }
          'unreadable settings' { throw 'private fixture payload' }
        }
      } elseif ($Method -ne 'GET') { throw 'Unexpected ARM method.' }
      elseif ($id -ceq "$site/fixture-func") {
        $item.name = 'fixture-func'; $item.kind = 'functionapp,linux'
        if ($case -ceq 'foreign function' -or ($late -and $case -ceq 'late function')) { $item.id += '/other' }
      } elseif ($id -ceq "$storage/fixturestorage") {
        $item.name = 'fixturestorage'
        $item.properties = @{ allowBlobPublicAccess = $false; supportsHttpsTrafficOnly = $true }
        if ($case -ceq 'a foreign storage ARM binding') { $item.id += '/other' }
        if ($case -ceq 'public blobs') { $item.properties.allowBlobPublicAccess = $true }
        if ($case -ceq 'late storage' -and $late) { $item.properties.supportsHttpsTrafficOnly = $false }
      } elseif ($id -ceq "$site/fixture-web") {
        $item.name = 'fixture-web'; $item.kind = 'app,linux'
        $item.properties = @{ httpsOnly = $true; defaultHostName = 'fixture-web.azurewebsites.net' }
        if ($case -ceq 'a foreign Web App ARM binding' -or ($late -and $case -ceq 'late web')) { $item.id += '/other' }
        if ($case -ceq 'HTTP site') { $item.properties.httpsOnly = $false }
      } elseif ($id -ceq "$site/fixture-web/config/authsettingsV2") {
        $f.AuthReads++
        $principals = @{ groups = @('33333333-3333-4333-8333-333333333333') }
        $aad = @{
          enabled = $true
          registration = @{ clientId = '44444444-4444-4444-8444-444444444444'; openIdIssuer = "https://login.microsoftonline.com/$($f.Tenant)/v2.0" }
          validation = @{ defaultAuthorizationPolicy = @{ allowedPrincipals = $principals }
            allowedAudiences = @('https://fixture-web.azurewebsites.net') }
        }
        $auth = @{
          platform = @{ enabled = $true }; httpSettings = @{ requireHttps = $true }
          globalValidation = @{ requireAuthentication = $true; unauthenticatedClientAction = 'RedirectToLoginPage' }
          identityProviders = @{ azureActiveDirectory = $aad }
        }
        switch ($case) {
          'auth target' { $item.id += '/foreign' }
          'disabled' { $auth.platform.enabled = $false }
          'auth file' { $auth.platform.configFilePath = 'other.json' }
          'AAD disabled' { $aad.enabled = $false }
          'missing auth flag' { $auth.globalValidation.Remove('requireAuthentication') }
          'array flag' { $auth.platform.enabled = @($true) }
          'other redirect' { $auth.globalValidation.redirectToProvider = 'other' }
          'application bypass' { $aad.validation.defaultAuthorizationPolicy.allowedApplications = @('other') }
          'string flag' { $auth.platform.enabled = 'true' }
          'no HTTPS' { $auth.httpSettings.requireHttps = $false }
          'anonymous' { $auth.globalValidation.unauthenticatedClientAction = 'AllowAnonymous' }
          'route bypass' { $auth.globalValidation.excludedPaths = @('/index.html') }
          'foreign issuer' { $aad.registration.openIdIssuer = 'other' }
          'extra audience' { $aad.validation.allowedAudiences += 'other' }
          'other provider' { $auth.identityProviders.google = @{ enabled = $true } }
          'custom provider' { $auth.identityProviders.customOpenIdConnectProviders = @{ alternate = @{} } }
          'identities' { $principals.identities = @('other') }
          'extra groups' { $principals.groups += 'other' }
          'group scalar' { $principals.groups = $principals.groups[0] }
          'wrong allowed group' { $principals.groups = @($f.Subscription) }
          'late auth' { if ($late) { $auth.globalValidation.requireAuthentication = $false } }
        }
        $item.properties = $auth
      } else { throw 'Unexpected ARM target.' }
      $content = $item | ConvertTo-Json -Compress -Depth 15
      if ($case -ceq 'duplicate setting' -and $id.EndsWith('/list')) {
        $content = $content.Replace('"STORAGE_ACCOUNT_NAME":','"STORAGE_ACCOUNT_NAME":"different","STORAGE_ACCOUNT_NAME":')
      }
      $status = if ($case -ceq 'partial settings response' -and $id.EndsWith('/list')) { 206 } else { 200 }
      [pscustomobject]@{ StatusCode = $status; Content = $content }
    }
    if ($Case -ceq 'stale Blob dates after receipt polling') {
      # Advance only after each Blob request, independently of deadline checks.
      Mock Get-Date { [datetime]::Now }
      Mock Get-Date {
        [datetime]::new(2026,12,31,23,59,30,[DateTimeKind]::Utc).AddSeconds(15 * $global:CandidateValidationFixture.BlobReads.Count)
      } -ParameterFilter { $AsUTC }
      Mock Start-Sleep {}
    }
    Mock Invoke-RestMethod {
      if ($Headers.ContainsKey('x-ms-date')) { throw 'Unexpected date on ARM or ordinary receipt request.' }
      $f = $global:CandidateValidationFixture
      switch -Wildcard (([uri]$Uri).AbsolutePath) {
        '*/host/default/listkeys' { $f.KeysRead++; return @{ masterKey = 'fixture-key' } }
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
      if ($f.Verify -and ([uri]$Uri).Host -ceq 'fixturestorage.blob.core.windows.net') {
        if ($Headers.Authorization -cne 'Bearer fixture-blob' -or $Headers['x-ms-version'] -cne '2021-12-02') {
          throw 'Unexpected Blob credentials or version.'
        }
        if ($Method -eq 'GET' -and ($MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0)) {
          throw 'Unexpected Blob GET redirect or retry options.'
        }
        $container = ([uri]$Uri).Segments[1].TrimEnd('/')
        $f.BlobReads += "$($Method.ToString().ToUpperInvariant()) $container $($Headers['x-ms-date'])"
      } elseif ($Headers.ContainsKey('x-ms-date')) { throw 'Unexpected date outside candidate Blob requests.' }
      if (([uri]$Uri).Host -ceq 'management.azure.com') {
        if ($MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0 -or $Headers.Authorization -cne 'Bearer fixture-arm') {
          throw 'Unexpected ARM transport.'
        }
        return New-HostedResponse $Uri $Method
      }
      if ($Method -eq 'HEAD' -or ($f.Case -ceq 'stale Blob dates after receipt polling' -and $Method -eq 'GET' -and
          ([uri]$Uri).AbsolutePath -like '/validation/*' -and $f.BlobReads.Count -le 3)) {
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
      if (-not $OutFile -or $MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0 -or
          $ConnectionTimeoutSeconds -ne 60 -or $OperationTimeoutSeconds -ne 60) { throw 'Unsafe readback options.' }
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
    if ($Verify) {
      $parameters.VerifyMaester300Report = $true
      $parameters.CandidateWorkloads = @('Teams')
      if ($Case -notin 'storage only','unrequested viewer','orphan group') {
        $parameters.CandidateWebAppName = 'fixture-web'
        $parameters.ExpectedSecurityGroupId = '33333333-3333-4333-8333-333333333333'
      }
      switch ($Case) {
        'missing group input' { $parameters.Remove('ExpectedSecurityGroupId') }
        'empty group input' { $parameters.ExpectedSecurityGroupId = [guid]::Empty.ToString() }
        'array group input' { $parameters.ExpectedSecurityGroupId = @($parameters.ExpectedSecurityGroupId) }
        'unexpected group input' { $parameters.ExpectedSecurityGroupId = $fixture.Tenant }
        'orphan group' { $parameters.ExpectedSecurityGroupId = $fixture.Tenant }
      }
    }
    try {
      if ($Preflight) {
        $caught = try { $null = & $entry @parameters; 'unexpected success' } catch { $_.Exception.Message }
        $expectedFailure = switch -Regex ($Case) {
          '^(missing|empty|array) group input$' { 'expectedViewerGroup' }
          '^orphan group$' { 'unexpectedViewerGroup' }
          '^(foreign function|public blobs|late (web|function|storage))$' { 'invalidReadbackTarget' }
          '^(wrong (storage|web|group)|mis-cased storage|partial settings response|array storage|partial web|foreign settings|duplicate setting|unreadable settings|unrequested viewer|late settings)$' { 'candidateDestinations' }
          default { 'candidateViewerPrivacy' }
        }
        $caught | Should -BeExactly "assessment.$expectedFailure"
        $caught | Should -Not -Match 'private fixture payload'
        $fixture.Posts | Should -Be 0
        $fixture.WebReads | Should -Be 0
        $fixture.KeysRead | Should -Be $(if ($Case -like 'late *') { 1 } else { 0 })
        return
      }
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
      if ($Case -ceq 'stale Blob dates after receipt polling') {
        $fixture.BlobReads | Should -BeExactly @(
          'HEAD validation Thu, 31 Dec 2026 23:59:30 GMT'
          'GET validation Thu, 31 Dec 2026 23:59:45 GMT'
          'GET validation Fri, 01 Jan 2027 00:00:00 GMT'
          'GET validation Fri, 01 Jan 2027 00:00:15 GMT'
          'GET archive Fri, 01 Jan 2027 00:00:30 GMT'
          'GET latest Fri, 01 Jan 2027 00:00:45 GMT'
        )
        Should -Invoke Get-Date -Exactly -Times 6 -ParameterFilter { $AsUTC }
        Should -Invoke Start-Sleep -Exactly -Times 2 -ParameterFilter { $Seconds -eq 15 }
      }
      $fixture.SettingsReads | Should -Be $(if ($Verify) { 2 } else { 0 })
      $fixture.AuthReads | Should -Be $(if ($Verify -and $Case -ne 'storage only') { 2 } else { 0 })
      $fixture.WebReads | Should -Be $(if ($Case -eq 'storage only') { 2 } elseif ($Verify) { 3 } else { 0 })
    } finally {
      if ($originalAz) { Set-Item function:global:az $originalAz }
      else { Remove-Item function:global:az -ErrorAction SilentlyContinue }
      Remove-Variable CandidateValidationFixture -Scope Global
    }
  }
}
