#Requires -Version 7.6
# Review process only. The packaged worker never imports this file.
. "$PSScriptRoot/Applicability.ps1"
Import-Module "$PSScriptRoot/../../scripts/FunctionValidation.Core.psm1" -Scope Local

function Get-RehearsalPin($RunId) { return $null }

function Get-RehearsalHash($Value) {
  $json = ConvertTo-Json -InputObject $Value -Depth 12 -Compress -WarningAction Stop
  Get-ReviewDigest ([Text.Encoding]::UTF8.GetBytes($json))
}

function Get-RehearsalFileHash($Path) {
  (Get-FileHash -LiteralPath $Path -ErrorAction Stop).Hash.ToLowerInvariant()
}

function Read-RehearsalPermit($Scope, $Files, [switch]$SyntheticAuthority) {
  if (-not $SyntheticAuthority) { throw 'rehearsal.optIn' }
  $pin = Get-RehearsalPin $Scope.runId
  if (-not $pin) { throw 'rehearsal.unapproved' }
  # Use an exact ordered JSON tuple. No GUID normalization, omitted defaults or workload inference.
  if (-not [object]::Equals($pin.ScopeSha256, (Get-RehearsalHash $Scope)) -or
      $Scope.workloads -isnot [array] -or $Scope.workloads.Count -ne 1 -or
      -not [object]::Equals($Scope.workloads[0], 'Azure') -or $Scope.mask -ne 1) { throw 'rehearsal.scope' }
  if ($Scope.artifactSha256 -cne (Get-RehearsalFileHash $Files.Zip)) { throw 'rehearsal.artifact' }
  $profile = Read-ReviewDocument "$PSScriptRoot/profile.v1.json" $pin.ProfileSha256
  $reservedKey = "function90-mask1/$($Scope.runId)"
  function Get-ReviewOwnerPins { @{ $reservedKey = $pin } }
  $approval = Read-ReviewDecisions $Files.Directory (ConvertFrom-Json $profile.GetRawText()) $pin.ProfileSha256 'function90-mask1' $Scope.runId
  foreach ($decision in $approval.Decisions) {
    if ($decision.Finding -cne 'Met') { throw 'rehearsal.gap' }
    $proof = Read-ReviewDocument "$($Files.Directory)/$($decision.Id).proof" $decision.ArtifactSha256
    $row = Read-ReviewFields $proof schema,scopeSha256,id,runId,disposition,target,manualOutcome,successorOutcome
    $expected = if ($decision.Disposition -ceq 'Successor') { 'Passed' } else { 'None' }
    if ($row.schema -cne 'synthetic-outcome.v1' -or $row.scopeSha256 -cne $pin.ScopeSha256 -or
        $row.id -cne $decision.Id -or $row.runId -cne $Scope.runId -or $row.disposition -cne $decision.Disposition -or
        $row.target -cne $decision.Target -or $row.manualOutcome -cne 'Met' -or $row.successorOutcome -cne $expected) {
      throw "rehearsal.outcome/$($decision.Id)"
    }
  }
  return $pin
}

function Get-NativePlanHash($Controls) {
  $ids = [string[]]$Controls.Keys
  [array]::Sort($ids, [StringComparer]::Ordinal)
  $rows = @(foreach ($id in $ids) {
    $item = $Controls[$id]
    [ordered]@{ id = $id; source = $item.Source; file = $item.File; instance = $item.InstanceSource
      named = $item.ExactlyNamed; disposition = $item.Disposition; reason = $item.Reason }
  })
  Get-RehearsalHash $rows
}

