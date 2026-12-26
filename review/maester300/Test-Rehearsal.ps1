#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}\z')][string]$ExpectedArtifactSha256,
      [Parameter(Mandatory)][string]$Zip, [Parameter(Mandatory)][string]$Archive,
      [Parameter(Mandatory)][string]$Workspace, [switch]$SyntheticAuthority)
if ($MyInvocation.InvocationName -eq '.' -or -not $SyntheticAuthority) { throw 'Use an isolated synthetic test process.' }
trap { Write-Host $_.ScriptStackTrace; break }
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/Rehearsal.ps1"
$directory = (New-Item -Type Directory "$Workspace/decisions").FullName
$folder = (New-Item -Type Directory "$Workspace/results").FullName
$files = @{ Directory = $directory; Archive = $Archive; Zip = $Zip; Folder = $folder }
$profile = Get-Content -Raw "$PSScriptRoot/profile.v1.json" | ConvertFrom-Json
$expected = [ordered]@{
  runId = [guid]::NewGuid().ToString('D')
  validationId = [guid]::NewGuid().ToString('D')
  invocationId = [guid]::NewGuid().ToString('D')
  tenantId = '11111111-1111-4111-8111-111111111111'
  subscriptionId = '33333333-3333-4333-8333-333333333333'
  resourceGroup = 'offline-rg'; functionApp = 'fixture-function'; slot = 'fixture'
  deploymentId = [guid]::NewGuid().ToString('D')
  artifactSha256 = $ExpectedArtifactSha256
  mask = 1; workloads = @('Azure')
  storage = 'syntheticstorage'; webApp = 'synthetic-web'
}
$scope = $expected | ConvertTo-Json | ConvertFrom-Json -AsHashtable
$run = $expected.runId
function Write-SyntheticRecord($Path, $Value) {
  $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $Value -Depth 8 -Compress))
  $hash = Get-ReviewDigest $bytes
  [IO.File]::WriteAllBytes($Path, $bytes)
  return $hash
}
function New-SyntheticPin($Case = 'Positive') {
  # Fixture issuer alone prepares the registry after the reservation. The reader
  # has no file, switch or parameter for accepting an applicant's digest.
  $binding = Get-RehearsalHash $expected
  $digest = '1fb5c39464cafa2cc9a527c2cb8fb9c0eefb5da385f72d28bef3e8e67735ea79'
  $decisions = @(foreach ($control in $profile.controls) {
    $id = $control.id
    $action = $control.allowedDispositions[0]
    $target = 'None'
    $successor = 'None'
    if ($id -ceq 'CISA.MS.EXO.2.1') { $action = 'Successor'; $target = 'Synthetic.001'; $successor = 'Passed' }
    $proof = [ordered]@{
      schema = 'synthetic-outcome.v1'; scopeSha256 = $binding; runId = $run; id = $id
      disposition = $action; target = $target; manualOutcome = 'Met'; successorOutcome = $successor
    }
    if ($id -ceq 'CISA.MS.EXO.14.4' -and $Case -ceq 'MissingManual') { $proof.Remove('manualOutcome') }
    if ($action -ceq 'Successor') {
      switch ($Case) {
        MissingSuccessor { $proof.Remove('successorOutcome') }
        FailedSuccessor { $proof.successorOutcome = 'Failed' }
        OtherTarget { $proof.target = 'Synthetic.002' }
        OtherRun { $proof.runId = $expected.invocationId }
        OtherScope { $proof.scopeSha256 = 'other' }
      }
    }
    $record = [ordered]@{
      schema = 'manual-review.v1'; scope = 'function90-mask1'; runId = $run; id = $id
      disposition = $action; target = $target; assessor = 'fixture-checker'; artifactRef = "fixture-$id"
      artifactSha256 = Write-SyntheticRecord "$directory/$id.proof" $proof
      finding = if ($Case -ceq 'Gap' -and $id -ceq 'CISA.MS.EXO.14.4') { 'Gap' } else { 'Met' }
    }
    [ordered]@{ id = $id; state = 'Approved'; approvalRef = "synthetic-$id"; disposition = $action
      target = $target; evidenceSha256 = Write-SyntheticRecord "$directory/$id.json" $record }
  })
  $packet = [ordered]@{ schema = 'owner-decisions.v1'; profileSha256 = $digest; scope = 'function90-mask1'
    runId = $run; owner = 'fixture-owner'; decisions = $decisions }
  [ordered]@{
    ScopeSha256 = $binding; ProfileSha256 = $digest
    Digest = Write-SyntheticRecord "$directory/decisions.json" $packet
    Owner = 'fixture-owner'; Successors = @{ 'CISA.MS.EXO.2.1' = 'Synthetic.001' }
    FullPlanSha256 = 'a1ed9fd0cf7140c2a0453f6ebf5cde00108a94b16435061954e3d2b3a05efc8e'
    BoundedPlanSha256 = '237029e7b37af084de68c12bb3b92e8bcca32539805295ea0999d5b0b54e1852'
  }
}

