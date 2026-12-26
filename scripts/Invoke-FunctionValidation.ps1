#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$SubscriptionId,
  [string]$TenantId,
  [Parameter(Mandatory)][string]$ResourceGroupName,
  [string]$FunctionAppName,
  [string]$StorageAccountName,
  [ValidateRange(1, 120)][int]$TimeoutMinutes = 15,
  [guid]$ApprovedDriftRunId,
  [switch]$PassThru,
  [switch]$SingleAttempt,
  [switch]$VerifyMaester300Report,
  $CandidateWebAppName = '',
  [string[]]$CandidateWorkloads = @(),
  $ExpectedSecurityGroupId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$approvedDrift = $PSBoundParameters.ContainsKey('ApprovedDriftRunId')
if (($VerifyMaester300Report -and ($approvedDrift -or -not $SingleAttempt)) -or
    ($CandidateWorkloads.Count -gt 0 -and -not $VerifyMaester300Report) -or
    ($CandidateWebAppName -and (-not $VerifyMaester300Report -or $CandidateWebAppName -isnot [string] -or
      $CandidateWebAppName -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9-]{0,59}\z'))) {
  throw 'Candidate report verification requires a single-attempt ordinary validation and an exact optional Web App name.'
}

$groupBound = $PSBoundParameters.ContainsKey('ExpectedSecurityGroupId')
if ($groupBound -and (-not $VerifyMaester300Report -or -not $CandidateWebAppName)) {
  throw 'assessment.unexpectedViewerGroup'
}
if ($VerifyMaester300Report) {
  $groupId = [guid]::Empty
  if ($CandidateWebAppName -isnot [string]) { throw 'assessment.invalidReadbackTarget' }
  if ($CandidateWebAppName -and ($ExpectedSecurityGroupId -isnot [string] -or
      -not [guid]::TryParseExact($ExpectedSecurityGroupId,'D',[ref]$groupId) -or $groupId -eq [guid]::Empty -or
      -not [StringComparer]::OrdinalIgnoreCase.Equals($ExpectedSecurityGroupId,$groupId.ToString('D')))) {
    throw 'assessment.expectedViewerGroup'
  }
  if ($ResourceGroupName -cnotmatch '\A[a-zA-Z0-9_.()-]{1,90}\z' -or $ResourceGroupName.EndsWith('.')) {
    throw 'assessment.invalidReadbackTarget'
  }
}
if ($approvedDrift -and ($PSVersionTable.PSVersion -lt [version]'7.6' -or $ApprovedDriftRunId -eq [guid]::Empty -or [string]::IsNullOrWhiteSpace($TenantId))) {
  throw 'Approved drift validation requires PowerShell 7.6+, a nonempty approved request ID, and the expected tenant.'
}

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FunctionValidation.Core.psm1') -Force

if (-not $FunctionAppName) { $FunctionAppName = $env:FUNCTION_APP_NAME }
if (-not $StorageAccountName) { $StorageAccountName = $env:STORAGE_ACCOUNT_NAME }
if ($FunctionAppName -notmatch '^[a-zA-Z0-9-]+$' -or $StorageAccountName -notmatch '^[a-z0-9]+$') {
  throw 'Validation requires exact FunctionAppName and StorageAccountName from the deployed environment.'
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

# The candidate verifier reads only explicitly selected resources. Raw JSON
# preserves ambiguous members until validation. Never emit the app settings.
function Read-CandidateArmResource($Id, $Version, [switch]$ListSettings) {
  $suffix = if ($ListSettings) { '/list' } else { '' }
  $request = @{
    Uri = "https://management.azure.com$Id$suffix" + "?api-version=$Version"
    Method = if ($ListSettings) { 'POST' } else { 'GET' }
    Headers = $armHeaders; MaximumRedirection = 0; MaximumRetryCount = 0
    ConnectionTimeoutSeconds = 60; OperationTimeoutSeconds = 60; ErrorAction = 'Stop'
  }
  $response = Invoke-WebRequest @request
  if (-not [object]::Equals($response.StatusCode,200) -or $response.Content -isnot [string]) { throw 'assessment.invalidReadbackTarget' }
  $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false }
  $document = [Text.Json.JsonDocument]::Parse($response.Content, $options)
  $document.Dispose()
  $resource = ConvertFrom-Json -InputObject $response.Content -NoEnumerate -DateKind String
  if ($null -eq $resource -or $resource.GetType() -ne [Management.Automation.PSCustomObject] -or
      $resource.id -isnot [string] -or -not [StringComparer]::OrdinalIgnoreCase.Equals($resource.id,$Id)) {
    throw 'assessment.invalidReadbackTarget'
  }
  return $resource
}

function Confirm-CandidateDestinations {
  $failure = 'assessment.invalidReadbackTarget'
  try {
    $siteId = $sitePath.Split('?')[0]
    $site = Read-CandidateArmResource $siteId '2023-12-01'
    $storage = Read-CandidateArmResource $storagePath.Split('?')[0] '2023-05-01'
    if (-not [object]::Equals($site.name,$FunctionAppName) -or $site.kind -isnot [string] -or
        [array]::IndexOf($site.kind.Split(','),'functionapp') -lt 0 -or
        -not [object]::Equals($storage.name,$StorageAccountName) -or
        $storage.properties.GetType() -ne [Management.Automation.PSCustomObject] -or
        -not [object]::Equals($storage.properties.allowBlobPublicAccess,$false) -or
        -not [object]::Equals($storage.properties.supportsHttpsTrafficOnly,$true)) { throw $failure }
    if ($CandidateWebAppName) {
      $webId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$CandidateWebAppName"
      $web = Read-CandidateArmResource $webId '2023-12-01'
      if (-not [object]::Equals($web.name,$CandidateWebAppName) -or $web.kind -isnot [string] -or
          [array]::IndexOf($web.kind.Split(','),'app') -lt 0 -or 'functionapp' -in $web.kind.Split(',')) { throw $failure }
      $failure = 'assessment.candidateViewerPrivacy'
      $auth = Read-CandidateArmResource "$webId/config/authsettingsV2" '2023-12-01'
      Assert-MaesterCandidateViewer $web $auth $ExpectedSecurityGroupId $TenantId $CandidateWebAppName
    }
    $failure = 'assessment.candidateDestinations'
    $settings = Read-CandidateArmResource "$siteId/config/appsettings" '2023-12-01' -ListSettings
    Assert-MaesterCandidateDestinations $settings.properties $StorageAccountName $CandidateWebAppName $ResourceGroupName
  } catch { throw $failure }
}

$sitePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/${FunctionAppName}?api-version=2023-12-01"
$storagePath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Storage/storageAccounts/$StorageAccountName" + '?api-version=2023-05-01'
if ($VerifyMaester300Report) {
  if ($FunctionAppName -cnotmatch '\A[a-zA-Z0-9][a-zA-Z0-9-]{0,59}\z' -or
      $StorageAccountName -cnotmatch '\A[a-z0-9]{3,24}\z') { throw 'assessment.invalidReadbackTarget' }
  $seenWorkloads = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($workload in $CandidateWorkloads) {
    if ([Array]::IndexOf(@('ExchangeOnline', 'SecurityCompliance', 'Teams', 'Azure'), $workload) -lt 0 -or -not $seenWorkloads.Add($workload)) {
      throw 'assessment.invalidExpectedWorkloads'
    }
  }
  Confirm-CandidateDestinations
} else {
  $site = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$sitePath" -Headers $armHeaders -ErrorAction Stop
  if ($site.name -ne $FunctionAppName -or $site.kind -notlike '*functionapp*') {
    throw "The selected resource '$FunctionAppName' is not the expected Function App."
  }
  $storage = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$storagePath" -Headers $armHeaders -ErrorAction Stop
  if ($storage.name -ne $StorageAccountName) { throw "The selected storage account '$StorageAccountName' was not found." }
}

$storageToken = & az account get-access-token --subscription $SubscriptionId --resource https://storage.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($storageToken)) { throw 'Could not acquire storage token for validation.' }
$blobHeaders = @{ Authorization = "Bearer $storageToken"; 'x-ms-version' = '2021-12-02' }

function New-CandidateBlobHeaders {
  # Date each request independently, including every receipt poll.
  $blobHeaders + @{ 'x-ms-date' = (Get-Date -AsUTC).ToString('R', [Globalization.CultureInfo]::InvariantCulture) }
}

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

$validationId = if ($approvedDrift) { $ApprovedDriftRunId } else { [guid]::NewGuid() }
$receiptUrl = "https://$StorageAccountName.blob.core.windows.net/validation/$($validationId.ToString('D')).json"
try {
  $probeHeaders = if ($VerifyMaester300Report) { New-CandidateBlobHeaders } else { $blobHeaders }
  Invoke-WebRequest -Method HEAD -Uri $receiptUrl -Headers $probeHeaders -UseBasicParsing -ErrorAction Stop | Out-Null
  throw 'The validation receipt already exists; refusing to reuse it.'
}
catch {
  $receiptStatus = Get-HttpStatusCode $_
  if ($receiptStatus -eq 403) {
    throw 'Read access to validation receipts is required on the selected storage account (HTTP 403).'
  }
  if ($receiptStatus -ne 404) { throw }
}

# Request the host key only after the caller has checked the receipt through Blob Storage.
$keysPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName/host/default/listkeys?api-version=2023-12-01"
$armOptions = if ($VerifyMaester300Report) { @{ MaximumRedirection = 0; MaximumRetryCount = 0 } } else { @{} }
$keys = Invoke-RestMethod @armOptions -Method POST -Uri "https://management.azure.com$keysPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
$masterKey = $keys.masterKey
if ([string]::IsNullOrWhiteSpace($masterKey)) { throw 'Function App master key was not returned.' }

$triggerUrl = "https://$FunctionAppName.azurewebsites.net/admin/functions/MaesterValidationTrigger"
$requestInput = if ($approvedDrift) { "approved-drift:$($validationId.ToString('D'))" } else { $validationId.ToString('D') }
$body = @{ input = $requestInput } | ConvertTo-Json -Compress
$triggerDeadline = (Get-Date).AddMinutes(10)
$accepted = $false
while ((Get-Date) -lt $triggerDeadline) {
  # A target failure is terminal, including after waits for the worker to start.
  $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
  if ($approvedDrift -or $SingleAttempt) {
    $subscriptionUri = "https://management.azure.com/subscriptions/${SubscriptionId}?api-version=2022-12-01"
    $selected = Invoke-RestMethod @armOptions -Method GET -Uri $subscriptionUri -Headers $armHeaders -ErrorAction Stop
    if (-not $selected -or -not $selected.PSObject.Properties['subscriptionId'] -or
        -not $selected.PSObject.Properties['tenantId'] -or -not $selected.PSObject.Properties['state'] -or
        $selected.subscriptionId -ne $SubscriptionId -or $selected.tenantId -ne $TenantId -or $selected.state -cne 'Enabled') {
      throw 'The selected ARM subscription must match the approved tenant and be Enabled.'
    }
  }
  if ($VerifyMaester300Report) {
    if ($selected.subscriptionId -isnot [string] -or $selected.tenantId -isnot [string] -or
        $selected.state -isnot [string] -or -not [object]::Equals($selected.state,'Enabled') -or
        -not [StringComparer]::OrdinalIgnoreCase.Equals($selected.subscriptionId,$SubscriptionId) -or
        -not [StringComparer]::OrdinalIgnoreCase.Equals($selected.tenantId,$TenantId)) { throw 'assessment.invalidReadbackTarget' }
    # Re-read after receipt probing and host-key acquisition. Never retry a failed preflight.
    Confirm-CandidateDestinations
  }
  $requestOptions = @{}
  if ($SingleAttempt) {
    $requestOptions = @{
      MaximumRedirection = 0
      MaximumRetryCount = 0
      ConnectionTimeoutSeconds = 60
      OperationTimeoutSeconds = 60
    }
    Write-Host "Submitting Function validation request '$validationId' once."
  }
  $response = $null
  try {
    $response = Invoke-WebRequest -Uri $triggerUrl -Method POST -Headers @{
      'x-functions-key' = $masterKey
      'Content-Type' = 'application/json'
    } -Body $body -UseBasicParsing -ErrorAction Stop @requestOptions
    if ([int]$response.StatusCode -ne 202) { throw "Validation trigger returned unexpected HTTP $($response.StatusCode)." }
    $accepted = $true
    break
  }
  catch {
    $code = Get-HttpStatusCode $_
    if ($SingleAttempt) {
      if ($null -eq $code -and $null -ne $response) { $code = [int]$response.StatusCode }
      $outcome = if ($null -ne $code) { "HTTP $code" } else { 'no confirmed HTTP response' }
      throw "Function validation POST for request '$validationId' returned $outcome. Reconcile the private claim and receipt before any new request."
    }
    if ($approvedDrift -or $code -notin @(404, 500, 502, 503, 504)) { throw }
    Start-Sleep -Seconds 20
  }
}
if (-not $accepted) { throw 'Validation trigger did not become available within ten minutes.' }

$deadline = (Get-Date).AddMinutes($TimeoutMinutes)
while ((Get-Date) -lt $deadline) {
  try {
    if ($VerifyMaester300Report) {
      $response = Invoke-WebRequest -Method GET -Uri $receiptUrl -Headers (New-CandidateBlobHeaders) -MaximumRedirection 0 -MaximumRetryCount 0 -ErrorAction Stop
      if ($response.StatusCode -ne 200) { throw 'assessment.candidateReceiptInvalid' }
      $receipt = ConvertFrom-MaesterCandidateReceipt -Json $response.Content
    } else {
      $receipt = Invoke-RestMethod -Method GET -Uri $receiptUrl -Headers $blobHeaders -ErrorAction Stop
    }
    Assert-MaesterValidationReceipt -Receipt $receipt -ValidationId $validationId -RequireApprovedDrift:$approvedDrift | Out-Null
    if (-not $VerifyMaester300Report -and $receipt.PSObject.Properties['assessmentMode']?.Value -ceq 'Maester300Candidate') {
      throw 'Candidate reports require explicit digest readback before validation can succeed.'
    }
    $result = [pscustomobject]@{
      ValidationPassed = $true
      ExecutionComplete = $true
      FunctionAppName = $FunctionAppName
      FinalStatus = 'Succeeded'
      ValidationId = $validationId.ToString('D')
      InvocationId = $receipt.invocationId
      SubscriptionId = $SubscriptionId
      ResourceGroupName = $ResourceGroupName
      CompletedAt = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ($VerifyMaester300Report) {
      # Receipt polling alone retries 404s. A missing destination is a failed
      # readback even when the Function wrote a Succeeded receipt.
      try {
        $digest = Assert-MaesterCandidateReportReadback -Receipt $receipt -ValidationId $validationId `
          -StorageAccountName $StorageAccountName -ExpectedWebAppName $CandidateWebAppName -ExpectedWorkloads $CandidateWorkloads -ReadBytes {
            param($Destination, $Uri)
            $headers = if ($Destination -ceq 'webApp') { $armHeaders } else { New-CandidateBlobHeaders }
            $path = [IO.Path]::GetTempFileName()
            try {
              $response = Invoke-WebRequest -Uri $Uri -Method GET -Headers $headers -MaximumRedirection 0 `
                -MaximumRetryCount 0 -ConnectionTimeoutSeconds 60 -OperationTimeoutSeconds 60 -OutFile $path -PassThru -ErrorAction Stop
              if ($response.StatusCode -ne 200 -or ([IO.FileInfo]::new($path)).Length -gt 32MB) {
                throw 'assessment.reportReadbackInvalid'
              }
              return ,[IO.File]::ReadAllBytes($path)
            } finally { [IO.File]::Delete($path) }
          }
      } catch { throw "Candidate report readback failed for request '$validationId'. $($_.Exception.Message)" }
      $result | Add-Member -NotePropertyName ReportSha256 -NotePropertyValue $digest
    }
    Write-Host "Function validation completed for request '$validationId'."
    if ($PassThru) { return $result }
    return
  }
  catch {
    if ((Get-HttpStatusCode $_) -ne 404) { throw }
  }
  Start-Sleep -Seconds 15
}
throw "Function validation request '$validationId' has no completed receipt after $TimeoutMinutes minutes."
