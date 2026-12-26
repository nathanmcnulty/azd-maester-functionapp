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

Write-Warning 'Function provisioning pauses the weekly timer for new and existing deployments. If you only need a consent review and want to keep the current schedule, stop before provisioning and run Setup-PostDeploy.ps1 -GraphPermissionReviewOnly. Resume scheduling explicitly after verifying the active deployment. See docs/function-graph-permissions.md.'
$viewer = & (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -CheckWizard -RejectStaticWebApp -PassThru

$preProvision = Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-PreProvision.psm1') -Force -PassThru
$options = @{
  SolutionName = 'function-app'
  SubscriptionId = $SubscriptionId
  TenantId = $TenantId
  Location = $env:AZURE_LOCATION
}

if ($viewer -ceq 'INCLUDE_CONTAINER_WEB_APP') {
  # The pinned wizard persists several settings before returning. Check its
  # actual boolean answer in a child scope for this invocation only.
  $wizard = $preProvision.NestedModules | Where-Object Name -CEQ 'Maester-UpWizard'
  & $wizard {
    param($entryPoint, $options)
    $readChoice = Get-Command Read-BoolChoice -CommandType Function -ErrorAction Stop
    function Read-BoolChoice {
      param($Prompt)
      $answer = & $readChoice -Prompt $Prompt @args
      if ($Prompt -ceq 'Include Web App?' -and $answer) {
        throw 'Choose only one report viewer. Disable Caddy before selecting App Service.'
      }
      return $answer
    }
    & $entryPoint @options
  } $preProvision.ExportedCommands['Invoke-MaesterPreProvision'] $options
}
else {
  Invoke-MaesterPreProvision @options
}

# The legacy wizard can change the saved App Service choice.
& (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -CheckWizard -RejectStaticWebApp