function Assert-Rejected($Name, [scriptblock]$Action, $Pattern) {
  try { $null = & $Action } catch {
    if ($_.Exception.Message -notlike $Pattern) { throw }
    Write-Host "BLOCKED $Name"
    return
  }
  throw "Unexpected acceptance of $Name"
}
$ledger = @{}
Assert-Rejected 'no opt-in' { New-RehearsalReservation $scope $ledger } 'rehearsal.optIn'
Assert-Rejected 'no reservation' { Confirm-RehearsalPermit $scope $files $ledger } 'rehearsal.unreserved'
New-RehearsalReservation $scope $ledger -SyntheticAuthority:$SyntheticAuthority
$registry = New-SyntheticPin
Assert-Rejected 'no trust' { Read-RehearsalPermit $scope $files -SyntheticAuthority } 'rehearsal.unapproved'
function Get-RehearsalPin($RunId) {
  if ([object]::Equals($RunId, $run)) { return $registry }
}

# Each malformed fixture gets a matching independent test pin, so failures
# exercise the evidence rules beyond the top-level digest check.
foreach ($case in 'Gap','MissingManual','MissingSuccessor','FailedSuccessor','OtherTarget','OtherRun','OtherScope') {
  $registry = New-SyntheticPin $case
  $pattern = switch -Wildcard ($case) {
    Gap { 'rehearsal.gap' }
    Missing* { 'review.missingField' }
    default { 'rehearsal.outcome/*' }
  }
  $unused = @{ $run = $ledger[$run].Clone() }
  Assert-Rejected $case { Confirm-RehearsalPermit $scope $files $unused } $pattern
  if ($unused[$run].Phase -cne 'Reserved') { throw 'Bad input authorized a run.' }
}
$registry = New-SyntheticPin
foreach ($field in $expected.Keys) {
  $changed = $expected | ConvertTo-Json | ConvertFrom-Json -AsHashtable
  $changed[$field] = 'changed'
  $pattern = if ($field -ceq 'runId') { 'rehearsal.unapproved' } else { 'rehearsal.scope' }
  Assert-Rejected "different $field" { Read-RehearsalPermit $changed $files -SyntheticAuthority } $pattern
}
$changed = $expected | ConvertTo-Json | ConvertFrom-Json -AsHashtable
$changed.workloads = @('Azure','Teams')
Assert-Rejected 'extra workload' { Read-RehearsalPermit $changed $files -SyntheticAuthority } 'rehearsal.scope'

