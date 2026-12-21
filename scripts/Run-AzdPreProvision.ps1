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

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-Helpers.psm1') -Force
& (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -AzdValues (Get-AzdEnvironmentValues)

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreProvision.psm1') -Force

Invoke-MaesterPreProvision `
  -SolutionName 'function-app' `
  -SubscriptionId $SubscriptionId `
  -TenantId $TenantId `
  -Location $env:AZURE_LOCATION

# The legacy wizard can change the saved App Service choice.
& (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -AzdValues (Get-AzdEnvironmentValues)
