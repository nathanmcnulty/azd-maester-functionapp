#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$OutputPath)

$ErrorActionPreference = 'Stop'
$lock = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../runtime-packages.lock.json') -Raw | ConvertFrom-Json
$maester = @($lock.packages | Where-Object name -CEQ 'Maester')
if ($maester.Count -ne 1) { throw 'Expected one Maester runtime pin.' }
$maester[0].version = '2.2.0'
$maester[0].sha256 = '8C8A9757771177BD89785262E6B38385CF5E5C19BB799E4399E77F6439AD699C'
$lock | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $OutputPath