Assert-Rejected 'reserved workload mismatch' { Confirm-RehearsalPermit $changed $files $ledger } 'rehearsal.scope'
Confirm-RehearsalPermit $scope $files $ledger
$app = "$Workspace/app"
$files.App = $app
$inputBytes = [IO.File]::ReadAllBytes($Zip)
if ((Get-ReviewDigest $inputBytes) -cne $ExpectedArtifactSha256) { throw 'rehearsal.artifact' }
$zipReader = [IO.Compression.ZipArchive]::new([IO.MemoryStream]::new($inputBytes, $false))
try { [IO.Compression.ZipFileExtensions]::ExtractToDirectory($zipReader, $app) } finally { $zipReader.Dispose() }
$ledger[$run].Tree = Get-RehearsalTreeHash $app
$ledger[$run].Archive = Get-RehearsalFileHash $Archive
if ($ledger[$run].Archive -cne $profile.packageSha256 -or
    (Get-RehearsalFileHash "$app/Modules/Maester/3.0.0/Maester.psm1") -cne $profile.engineSha256 -or
    (Get-RehearsalFileHash "$app/MaesterTimerTrigger/Maester300Assessment.ps1") -cne
      '7c4ba2d48a8e0c4ddc13e97f5d82d8a84f0ee8bffd33b67b97464c28e528dfc2') { throw 'rehearsal.package' }
$env:PSModulePath = "$app/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_PACK_HOME = "$Workspace/packs"
Import-Module "$app/Modules/Pester/6.2.0/Pester.psd1"
Import-Module "$app/Modules/Maester/3.0.0/Maester.psd1"
Import-Module "$app/Maester.AssessmentHealth.psm1" -Force
. "$app/MaesterTimerTrigger/Maester300Assessment.ps1"
$attempts = [Collections.Generic.List[string]]::new()
& (Get-Module Maester) {
  param($Attempts)
  $script:OfflineAttempts = $Attempts
  foreach ($command in 'Invoke-WebRequest','Invoke-RestMethod','Invoke-MgGraphRequest','Connect-MgGraph','Send-MtMail','Install-MtPack','Restore-MtPack') {
    Set-Item "function:script:$command" -Value {
      $script:OfflineAttempts.Add($MyInvocation.MyCommand.Name)
      throw 'Maester transport is forbidden in the offline fixture.'
    }
  }
} $attempts
$catalog = @(Get-Maester300Catalog (Get-Module Maester).ModuleBase)
$batch = Invoke-ReservedAssessment $scope $files $catalog $ledger
if ($attempts.Count -or -not $global:AzureContextChecks) { throw 'Unexpected fixture transport or missing context.' }
$staged = New-StagedPublication $scope $batch

