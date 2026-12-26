#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

& (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -CheckWizard -RejectStaticWebApp

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreUp.psm1') -Force

Invoke-MaesterPreUp
