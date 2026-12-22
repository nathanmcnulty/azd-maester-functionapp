#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$SubscriptionId,
  [Parameter(Mandatory)][string]$TenantId,
  [Parameter(Mandatory)][string]$ResourceGroupName,
  [Parameter(Mandatory)][string]$FunctionAppName,
  [Parameter(Mandatory)]$ValidationResult
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if ($ValidationResult.ValidationPassed -isnot [bool] -or -not $ValidationResult.ValidationPassed) { return $false }
$request = [guid]::Empty
$invocation = [guid]::Empty
if ($ValidationResult.ExecutionComplete -isnot [bool] -or -not $ValidationResult.ExecutionComplete -or
    $ValidationResult.FinalStatus -cne 'Succeeded' -or
    $ValidationResult.SubscriptionId -isnot [string] -or $ValidationResult.SubscriptionId -ine $SubscriptionId -or
    $ValidationResult.ResourceGroupName -isnot [string] -or $ValidationResult.ResourceGroupName -ine $ResourceGroupName -or
    $ValidationResult.FunctionAppName -isnot [string] -or $ValidationResult.FunctionAppName -ine $FunctionAppName -or
    $ValidationResult.ValidationId -isnot [string] -or -not [guid]::TryParse($ValidationResult.ValidationId, [ref]$request) -or $request -eq [guid]::Empty -or
    $ValidationResult.InvocationId -isnot [string] -or -not [guid]::TryParse($ValidationResult.InvocationId, [ref]$invocation) -or $invocation -eq [guid]::Empty) {
  throw 'The Function schedule requires a correlated successful validation for the exact deployment.'
}

$target = @('--subscription', $SubscriptionId, '--resource-group', $ResourceGroupName, '--name', $FunctionAppName)
$setting = 'AzureWebJobs.MaesterTimerTrigger.Disabled'
$null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
& az functionapp config appsettings set @target --settings "$setting=false" --only-show-errors --output none
if ($LASTEXITCODE -ne 0) { throw 'The Function schedule setting could not be updated.' }
$readback = & az functionapp config appsettings list @target --query "[?name=='$setting'].value" --only-show-errors --output json
if ($LASTEXITCODE -ne 0) { throw 'The Function schedule setting could not be verified.' }
$values = ConvertFrom-Json -InputObject ($readback -join "`n") -NoEnumerate
if ($values -isnot [array] -or $values.Count -ne 1 -or $values[0] -isnot [string] -or $values[0] -cne 'false') {
  throw 'The Function schedule setting could not be verified.'
}
return $true
