$global:tick = 0
$global:attempted = $false
$global:armSubscriptionChecked = $false
$global:requestId = $null
$root = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
Microsoft.PowerShell.Core\Import-Module (Join-Path $root 'scripts/FunctionValidation.Core.psm1') -Force
function Import-Module { param($Name, [switch]$Force) }
function Get-Date {
  $global:tick++
  return ([datetime]'2026-10-03T00:00:00Z').AddSeconds(10 * $global:tick)
}
function Start-Sleep { param($Seconds) }
function Get-AzCliSubscriptionContext {
  param($SubscriptionId, $TenantId)
  Write-Host 'tenant-context-requested'
  if ($TenantId -ne '22222222-2222-4222-8222-222222222222') { throw 'Unexpected validation tenant.' }
  return @{ id = '11111111-1111-4111-8111-111111111111'; tenantId = $TenantId }
}
function az {
  $global:LASTEXITCODE = 0
  return 'synthetic-token'
}
function Throw-Http404 {
  $errorValue = [Exception]::new('simulated 404')
  $errorValue | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = 404 })
  throw $errorValue
}
function Invoke-WebRequest {
  param(
    $Uri, $Method, $Headers, $Body, [switch]$UseBasicParsing, $ErrorAction,
    $MaximumRedirection, $MaximumRetryCount, $ConnectionTimeoutSeconds, $OperationTimeoutSeconds
  )
  if ($Method -eq 'HEAD') {
    if ($env:VALIDATION_TEST_MODE -eq 'collision') { return [pscustomobject]@{ StatusCode = 200 } }
    if ($env:VALIDATION_TEST_MODE -in @('forbidden', 'approved-forbidden')) {
      $errorValue = [Exception]::new('synthetic storage response body')
      $errorValue | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = 403 })
      throw $errorValue
    }
    Throw-Http404
  }
  if ($Method -eq 'POST' -and $Uri -like '*/admin/functions/MaesterValidationTrigger') {
    Write-Host 'trigger-post-attempted'
    $global:requestId = ($Body | ConvertFrom-Json).input
    if ($env:VALIDATION_TEST_MODE -like 'single-*') {
      if (-not $global:armSubscriptionChecked) { throw 'Single attempt lacked a fresh ARM subscription check.' }
      if ($MaximumRedirection -ne 0 -or $MaximumRetryCount -ne 0 -or
          $ConnectionTimeoutSeconds -ne 60 -or $OperationTimeoutSeconds -ne 60 -or $ErrorAction -ne 'Stop') {
        throw 'Single attempt lacked explicit transport controls.'
      }
      if ($env:VALIDATION_TEST_MODE -eq 'single-response-lost') {
        throw 'simulated response lost after provider accepted the request'
      }
      if ($env:VALIDATION_TEST_MODE -eq 'single-unexpected-status') {
        return [pscustomobject]@{ StatusCode = 200 }
      }
      if ($env:VALIDATION_TEST_MODE -match '^single-http-(\d{3})$') {
        $errorValue = [Exception]::new('simulated response with private body')
        $errorValue | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = [int]$Matches[1] })
        throw $errorValue
      }
    }
    if ($env:VALIDATION_TEST_MODE -eq 'legacy-retry' -and -not $global:attempted) {
      if ($ErrorAction -ne 'Stop' -or $null -ne $MaximumRedirection -or $null -ne $MaximumRetryCount) {
        throw 'Legacy transport behavior changed.'
      }
      $global:attempted = $true
      Throw-Http404
    }
    if ($env:VALIDATION_TEST_MODE -like 'approved*') {
      if (-not $global:armSubscriptionChecked) { throw 'Approved request lacked a fresh ARM subscription check.' }
      if (-not $global:requestId.StartsWith('approved-drift:', [StringComparison]::Ordinal)) {
        throw 'Approved request lacked the explicit approved mode.'
      }
      $global:requestId = $global:requestId.Substring('approved-drift:'.Length)
    }
    $parsed = [guid]::Empty
    if (-not [guid]::TryParse($global:requestId, [ref]$parsed)) { throw 'No GUID trigger input.' }
    if ($env:VALIDATION_TEST_MODE -eq 'approved-uncertain') {
      if ($global:attempted) { throw 'Unexpected replay of approved run.' }
      $global:attempted = $true
      Throw-Http404
    }
    return [pscustomobject]@{ StatusCode = 202 }
  }
  throw "Unexpected web request: $Method $Uri"
}
function Invoke-RestMethod {
  param($Uri, $Method, $Headers, $Body, $ContentType, $ErrorAction)
  if ($Uri -eq 'https://management.azure.com/subscriptions/11111111-1111-4111-8111-111111111111?api-version=2022-12-01' -and $Method -eq 'GET') {
    $global:armSubscriptionChecked = $true
    $response = [ordered]@{
      subscriptionId = '11111111-1111-4111-8111-111111111111'
      tenantId = '22222222-2222-4222-8222-222222222222'
      state = 'Enabled'
    }
    switch ($env:VALIDATION_TEST_MODE) {
      { $_ -in @('approved-disabled', 'single-disabled') } { $response.state = 'Disabled' }
      'approved-foreign-tenant' { $response.tenantId = '44444444-4444-4444-8444-444444444444' }
      'approved-foreign-subscription' { $response.subscriptionId = '44444444-4444-4444-8444-444444444444' }
      'approved-missing-state' { $response.Remove('state') }
    }
    return [pscustomobject]$response
  }
  if ($Uri -match '/listkeys\?api-version=') {
    Write-Host 'host-key-requested'
    return [pscustomobject]@{ masterKey = 'synthetic-master-key' }
  }
  if ($Uri -match '/providers/Microsoft.Web/sites/func-test\?api-version=') {
    return [pscustomobject]@{ name = 'func-test'; kind = 'functionapp,linux' }
  }
  if ($Uri -match '/providers/Microsoft.Storage/storageAccounts/sttest\?api-version=') {
    return [pscustomobject]@{ name = 'sttest' }
  }
  if ($Uri -like 'https://sttest.blob.core.windows.net/validation/*.json') {
    Write-Host 'receipt-read-attempted'
    if ($env:VALIDATION_TEST_MODE -in @('missing', 'single-missing')) { Throw-Http404 }
    $receiptId = if ($env:VALIDATION_TEST_MODE -eq 'stale') { [guid]::NewGuid().ToString('D') } else { $global:requestId }
    $state = if ($env:VALIDATION_TEST_MODE -eq 'failed') { 'Failed' } else { 'Succeeded' }
    return [pscustomobject]@{
      schemaVersion = 2
      maesterVersion = '3.0.0'
      validationId = $receiptId
      invocationId = '42418907-3b78-4c2a-8b29-26659755af4c'
      status = $state
      assessmentMode = if ($env:VALIDATION_TEST_MODE -eq 'approved' -or $env:VALIDATION_TEST_MODE -like 'approved-tenant-*') { 'ApprovedDrift' } else { 'Standard' }
    }
  }
  throw "Unexpected REST request: $Method $Uri"
}
$PSStyle.OutputRendering = 'PlainText'
try {
  $env:AZURE_TENANT_ID = '22222222-2222-4222-8222-222222222222'
  $validationParameters = @{ TenantId = '22222222-2222-4222-8222-222222222222' }
  if ($env:VALIDATION_TEST_MODE -like 'approved*') {
    $validationParameters.ApprovedDriftRunId = [guid]'33333333-3333-4333-8333-333333333333'
  }
  if ($env:VALIDATION_TEST_MODE -like 'single-*') { $validationParameters.SingleAttempt = $true }
  switch ($env:VALIDATION_TEST_MODE) {
    'success' { $validationParameters.Remove('TenantId') }
    'approved' { $env:AZURE_TENANT_ID = '44444444-4444-4444-8444-444444444444' }
    'approved-tenant-omitted' { $validationParameters.Remove('TenantId') }
    'approved-tenant-null' { $validationParameters.TenantId = $null }
    'approved-tenant-empty' { $validationParameters.TenantId = '' }
    'approved-tenant-whitespace' { $validationParameters.TenantId = " `t`r`n" }
  }
  $result = & (Join-Path $root 'scripts/Invoke-FunctionValidation.ps1') `
    -SubscriptionId '11111111-1111-4111-8111-111111111111' `
    -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' -StorageAccountName 'sttest' `
    -TimeoutMinutes 1 -PassThru @validationParameters
  $result | ConvertTo-Json -Compress
  exit 0
}
catch {
  Write-Error $_.Exception.Message
  exit 1
}
