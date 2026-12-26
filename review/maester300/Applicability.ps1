#Requires -Version 7.6
# Offline review only. Nothing here is imported by the Function or ZIP builder.
Import-Module "$PSScriptRoot/../../src/Maester.AssessmentHealth.psm1" -Scope Local
. "$PSScriptRoot/../../scripts/Maester300Assessment.ps1"

function Get-ReviewOwnerPins {
  # Independent trust boundary. No approved packets. No CLI, environment or file override.
  return @{}
}

function Get-ReviewDigest([byte[]]$Bytes) {
  [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Read-ReviewDocument($Path, $ExpectedDigest) {
  $bytes = [IO.File]::ReadAllBytes($Path)
  if (-not [object]::Equals((Get-ReviewDigest $bytes), $ExpectedDigest)) { throw 'review.digest' }
  $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false; MaxDepth = 5 }
  $doc = [Text.Json.JsonDocument]::Parse([ReadOnlyMemory[byte]]$bytes, $options)
  try { $doc.RootElement.Clone() } finally { $doc.Dispose() }
}

# Closed, case-sensitive string records. One array of records is allowed on the packet.
function Read-ReviewFields($Element, [string[]]$Fields) {
  $record = @{}
  $remaining = [Collections.Generic.HashSet[string]]::new($Fields, [StringComparer]::Ordinal)
  foreach ($field in $Element.EnumerateObject()) {
    if (-not $remaining.Remove($field.Name)) { throw 'review.field' }
    if ($field.Name -ceq 'decisions') {
      $record.decisions = @($field.Value.EnumerateArray())
    } else {
      $value = $field.Value.GetString()
      if ($value -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') { throw 'review.value' }
      $record[$field.Name] = $value
    }
  }
  if ($remaining.Count) { throw 'review.missingField' }
  return $record
}

function Read-ReviewDecisions($Directory, $Profile, $Digest, $Scope, $RunId) {
  $pin = (Get-ReviewOwnerPins)["$Scope/$RunId"]
  if (-not $pin) { throw 'review.unapproved' }
  $element = Read-ReviewDocument "$Directory/decisions.json" $pin.Digest
  $packet = Read-ReviewFields $element schema,profileSha256,scope,runId,owner,decisions
  if ($packet.schema -cne 'owner-decisions.v1' -or $packet.profileSha256 -cne $Digest -or
      $packet.scope -cne $Scope -or $packet.runId -cne $RunId -or $packet.owner -cne $pin.Owner -or
      $packet.decisions.Count -ne $Profile.controls.Count) { throw 'review.packet' }

  $references = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $decisions = @(for ($i = 0; $i -lt $Profile.controls.Count; $i++) {
    $control = $Profile.controls[$i]
    $id = $control.id
    $decision = Read-ReviewFields $packet.decisions[$i] id,state,approvalRef,disposition,target,evidenceSha256
    if ($decision.id -cne $id -or $decision.state -cne 'Approved' -or
        $decision.disposition -cnotin $control.allowedDispositions -or
        -not $references.Add($decision.approvalRef)) { throw "review.decision/$id" }
    if ($decision.disposition -ceq 'Successor') {
      if ($decision.target -ceq 'None' -or $decision.target -ieq $id -or
          $decision.target -cne $pin.Successors[$id]) { throw "review.successor/$id" }
    } elseif ($decision.target -cne 'None') { throw "review.target/$id" }

    # File names come only from the pinned profile. Every control needs its own evidence.
    $manual = Read-ReviewDocument "$Directory/$id.json" $decision.evidenceSha256
    $record = Read-ReviewFields $manual schema,scope,runId,id,disposition,target,assessor,artifactRef,artifactSha256,finding
    if ($record.schema -cne 'manual-review.v1' -or $record.scope -cne $Scope -or
        $record.runId -cne $RunId -or $record.id -cne $id -or $record.assessor -ieq $packet.owner -or
        $record.disposition -cne $decision.disposition -or $record.target -cne $decision.target -or
        $record.finding -cnotin 'Met','Gap' -or -not $references.Add($record.artifactRef)) {
      throw "review.evidence/$id"
    }
    $proof = [IO.File]::ReadAllBytes("$Directory/$id.proof")
    if (-not $proof.Length -or $record.artifactSha256 -cne (Get-ReviewDigest $proof) -or
        -not $references.Add($record.artifactSha256)) { throw "review.artifact/$id" }
    [pscustomobject]@{ Id = $id; Disposition = $decision.disposition; Target = $decision.target
      Owner = $packet.owner; ApprovalRef = $decision.approvalRef; EvidenceSha256 = $decision.evidenceSha256
      ArtifactRef = $record.artifactRef; ArtifactSha256 = $record.artifactSha256; Assessor = $record.assessor; Finding = $record.finding }
  })
  [pscustomobject]@{ PacketSha256 = $pin.Digest; Decisions = $decisions }
}

function Get-ReviewNativePlan($Module, $Catalog, $Exclude, $Context, $RunId) {
  # The same private planner as Invoke-Maester 3.0.0. Stop before any test or provider.
  $rows = & $Module {
    param($ids, $tenant, $run)
    $config = Resolve-MtRunConfig -Config @{ Metadata = @{ RunId = $run } }
    $selection = Resolve-MtSelection -RunConfig $config -ExcludeTestId $ids
    $defaults = @('Preview','LongRunning','AD')
    Resolve-MtNativePlan -Test @(Get-MtTestCatalog) -RunConfig $config -TenantContext $tenant -Selection $selection -AutoExcludedTag $defaults -ExcludeTag $defaults
  } $Exclude $Context $RunId
  $capture = @{
    Controls = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    Excluded = [Collections.Generic.HashSet[string]]::new([string[]]$Exclude, [StringComparer]::Ordinal)
  }
  foreach ($row in $rows) {
    $capture.Controls.Add($row.Test.Id, @{
      Source = $row.Test.Source; File = $row.Test.File; InstanceSource = $row.Test.InstanceSource
      ExactlyNamed = $row.ExactlyNamed; Disposition = $row.Disposition; Reason = $row.ReasonCode
    })
  }
  Assert-Maester300Plan $Catalog $capture
  return $capture
}

function New-ApplicabilityReviewPlan {
  [CmdletBinding()]
  param(
    [switch]$OptIn,
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$Archive,
    [Parameter(Mandatory)][guid]$RunId,
    [Parameter(Mandatory)][ValidateRange(0,7)][int]$Mask,
    [Parameter(Mandatory)][AllowEmptyCollection()][string[]]$SyntheticLicense,
    $Observation
  )
  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'
  if (-not $OptIn -or $RunId -eq [guid]::Empty) { throw 'review.optIn' }
  $digest = '1fb5c39464cafa2cc9a527c2cb8fb9c0eefb5da385f72d28bef3e8e67735ea79'
  $root = Read-ReviewDocument "$PSScriptRoot/profile.v1.json" $digest
  $profile = ConvertFrom-Json -InputObject $root.GetRawText()
  if ($profile.schema -cne 'maester-applicability/v1' -or $profile.version -cne '1.0.0' -or
      $profile.controls.Count -ne 6) { throw 'review.profile' }
  $scope = "function90-mask$Mask"
  $run = $RunId.ToString('D')
  $approval = Read-ReviewDecisions $Directory $profile $digest $scope $run

  $module = @(Get-Module Maester)
  if ($module.Count -ne 1 -or $module[0].Version.ToString() -cne $profile.maester -or
      (Get-FileHash -LiteralPath $Archive).Hash -ine $profile.packageSha256 -or
      (Get-FileHash -LiteralPath "$($module[0].ModuleBase)/Maester.TestCatalog.json").Hash -ine $profile.catalogSha256 -or
      (Get-FileHash -LiteralPath "$($module[0].ModuleBase)/Maester.psm1").Hash -ine $profile.engineSha256) {
    throw 'review.engine'
  }
  $catalog = @(Get-Maester300Catalog $module[0].ModuleBase)
  $enabled = @(
    if ($Mask -band 1) { 'Azure' }
    if ($Mask -band 2) { 'ExchangeOnline'; 'SecurityCompliance' }
    if ($Mask -band 4) { 'Teams' }
  )
  $context = [pscustomobject]@{
    Platform = 'Linux'
    Services = [pscustomobject]@{
      Graph = $true; ActiveDirectory = $false; AzureDevOps = $false; GitHub = $false; SharePointOnline = $false
      Azure = 'Azure' -cin $enabled; Teams = 'Teams' -cin $enabled
      ExchangeOnline = 'ExchangeOnline' -cin $enabled; SecurityCompliance = 'SecurityCompliance' -cin $enabled
    }
    Licenses = [pscustomobject]@{ State = 'Known'; ServicePlanNames = $SyntheticLicense; ServicePlanIds = @(); SkuIds = @() }
  }
  $original = @(Get-Maester300Exclusions $catalog $enabled)
  $before = Get-ReviewNativePlan $module[0] $catalog $original $context $run
  foreach ($control in $profile.controls) {
    $item = $before.Controls[$control.id]
    $entry = $catalog.Where({ $_.Id -ceq $control.id }, 'First')[0]
    if ($item.Disposition -cne $profile.eligibility.disposition -or $item.InstanceSource -or
        $item.File -cne $control.file -or $entry.FunctionName -cne $control.functionName -or
        $entry.Lifecycle -cne $control.lifecycle) {
      throw "review.ineligible/$($control.id)"
    }
  }
  $exclude = $original + $profile.controls.id
  $after = Get-ReviewNativePlan $module[0] $catalog $exclude $context $run
  foreach ($id in $before.Controls.Keys) {
    if ($id -cin $profile.controls.id) {
      if ($after.Controls[$id].Disposition -cne $profile.expected.disposition -or
          $after.Controls[$id].Reason -cne $profile.expected.reasonCode) { throw "review.exclusion/$id" }
      continue
    }
    foreach ($key in 'Disposition','Reason') {
      if (-not [object]::Equals($before.Controls[$id][$key], $after.Controls[$id][$key])) { throw "review.delta/$id" }
    }
  }
  $plan = [pscustomobject]@{
    ReviewOnly = $true; CoverageClaim = $false; RunId = $run; Scope = $scope
    ProfileSha256 = $digest; PacketSha256 = $approval.PacketSha256; Decisions = $approval.Decisions
    EnabledWorkloads = $enabled; ExcludeTestId = $exclude; Controls = $after.Controls
  }
  if ($PSBoundParameters.ContainsKey('Observation')) {
    Assert-ReviewObservation $plan $catalog $Observation '11111111-1111-4111-8111-111111111111'
  }
  return $plan
}

# Internal check against the freshly planned set. Never infer applicability from a skip.
function Assert-ReviewObservation($Plan, $Catalog, $Observation, $ExpectedTenantId) {
  $capture = $Observation.Capture
  $exclusions = [Collections.Generic.HashSet[string]]::new([string[]]$Plan.ExcludeTestId, [StringComparer]::Ordinal)
  if (-not [object]::Equals($capture.RunId, $Plan.RunId) -or
      -not [object]::Equals($Observation.ProfileSha256, $Plan.ProfileSha256) -or
      -not [object]::Equals($Observation.PacketSha256, $Plan.PacketSha256) -or
      $capture.Excluded.Count -ne $exclusions.Count -or -not $exclusions.SetEquals([string[]]$capture.Excluded) -or
      $capture.Controls.Count -ne $Plan.Controls.Count -or
      $Observation.PassThru.ExecutedAt -ne $Observation.Json.ExecutedAt) { throw 'review.membership' }
  foreach ($id in $capture.Controls.Keys) {
    if (-not $Plan.Controls.ContainsKey($id)) { throw "review.unknown/$id" }
    foreach ($key in 'Source','File','InstanceSource','ExactlyNamed','Disposition','Reason') {
      if (-not [object]::Equals($Plan.Controls[$id][$key], $capture.Controls[$id][$key])) {
        throw "review.plan/$id"
      }
    }
  }
  foreach ($family in $capture.Families.Values) {
    if (-not [object]::Equals($family.Complete, $true) -or $family.Empty -isnot [bool] -or
        $family.Ids -isnot [array] -or $family.Empty -ne ($family.Ids.Count -eq 0)) {
      throw 'assessment.familyExpansionInvalid'
    }
  }
  foreach ($view in 'PassThru','Json') {
    $decoded = ConvertFrom-Maester300Evidence $Observation[$view] $view -ExpectedTenantId $ExpectedTenantId
    Assert-Maester300Native $decoded.Rows $Catalog $capture $decoded.RunId
    foreach ($id in $Plan.Controls.Keys) {
      $decision = $Plan.Controls[$id]
      if ($decision.Disposition -ceq 'Run') { continue }
      $row = $decoded.Rows[$id]
      if (-not [object]::Equals($row.ReasonCode, $decision.Reason) -or
          -not [object]::Equals($row.Result, $decision.Disposition)) { throw "review.outcome/$id" }
    }
    $null = Get-Maester300Coverage $decoded.Rows $Plan.EnabledWorkloads $Catalog
    foreach ($id in 'FUNCTION.3001','FUNCTION.3002') {
      $row = $decoded.Rows[$id]
      if (-not [object]::Equals($row.Id, $id) -or $row.Format -cne 'Pester' -or $row.Result -cne 'Passed' -or
          $null -ne $row.ReasonCode) { throw 'review.integrity' }
    }
    foreach ($row in $decoded.Rows.Values) {
      Assert-MaesterAssessmentRowHealth -Row $row -Format $row.Format
    }
  }
}