function New-RehearsalPlan($Scope, $Files, $Pin, $Catalog) {
  $reservedKey = "function90-mask1/$($Scope.runId)"
  function Get-ReviewOwnerPins { @{ $reservedKey = $Pin } }
  $options = @{
    Directory = $Files.Directory; RunId = $Scope.runId; Archive = $Files.Archive; Mask = $Scope.mask
    SyntheticLicense = [string[]]($Catalog.License -split '&' | Sort-Object -Unique)
  }
  $full = New-ApplicabilityReviewPlan @options -OptIn
  # Only the fixture may bound bodies. Keep the six in scope until the profile is applied.
  $keep = @('MT.1068','MT.1069','MT.1070','MT.1024','MT.1059','CIS.M365.9.1.1','MT.1033','DISA.V-267303')
  $candidates = $keep + $full.Decisions.Id
  $exclude = @($Catalog.Id.Where({ $_ -cnotin $candidates })) + $full.Decisions.Id
  $context = [pscustomobject]@{
    Platform = 'Linux'
    Services = [pscustomobject]@{ Graph = $true; Azure = $true; ActiveDirectory = $false }
    Licenses = [pscustomobject]@{ State = 'Known'; ServicePlanNames = @('EXCHANGE_DLP'); ServicePlanIds = @(); SkuIds = @() }
  }
  $bounded = Get-ReviewNativePlan (Get-Module Maester) $Catalog $exclude $context $Scope.runId
  foreach ($id in $candidates) {
    foreach ($key in 'Disposition','Reason') {
      if (-not [object]::Equals($bounded.Controls[$id][$key], $full.Controls[$id][$key])) { throw "rehearsal.bound/$id" }
    }
  }
  $fullDigest = Get-NativePlanHash $full.Controls
  $boundedDigest = Get-NativePlanHash $bounded.Controls
  if ($fullDigest -cne $Pin.FullPlanSha256 -or $boundedDigest -cne $Pin.BoundedPlanSha256) {
    throw "rehearsal.plan/$fullDigest/$boundedDigest"
  }
  $full.Controls = $bounded.Controls
  $full.ExcludeTestId = $exclude
  return $full
}

function Invoke-RehearsalAdapter($Plan, $Folder, $Trace, $Authority, $ExpectedTenantId) {
  # The fixture installs in-module synthetic responses, then calls the original
  # packaged Invoke-Maester300Engine. Keep both aliases local to this invocation.
  . "$PSScriptRoot/../../tests/fixtures/LockedFunction300.ps1"
  $Scenario = 'CandidateAzureCoverage'
  $CoreModulesOnly = $true
  function Get-ReservedExclusions($Catalog, $EnabledWorkloads) {
    if ($EnabledWorkloads.Count -ne 1 -or $EnabledWorkloads[0] -cne 'Azure') { throw 'rehearsal.workloads' }
    $Plan.ExcludeTestId
  }
  function Invoke-ReservedEngine($Parameters, $Capture) {
    if ($Trace.Count -or $Capture.Controls.Count -or $Capture.Outcomes.Count -or $Capture.Families.Count -or
        -not [object]::Equals($Parameters.Config.Metadata.RunId, $Capture.RunId) -or
        -not $Capture.Excluded.SetEquals([string[]]$Plan.ExcludeTestId) -or
        $Parameters.ExcludeTestId.Count -ne $Capture.Excluded.Count -or
        -not $Capture.Excluded.SetEquals([string[]]$Parameters.ExcludeTestId)) { throw 'rehearsal.engineInput' }
    # The adapter allocates a private nonce. Bind both unused slots exactly once,
    # before the engine sees either. Never rewrite a result or a planned row.
    $Parameters.Config.Metadata.RunId = $Plan.RunId
    $Parameters.Config.Metadata.RehearsalSha256 = $Authority
    $Capture.RunId = $Plan.RunId
    $Trace.Capture = $Capture
    $Trace.PassThru = Invoke-LockedFixture -Options $Parameters -Capture $Capture
    $Trace.Witness = Get-RehearsalWitness $Folder
    return $Trace.PassThru
  }
  Set-Alias Get-Maester300Exclusions Get-ReservedExclusions
  Set-Alias Invoke-Maester300Engine Invoke-ReservedEngine
  Invoke-Maester300Assessment -OutputDirectory $Folder -EnabledWorkloads $Plan.EnabledWorkloads -ExpectedTenantId $ExpectedTenantId
}

