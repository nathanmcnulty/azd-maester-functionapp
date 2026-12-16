#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$EnvironmentName,

  [Parameter(Mandatory = $false)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupObjectId,

  [Parameter(Mandatory = $false)]
  [ValidateSet('Minimal', 'Extended')]
  [string]$PermissionProfile = 'Extended',

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeAzure,

  [Parameter(Mandatory = $false)]
  [ValidateSet('FC1', 'B1')]
  [string]$Plan,

  [Parameter(Mandatory = $false)]
  [string]$RetainPackagePath
)

# Unambiguous no-provisioning, no-permission-write Function App package promotion entry point.
# Bypasses azd provision / Bicep (which would evaluate ARM role assignments) and delegates
# directly to Setup-PostDeploy.ps1 -PackageOnly while preserving existing cleanup ownership journals.

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$setupArgs = @{
  PackageOnly       = $true
  PermissionProfile = $PermissionProfile
}
if ($SubscriptionId) { $setupArgs['SubscriptionId'] = $SubscriptionId }
if ($EnvironmentName) { $setupArgs['EnvironmentName'] = $EnvironmentName }
if ($ResourceGroupName) { $setupArgs['ResourceGroupName'] = $ResourceGroupName }
if ($TenantId) { $setupArgs['TenantId'] = $TenantId }
if ($SecurityGroupObjectId) { $setupArgs['SecurityGroupObjectId'] = $SecurityGroupObjectId }
if ($PSBoundParameters.ContainsKey('IncludeExchange')) { $setupArgs['IncludeExchange'] = $IncludeExchange }
if ($PSBoundParameters.ContainsKey('IncludeTeams')) { $setupArgs['IncludeTeams'] = $IncludeTeams }
if ($PSBoundParameters.ContainsKey('IncludeAzure')) { $setupArgs['IncludeAzure'] = $IncludeAzure }
if ($Plan) { $setupArgs['Plan'] = $Plan }
if ($RetainPackagePath) { $setupArgs['RetainPackagePath'] = $RetainPackagePath }

& (Join-Path $PSScriptRoot 'Setup-PostDeploy.ps1') @setupArgs
