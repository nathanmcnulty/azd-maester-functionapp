$global:tick = 0
$global:requestId = $null
$global:triggerCalled = $false
$global:runId = [guid]::NewGuid().ToString('D')
$global:reportHtml = '<html><body>maester-3.0.0-verified-report</body></html>'
$global:reportBytes = [Text.Encoding]::UTF8.GetBytes($global:reportHtml)
$global:reportSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($global:reportBytes)).ToLowerInvariant()
$global:baselineZipBytes = [Text.Encoding]::UTF8.GetBytes('retained-baseline-2.2.0-zip-bytes')
$global:baselineZipSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($global:baselineZipBytes)).ToLowerInvariant()
$global:archiveBlob = "maester-report-2026-12-06-230000-$($global:runId).html.gz"
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Microsoft.PowerShell.Core\Import-Module (Join-Path $root 'scripts/FunctionValidation.Core.psm1') -Force
function Import-Module { param($Name, [switch]$Force) }
function Get-Date {
  $global:tick++
  return ([datetime]'2026-10-03T00:00:00Z').AddSeconds(10 * $global:tick)
}
function Start-Sleep { param($Seconds) }
function Get-AzCliSubscriptionContext { return @{ tenantId = '22222222-2222-4222-8222-222222222222' } }
function az {
  $global:LASTEXITCODE = 0
  return 'synthetic-token'
}
function Assert-BlobHeaders {
  param($Headers, [string]$Context)
  if ($null -eq $Headers -or
      $Headers['Authorization'] -cne 'Bearer synthetic-token' -or
      $Headers['x-ms-version'] -cne '2021-12-02' -or
      [string]$Headers['x-ms-date'] -cnotmatch '^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\z') {
    throw "Blob request ($Context) is missing required Authorization, x-ms-version, or RFC1123 GMT x-ms-date header."
  }
}
function Compress-BytesGzip {
  param([byte[]]$Bytes)
  $ms = [IO.MemoryStream]::new()
  $gz = [IO.Compression.GzipStream]::new($ms, [IO.Compression.CompressionMode]::Compress)
  try {
    $gz.Write($Bytes, 0, $Bytes.Length)
  }
  finally { $gz.Dispose() }
  $result = $ms.ToArray()
  $ms.Dispose()
  return ,$result
}
function Throw-Http404 {
  $errorValue = [Exception]::new('simulated 404')
  $errorValue | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = 404 })
  throw $errorValue
}
function Invoke-RawHttpGet {
  param([string]$Uri, [hashtable]$Headers)
  if ($Uri -eq 'https://func-test.scm.azurewebsites.net/api/vfs/data/SitePackages/baseline-220.zip') {
    $zipBytes = if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-wrong-zip-sha') { [Text.Encoding]::UTF8.GetBytes('different-zip-bytes') } else { $global:baselineZipBytes }
    return [pscustomobject]@{ StatusCode = 200; Bytes = $zipBytes; ContentEncoding = ''; ContentType = 'application/zip' }
  }
  if ($Uri -eq "https://sttest.blob.core.windows.net/archive/$($global:archiveBlob)") {
    Assert-BlobHeaders -Headers $Headers -Context "GET raw archive"
    [byte[]]$bytes = if ($env:VALIDATION_TEST_MODE -eq 'archive-mismatch') { [Text.Encoding]::UTF8.GetBytes('<html>stale-archive</html>') } else { $global:reportBytes }
    if ($env:VALIDATION_TEST_MODE -eq 'uncompressed-archive') {
      return [pscustomobject]@{ StatusCode = 200; Bytes = $bytes; ContentEncoding = 'gzip'; ContentType = 'application/gzip' }
    }
    $gzOnce = Compress-BytesGzip -Bytes $bytes
    if ($env:VALIDATION_TEST_MODE -eq 'double-gzip-archive') {
      $gzTwice = Compress-BytesGzip -Bytes $gzOnce
      return [pscustomobject]@{ StatusCode = 200; Bytes = $gzTwice; ContentEncoding = 'gzip'; ContentType = 'application/gzip' }
    }
    return [pscustomobject]@{ StatusCode = 200; Bytes = $gzOnce; ContentEncoding = 'gzip'; ContentType = 'application/gzip' }
  }
  throw "Unexpected raw HTTP GET: $Uri"
}
function Invoke-WebRequest {
  param($Uri, $Method, $Headers, $Body, [switch]$UseBasicParsing, $ErrorAction)
  if ($Method -eq 'HEAD' -and $Uri -eq 'https://sttest.blob.core.windows.net/latest/latest.html') {
    Assert-BlobHeaders -Headers $Headers -Context "HEAD latest"
    return [pscustomobject]@{ StatusCode = 200; Headers = @{ ETag = '"etag-old"' } }
  }
  if ($Method -eq 'HEAD') {
    Assert-BlobHeaders -Headers $Headers -Context "HEAD $Uri"
    if ($env:VALIDATION_TEST_MODE -eq 'collision') { return [pscustomobject]@{ StatusCode = 200 } }
    Throw-Http404
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://func-test.scm.azurewebsites.net/api/vfs/site/wwwroot/MaesterTimerTrigger/Maester300Assessment.ps1') {
    if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-still-300-adapter') {
      return [pscustomobject]@{ StatusCode = 200; Content = 'still-v3' }
    }
    Throw-Http404
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://func-test.scm.azurewebsites.net/api/vfs/site/wwwroot/Modules/Maester/2.2.0/Maester.psd1') {
    return [pscustomobject]@{ StatusCode = 200; Content = '@{ ModuleVersion = "2.2.0" }' }
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://func-test.scm.azurewebsites.net/api/vfs/data/SitePackages/packagename.txt') {
    return [pscustomobject]@{ StatusCode = 200; Content = 'baseline-220.zip' }
  }
  if ($Method -eq 'POST' -and $Uri -like '*/admin/functions/MaesterValidationTrigger') {
    $global:triggerCalled = $true
    $global:requestId = ($Body | ConvertFrom-Json).input
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($global:requestId, [ref]$parsed)) { throw 'No GUID trigger input.' }
    return [pscustomobject]@{ StatusCode = 202 }
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://sttest.blob.core.windows.net/latest/latest.html') {
    Assert-BlobHeaders -Headers $Headers -Context "GET latest"
    [byte[]]$bytes = if ($env:VALIDATION_TEST_MODE -eq 'latest-mismatch') { [Text.Encoding]::UTF8.GetBytes('<html>stale-latest</html>') } else { $global:reportBytes }
    $etag = if ($env:VALIDATION_TEST_MODE -in 'legacy-220-stale-latest', 'legacy-220-unchanged-etag-fresh-time') { '"etag-old"' } else { '"etag-new"' }
    $lastMod = if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-stale-latest') { 'Mon, 01 Jan 2024 00:00:00 GMT' } else { [datetimeoffset]::UtcNow.ToString('R') }
    return [pscustomobject]@{ StatusCode = 200; Content = $bytes; Headers = @{ ETag = $etag; 'Last-Modified' = $lastMod } }
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://web-test.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html') {
    if ($Headers['Authorization'] -cne 'Bearer synthetic-token') { throw 'Web App readback missing ARM bearer token.' }
    [byte[]]$bytes = if ($env:VALIDATION_TEST_MODE -eq 'webapp-mismatch') { [Text.Encoding]::UTF8.GetBytes('<html>stale-webapp</html>') } else { $global:reportBytes }
    return [pscustomobject]@{ StatusCode = 200; Content = $bytes }
  }
  throw "Unexpected web request: $Method $Uri"
}
function Invoke-RestMethod {
  param($Uri, $Method, $Headers, $Body, $ContentType, $ErrorAction)
  if ($Uri -match '/listkeys\?api-version=') {
    return [pscustomobject]@{ masterKey = 'synthetic-master-key' }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/func-test\?api-version=') {
    return [pscustomobject]@{ name = 'func-test'; kind = 'functionapp,linux' }
  }
  if ($Uri -match '/providers/Microsoft.Storage/storageAccounts/sttest\?api-version=') {
    return [pscustomobject]@{ name = 'sttest' }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/func-test/config/appsettings/list\?api-version=') {
    $hostGroup = if ($env:VALIDATION_TEST_MODE -eq 'webapp-missing-host-group') { '' } else { '44444444-4444-4444-8444-444444444444' }
    return [pscustomobject]@{ properties = [pscustomobject]@{ SECURITY_GROUP_OBJECT_ID = $hostGroup } }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/web-test/config/authsettingsV2\?api-version=') {
    $isPrivate = ($env:VALIDATION_TEST_MODE -ne 'webapp-unauthenticated')
    $excluded = if ($env:VALIDATION_TEST_MODE -eq 'webapp-excluded-path') { @('/index.html') } else { @() }
    $groups = if (-not $isPrivate) { @() } elseif ($env:VALIDATION_TEST_MODE -eq 'webapp-wrong-group') { @('99999999-9999-4999-8999-999999999999') } else { @('44444444-4444-4444-8444-444444444444') }
    return [pscustomobject]@{
      properties = [pscustomobject]@{
        platform          = [pscustomobject]@{ enabled = $isPrivate }
        globalValidation  = [pscustomobject]@{
          requireAuthentication       = $isPrivate
          unauthenticatedClientAction = if ($isPrivate) { 'RedirectToLoginPage' } else { 'AllowAnonymous' }
          excludedPaths               = $excluded
        }
        httpSettings      = [pscustomobject]@{ requireHttps = $true }
        identityProviders = [pscustomobject]@{
          azureActiveDirectory = [pscustomobject]@{
            enabled    = $isPrivate
            validation = [pscustomobject]@{
              defaultAuthorizationPolicy = [pscustomobject]@{
                allowedPrincipals = [pscustomobject]@{
                  groups = $groups
                }
              }
            }
          }
        }
      }
    }
  }
  if ($Uri -like 'https://sttest.blob.core.windows.net/validation/*.json') {
    Assert-BlobHeaders -Headers $Headers -Context "GET receipt"
    if ($env:VALIDATION_TEST_MODE -eq 'missing') { Throw-Http404 }
    $receiptId = if ($env:VALIDATION_TEST_MODE -eq 'stale') { [guid]::NewGuid().ToString('D') } else { $global:requestId }
    $state = if ($env:VALIDATION_TEST_MODE -eq 'failed') { 'Failed' } else { 'Succeeded' }
    if ($env:VALIDATION_TEST_MODE -in 'legacy-220', 'legacy-220-stale-latest', 'legacy-220-unchanged-etag-fresh-time') {
      return [pscustomobject]@{
        schemaVersion = 1
        validationId  = $receiptId
        invocationId  = [guid]::NewGuid().ToString('D')
        status        = $state
      }
    }
    $webAppState = if ($env:VALIDATION_TEST_WEBAPP) { 'Published' } else { 'Disabled' }
    $assessmentObj = [ordered]@{
      runId        = $global:runId
      reportSha256 = $global:reportSha256
      jsonSha256   = 'b' * 64
      counts       = [pscustomobject]@{
        PassedCount = 2; FailedCount = 0; InvestigateCount = 0
        SkippedCount = 0; NotRunCount = 0; ErrorCount = 0; TotalCount = 2
      }
      coreCases    = [pscustomobject]@{ 'MT.1068' = 'Passed'; 'MT.1069' = 'Passed' }
    }
    if ($env:VALIDATION_TEST_MODE -ne 'missing-workloads') {
      $workloadMap = [ordered]@{}
      if ($env:VALIDATION_TEST_MODE -eq 'expected-workload-present') {
        $workloadMap['ExchangeOnline'] = [pscustomobject]@{ ExecutedCount = 1; SampleControls = @('CIS.M365.1.3.6') }
      }
      $assessmentObj['workloads'] = [pscustomobject]$workloadMap
    }
    return [pscustomobject]@{
      schemaVersion = 1
      validationId  = $receiptId
      invocationId  = [guid]::NewGuid().ToString('D')
      status        = $state
      runtime       = [pscustomobject]@{ powerShell = '7.4.17'; dotnet = '8.0.28'; maester = '3.0.0' }
      assessment    = [pscustomobject]$assessmentObj
      publication   = [pscustomobject]@{
        archive     = 'Published'
        archiveBlob = $global:archiveBlob
        latest      = 'Published'
        webApp      = $webAppState
        mail        = 'Disabled'
      }
    }
  }
  throw "Unexpected REST request: $Method $Uri"
}
$PSStyle.OutputRendering = 'PlainText'
try {
  $invokeParams = @{
    SubscriptionId     = '11111111-1111-4111-8111-111111111111'
    ResourceGroupName  = 'rg-test'
    FunctionAppName    = 'func-test'
    StorageAccountName = 'sttest'
    TimeoutMinutes     = 1
    PassThru           = $true
  }
  if ($env:VALIDATION_TEST_WEBAPP) {
    $invokeParams['WebAppName'] = $env:VALIDATION_TEST_WEBAPP
    if ($env:VALIDATION_TEST_MODE -ne 'webapp-missing-expected-group') {
      $invokeParams['ExpectedSecurityGroupId'] = '44444444-4444-4444-8444-444444444444'
    }
  }
  if ($env:VALIDATION_TEST_MODE -in 'expected-workload-missing', 'expected-workload-present') {
    $invokeParams['ExpectedWorkloads'] = @('ExchangeOnline')
  }
  if ($env:VALIDATION_TEST_MODE -in 'legacy-220', 'legacy-220-still-300-receipt', 'legacy-220-still-300-adapter', 'legacy-220-stale-latest', 'legacy-220-unchanged-etag-fresh-time', 'legacy-220-wrong-zip-sha') {
    $invokeParams['LegacyMaester220'] = $true
    $invokeParams['ExpectedBaselinePackageSha256'] = $global:baselineZipSha256
  }
  $result = & (Join-Path $root 'scripts/Invoke-FunctionValidation.ps1') @invokeParams
  $result | ConvertTo-Json -Compress
  exit 0
}
catch {
  Write-Error "$($_.Exception.Message) [TriggerCalled=$($global:triggerCalled)]"
  exit 1
}