function Get-RehearsalWitness($Folder) {
  [ordered]@{
    json = Get-RehearsalFileHash "$Folder/assessment.json"
    nunit3 = Get-RehearsalFileHash "$Folder/pester-engine.xml"
    html = Get-RehearsalFileHash "$Folder/assessment.html"
  }
}

function Get-RehearsalTreeHash($App) {
  $paths = [IO.Directory]::GetFiles($App, '*', [IO.SearchOption]::AllDirectories)
  [array]::Sort($paths, [StringComparer]::Ordinal)
  $files = @(foreach ($path in $paths) {
    [IO.Path]::GetRelativePath($App, $path) + '=' + (Get-ReviewDigest ([IO.File]::ReadAllBytes($path)))
  })
  Get-RehearsalHash $files
}

function New-RehearsalReservation($Scope, $Ledger, [switch]$SyntheticAuthority) {
  if (-not $SyntheticAuthority) { throw 'rehearsal.optIn' }
  if ($Ledger.ContainsKey($Scope.runId)) { throw 'rehearsal.replay' }
  foreach ($field in 'runId','validationId','invocationId','tenantId','subscriptionId','deploymentId') {
    $id = [guid]::Empty
    if (-not [guid]::TryParseExact($Scope[$field], 'D', [ref]$id) -or $id -eq [guid]::Empty -or
        -not [object]::Equals($Scope[$field], $id.ToString('D'))) { throw 'rehearsal.identity' }
  }
  $Ledger.Add($Scope.runId, @{ Phase = 'Reserved'; ScopeSha256 = Get-RehearsalHash $Scope })
}

function Confirm-RehearsalPermit($Scope, $Files, $Ledger) {
  $reservation = $Ledger[$Scope.runId]
  if (-not $reservation -or $reservation.Phase -cne 'Reserved') { throw 'rehearsal.unreserved' }
  if ((Get-RehearsalHash $Scope) -cne $reservation.ScopeSha256) { throw 'rehearsal.scope' }
  $pin = Read-RehearsalPermit $Scope $Files -SyntheticAuthority
  $reservation.Authority = Get-RehearsalHash $pin
  $reservation.Phase = 'Bound'
}

function Assert-ReservedPlan($Scope, $Files, $Plan, $Reservation) {
  $pin = Read-RehearsalPermit $Scope $Files -SyntheticAuthority
  if ((Get-RehearsalHash $pin) -cne $Reservation.Authority) { throw 'rehearsal.changedAuthority' }
  if (-not [object]::Equals($Scope.runId, $Plan.RunId) -or $Plan.Scope -cne 'function90-mask1' -or
      $Plan.PacketSha256 -cne $pin.Digest -or $Plan.ProfileSha256 -cne $pin.ProfileSha256 -or
      (Get-RehearsalHash $Plan.EnabledWorkloads) -cne (Get-RehearsalHash $Scope.workloads) -or
      (Get-NativePlanHash $Plan.Controls) -cne $pin.BoundedPlanSha256 -or
      (Get-RehearsalHash $Plan.Decisions) -cne $Reservation.Decisions -or
      (Get-RehearsalHash $Plan.ExcludeTestId) -cne $Reservation.Exclusions) { throw 'rehearsal.reservedPlan' }
  if ((Get-RehearsalTreeHash $Files.App) -cne $Reservation.Tree -or
      (Get-RehearsalFileHash $Files.Archive) -cne $Reservation.Archive) { throw 'rehearsal.package' }
  return $pin
}

