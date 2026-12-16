#Requires -Version 7.6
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

# The wizard persists the final azd resource group and provisioning parameters.
Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force
Invoke-MaesterPreProvision -SolutionName 'function-app' -SubscriptionId $SubscriptionId -TenantId $TenantId -Location $env:AZURE_LOCATION

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-Helpers.psm1') -Force
$values = Get-AzdEnvironmentValues -EnvironmentName $env:AZURE_ENV_NAME
$resolvedSubId = [string]$values['AZURE_SUBSCRIPTION_ID']
$resolvedEnvName = [string]$values['AZURE_ENV_NAME']
$resolvedRgName = [string]$values['AZURE_RESOURCE_GROUP']
if ($resolvedSubId -notmatch '^[a-f0-9-]{36}$' -or -not $resolvedEnvName -or $resolvedRgName -notmatch '^[\w.()-]+$' -or
    ($SubscriptionId -and $SubscriptionId -ine $resolvedSubId) -or
    ($env:AZURE_SUBSCRIPTION_ID -and $env:AZURE_SUBSCRIPTION_ID -ine $resolvedSubId) -or
    ($env:AZURE_ENV_NAME -and $env:AZURE_ENV_NAME -cne $resolvedEnvName) -or
    ($env:AZURE_RESOURCE_GROUP -and $env:AZURE_RESOURCE_GROUP -ine $resolvedRgName)) {
  throw 'mail.v3.hostStateUnverifiable: Could not resolve the exact azd provisioning scope.'
}
if (-not [string]::IsNullOrWhiteSpace($values['MAIL_RECIPIENT']) -or
    -not [string]::IsNullOrWhiteSpace($values['MAIL_SENDER'])) {
  throw 'mail.v3.unsupportedBeforeScopeVerification: The azd environment has mail settings configured.'
}

$armToken = & az account get-access-token --subscription $resolvedSubId --resource https://management.azure.com/ --query accessToken -o tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace([string]$armToken)) {
  throw 'mail.v3.hostStateUnverifiable: Could not acquire ARM token to inspect the provisioning target.'
}
$armHeaders = @{ Authorization = "Bearer $armToken" }
$groupPath = "/subscriptions/$resolvedSubId/resourceGroups/$resolvedRgName"
try {
  $group = Invoke-RestMethod -Method GET -Uri "https://management.azure.com${groupPath}?api-version=2021-04-01" -Headers $armHeaders
  if ($group.id -ine $groupPath) { throw 'Unexpected resource group identity.' }
}
catch {
  if ((Get-PreProvisionHttpStatusCode $_) -eq 404) { return }
  throw 'mail.v3.hostStateUnverifiable: Could not verify the provisioning resource group.'
}

# Use the same Bicep functions and canonical resourceGroup().id as main.bicep.
# FUNCTION_APP_NAME is an output from an earlier deployment and has no bearing on this target.
$priorGroupId = $env:MAESTER_PREFLIGHT_RESOURCE_GROUP_ID
$priorEnvironmentName = $env:MAESTER_PREFLIGHT_ENVIRONMENT_NAME
try {
  $env:MAESTER_PREFLIGHT_RESOURCE_GROUP_ID = $group.id
  $env:MAESTER_PREFLIGHT_ENVIRONMENT_NAME = $resolvedEnvName
  $preflightParams = Join-Path (Split-Path $PSScriptRoot -Parent) 'infra/preflight-target.bicepparam'
  $compiled = & az bicep build-params --file $preflightParams --stdout
  if ($LASTEXITCODE -ne 0) { throw 'Bicep parameter evaluation failed.' }
  $parameters = ($compiled | ConvertFrom-Json).parametersJson | ConvertFrom-Json
  $targetName = [string]$parameters.parameters.functionAppName.value
  if ($targetName -notmatch '^func-maester-[a-z2-7]{12}$') { throw 'Unexpected Function App name.' }
}
catch {
  throw 'mail.v3.hostStateUnverifiable: Could not evaluate the Function App name from the Bicep provisioning scope.'
}
finally {
  $env:MAESTER_PREFLIGHT_RESOURCE_GROUP_ID = $priorGroupId
  $env:MAESTER_PREFLIGHT_ENVIRONMENT_NAME = $priorEnvironmentName
}

$siteUri = "https://management.azure.com$groupPath/providers/Microsoft.Web/sites/$targetName"
try {
  $site = Invoke-RestMethod -Method GET -Uri "${siteUri}?api-version=2023-12-01" -Headers $armHeaders
  if ($site.name -ine $targetName -or $site.kind -notlike '*functionapp*') { throw 'Unexpected Function App identity.' }
}
catch {
  if ((Get-PreProvisionHttpStatusCode $_) -eq 404) { return }
  throw 'mail.v3.hostStateUnverifiable: Could not verify the exact Function App provisioning target.'
}

try {
  $settings = Invoke-RestMethod -Method POST -Uri "$siteUri/config/appsettings/list?api-version=2023-12-01" -Headers $armHeaders -Body '{}' -ContentType 'application/json'
  $props = $settings.properties
  if ($props -isnot [pscustomobject]) { throw 'Invalid app settings response.' }
}
catch {
  throw "mail.v3.hostStateUnverifiable: Could not read hosted app settings for '$targetName' before provisioning."
}
foreach ($setting in 'MAIL_RECIPIENT', 'MAIL_SENDER') {
  if ($props.PSObject.Properties[$setting] -and -not [string]::IsNullOrWhiteSpace($props.$setting)) {
    throw "mail.v3.existingHostMailBlocked: Existing Function App '$targetName' has mail notification settings. Provisioning would overwrite those settings."
  }
}
