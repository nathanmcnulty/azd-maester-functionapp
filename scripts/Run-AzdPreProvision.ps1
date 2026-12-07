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

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force

Invoke-MaesterPreProvision `
  -SolutionName 'function-app' `
  -SubscriptionId $SubscriptionId `
  -TenantId $TenantId `
  -Location $env:AZURE_LOCATION