function Assert-RehearsalExecution($Scope, $Files, $Plan, $Trace, $Result, $Catalog, $Pin) {
  if ((Get-RehearsalHash (Get-RehearsalWitness $Files.Folder)) -cne (Get-RehearsalHash $Trace.Witness) -or
      $Trace.Witness.html -cne $Result.ReportSha256 -or
      $Trace.Witness.html -cne (Get-ReviewDigest $Result.ReportBytes)) { throw 'rehearsal.witness' }
  if (-not [object]::Equals($Trace.PassThru.TenantId, $Scope.tenantId) -or
      -not [object]::Equals($Trace.Json.TenantId, $Scope.tenantId) -or
      -not [object]::Equals($Trace.SubscriptionId, $Scope.subscriptionId) -or
      -not [object]::Equals($Trace.Capture.RunId, $Scope.runId) -or
      (Get-NativePlanHash $Trace.Capture.Controls) -cne $Pin.BoundedPlanSha256) { throw 'rehearsal.execution' }
  $authority = Get-RehearsalHash $Pin
  foreach ($view in $Trace.PassThru, $Trace.Json) {
    if (-not [object]::Equals($view.RunMetadata.RehearsalSha256, $authority)) { throw 'rehearsal.metadata' }
  }
  Assert-ReviewObservation $Plan $Catalog $Trace $Scope.tenantId
}

function Invoke-ReservedAssessment($Scope, $Files, $Catalog, $Ledger) {
  $reservation = $Ledger[$Scope.runId]
  if ($reservation.Phase -cne 'Bound') { throw 'rehearsal.replay' }
  $reservation.Phase = 'Running'
  $pin = Read-RehearsalPermit $Scope $Files -SyntheticAuthority
  if ((Get-RehearsalHash $pin) -cne $reservation.Authority) { throw 'rehearsal.changedAuthority' }
  $plan = New-RehearsalPlan $Scope $Files $pin $Catalog
  $reservation.Decisions = Get-RehearsalHash $plan.Decisions
  $reservation.Exclusions = Get-RehearsalHash $plan.ExcludeTestId
  $null = Assert-ReservedPlan $Scope $Files $plan $reservation
  $trace = @{}
  $result = Invoke-RehearsalAdapter $plan $Files.Folder $trace $reservation.Authority $Scope.tenantId
  $trace.Json = Get-Content -Raw -LiteralPath "$($Files.Folder)/assessment.json" | ConvertFrom-Json
  $trace.ProfileSha256 = $plan.ProfileSha256
  $trace.PacketSha256 = $plan.PacketSha256
  $trace.SubscriptionId = & (Get-Module Maester) { (Get-AzContext).Subscription.Id }
  Assert-RehearsalExecution $Scope $Files $plan $trace $result $Catalog $pin

  $name = 'maester-report-' + [datetime]::UtcNow.ToString('yyyy-MM-dd-HHmmss') + '-' + ([guid]$Scope.validationId).ToString('N') + '.html.gz'
  $receipt = [ordered]@{
    schemaVersion = 1; validationId = $Scope.validationId; invocationId = $Scope.invocationId
    status = 'Simulated'; assessmentMode = 'OfflineApplicabilityRehearsal'
    review = [ordered]@{
      synthetic = $true; coverageClaim = $false; scope = $Scope; authoritySha256 = $reservation.Authority
      packetSha256 = $pin.Digest; profileSha256 = $pin.ProfileSha256
      fullPlanSha256 = $pin.FullPlanSha256; boundedPlanSha256 = $pin.BoundedPlanSha256
      captureSha256 = Get-RehearsalHash $trace.Capture
      witnesses = $trace.Witness
    }
    report = [ordered]@{
      sha256 = $result.ReportSha256; storageAccountName = $Scope.storage; archiveBlob = $name
      webAppName = $Scope.webApp; core = $result.Coverage.Core; workloads = $result.Coverage.Workloads
    }
  }
  $json = ConvertTo-Json -InputObject $receipt -Depth 10 -Compress
  $reservation.Receipt = Get-ReviewDigest ([Text.Encoding]::UTF8.GetBytes($json))
  $reservation.Phase = 'Assessed'
  @{ Plan = $plan; Trace = $trace; Report = $result; Receipt = $json }
}

