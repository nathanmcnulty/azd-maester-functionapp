#Requires -Version 7.6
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
  [string]$ExpectedLegacyMailRecipient,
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
if (-not $PSBoundParameters.ContainsKey('WebAppName') -and $env:WEB_APP_NAME) { $WebAppName = $env:WEB_APP_NAME }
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

if ([string]::IsNullOrWhiteSpace($TenantId)) { $TenantId = $env:AZURE_TENANT_ID }
if ([string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
}
$account = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $account.id
$TenantId = $account.tenantId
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

# Read the worker's actual destinations before triggering, including on the legacy path.
$hostSettingsPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName/config/appsettings/list?api-version=2023-12-01"
$hostSettings = Invoke-RestMethod -Method POST -Uri "https://management.azure.com$hostSettingsPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
if ($null -eq $hostSettings -or -not $hostSettings.PSObject.Properties['properties'] -or
    $hostSettings.properties -isnot [pscustomobject]) {
  throw 'Function App app settings could not be read.'
}
$hostProps = $hostSettings.properties
Assert-FunctionHostedReportDestinations -Settings $hostProps -StorageAccountName $StorageAccountName -WebAppName $WebAppName -ResourceGroupName $ResourceGroupName

$recipientSetting = $hostProps.PSObject.Properties['MAIL_RECIPIENT']
$senderSetting = $hostProps.PSObject.Properties['MAIL_SENDER']
$hostMailRecipient = if ($recipientSetting) { [string]$recipientSetting.Value } else { '' }
$hostMailSender = if ($senderSetting) { [string]$senderSetting.Value } else { '' }
$hasHostedMail = -not [string]::IsNullOrWhiteSpace($hostMailRecipient) -or -not [string]::IsNullOrWhiteSpace($hostMailSender)
if (-not $LegacyMaester220 -and ($hasHostedMail -or $ExpectMail)) {
  throw 'mail.v3.unsupportedBeforeScopeVerification: Validation cannot trigger mail-enabled Maester 3.0.0.'
}
if ($LegacyMaester220 -and ($hasHostedMail -or $ExpectMail -or $ExpectedLegacyMailRecipient)) {
  $mailAddress = $null
  if (-not [Net.Mail.MailAddress]::TryCreate($hostMailRecipient, [ref]$mailAddress) -or
      $mailAddress.Address -ine $hostMailRecipient -or $hostMailRecipient -ine $ExpectedLegacyMailRecipient) {
    throw 'Legacy validation requires -ExpectedLegacyMailRecipient to match the single hosted MAIL_RECIPIENT exactly before enabling a mail-capable run.'
  }
}

if ($expectWebApp) {
  $expectedGroupGuid = [guid]::Empty
  if (-not [guid]::TryParse($ExpectedSecurityGroupId, [ref]$expectedGroupGuid) -or $expectedGroupGuid -eq [guid]::Empty) {
    throw "Web App '$WebAppName' validation requires an independently configured security group GUID (-ExpectedSecurityGroupId / SECURITY_GROUP_OBJECT_ID / EASY_AUTH_SECURITY_GROUP_OBJECT_ID)."
  }
  $ExpectedSecurityGroupId = $expectedGroupGuid.ToString('D')

  $hostGroupId = foreach ($key in 'SECURITY_GROUP_OBJECT_ID', 'EASY_AUTH_SECURITY_GROUP_OBJECT_ID') {
    $setting = $hostProps.PSObject.Properties[$key]
    if ($setting -and -not [string]::IsNullOrWhiteSpace($setting.Value)) {
      ([string]$setting.Value).Trim()
      break
    }
  }
  # Historical 2.2.0 packages rely on the viewer's Easy Auth and may have no group setting.
  if (($hostGroupId -or -not $LegacyMaester220) -and $hostGroupId -ine $ExpectedSecurityGroupId) {
    throw "Validation refused: hosted Function App '$FunctionAppName' is missing SECURITY_GROUP_OBJECT_ID='$ExpectedSecurityGroupId' (or EASY_AUTH_SECURITY_GROUP_OBJECT_ID)."
  }

  $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$WebAppName/config/authsettingsV2?api-version=2023-12-01"
  $preWebAppAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$authPath" -Headers $armHeaders -ErrorAction Stop
  Assert-WebAppPrivateAuth -AuthSettings $preWebAppAuth -WebAppName $WebAppName -ExpectedSecurityGroupId $ExpectedSecurityGroupId | Out-Null
}

$preLatestEtag = $null
if ($LegacyMaester220) {
  $expectedBaselineHex = $ExpectedBaselinePackageSha256.Trim().ToLowerInvariant()
  if ($expectedBaselineHex -notmatch '^[0-9a-fA-F]{64}\z') {
    throw 'Legacy Maester 2.2.0 validation requires -ExpectedBaselinePackageSha256 (or BASELINE_FUNCTION_PACKAGE_SHA256) to verify exact retained baseline ZIP activation.'
  }

  . (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
  $plan = Resolve-MaesterHostingPlan -Site $site -Label 'Function App' -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName -GetResource {
    param($path)
    Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders -ErrorAction Stop
  }
  $packageSetting = $hostProps.PSObject.Properties['WEBSITE_RUN_FROM_PACKAGE']
  $runFromPackage = if ($packageSetting) { [string]$packageSetting.Value } else { '' }

  switch ($plan.sku.name) {
    'B1' {
      if ($runFromPackage -cne '1') { throw 'Exact baseline ZIP readback on B1 requires an active WEBSITE_RUN_FROM_PACKAGE=1 mount.' }
      $kuduRoot = "https://$FunctionAppName.scm.azurewebsites.net/api/vfs"
      $pointerUrl = "$kuduRoot/data/SitePackages/packagename.txt"
      $pointer = Invoke-WebRequest -Method GET -Uri $pointerUrl -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
      $activePkgName = [Text.Encoding]::UTF8.GetString((Get-ResponseBytes -Response $pointer)).Trim()
      if ([int]$pointer.StatusCode -ne 200 -or $activePkgName -notmatch '^[a-z0-9_-][a-z0-9_.-]*\.zip$') {
        throw 'Legacy validation could not read a valid active SitePackages pointer.'
      }
      $activeZipRaw = Invoke-RawHttpGet -Uri "$kuduRoot/data/SitePackages/$activePkgName" -Headers $armHeaders

      try {
        Invoke-WebRequest -Method GET -Uri "$kuduRoot/site/wwwroot/MaesterTimerTrigger/Maester300Assessment.ps1" -Headers $armHeaders -UseBasicParsing -ErrorAction Stop | Out-Null
        throw 'Legacy Maester 2.2.0 validation refused: Maester 3.0.0 adapter is still active.'
      }
      catch {
        if ((Get-HttpStatusCode $_) -ne 404) { throw }
      }
      $manifest = Invoke-WebRequest -Method GET -Uri "$kuduRoot/site/wwwroot/Modules/Maester/2.2.0/Maester.psd1" -Headers $armHeaders -UseBasicParsing -ErrorAction Stop
      if ([int]$manifest.StatusCode -ne 200) { throw 'Legacy validation could not read the active Maester 2.2.0 module manifest.' }
    }
    'Y1' {
      # Linux Consumption config-zip sets WEBSITE_RUN_FROM_PACKAGE to the uploaded release blob.
      $packageUri = $null
      if (-not [uri]::TryCreate($runFromPackage, [UriKind]::Absolute, [ref]$packageUri) -or
          $packageUri.Scheme -cne 'https' -or $packageUri.Host -ine "$StorageAccountName.blob.core.windows.net" -or
          -not $packageUri.IsDefaultPort -or $packageUri.UserInfo -or $packageUri.Fragment -or
          $packageUri.AbsolutePath -notmatch '^/function-releases/[a-z0-9_-]+\.zip$') {
        throw 'Exact baseline ZIP readback on Y1 requires the hosted WEBSITE_RUN_FROM_PACKAGE URL for a function-releases blob in the expected storage account.'
      }
      $readHeaders = if ($packageUri.Query) { @{} } else { New-BlobRequestHeaders -StorageToken $storageToken }
      try {
        $activeZipRaw = Invoke-RawHttpGet -Uri $packageUri.AbsoluteUri -Headers $readHeaders
      }
      catch {
        # The hosted pointer can contain a SAS. Keep it out of error output.
        throw 'Legacy validation could not read the active Y1 release blob.'
      }
    }
    default {
      throw "Exact active baseline ZIP readback is unsupported on hosted plan '$($plan.sku.name)'."
    }
  }

  $activeZipSha = Get-BytesSha256Hex -Bytes $activeZipRaw.Bytes
  if ($activeZipRaw.StatusCode -ne 200 -or $activeZipSha -cne $expectedBaselineHex) {
    throw "Legacy Maester 2.2.0 validation refused: active package ZIP SHA-256 ($activeZipSha) disagreed with expected retained baseline ($expectedBaselineHex)."
  }
  $activeZipStream = [IO.MemoryStream]::new($activeZipRaw.Bytes, $false)
  try {
    if ((Get-MaesterFunctionPackageVersion -ZipStream $activeZipStream) -ne '2.2.0') {
      throw 'The active package ZIP is not a Maester 2.2.0 Function package.'
    }
  }
  finally { $activeZipStream.Dispose() }

  $latestUrl = "https://$StorageAccountName.blob.core.windows.net/latest/latest.html"
  try {
    $preLatestHead = Invoke-WebRequest -Method HEAD -Uri $latestUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken) -UseBasicParsing -ErrorAction Stop
    $preLatestEtag = Get-ResponseHeaderValue -Response $preLatestHead -HeaderName 'ETag'
    if ([int]$preLatestHead.StatusCode -ne 200 -or [string]::IsNullOrWhiteSpace($preLatestEtag)) {
      throw 'Legacy validation could not read an ETag for the existing latest/latest.html blob.'
    }
  }
  catch {
    if ((Get-HttpStatusCode $_) -ne 404) { throw }
  }
}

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
$triggerStartedAtUtc = [datetimeoffset]::UtcNow
while ((Get-Date) -lt $triggerDeadline) {
  # A target failure is terminal, including after waits for the worker to start.
  $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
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

      $latestResp = Invoke-WebRequest -Method GET -Uri $latestUrl -Headers (New-BlobRequestHeaders -StorageToken $storageToken) -UseBasicParsing -ErrorAction Stop
      $latestBytes = Get-ResponseBytes -Response $latestResp
      if ($latestBytes.Length -le 0) {
        throw 'Legacy baseline latest/latest.html readback returned empty content.'
      }
      $postLatestEtag = Get-ResponseHeaderValue -Response $latestResp -HeaderName 'ETag'
      if ([int]$latestResp.StatusCode -ne 200 -or [string]::IsNullOrWhiteSpace($postLatestEtag) -or $postLatestEtag -ceq $preLatestEtag) {
        throw 'Legacy Maester 2.2.0 validation refused: latest/latest.html ETag was unchanged or missing after triggering validation.'
      }
      $modifiedAt = [datetimeoffset]::MinValue
      $lastModified = Get-ResponseHeaderValue -Response $latestResp -HeaderName 'Last-Modified'
      # Azure Blob Last-Modified has one-second resolution.
      $triggerSecond = [datetimeoffset]::FromUnixTimeSeconds($triggerStartedAtUtc.ToUnixTimeSeconds())
      if (-not [datetimeoffset]::TryParseExact($lastModified, 'r', [Globalization.CultureInfo]::InvariantCulture,
          [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$modifiedAt) -or $modifiedAt -lt $triggerSecond) {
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
