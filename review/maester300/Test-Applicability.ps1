#Requires -Version 7.6
param([Parameter(Mandatory)][string]$App, [Parameter(Mandatory)][string]$Archive,
      [Parameter(Mandatory)][string]$Workspace)
if ($MyInvocation.InvocationName -eq '.') { throw 'Run this fixture in a separate pwsh process.' }
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$Workspace = (New-Item -ItemType Directory -Path "$Workspace/synthetic-review").FullName
$env:PSModulePath = "$App/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_PACK_HOME = "$Workspace/packs"
Import-Module "$App/Modules/Maester/3.0.0/Maester.psd1"
. "$PSScriptRoot/Applicability.ps1"
$catalog = @(Get-Maester300Catalog (Get-Module Maester).ModuleBase)
$profilePath = "$PSScriptRoot/profile.v1.json"
$profile = Get-Content -Raw -LiteralPath $profilePath | ConvertFrom-Json
$digest = (Get-FileHash -LiteralPath $profilePath).Hash.ToLowerInvariant()
$run = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa'
$options = @{ Directory = $Workspace; RunId = $run; Mask = 0; Archive = $Archive
  SyntheticLicense = [string[]]($catalog.License -split '&' | Sort-Object -Unique) }

function Assert-Blocked($Name, [scriptblock]$Action, $Pattern) {
  try { $null = & $Action } catch {
    if ($_.Exception.Message -notlike $Pattern) { throw }
    Write-Host "BLOCKED $Name"
    return
  }
  throw "Unexpected acceptance of $Name"
}