# Fork only the test ledger before commit. Each attempt consumes its copy and
# has to reject without making even one destination visible.
function Test-LateChange($Name, [scriptblock]$Change, [scriptblock]$Restore, $Pattern) {
  $trial = @{ $run = $ledger[$run].Clone() }
  try {
    & $Change
    Assert-Rejected $Name { Publish-Rehearsal $scope $files $catalog $trial $batch $staged } $Pattern
    if ($trial[$run].ContainsKey('Published')) { throw "Leaked publication for $Name" }
  } finally { & $Restore }
}
$other = $expected.invocationId
Test-LateChange 'late tenant' { $scope.tenantId = $other } { $scope.tenantId = $expected.tenantId } 'rehearsal.scope'
Test-LateChange 'late deployment' { $scope.deploymentId = $other } { $scope.deploymentId = $expected.deploymentId } 'rehearsal.scope'
Test-LateChange 'late workload' { $scope.workloads = @() } { $scope.workloads = @('Azure') } 'rehearsal.scope'
Test-LateChange 'late artifact path' { $files.Zip = $Archive } { $files.Zip = $Zip } 'rehearsal.artifact'
$originalPlan = $registry.FullPlanSha256
Test-LateChange 'substituted registry' { $registry.FullPlanSha256 = 'other' } { $registry.FullPlanSha256 = $originalPlan } 'rehearsal.changedAuthority'
Test-LateChange 'plan run' { $batch.Plan.RunId = $other } { $batch.Plan.RunId = $run } 'rehearsal.reservedPlan'
Test-LateChange 'plan membership' { $batch.Plan.Controls['MT.1068'].Disposition = 'NotRun' } {
  $batch.Plan.Controls['MT.1068'].Disposition = 'Run'
} 'rehearsal.reservedPlan'
Test-LateChange 'late manual gap' { $batch.Plan.Decisions[1].Finding = 'Gap' } {
  $batch.Plan.Decisions[1].Finding = 'Met'
} 'rehearsal.reservedPlan'
Test-LateChange 'different actual subscription' { $batch.Trace.SubscriptionId = $other } {
  $batch.Trace.SubscriptionId = $expected.subscriptionId
} 'rehearsal.execution'
Test-LateChange 'different actual tenant' { $batch.Trace.PassThru.TenantId = $other } {
  $batch.Trace.PassThru.TenantId = $expected.tenantId
} 'rehearsal.execution'
Test-LateChange 'actual authority' { $batch.Trace.Json.RunMetadata.RehearsalSha256 = 'other' } {
  $batch.Trace.Json.RunMetadata.RehearsalSha256 = $ledger[$run].Authority
} 'rehearsal.metadata'
Test-LateChange 'actual plan capture' { $batch.Trace.Capture.RunId = $other } {
  $batch.Trace.Capture.RunId = $run
} 'rehearsal.substitution'
Test-LateChange 'actual JSON run' { $batch.Trace.Json.RunMetadata.RunId = $other } {
  $batch.Trace.Json.RunMetadata.RunId = $run
} 'assessment.nativeRunMismatch'
Test-LateChange 'returned HTML' { $batch.Report.ReportBytes[0]++ } { $batch.Report.ReportBytes[0]-- } 'rehearsal.witness'
foreach ($file in 'assessment.json','pester-engine.xml','assessment.html','decisions.json','CISA.MS.EXO.2.1.proof') {
  $path = if ($file -in 'decisions.json','CISA.MS.EXO.2.1.proof') { "$directory/$file" } else { "$folder/$file" }
  $pattern = switch ($file) {
    'decisions.json' { 'review.digest' }
    'CISA.MS.EXO.2.1.proof' { 'review.artifact/*' }
    default { 'rehearsal.witness' }
  }
  $originalBytes = [IO.File]::ReadAllBytes($path)
  Test-LateChange "late $file" { [IO.File]::AppendAllText($path,' ') } {
    [IO.File]::WriteAllBytes($path,$originalBytes)
  } $pattern
}
$receiptPath = $staged.Keys.Where({ $_.Contains('/validation/') })[0]
$originalReceipt = $batch.Receipt
foreach ($value in $run,$expected.validationId,$expected.invocationId,$registry.BoundedPlanSha256,$registry.Digest) {
  Test-LateChange "receipt substitution $value" {
    $batch.Receipt = $originalReceipt.Replace($value, 'other')
    $staged[$receiptPath] = [Text.Encoding]::UTF8.GetBytes($batch.Receipt)
  } {
    $batch.Receipt = $originalReceipt
    $staged[$receiptPath] = [Text.Encoding]::UTF8.GetBytes($originalReceipt)
  } 'rehearsal.receipt'
}
foreach ($part in '/archive/','/latest/','/api/vfs/') {
  $uri = $staged.Keys.Where({ $_.Contains($part) })[0]
  $originalBytes = $staged[$uri]
  Test-LateChange "different $part content" { $staged[$uri] = [byte[]]@(1,2,3) } {
    $staged[$uri] = $originalBytes
  } 'assessment.reportReadbackMismatch:*'
}
Write-Host 'PASS no writes in rejected publication attempts'

Publish-Rehearsal $scope $files $catalog $ledger $batch $staged
Assert-Rejected 'second commit' { Publish-Rehearsal $scope $files $catalog $ledger $batch $staged } 'rehearsal.replay'
Assert-Rejected 'second reservation' { New-RehearsalReservation $scope $ledger -SyntheticAuthority } 'rehearsal.replay'
Assert-Rejected 'synthetic receipt in live verifier' {
  Assert-MaesterValidationReceipt (ConvertFrom-MaesterCandidateReceipt $batch.Receipt) $scope.validationId
} '*unknown status*'
if ($ledger[$run].Published.Count -ne 4) { throw 'Publication missing.' }
[IO.File]::WriteAllText("$Workspace/receipt.json", $batch.Receipt)
Write-Host "PASS reserved run $run with four synthetic destinations and no coverage claim."
