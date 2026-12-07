[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$SubscriptionId,
  [string]$TenantId,
  [Parameter(Mandatory)][string]$ResourceGroupName,
  [string]$FunctionAppName,
  [string]$StorageAccountName,
  [string]$WebAppName,
  [string]$ExpectedSecurityGroupId,
  [switch]$ExpectMail,
  [string[]]$ExpectedWorkloads = @(),
  [switch]$LegacyMaester220,
  [string]$ExpectedBaselinePackageSha256,
  [ValidateRange(1, 120)][int]$TimeoutMinutes = 15,
  [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FunctionValidation.Core.psm1') -Force

if (-not $FunctionAppName) { $FunctionAppName = $env:FUNCTION_APP_NAME }
if (-not $StorageAccountName) { $StorageAccountName = $env:STORAGE_ACCOUNT_NAME }
if (-not $WebAppName -and $env:WEB_APP_NAME) { $WebAppName = $env:WEB_APP_NAME }
if (-not $ExpectedSecurityGroupId) {
  if ($env:SECURITY_GROUP_OBJECT_ID) { $ExpectedSecurityGroupId = $env:SECURITY_GROUP_OBJECT_ID }
  elseif ($env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) { $ExpectedSecurityGroupId = $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID }
}
if (-not $ExpectedBaselinePackageSha256 -and $env:BASELINE_FUNCTION_PACKAGE_SHA256) {
  $ExpectedBaselinePackageSha256 = $env:BASELINE_FUNCTION_PACKAGE_SHA256.Trim()
}
if (-not $PSBoundParameters.ContainsKey('ExpectMail') -and
    -not [string]::IsNullOrWhiteSpace($env:MAIL_RECIPIENT) -and
    -not [string]::IsNullOrWhiteSpace($env:MAIL_SENDER)) {
  $ExpectMail = $true
}
if (-not $PSBoundParameters.ContainsKey('ExpectedWorkloads') -and -not $LegacyMaester220) {
  $derivedWorkloads = @()
  if ($env:INCLUDE_EXCHANGE -and $env:INCLUDE_EXCHANGE.Trim().ToLowerInvariant() -eq 'true') { $derivedWorkloads += 'ExchangeOnline' }
  if ($env:INCLUDE_TEAMS -and $env:INCLUDE_TEAMS.Trim().ToLowerInvariant() -eq 'true') { $derivedWorkloads += 'Teams' }
  if ($env:INCLUDE_AZURE -and $env:INCLUDE_AZURE.Trim().ToLowerInvariant() -eq 'true') { $derivedWorkloads += 'Azure' }
  $ExpectedWorkloads = $derivedWorkloads
}
if ($FunctionAppName -notmatch '^[a-zA-Z0-9-]+$' -or $StorageAccountName -notmatch '^[a-z0-9]+$') {
  throw 'Validation requires exact FunctionAppName and StorageAccountName from the deployed environment.'
}
$expectWebApp = -not [string]::IsNullOrWhiteSpace($WebAppName)
if ($expectWebApp -and $WebAppName -notmatch '^[a-zA-Z0-9-]+$') {
  throw "Invalid WebAppName '$WebAppName'."
}

$account = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
if (-not $TenantId) { $TenantId = $account.tenantId }
$armToken = & az account get-access-token --subscription $SubscriptionId --resource https://management.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($armToken)) { throw 'Could not acquire ARM token for validation.' }
$armHeaders = @{ Authorization = "Bearer $armToken" }

# Exact target GETs prevent a stale environment setting from silently choosing a
# different resource in a group with multiple apps or storage accounts.
$sitePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/${FunctionAppName}?api-version=2023-12-01"
$site = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$sitePath" -Headers $armHeaders -ErrorAction Stop
if ($site.name -ne $FunctionAppName -or $site.kind -notlike '*functionapp*') {
  throw "The selected resource '$FunctionAppName' is not the expected Function App."
}
$storagePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Storage/storageAccounts/$StorageAccountName" + '?api-version=2023-05-01'
$storage = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$storagePath" -Headers $armHeaders -ErrorAction Stop
if ($storage.name -ne $StorageAccountName) { throw "The selected storage account '$StorageAccountName' was not found." }

$keysPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName/host/default/listkeys?api-version=2023-12-01"
$keys = Invoke-RestMethod -Method POST -Uri "https://management.azure.com$keysPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
$masterKey = $keys.masterKey
if ([string]::IsNullOrWhiteSpace($masterKey)) { throw 'Function App master key was not returned.' }

$storageToken = & az account get-access-token --subscription $SubscriptionId --resource https://storage.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($storageToken)) { throw 'Could not acquire storage token for validation.' }

function Get-HttpStatusCode {
  param($ErrorRecord)
  $exception = $ErrorRecord.Exception
  while ($exception) {
    if ($exception.PSObject.Properties['Response'] -and $exception.Response -and
        $exception.Response.PSObject.Properties['StatusCode']) {
      return [int]$exception.Response.StatusCode
    }
    $exception = $exception.InnerException
  }
  return $null
}

function Get-ResponseBytes {
  param([Parameter(Mandatory)]$Response)

  if ($Response -is [byte[]]) { return ,$Response }
  if ($Response.PSObject.Properties['RawContentStream'] -and $null -ne $Response.RawContentStream) {
    $ms = [System.IO.MemoryStream]::new()
    try {
      if ($Response.RawContentStream.CanSeek) { $Response.RawContentStream.Position = 0 }
      $Response.RawContentStream.CopyTo($ms)
      return ,$ms.ToArray()
    }
    finally { $ms.Dispose() }
  }
  if ($Response.PSObject.Properties['Content']) {
    if ($Response.Content -is [byte[]]) { return ,$Response.Content }
    if ($Response.Content -is [string]) { return ,[Text.Encoding]::UTF8.GetBytes($Response.Content) }
  }
  throw 'Could not extract response bytes for digest verification.'
}

function Get-ResponseHeaderValue {
  param($Response, [string]$HeaderName)
  if ($null -eq $Response -or -not $Response.PSObject.Properties['Headers'] -or $null -eq $Response.Headers) { return $null }
  foreach ($key in $Response.Headers.Keys) {
    if ([StringComparer]::OrdinalIgnoreCase.Equals([string]$key, $HeaderName)) {
      $val = $Response.Headers[$key]
      if ($val -is [array]) { return [string]($val -join ',') }
      return [string]$val
    }
  }
  return $null
}

# Verify optional Web App private Easy Auth AND hosted Function App security group binding
# BEFORE triggering any validation run so an unprotected report route can never be populated.
if ($expectWebApp) {
  $expectedGroupGuid = [guid]::Empty
  if ([string]::IsNullOrWhiteSpace($ExpectedSecurityGroupId) -or
      -not [guid]::TryParse($ExpectedSecurityGroupId.Trim(), [ref]$expectedGroupGuid) -or
      $expectedGroupGuid -eq [guid]::Empty) {
    throw "Web App '$WebAppName' validation requires an independently configured security group GUID (-ExpectedSecurityGroupId / SECURITY_GROUP_OBJECT_ID / EASY_AUTH_SECURITY_GROUP_OBJECT_ID)."
  }
  $ExpectedSecurityGroupId = $expectedGroupGuid.ToString('D')

  $preAuthPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$WebAppName/config/authsettingsV2?api-version=2023-12-01"
  $preWebAppAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$preAuthPath" -Headers $armHeaders -ErrorAction Stop
  Assert-WebAppPrivateAuth -AuthSettings $preWebAppAuth -WebAppName $WebAppName -ExpectedSecurityGroupId $ExpectedSecurityGroupId | Out-Null

  # Verify the hosted Function App actually received the same expected security group ID.
  $hostSettingsPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName/config/appsettings/list?api-version=2023-12-01"
  $hostSettingsResp = Invoke-RestMethod -Method POST -Uri "https://management.azure.com$hostSettingsPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
  $hostProps = if ($null -ne $hostSettingsResp -and $hostSettingsResp.PSObject.Properties['properties']) { $hostSettingsResp.properties } else { $null }
  $hostGroupId = if ($null -ne $hostProps -and $hostProps.PSObject.Properties['SECURITY_GROUP_OBJECT_ID'] -and $hostProps.SECURITY_GROUP_OBJECT_ID) {
    ([string]$hostProps.SECURITY_GROUP_OBJECT_ID).Trim()
  }
  elseif ($null -ne $hostProps -and $hostProps.PSObject.Properties['EASY_AUTH_SECURITY_GROUP_OBJECT_ID'] -and $hostProps.EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    ([string]$hostProps.EASY_AUTH_SECURITY_GROUP_OBJECT_ID).Trim()
  }
  else { '' }
  if ([string]::IsNullOrWhiteSpace($hostGroupId) -or -not [StringComparer]::OrdinalIgnoreCase.Equals($hostGroupId, $ExpectedSecurityGroupId)) {
    throw "Validation refused: hosted Function App '$FunctionAppName' is missing SECURITY_GROUP_OBJECT_ID='$ExpectedSecurityGroupId' (or EASY_AUTH_SECURITY_GROUP_OBJECT_ID)."
  }
}

# For legacy Maester 2.2.0 rollback validation, independently verify:
#   1. Exact retained baseline ZIP SHA-256 is active in Kudu data/SitePackages,
#   2. Maester 3.0.0 adapter is absent (404) and Maester 2.2.0 manifest is present (200),
#   3. Snapshot latest.html ETag before triggering.
$preLatestEtag = $null
if ($LegacyMaester220) {
  if ([string]::IsNullOrWhiteSpace($ExpectedBaselinePackageSha256) -or
      $ExpectedBaselinePackageSha256.Trim() -cnotmatch '^[0-9a-fA-F]{64}\z') {
    throw 'Legacy Maester 2.2.0 validation requires -ExpectedBaselinePackageSha256 (or BASELINE_FUNCTION_PACKAGE_SHA256) to verify exact retained baseline ZIP activation.'
  }
  $expectedBaselineHex = $ExpectedBaselinePackageSha256.Trim().ToLowerInvariant()

  $v3AdapterUrl = "https://$FunctionAppName.scm.azurewebsites.net/api/vfs/site/wwwroot/MaesterTimerTrigger/Maester300Assessment.ps1"
  try {
    Invoke-WebRequest -Method GET -Uri $v3AdapterUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop | Out-Null
    throw "Legacy Maester 2.2.0 validation refused: Maester 3.0.0 adapter is still active on Function App '$FunctionAppName'."
  }
  catch {
    if ((Get-HttpStatusCode $_) -ne 404) { throw }
  }
  $v2ManifestUrl = "https://$FunctionAppName.scm.azurewebsites.net/api/vfs/site/wwwroot/Modules/Maester/2.2.0/Maester.psd1"
  $v2ManifestResp = Invoke-WebRequest -Method GET -Uri $v2ManifestUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
  if ([int]$v2ManifestResp.StatusCode -ne 200) {
    throw "Legacy Maester 2.2.0 validation refused: Maester 2.2.0 module manifest was not found on Function App '$FunctionAppName'."
  }

  $pkgPointerUrl = "https://$FunctionAppName.scm.azurewebsites.net/api/vfs/data/SitePackages/packagename.txt"
  $pkgPointerResp = Invoke-WebRequest -Method GET -Uri $pkgPointerUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
  $activePkgName = ([Text.Encoding]::UTF8.GetString((Get-ResponseBytes -Response $pkgPointerResp))).Trim()
  if ([string]::IsNullOrWhiteSpace($activePkgName) -or $activePkgName -match '[/\\]' -or $activePkgName -notlike '*.zip') {
    throw "Legacy Maester 2.2.0 validation refused: invalid active SitePackages pointer '$activePkgName'."
  }
  $activeZipUrl = "https://$FunctionAppName.scm.azurewebsites.net/api/vfs/data/SitePackages/$activePkgName"
  $activeZipRaw = Invoke-RawHttpGet -Uri $activeZipUrl -Headers $armHeaders
  $activeZipSha = Get-BytesSha256Hex -Bytes $activeZipRaw.Bytes
  if ($activeZipSha -cne $expectedBaselineHex) {
    throw "Legacy Maester 2.2.0 validation refused: active SitePackages ZIP '$activePkgName' SHA-256 ($activeZipSha) disagreed with expected retained baseline ($expectedBaselineHex)."
  }

  $latestHeadUrl = "https://$StorageAccountName.blob.core.windows.net/latest/latest.html"
  try {
    $preLatestHead = Invoke-WebRequest -Method HEAD -Uri $latestHeadUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken) -UseBasicParsing -ErrorAction Stop
    $preLatestEtag = Get-ResponseHeaderValue -Response $preLatestHead -HeaderName 'ETag'
  }
  catch {
    if ((Get-HttpStatusCode $_) -ne 404) { throw }
  }
}

$triggerStartedAtUtc = [datetimeoffset]::UtcNow
$validationId = [guid]::NewGuid()
$receiptUrl = "https://$StorageAccountName.blob.core.windows.net/validation/$($validationId.ToString('D')).json"
try {
  $headHeaders = New-BlobRequestHeaders -StorageToken $storageToken
  Invoke-WebRequest -Method HEAD -Uri $receiptUrl -Headers $headHeaders -UseBasicParsing -ErrorAction Stop | Out-Null
  throw 'The newly generated validation receipt already exists; refusing to reuse it.'
}
catch {
  if ((Get-HttpStatusCode $_) -ne 404) { throw }
}

$triggerUrl = "https://$FunctionAppName.azurewebsites.net/admin/functions/MaesterValidationTrigger"
$body = @{ input = $validationId.ToString('D') } | ConvertTo-Json -Compress
$triggerDeadline = (Get-Date).AddMinutes(10)
$accepted = $false
while ((Get-Date) -lt $triggerDeadline) {
  try {
    $response = Invoke-WebRequest -Uri $triggerUrl -Method POST -Headers @{
      'x-functions-key' = $masterKey
      'Content-Type'    = 'application/json'
    } -Body $body -UseBasicParsing -ErrorAction Stop
    if ([int]$response.StatusCode -ne 202) { throw "Validation trigger returned unexpected HTTP $($response.StatusCode)." }
    $accepted = $true
    break
  }
  catch {
    $code = Get-HttpStatusCode $_
    if ($code -notin @(404, 500, 502, 503, 504)) { throw }
    Start-Sleep -Seconds 20
  }
}
if (-not $accepted) { throw 'Validation trigger did not become available within ten minutes.' }

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ((Get-Date) -lt $deadline) {
  try {
    $pollHeaders = New-BlobRequestHeaders -StorageToken $storageToken
    $receipt = Invoke-RestMethod -Method GET -Uri $receiptUrl -Headers $pollHeaders -ErrorAction Stop

    if ($LegacyMaester220) {
      Assert-MaesterValidationReceipt -Receipt $receipt -ValidationId $validationId -RequireLegacyMaester220 | Out-Null

      $latestUrl = "https://$StorageAccountName.blob.core.windows.net/latest/latest.html"
      $latestResp = Invoke-WebRequest -Method GET -Uri $latestUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken) -UseBasicParsing -ErrorAction Stop
      $latestBytes = Get-ResponseBytes -Response $latestResp
      if ($latestBytes.Length -le 0) {
        throw 'Legacy baseline latest/latest.html readback returned empty content.'
      }
      $postLatestEtag = Get-ResponseHeaderValue -Response $latestResp -HeaderName 'ETag'
      $postLatestModifiedRaw = Get-ResponseHeaderValue -Response $latestResp -HeaderName 'Last-Modified'
      $isFresh = $false
      if (-not [string]::IsNullOrWhiteSpace($preLatestEtag)) {
        # When a prior ETag existed, an unchanged (or missing) ETag NEVER qualifies by time fallback.
        if ([string]::IsNullOrWhiteSpace($postLatestEtag) -or $postLatestEtag -ceq $preLatestEtag) {
          throw 'Legacy Maester 2.2.0 validation refused: latest/latest.html ETag was unchanged after triggering validation.'
        }
        $isFresh = $true
      }
      else {
        if (-not [string]::IsNullOrWhiteSpace($postLatestEtag)) {
          $isFresh = $true
        }
        elseif (-not [string]::IsNullOrWhiteSpace($postLatestModifiedRaw)) {
          $parsedMod = [datetimeoffset]::MinValue
          if ([datetimeoffset]::TryParse($postLatestModifiedRaw, [ref]$parsedMod)) {
            $isFresh = ($parsedMod -ge $triggerStartedAtUtc.AddSeconds(-5))
          }
        }
      }
      if (-not $isFresh) {
        throw 'Legacy Maester 2.2.0 validation refused: latest/latest.html was not freshly updated after triggering validation.'
      }
      $latestDigest = Get-BytesSha256Hex -Bytes $latestBytes

      if ($expectWebApp) {
        $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$WebAppName/config/authsettingsV2?api-version=2023-12-01"
        $webAppAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$authPath" -Headers $armHeaders -ErrorAction Stop
        Assert-WebAppPrivateAuth -AuthSettings $webAppAuth -WebAppName $WebAppName -ExpectedSecurityGroupId $ExpectedSecurityGroupId | Out-Null

        $kuduUrl = "https://$WebAppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
        $webAppResp = Invoke-WebRequest -Method GET -Uri $kuduUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
        $webAppDigest = Get-BytesSha256Hex -Bytes (Get-ResponseBytes -Response $webAppResp)
        if ($webAppDigest -cne $latestDigest) {
          throw "Web App '$WebAppName' readback SHA-256 ($webAppDigest) disagreed with latest.html digest ($latestDigest)."
        }
      }

      $legacyResult = [pscustomobject]@{
        ValidationPassed  = $true
        ExecutionComplete = $true
        FunctionAppName   = $FunctionAppName
        FinalStatus       = 'Succeeded'
        ValidationId      = $validationId.ToString('D')
        InvocationId      = $receipt.invocationId
        MaesterVersion    = '2.2.0'
        ReportSha256      = $latestDigest
        ArchiveBlob       = $null
        SubscriptionId    = $SubscriptionId
        ResourceGroupName = $ResourceGroupName
        CompletedAt       = (Get-Date).ToUniversalTime().ToString('o')
      }
      Write-Host "Legacy Maester 2.2.0 validation completed for request '$validationId' (LatestSha256=$latestDigest)."
      if ($PassThru) { return $legacyResult }
      return
    }

    Assert-MaesterValidationReceipt -Receipt $receipt -ValidationId $validationId `
      -RequireMaester300 -ExpectWebApp $expectWebApp -ExpectMail ([bool]$ExpectMail) `
      -ExpectedWorkloads $ExpectedWorkloads | Out-Null

    $expectedDigest = [string]$receipt.assessment.reportSha256
    $archiveBlob = [string]$receipt.publication.archiveBlob

    # Read back the exact stored archive representation with transparent HTTP decompression disabled,
    # then decode exactly once and assert SHA-256 parity with the receipt.
    $archiveUrl = "https://$StorageAccountName.blob.core.windows.net/archive/$archiveBlob"
    $archiveRaw = Invoke-RawHttpGet -Uri $archiveUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken)
    $archivePlainBytes = Resolve-MaesterArchiveBytes -Bytes $archiveRaw.Bytes -RequireGzipStored
    $archiveDigest = Get-BytesSha256Hex -Bytes $archivePlainBytes
    if ($archiveDigest -cne $expectedDigest) {
      throw "Archive readback '$archiveBlob' SHA-256 ($archiveDigest) disagreed with receipt digest ($expectedDigest)."
    }

    # Read back and digest-verify latest/latest.html.
    $latestUrl = "https://$StorageAccountName.blob.core.windows.net/latest/latest.html"
    $latestResp = Invoke-WebRequest -Method GET -Uri $latestUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken) -UseBasicParsing -ErrorAction Stop
    $latestDigest = Get-BytesSha256Hex -Bytes (Get-ResponseBytes -Response $latestResp)
    if ($latestDigest -cne $expectedDigest) {
      throw "Latest report readback SHA-256 ($latestDigest) disagreed with receipt digest ($expectedDigest)."
    }

    # Recheck private Easy Auth and digest-verify Web App index.html when configured.
    if ($expectWebApp) {
      $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$WebAppName/config/authsettingsV2?api-version=2023-12-01"
      $webAppAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$authPath" -Headers $armHeaders -ErrorAction Stop
      Assert-WebAppPrivateAuth -AuthSettings $webAppAuth -WebAppName $WebAppName -ExpectedSecurityGroupId $ExpectedSecurityGroupId | Out-Null

      $kuduUrl = "https://$WebAppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
      $webAppResp = Invoke-WebRequest -Method GET -Uri $kuduUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
      $webAppDigest = Get-BytesSha256Hex -Bytes (Get-ResponseBytes -Response $webAppResp)
      if ($webAppDigest -cne $expectedDigest) {
        throw "Web App '$WebAppName' readback SHA-256 ($webAppDigest) disagreed with receipt digest ($expectedDigest)."
      }
    }

    $result = [pscustomobject]@{
      ValidationPassed  = $true
      ExecutionComplete = $true
      FunctionAppName   = $FunctionAppName
      FinalStatus       = 'Succeeded'
      ValidationId      = $validationId.ToString('D')
      InvocationId      = $receipt.invocationId
      MaesterVersion    = $receipt.runtime.maester
      ReportSha256      = $expectedDigest
      ArchiveBlob       = $archiveBlob
      SubscriptionId    = $SubscriptionId
      ResourceGroupName = $ResourceGroupName
      CompletedAt       = (Get-Date).ToUniversalTime().ToString('o')
    }
    Write-Host "Function validation completed for request '$validationId' (ReportSha256=$expectedDigest, Archive=$archiveBlob)."
    if ($PassThru) { return $result }
    return
  }
  catch {
    if ((Get-HttpStatusCode $_) -ne 404) { throw }
  }
  Start-Sleep -Seconds 15
}
throw "Function validation request '$validationId' has no completed receipt after $TimeoutMinutes minutes."
