#Requires -Version 7.6
param([Parameter(Mandatory)][string]$App, [Parameter(Mandatory)][string]$Workspace)
$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$App/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_PACK_HOME = "$Workspace/packs"
Import-Module "$App/Modules/Pester/6.2.0/Pester.psd1"
Import-Module "$App/Modules/Maester/3.0.0/Maester.psd1"
. "$App/MaesterTimerTrigger/Maester300Assessment.ps1"
$catalog = @(Get-Maester300Catalog -ModuleBase (Get-Module Maester).ModuleBase)
if ($catalog.Count -ne 914) { throw 'Unexpected native catalog.' }
$pack = @(Get-MtPack -Id 'maester.zero-trust-assessment')
if ($pack.Count -ne 1 -or -not $pack[0].BuiltIn -or $pack[0].Status -cne 'Ready' -or $pack[0].Tests -le 0) {
  throw 'The packaged Zero Trust pack was not discovered.'
}

$global:ArmProbes = 0
& (Get-Module Maester) {
  function script:Get-MgContext {
    [pscustomobject]@{
      TenantId = '11111111-1111-4111-8111-111111111111'
      ClientId = '22222222-2222-4222-8222-222222222222'
      AuthType = 'AppOnly'
      Environment = 'Global'
      Account = ''
      Scopes = @('Policy.Read.All')
    }
  }
  function script:Invoke-MtGraphRequest {
    param($RelativeUri)
    switch ($RelativeUri) {
      'organization' { @{ id = '11111111-1111-4111-8111-111111111111'; displayName = 'Offline fixture' } }
      'subscribedSkus' { return }
      default { throw 'Unexpected Graph read.' }
    }
  }
  function script:Get-AzContext { @{Subscription = @{Id = '33333333-3333-4333-8333-333333333333'}} }
  function script:Invoke-AzRestMethod {
    [CmdletBinding()]param($Method,$Path)
    if ($Method -cne 'GET' -or $Path -cne 'subscriptions?api-version=2022-12-01') { throw 'Unexpected ARM read.' }
    $global:ArmProbes++
    @{StatusCode = 200; Content = '{"value":[]}'}
  }
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Send-MtMail','Install-MtPack','Restore-MtPack') {
    Set-Item "function:script:$command" { throw 'Offline fixture forbids transport.' }
  }
}

# Intercept at the final invocation boundary. Do not add any ID filters.
function Invoke-SelectionProbe {
  param($Parameters, $Capture)
  if ($Parameters.ContainsKey('TestId') -or $Parameters.ContainsKey('IncludePreview') -or
      $Parameters.ContainsKey('IncludeLongRunning') -or $Parameters.Config.Count -ne 1) { throw 'Selection overridden.' }
  $actual = [Collections.Generic.HashSet[string]]::new([string[]]$Parameters.ExcludeTestId, [StringComparer]::Ordinal)
  if ($actual.Count -ne $Parameters.ExcludeTestId.Count -or -not $actual.SetEquals([string[]]$expectedIds)) {
    throw "Wrong exclusions for mask $mask."
  }
  if ($mask -in 0,1,2,4,7) {
    $plan = Maester\Invoke-Maester @Parameters -DryRun
    $native = @($plan.Tests | Where-Object Format -CEQ 'Native')
    $excluded = @($native | Where-Object ReasonCode -CEQ 'ExcludedById')
    $preview = @($native | Where-Object ReasonCode -CEQ 'Preview').Count
    $long = @($native | Where-Object ReasonCode -CEQ 'LongRunning').Count
    $mixed = ($native | Where-Object Id -CEQ 'MT.1056').ReasonCode
    $azure = ($native | Where-Object Id -CEQ 'CIS.M365.9.1.1').ReasonCode
    $expectedAzure = if ($mask -band 1) { 'DryRun' } else { 'ExcludedById' }
    $expectedLong = if ($mask -band 2) { 18 } else { 16 }
    if ($native.Count -ne 914 -or -not $actual.SetEquals([string[]]$excluded.Id) -or $preview -ne 41 -or
        $long -ne $expectedLong -or $mixed -cne $expectedAzure -or $azure -cne $expectedAzure) {
      throw "Plan mismatch mask=$mask native=$($native.Count) exclusions=$($excluded.Count) Preview=$preview LongRunning=$long mixed=$mixed Azure=$azure"
    }
    Write-Host "DryRun mask=$mask Preview=$preview LongRunning=$long mixed=$mixed Azure=$azure"
  }
  throw 'fixture.selectionVerified'
}
Set-Alias Invoke-Maester300Engine Invoke-SelectionProbe
foreach ($mask in 0..7) {
  $enabled = @(
    if ($mask -band 1) { 'Azure' }
    if ($mask -band 2) { 'ExchangeOnline'; 'SecurityCompliance' }
    if ($mask -band 4) { 'Teams' }
  )
  $expectedIds = @(foreach ($entry in $catalog) {
    if ($entry.Id -ceq 'MT.1060' -or
        (-not ($mask -band 1) -and 'Azure' -cin $entry.Service) -or
        (-not ($mask -band 2) -and ('ExchangeOnline' -cin $entry.Service -or 'SecurityCompliance' -cin $entry.Service)) -or
        (-not ($mask -band 4) -and 'Teams' -cin $entry.Service)) { $entry.Id }
  })
  $folder = New-Item -ItemType Directory -Path "$Workspace/plan-$mask"
  try {
    Invoke-Maester300Assessment -OutputDirectory $folder.FullName -EnabledWorkloads $enabled -ExpectedTenantId '11111111-1111-4111-8111-111111111111'
    throw 'Probe unexpectedly returned.'
  } catch {
    if ($_.Exception.Message -cne 'fixture.selectionVerified') { throw }
  }
  Write-Host "Selection mask=$mask excluded=$($expectedIds.Count) verified"
}
if (-not $global:ArmProbes) { throw 'The synthetic subscription-visible ARM context was not probed.' }
Write-Host "ARM fixture probes=$global:ArmProbes"