# Prepare all outputs in private memory. Both verification stages finish before
# the single assignment that makes any simulated destination visible.
function New-StagedPublication($Scope, $Batch) {
  $receipt = ConvertFrom-MaesterCandidateReceipt $Batch.Receipt
  $bytes = $Batch.Report.ReportBytes
  $stream = [IO.MemoryStream]::new()
  try {
    $gzip = [IO.Compression.GzipStream]::new($stream, [IO.Compression.CompressionLevel]::Optimal, $true)
    try { $gzip.Write($bytes, 0, $bytes.Length) } finally { $gzip.Dispose() }
    $archive = $stream.ToArray()
  } finally { $stream.Dispose() }
  $origin = "https://$($Scope.storage).blob.core.windows.net"
  $objects = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  $objects.Add("$origin/archive/$($receipt.report.archiveBlob)", $archive)
  $objects.Add("$origin/latest/latest.html", $bytes.Clone())
  $objects.Add("https://$($Scope.webApp).scm.azurewebsites.net/api/vfs/site/wwwroot/index.html", $bytes.Clone())
  $objects.Add("$origin/validation/$($Scope.validationId).json", [Text.Encoding]::UTF8.GetBytes($Batch.Receipt))
  return $objects
}

function Publish-Rehearsal($Scope, $Files, $Catalog, $Ledger, $Batch, $Staged) {
  $reservation = $Ledger[$Scope.runId]
  if (-not $reservation -or $reservation.Phase -cne 'Assessed') { throw 'rehearsal.replay' }
  $reservation.Phase = 'Consumed'
  $pin = Assert-ReservedPlan $Scope $Files $Batch.Plan $reservation
  $path = "https://$($Scope.storage).blob.core.windows.net/validation/$($Scope.validationId).json"
  if ($Staged.Count -ne 4 -or (Get-ReviewDigest $Staged[$path]) -cne $reservation.Receipt -or
      (Get-ReviewDigest ([Text.Encoding]::UTF8.GetBytes($Batch.Receipt))) -cne $reservation.Receipt) {
    throw 'rehearsal.receipt'
  }
  $receipt = ConvertFrom-MaesterCandidateReceipt ([Text.Encoding]::UTF8.GetString($Staged[$path]))
  if ((Get-RehearsalHash $Batch.Trace.Capture) -cne $receipt.review.captureSha256 -or
      (Get-RehearsalHash $Batch.Trace.Witness) -cne (Get-RehearsalHash $receipt.review.witnesses) -or
      $Batch.Report.ReportSha256 -cne $receipt.report.sha256) { throw 'rehearsal.substitution' }
  Assert-RehearsalExecution $Scope $Files $Batch.Plan $Batch.Trace $Batch.Report $Catalog $pin
  $read = { param($name,$uri) return ,$Staged[$uri] }.GetNewClosure()
  # The stored receipt cannot pass the production status/mode gates. Exercise
  # the existing content verifier through a transient in-memory projection.
  $projection = $receipt.PSObject.Copy()
  $projection.status = 'Succeeded'
  $projection.assessmentMode = 'Maester300Candidate'
  $check = @{
    Receipt = $projection; ValidationId = $Scope.validationId; StorageAccountName = $Scope.storage
    ExpectedWebAppName = $Scope.webApp; ExpectedWorkloads = $Scope.workloads; ReadBytes = $read
  }
  $digest = Assert-MaesterCandidateReportReadback @check
  if ($digest -cne $receipt.review.witnesses.html) { throw 'rehearsal.readback' }
  $published = @{}
  foreach ($key in $Staged.Keys) { $published.Add($key, $Staged[$key].Clone()) }
  $reservation.Published = $published
}
