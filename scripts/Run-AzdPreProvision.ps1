[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$TenantId
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Block mail-enabled Maester 3.0.0 promotion before provisioning because effective
# Exchange mailbox scope (RBAC for Applications / ApplicationAccessPolicy) and
# hosted MAIL_SENDER wiring are not established on this candidate.
$preMailRecipient = if ($env:MAIL_RECIPIENT) { $env:MAIL_RECIPIENT.Trim() } else { '' }
$preMailSender = if ($env:MAIL_SENDER) { $env:MAIL_SENDER.Trim() } else { '' }
if (-not [string]::IsNullOrWhiteSpace($preMailRecipient) -or -not [string]::IsNullOrWhiteSpace($preMailSender)) {
  throw ('mail.v3.unsupportedBeforeScopeVerification: Mail-enabled Maester 3.0.0 promotion is blocked before provisioning ' +
    'because effective Exchange mailbox scoping and hosted MAIL_SENDER wiring are not verified on this candidate. ' +
    'Clear MAIL_RECIPIENT and MAIL_SENDER to proceed without mail, or remain on the retained Maester 2.2.0 baseline for mail-enabled deployments.')
}

# Prevent azd up / azd provision from mutating Bicep/ARM role assignments when
# package-only promotion is requested.
$prePackageOnly = ($env:PACKAGE_ONLY -and $env:PACKAGE_ONLY.Trim().ToLowerInvariant() -eq 'true')
$preSkipGrants = ($env:SKIP_GRAPH_GRANT_CHANGES -and $env:SKIP_GRAPH_GRANT_CHANGES.Trim().ToLowerInvariant() -eq 'true')
if ($prePackageOnly -or $preSkipGrants) {
  throw ('consent.packageOnlyMustBypassProvisioning: PACKAGE_ONLY / SKIP_GRAPH_GRANT_CHANGES cannot run through azd up / azd provision ' +
    'because Bicep provisioning evaluates ARM role assignments before postprovision hooks run. ' +
    'Run ./scripts/Promote-FunctionPackageOnly.ps1 directly to promote the Function App package with zero ARM, RBAC, Graph, or Easy Auth writes.')
}

function Get-PreProvisionHttpStatusCode {
  param($ErrorRecord)
  $ex = $ErrorRecord.Exception
  while ($ex) {
    if ($ex.PSObject.Properties['Response'] -and $ex.Response -and $ex.Response.PSObject.Properties['StatusCode']) {
      return [int]$ex.Response.StatusCode
    }
    $ex = $ex.InnerException
  }
  return $null
}

# Inspect any existing Function App's hosted app settings BEFORE Bicep provisioning runs,
# so empty operator env settings cannot silently overwrite a live 2.2.0 MAIL_RECIPIENT.
# Unknown/unreadable host state fails closed without exposing setting values.
$resolvedSubId = if (-not [string]::IsNullOrWhiteSpace($SubscriptionId)) { $SubscriptionId.Trim() } elseif ($env:AZURE_SUBSCRIPTION_ID) { $env:AZURE_SUBSCRIPTION_ID.Trim() } else { '' }
$resolvedEnvName = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME.Trim() } else { '' }
$resolvedRgName = if ($env:AZURE_RESOURCE_GROUP) { $env:AZURE_RESOURCE_GROUP.Trim() } elseif ($resolvedEnvName) { "rg-$resolvedEnvName" } else { '' }
$explicitFunctionName = if ($env:FUNCTION_APP_NAME) { $env:FUNCTION_APP_NAME.Trim() } else { '' }

