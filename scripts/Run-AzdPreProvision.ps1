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

$swaSelection = $env:INCLUDE_STATIC_WEB_APP
if ($swaSelection -eq 'true') {
  if (@($env:INCLUDE_WEB_APP, $env:INCLUDE_CONTAINER_WEB_APP) -contains 'true') {
    throw 'Select only one Maester report viewer before provision.'
  }

  throw 'Function App SWA publication requires the separate trusted publisher. Disable INCLUDE_STATIC_WEB_APP before azd provision.'
}
if ($null -ne $swaSelection -and $swaSelection -ne 'false') {
  throw 'INCLUDE_STATIC_WEB_APP must be true or false.'
}

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force

Invoke-MaesterPreProvision `
  -SolutionName 'function-app' `
  -SubscriptionId $SubscriptionId `
  -TenantId $TenantId `
  -Location $env:AZURE_LOCATION
