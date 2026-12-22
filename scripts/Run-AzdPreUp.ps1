#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-Helpers.psm1') -Force
& (Join-Path $PSScriptRoot 'Assert-FunctionViewerSelection.ps1') -AzdValues (Get-AzdEnvironmentValues -EnvironmentName $env:AZURE_ENV_NAME) -RejectStaticWebApp

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreUp.psm1') -Force

Invoke-MaesterPreUp