if (-not [string]::IsNullOrWhiteSpace($resolvedSubId) -and -not [string]::IsNullOrWhiteSpace($resolvedRgName)) {
  $armToken = $null
  try {
    $armToken = & az account get-access-token --subscription $resolvedSubId --resource https://management.azure.com/ --query accessToken -o tsv 2>$null
  }
  catch {
    $armToken = $null
  }
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$armToken)) {
    throw 'mail.v3.hostStateUnverifiable: Could not acquire ARM token to verify existing Function App mail settings before provisioning. Aborting safely without modifying the host.'
  }
  $armHeaders = @{ Authorization = "Bearer $([string]$armToken)" }

  $sitesToInspect = [Collections.Generic.List[string]]::new()
  if (-not [string]::IsNullOrWhiteSpace($explicitFunctionName)) {
    $siteUri = "https://management.azure.com/subscriptions/$resolvedSubId/resourceGroups/$resolvedRgName/providers/Microsoft.Web/sites/${explicitFunctionName}?api-version=2023-12-01"
    try {
      $site = Invoke-RestMethod -Method GET -Uri $siteUri -Headers $armHeaders -ErrorAction Stop
      if ($null -eq $site -or [string]$site.name -ne $explicitFunctionName) {
        throw 'mail.v3.hostStateUnverifiable: Existing Function App lookup returned an unexpected response.'
      }
      $sitesToInspect.Add($explicitFunctionName)
    }
    catch {
      if ((Get-PreProvisionHttpStatusCode $_) -ne 404) {
        throw 'mail.v3.hostStateUnverifiable: Could not verify existing Function App state before provisioning. Aborting safely without exposing values.'
      }
    }
  }
  else {
    $listUri = "https://management.azure.com/subscriptions/$resolvedSubId/resourceGroups/$resolvedRgName/providers/Microsoft.Web/sites?api-version=2023-12-01"
    try {
      $listResp = Invoke-RestMethod -Method GET -Uri $listUri -Headers $armHeaders -ErrorAction Stop
      if ($null -eq $listResp -or -not $listResp.PSObject.Properties['value']) {
        throw 'mail.v3.hostStateUnverifiable: Existing resource group site listing returned an unexpected response.'
      }
      foreach ($candidate in @($listResp.value)) {
        if ($null -eq $candidate -or [string]$candidate.kind -notlike '*functionapp*') { continue }
        $tags = if ($candidate.PSObject.Properties['tags']) { $candidate.tags } else { $null }
        $isMaesterFunc = ($null -ne $tags -and
          $tags.PSObject.Properties['workload'] -and [string]$tags.workload -eq 'maester' -and
          $tags.PSObject.Properties['solution'] -and [string]$tags.solution -eq 'function-app')
        if ($isMaesterFunc -and -not [string]::IsNullOrWhiteSpace([string]$candidate.name)) {
          $sitesToInspect.Add([string]$candidate.name)
        }
      }
    }
    catch {
      if ((Get-PreProvisionHttpStatusCode $_) -ne 404) {
        throw 'mail.v3.hostStateUnverifiable: Could not inspect existing Function Apps in resource group before provisioning. Aborting safely without exposing values.'
      }
    }
  }

  foreach ($existingSiteName in @($sitesToInspect | Select-Object -Unique)) {
    $settingsUri = "https://management.azure.com/subscriptions/$resolvedSubId/resourceGroups/$resolvedRgName/providers/Microsoft.Web/sites/$existingSiteName/config/appsettings/list?api-version=2023-12-01"
    $settingsResp = $null
    try {
      $settingsResp = Invoke-RestMethod -Method POST -Uri $settingsUri -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
    }
    catch {
      throw "mail.v3.hostStateUnverifiable: Could not read hosted app settings for existing Function App '$existingSiteName' before provisioning. Aborting safely without exposing values."
    }
    if ($null -eq $settingsResp -or -not $settingsResp.PSObject.Properties['properties'] -or $null -eq $settingsResp.properties) {
      throw "mail.v3.hostStateUnverifiable: Hosted app settings response for existing Function App '$existingSiteName' was incomplete. Aborting safely without exposing values."
    }
    $props = $settingsResp.properties
    $hostMailRecip = if ($props.PSObject.Properties['MAIL_RECIPIENT'] -and $null -ne $props.MAIL_RECIPIENT) { ([string]$props.MAIL_RECIPIENT).Trim() } else { '' }
    $hostMailSender = if ($props.PSObject.Properties['MAIL_SENDER'] -and $null -ne $props.MAIL_SENDER) { ([string]$props.MAIL_SENDER).Trim() } else { '' }
    if (-not [string]::IsNullOrWhiteSpace($hostMailRecip) -or -not [string]::IsNullOrWhiteSpace($hostMailSender)) {
      throw ("mail.v3.existingHostMailBlocked: Existing Function App '$existingSiteName' has mail notification settings configured on the host. " +
        'Blocking Maester 3.0.0 provisioning so empty operator settings cannot overwrite live 2.2.0 mail configuration. (Setting values intentionally omitted.)')
    }
  }
}

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force

Invoke-MaesterPreProvision `
  -SolutionName 'function-app' `
  -SubscriptionId $SubscriptionId `
  -TenantId $TenantId `
  -Location $env:AZURE_LOCATION
