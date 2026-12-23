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
  [string]$CandidateWebAppName,
  [string[]]$CandidateWorkloads = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$approvedDrift = $PSBoundParameters.ContainsKey('ApprovedDriftRunId')
if (($VerifyMaester300Report -and ($approvedDrift -or -not $SingleAttempt)) -or
    ($CandidateWorkloads.Count -gt 0 -and -not $VerifyMaester300Report) -or
    ($CandidateWebAppName -and (-not $VerifyMaester300Report -or $CandidateWebAppName -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9-]{0,59}$'))) {
  throw 'Candidate report verification requires a single-attempt ordinary validation and an exact optional Web App name.'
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

if ($VerifyMaester300Report) {
  if ($site.name -isnot [string] -or $site.kind -isnot [string] -or 'functionapp' -notin $site.kind.Split(',') -or
      $storage.name -isnot [string] -or $site.id -isnot [string] -or -not [string]::Equals($site.id, $sitePath.Split('?')[0], [StringComparison]::OrdinalIgnoreCase) -or
      $storage.id -isnot [string] -or -not [string]::Equals($storage.id, $storagePath.Split('?')[0], [StringComparison]::OrdinalIgnoreCase)) {
    throw 'assessment.invalidReadbackTarget'
  }
  $seenWorkloads = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($workload in $CandidateWorkloads) {
    if ([Array]::IndexOf(@('ExchangeOnline', 'SecurityCompliance', 'Teams', 'Azure'), $workload) -lt 0 -or -not $seenWorkloads.Add($workload)) {
      throw 'assessment.invalidExpectedWorkloads'
    }
  }
}
if ($CandidateWebAppName) {
  $webPath = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/${CandidateWebAppName}?api-version=2023-12-01"
  $web = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$webPath" -Headers $armHeaders -MaximumRedirection 0 -ErrorAction Stop
  if ($web.name -isnot [string] -or $web.name -cne $CandidateWebAppName -or
      $web.id -isnot [string] -or -not [string]::Equals($web.id, $webPath.Split('?')[0], [StringComparison]::OrdinalIgnoreCase) -or
      $web.kind -isnot [string] -or 'app' -notin $web.kind.Split(',') -or 'functionapp' -in $web.kind.Split(',')) {
    throw 'assessment.invalidReadbackTarget'
  }
}

$storageToken = & az account get-access-token --subscription $SubscriptionId --resource https://storage.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($storageToken)) { throw 'Could not acquire storage token for validation.' }
$blobHeaders = @{ Authorization = "Bearer $storageToken"; 'x-ms-version' = '2021-12-02' }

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
  Invoke-WebRequest -Method HEAD -Uri $receiptUrl -Headers $blobHeaders -UseBasicParsing -ErrorAction Stop | Out-Null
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
$keys = Invoke-RestMethod -Method POST -Uri "https://management.azure.com$keysPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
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
    $selected = Invoke-RestMethod -Method GET -Uri $subscriptionUri -Headers $armHeaders -ErrorAction Stop
    if (-not $selected -or -not $selected.PSObject.Properties['subscriptionId'] -or
        -not $selected.PSObject.Properties['tenantId'] -or -not $selected.PSObject.Properties['state'] -or
        $selected.subscriptionId -ne $SubscriptionId -or $selected.tenantId -ne $TenantId -or $selected.state -cne 'Enabled') {
      throw 'The selected ARM subscription must match the approved tenant and be Enabled.'
    }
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
      $response = Invoke-WebRequest -Method GET -Uri $receiptUrl -Headers $blobHeaders -MaximumRedirection 0 -MaximumRetryCount 0 -ErrorAction Stop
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
            $headers = if ($Destination -ceq 'webApp') { $armHeaders } else { $blobHeaders }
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