function Write-Fixture($Path, $Value) {
  [IO.File]::WriteAllText($Path, (ConvertTo-Json -InputObject $Value -Depth 8 -Compress))
  return (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant()
}

function New-Fixture($Scope) {
  $decisions = @(foreach ($control in $profile.controls) {
    $id = $control.id
    $action = $control.allowedDispositions[0]
    $target = 'None'
    if ($id -ceq 'CISA.MS.EXO.2.1') { $action = 'Successor'; $target = 'Synthetic.001' }
    $proof = [Text.Encoding]::UTF8.GetBytes("Synthetic evidence for $id")
    [IO.File]::WriteAllBytes("$Workspace/$id.proof", $proof)
    $record = @{
      schema = 'manual-review.v1'; scope = $Scope; runId = $run; id = $id; disposition = $action
      target = $target; assessor = 'fixture-checker'; artifactRef = "fixture-$id"; artifactSha256 = Get-ReviewDigest $proof
      finding = if ($id -ceq 'CISA.MS.EXO.14.4') { 'Gap' } else { 'Met' }
    }
    @{ id = $id; state = 'Approved'; approvalRef = "synthetic-$id"; disposition = $action
       target = $target; evidenceSha256 = Write-Fixture "$Workspace/$id.json" $record }
  })
  @{ schema = 'owner-decisions.v1'; profileSha256 = $digest; scope = $Scope; runId = $run
     owner = 'fixture-owner'; decisions = $decisions }
}

$packetPath = "$Workspace/decisions.json"
$packet = New-Fixture 'function90-mask0'
$null = Write-Fixture $packetPath $packet
Assert-Blocked 'no opt-in' { New-ApplicabilityReviewPlan @options } 'review.optIn'
Assert-Blocked 'self-asserted owner' { New-ApplicabilityReviewPlan @options -OptIn } 'review.unapproved'

# Substitute only the empty trust function in this disposable test process.
$fixturePins = @{}
function Get-ReviewOwnerPins { return $fixturePins }
function Set-FixturePacket($PacketValue) {
  $fixturePins["function90-mask$($options.Mask)/$run"] = @{
    Digest = Write-Fixture $packetPath $PacketValue
    Owner = 'fixture-owner'; Successors = @{ 'CISA.MS.EXO.2.1' = 'Synthetic.001' }
  }
}
Set-FixturePacket $packet
$plan = New-ApplicabilityReviewPlan @options -OptIn
Write-Host "Locked native plan $($plan.Controls.Count), exclusions $($plan.ExcludeTestId.Count)"

function New-Projection($Rows) {
  $result = [ordered]@{ TenantId = '11111111-1111-4111-8111-111111111111'; SchemaVersion = '2.1'; CatalogVersion = '3.0.0'; Selection = [pscustomobject]@{ DryRun = $false }
    ExecutedAt = [datetime]'2026-01-01Z'; RunMetadata = [pscustomobject]@{ RunId = $run }
    Tests = $Rows; TotalCount = $Rows.Count }
  foreach ($status in 'Passed','Failed','Investigate','Skipped','NotRun','Error') {
    $result["$($status)Count"] = $Rows.Where({ $_.Result -ceq $status }).Count
  }
  [pscustomobject]$result
}

function New-Observation($Expected) {
  $capture = @{ RunId = $run; Controls = @{}; Families = @{}; Outcomes = @{}
    Excluded = [Collections.Generic.HashSet[string]]::new([string[]]$Expected.ExcludeTestId, [StringComparer]::Ordinal) }
  $rows = @(foreach ($entry in $catalog) {
    $id = $entry.Id
    $decision = $Expected.Controls[$id].Clone()
    $capture.Controls[$id] = $decision
    $parent = if ($entry.InstanceSource) { $id }
    $instance = $null
    $status = $decision.Disposition
    if ($status -ceq 'Run') {
      $status = if ($id -ceq 'MT.1068') { 'Failed' } else { 'Passed' }
      if ($entry.InstanceSource) {
        $instance = "$id.synthetic"
        $capture.Families[$id] = @{ Complete = $true; Empty = $false; Ids = @($instance) }
        $id = $instance
      }
    }
    $capture.Outcomes[$id] = @{ Result = $status; Reason = $decision.Reason }
    [pscustomobject]@{ Id = $id; Format = 'Native'; Source = $entry.Source; ScriptBlockFile = $entry.File
      ErrorRecord = @(); Diagnostics = @(); ParentId = $parent; InstanceId = $instance; Result = $status; ReasonCode = $decision.Reason }
  })
  foreach ($id in 'FUNCTION.3001','FUNCTION.3002') {
    $rows += [pscustomobject]@{ Id = $id; Format = 'Pester'; ErrorRecord = @(); Result = 'Passed'; ReasonCode = $null }
  }
  @{ ProfileSha256 = $Expected.ProfileSha256; PacketSha256 = $Expected.PacketSha256
     Capture = $capture; PassThru = New-Projection $rows
     Json = New-Projection @($rows.ForEach({ $_.PSObject.Copy() })) }
}

function Assert-Positive($Expected, $Excluded) {
  if ($Expected.Controls.Count -ne 914 -or $Expected.ExcludeTestId.Count -ne $Excluded -or
      $Expected.CoverageClaim -or -not $Expected.ReviewOnly -or $Expected.Decisions.Count -ne 6 -or
      $Expected.Decisions[1].Finding -cne 'Gap' -or $Expected.ProfileSha256 -cne $digest) { throw 'Bad review' }
  foreach ($id in 'CISA.MS.AAD.5.4','CISA.MS.EXO.14.4','CISA.MS.EXO.16.2','CISA.MS.EXO.17.2','CISA.MS.EXO.2.1','CISA.MS.EXO.8.3') {
    if ($Expected.Controls[$id].Reason -cne 'ExcludedById' -or $Expected.Controls[$id].Disposition -cne 'NotRun' -or
        $id -cnotin $Expected.Decisions.Id) { throw "Missing $id" }
  }
  $count = @($Expected.Controls.Values | Where-Object Disposition -CEQ 'Run').Count
  Write-Host "PASS $($Expected.Scope) native=914 exclusions=$Excluded Run=$count six=NotRun/ExcludedById coverageClaim=false"
}

$observation = New-Observation $plan
Assert-Positive (New-ApplicabilityReviewPlan @options -OptIn -Observation $observation) 207
$plan.Decisions | ForEach-Object { Write-Host "Synthetic $($_.Id) $($_.Disposition) target=$($_.Target) finding=$($_.Finding)" }
function Test-Drift($Name, [scriptblock]$Mutate, $Pattern) {
  $sample = New-Observation $plan
  & $Mutate
  Assert-Blocked $Name { Assert-ReviewObservation $plan $catalog $sample '11111111-1111-4111-8111-111111111111' } $Pattern
}
Test-Drift 'plan control removed' { $sample.Capture.Controls.Remove('MT.1068') } 'review.membership'
Test-Drift 'extra exclusion' { $null = $sample.Capture.Excluded.Add('MT.1068') } 'review.membership'
Test-Drift 'plan disposition changed' { $sample.Capture.Controls['MT.1068'].Disposition = 'NotRun' } 'review.plan/*'
Test-Drift 'wrong run' { $sample.Json.RunMetadata.RunId = 'other' } 'assessment.nativeRunMismatch'
Test-Drift 'changed native source' { $sample.Json.Tests[0].Source = 'Other' } 'assessment.nativeMembershipMismatch'
Test-Drift 'missing decision row' {
  $sample.PassThru = New-Projection @($sample.PassThru.Tests.Where({ $_.Id -cne 'CISA.MS.EXO.14.4' }))
} 'assessment.nativeMembershipMismatch'
Test-Drift 'duplicate result' { $sample.Json = New-Projection ($sample.Json.Tests + $sample.Json.Tests[0]) } '*duplicate*'
Test-Drift 'unknown extra result' {
  $sample.Json = New-Projection ($sample.Json.Tests + [pscustomobject]@{ Id='Extra'; Format='Native'; Result='Passed'; ReasonCode=$null })
} 'assessment.nativeMembershipMismatch'
Test-Drift 'incomplete family' { $sample.Capture.Families[@($sample.Capture.Families.Keys)[0]].Complete = $false } 'assessment.familyExpansionInvalid'
function Set-Outcome($Id, $Status, $Reason) {
  $sample.Capture.Outcomes[$Id] = @{ Result = $Status; Reason = $Reason }
  foreach ($view in 'PassThru','Json') {
    $row = $sample[$view].Tests.Where({ $_.Id -ceq $Id })[0]
    $row.Result = $Status
    $row.ReasonCode = $Reason
    $sample[$view] = New-Projection $sample[$view].Tests
  }
}
Test-Drift 'matching conditional skip' { Set-Outcome 'MT.1068' Skipped TestSkipped } 'assessment.nativeNotExecuted:*'
Test-Drift 'matching exclusion rewritten to skip' { Set-Outcome 'CISA.MS.EXO.14.4' Skipped TestSkipped } 'assessment.nativeOutcomeMismatch'
Test-Drift 'retirement reported passed' { Set-Outcome 'CISA.MS.AAD.5.4' Passed $null } 'assessment.nativeOutcomeMismatch'
Test-Drift 'successor reported executed' { Set-Outcome 'CISA.MS.EXO.2.1' Failed $null } 'assessment.nativeOutcomeMismatch'
Test-Drift 'wrong default exclusion reason' { Set-Outcome 'MT.1060' NotRun Preview } 'assessment.nativeOutcomeMismatch'
Test-Drift 'passed with skip reason' { Set-Outcome 'MT.1068' Passed TestSkipped } 'assessment.unclassifiedFailure'
Test-Drift 'nonordinal reason' { Set-Outcome 'CISA.MS.EXO.16.2' NotRun ('ExcludedById' + [char]0) } 'review.outcome/*'
Test-Drift 'changed origin packet' { $sample.PacketSha256 = 'other' } 'review.membership'
Test-Drift 'contradictory timestamps' { $sample.Json.ExecutedAt = $sample.Json.ExecutedAt.AddSeconds(1) } 'review.membership'
Test-Drift 'masked native errors' { $sample.Json.Tests[0].ErrorRecord = @('error') } 'assessment.unclassifiedFailure'
Test-Drift 'masked diagnostics' { $sample.PassThru.Tests[0].Diagnostics = @('ERROR: failure') } 'assessment.invalidNativeDiagnostics'
Test-Drift 'mis-cased plan key' {
  $item = $sample.Capture.Controls['MT.1068']
  $sample.Capture.Controls.Remove('MT.1068')
  $sample.Capture.Controls['mt.1068'] = $item
} 'review.unknown/*'

function Test-Packet($Name, [scriptblock]$Mutate, $Pattern) {
  # Re-pin even malformed input so semantic validation is exercised beyond the hash check.
  $candidate = New-Fixture 'function90-mask0'
  & $Mutate
  Set-FixturePacket $candidate
  Assert-Blocked $Name { New-ApplicabilityReviewPlan @options -OptIn } $Pattern
}
Test-Packet 'pending owner decision' { $candidate.decisions[0].state = 'Pending' } 'review.decision/*'
Test-Packet 'unexpected owner' { $candidate.owner = 'other' } 'review.packet'
Test-Packet 'wrong profile version digest' { $candidate.profileSha256 = 'old' } 'review.packet'
Test-Packet 'stale owner run' { $candidate.runId = 'stale' } 'review.packet'
Test-Packet 'other consumer' { $candidate.scope = 'ado' } 'review.packet'
Test-Packet 'extra key' { $candidate.allow = 'all' } 'review.field'
Test-Packet 'unknown ID' { $candidate.decisions[1].id = 'MT.1068' } 'review.decision/*'
Test-Packet 'case drift' { $candidate.decisions[0].id = 'cisa.ms.aad.5.4' } 'review.decision/*'
Test-Packet 'truncated packet' { $candidate.decisions = $candidate.decisions[0..4] } 'review.packet'
Test-Packet 'extra disposition' { $candidate.decisions += $candidate.decisions[0] } 'review.packet'
Test-Packet 'unknown disposition' { $candidate.decisions[1].disposition = 'Conditional' } 'review.decision/*'
Test-Packet 'duplicate decision' { $candidate.decisions[1] = $candidate.decisions[0] } 'review.decision/*'
Test-Packet 'unreviewed successor' { $candidate.decisions[4].target = 'Other.001' } 'review.successor/*'
Test-Packet 'retirement of stable control' { $candidate.decisions[2].disposition = 'Retirement' } 'review.decision/*'
Test-Packet 'unresolved deprecation' { $candidate.decisions[0].disposition = 'Manual' } 'review.decision/*'
Test-Packet 'missing owner reference' { $candidate.decisions[1].Remove('approvalRef') } 'review.missingField'
Test-Packet 'blank reference' { $candidate.decisions[1].approvalRef = ' ' } 'review.value'
Test-Packet 'manual evidence swapped' { $candidate.decisions[0].evidenceSha256 = $candidate.decisions[1].evidenceSha256 } 'review.digest'
Test-Packet 'modified artifact' { [IO.File]::AppendAllText("$Workspace/CISA.MS.EXO.16.2.proof", 'extra') } 'review.artifact/*'
Test-Packet 'absent retirement evidence' { [IO.File]::Move("$Workspace/CISA.MS.AAD.5.4.json", "$Workspace/missing") } '*ReadAllBytes*'
function Set-ManualFixture([scriptblock]$Edit) {
  $path = "$Workspace/CISA.MS.EXO.14.4.json"
  $manual = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json -AsHashtable
  & $Edit
  $candidate.decisions[1].evidenceSha256 = Write-Fixture $path $manual
}
Test-Packet 'self review' { Set-ManualFixture { $manual.assessor = 'FIXTURE-OWNER' } } 'review.evidence/*'
Test-Packet 'unknown finding' { Set-ManualFixture { $manual.finding = 'Waived' } } 'review.evidence/*'
Test-Packet 'cross-run evidence' { Set-ManualFixture { $manual.runId = 'other' } } 'review.evidence/*'
Test-Packet 'cross-control evidence' { Set-ManualFixture { $manual.id = 'CISA.MS.EXO.8.3' } } 'review.evidence/*'
Test-Packet 'reused proof' {
  Set-ManualFixture {
    $content = [IO.File]::ReadAllBytes("$Workspace/CISA.MS.AAD.5.4.proof")
    [IO.File]::WriteAllBytes("$Workspace/CISA.MS.EXO.14.4.proof", $content)
    $manual.artifactSha256 = Get-ReviewDigest $content
  }
} 'review.artifact/*'
$packet = New-Fixture 'function90-mask0'
Set-FixturePacket $packet
[IO.File]::AppendAllText($packetPath, ' ')
Assert-Blocked 'packet changed after approval' { New-ApplicabilityReviewPlan @options -OptIn -Observation $observation } 'review.digest'
$duplicate = '{"schema":"owner-decisions.v1",' + [IO.File]::ReadAllText($packetPath).Substring(1)
[IO.File]::WriteAllText($packetPath, $duplicate)
$fixturePins["function90-mask0/$run"].Digest = (Get-FileHash $packetPath).Hash.ToLowerInvariant()
Assert-Blocked 'duplicate JSON member' { New-ApplicabilityReviewPlan @options -OptIn } '*duplicate*'
Set-FixturePacket $packet
Copy-Item $profilePath "$Workspace/altered.json"
[IO.File]::AppendAllText("$Workspace/altered.json", ' ')
Assert-Blocked 'altered profile' { Read-ReviewDocument "$Workspace/altered.json" $digest } 'review.digest'
$wrong = $options.Clone()
$wrong.Archive = $profilePath
Assert-Blocked 'wrong archive' { New-ApplicabilityReviewPlan @wrong -OptIn } 'review.engine'
$wrong = $options.Clone()
$wrong.SyntheticLicense = @($options.SyntheticLicense.Where({ $_ -cne 'ATP_ENTERPRISE' }))
Assert-Blocked 'missing ATP prerequisite' { New-ApplicabilityReviewPlan @wrong -OptIn } 'assessment.nativePrerequisite:*:LicenseNotFound'
$options.Mask = 7
Assert-Blocked 'unapproved workload change' { New-ApplicabilityReviewPlan @options -OptIn } 'review.unapproved'
$counts = @(201,180,45,24,179,158,22,1)
foreach ($mask in 1..7) {
  $options.Mask = $mask
  Set-FixturePacket (New-Fixture "function90-mask$mask")
  $workloadPlan = New-ApplicabilityReviewPlan @options -OptIn
  Assert-Positive $workloadPlan ($counts[$mask] + 6)
  Assert-ReviewObservation $workloadPlan $catalog (New-Observation $workloadPlan) '11111111-1111-4111-8111-111111111111'
}
Write-Host 'PASS offline review only. No approval or coverage claim.'
