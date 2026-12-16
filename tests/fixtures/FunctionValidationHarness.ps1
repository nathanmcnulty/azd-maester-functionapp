$global:tick = 0
$global:requestId = $null
$global:triggerCalled = $false
$global:runId = [guid]::NewGuid().ToString('D')
$global:reportHtml = '<html><body>maester-3.0.0-verified-report</body></html>'
$global:reportBytes = [Text.Encoding]::UTF8.GetBytes($global:reportHtml)
$global:reportSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($global:reportBytes)).ToLowerInvariant()
$zipStream = [IO.MemoryStream]::new()
$zip = [IO.Compression.ZipArchive]::new($zipStream, [IO.Compression.ZipArchiveMode]::Create, $true)
foreach ($file in 'host.json', 'Modules/Maester/2.2.0/Maester.psd1') {
  $writer = [IO.StreamWriter]::new($zip.CreateEntry($file).Open())
  $writer.Write('{}')
  $writer.Dispose()
}
$zip.Dispose()
$global:baselineZipBytes = $zipStream.ToArray()
$zipStream.Dispose()
$planId = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-test/providers/Microsoft.Web/serverfarms/plan-test'
$sku = if ($env:VALIDATION_TEST_MODE -like 'legacy-220-y1*') { 'Y1' } elseif ($env:VALIDATION_TEST_MODE -eq 'legacy-220-flex') { 'FC1' } else { 'B1' }
$packageUrl = 'https://sttest.blob.core.windows.net/function-releases/baseline-220.zip?sig=synthetic'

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
function Get-AzCliSubscriptionContext { return @{ id = '11111111-1111-4111-8111-111111111111'; tenantId = '22222222-2222-4222-8222-222222222222' } }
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
  if (($sku -eq 'B1' -and $Uri -eq 'https://func-test.scm.azurewebsites.net/api/vfs/data/SitePackages/baseline-220.zip') -or
      ($sku -eq 'Y1' -and $Uri -eq $packageUrl)) {
    $zipBytes = if ($env:VALIDATION_TEST_MODE -like 'legacy-220*wrong-zip-sha') { [Text.Encoding]::UTF8.GetBytes('different-zip-bytes') } else { $global:baselineZipBytes }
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
    if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-create-latest') { Throw-Http404 }
    $etag = if ($env:VALIDATION_TEST_MODE -ne 'legacy-220-unreadable-etag') { '"etag-old"' } else { '' }
    return [pscustomobject]@{ StatusCode = 200; Headers = @{ ETag = $etag } }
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
    $lastMod = if ($env:VALIDATION_TEST_MODE -in 'legacy-220-stale-latest', 'legacy-220-changed-etag-old-time') { 'Mon, 01 Jan 2024 00:00:00 GMT' } else { [datetimeoffset]::UtcNow.ToString('R') }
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
    return [pscustomobject]@{ name = 'func-test'; kind = 'functionapp,linux'; properties = [pscustomobject]@{ serverFarmId = $planId } }
  }
  if ($Uri -eq "https://management.azure.com${planId}?api-version=2024-04-01") {
    return [pscustomobject]@{ id = $planId; type = 'Microsoft.Web/serverfarms'; sku = [pscustomobject]@{ name = $sku } }
  }
  if ($Uri -match '/providers/Microsoft.Storage/storageAccounts/sttest\?api-version=') {
    return [pscustomobject]@{ name = 'sttest' }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/func-test/config/appsettings/list\?api-version=') {
    $hostGroup = if ($env:VALIDATION_TEST_MODE -in 'webapp-missing-host-group', 'legacy-220') { '' } else { '44444444-4444-4444-8444-444444444444' }
    $hostedName = $env:VALIDATION_TEST_WEBAPP
    if ($env:VALIDATION_TEST_MODE -in 'webapp-other-hosted-viewer', 'legacy-220-other-hosted-viewer', 'webapp-unexpected-viewer') { $hostedName = 'web-other' }
    $hostedRg = if ($env:VALIDATION_TEST_MODE -eq 'webapp-other-hosted-group') { 'rg-other' } elseif ($hostedName) { 'rg-test' }
    $packageSetting = if ($sku -eq 'Y1') { $packageUrl } elseif ($env:VALIDATION_TEST_MODE -ne 'legacy-220-extracted') { '1' }
    if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-y1-wrong-account') { $packageSetting = $packageUrl.Replace('sttest.', 'other.') }
    return [pscustomobject]@{ properties = [pscustomobject]@{
      STORAGE_ACCOUNT_NAME = 'sttest'
      MAIL_RECIPIENT = if ($env:VALIDATION_TEST_MODE -like '*hosted-mail*') { 'baseline@example.test' } else { '' }
      MAIL_SENDER = if ($env:VALIDATION_TEST_MODE -eq 'candidate-hosted-mail') { 'sender@example.test' } else { '' }
      WEB_APP_NAME = $hostedName
      WEB_APP_RESOURCE_GROUP_NAME = $hostedRg
      SECURITY_GROUP_OBJECT_ID = $hostGroup
      WEBSITE_RUN_FROM_PACKAGE = $packageSetting
    } }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/web-test/config/authsettingsV2\?api-version=') {
    $isPrivate = ($env:VALIDATION_TEST_MODE -ne 'webapp-unauthenticated')
    $excluded = if ($env:VALIDATION_TEST_MODE -eq 'webapp-excluded-path') { @('/index.html') } else { @() }
    $groups = if (-not $isPrivate) { @() } elseif ($env:VALIDATION_TEST_MODE -eq 'webapp-wrong-group') { @('99999999-9999-4999-8999-999999999999') } else { @('44444444-4444-4444-8444-444444444444') }
    $auth = [pscustomobject]@{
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
    if ($env:VALIDATION_TEST_MODE -like '*webapp-other-provider') {
      $auth.properties.identityProviders | Add-Member -NotePropertyName google -NotePropertyValue ([pscustomobject]@{ enabled = $true })
    }
    if ($env:VALIDATION_TEST_MODE -like '*webapp-registered-provider*') {
      $google = [pscustomobject]@{ registration = [pscustomobject]@{ clientId = 'synthetic-id'; clientSecretSettingName = 'GOOGLE_SECRET' } }
      if ($env:VALIDATION_TEST_MODE -eq 'webapp-registered-provider-disabled') {
        $google | Add-Member -NotePropertyName enabled -NotePropertyValue $false
      }
      $auth.properties.identityProviders | Add-Member -NotePropertyName google -NotePropertyValue $google
    }
    if ($env:VALIDATION_TEST_MODE -eq 'webapp-custom-provider') {
      $custom = [pscustomobject]@{ partner = [pscustomobject]@{ enabled = $true } }
      $auth.properties.identityProviders | Add-Member -NotePropertyName customOpenIdConnectProviders -NotePropertyValue $custom
    }
    return $auth
  }
  if ($Uri -like 'https://sttest.blob.core.windows.net/validation/*.json') {
    Assert-BlobHeaders -Headers $Headers -Context "GET receipt"
    if ($env:VALIDATION_TEST_MODE -eq 'missing') { Throw-Http404 }
    $receiptId = if ($env:VALIDATION_TEST_MODE -eq 'stale') { [guid]::NewGuid().ToString('D') } else { $global:requestId }
    $state = if ($env:VALIDATION_TEST_MODE -eq 'failed') { 'Failed' } else { 'Succeeded' }
    if ($env:VALIDATION_TEST_MODE -like 'legacy-220*' -and $env:VALIDATION_TEST_MODE -ne 'legacy-220-still-300-receipt') {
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
      runtime       = [pscustomobject]@{ powerShell = '7.6.6'; dotnet = '10.0.12'; maester = '3.0.0' }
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
    TenantId           = '22222222-2222-4222-8222-222222222222'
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
  if ($env:VALIDATION_TEST_MODE -eq 'explicit-no-viewer') {
    $env:WEB_APP_NAME = 'stale-web'
    $invokeParams['WebAppName'] = ''
  }
  if ($env:VALIDATION_TEST_MODE -in 'expected-workload-missing', 'expected-workload-present') {
    $invokeParams['ExpectedWorkloads'] = @('ExchangeOnline')
  }
  if ($env:VALIDATION_TEST_MODE -like 'legacy-220*') {
    $invokeParams['LegacyMaester220'] = $true
    $invokeParams['ExpectedBaselinePackageSha256'] = $global:baselineZipSha256
  }
  if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-hosted-mail-approved') {
    $invokeParams['ExpectedLegacyMailRecipient'] = 'baseline@example.test'
  }
  if ($env:VALIDATION_TEST_MODE -eq 'legacy-220-hosted-mail-wrong') {
    $invokeParams['ExpectedLegacyMailRecipient'] = 'different@example.test'
  }
  $result = & (Join-Path $root 'scripts/Invoke-FunctionValidation.ps1') @invokeParams
  $result | ConvertTo-Json -Compress
  exit 0
}
catch {
  Write-Error "$($_.Exception.Message) [TriggerCalled=$($global:triggerCalled)]"
  exit 1
}
