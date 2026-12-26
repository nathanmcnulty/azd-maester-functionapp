#Requires -Version 7.6
function Assert-Maester300Tenant {
  param($ExpectedTenantId, $ReportedTenantId, [string]$Source)
  $expected = [guid]::Empty
  if ($ExpectedTenantId -isnot [string] -or -not [guid]::TryParseExact($ExpectedTenantId, 'D', [ref]$expected) -or
      $expected -eq [guid]::Empty -or -not [StringComparer]::OrdinalIgnoreCase.Equals($ExpectedTenantId, $expected.ToString('D')) -or
      $ReportedTenantId -isnot [string] -or -not [StringComparer]::OrdinalIgnoreCase.Equals($ReportedTenantId, $ExpectedTenantId)) {
    throw "assessment.tenantMismatch:$Source"
  }
}

function ConvertFrom-Maester300Evidence {
  param($Evidence, [string]$Source, [Parameter(Mandatory)]$ExpectedTenantId)

  if ($null -eq $Evidence -or $Evidence.GetType() -ne [System.Management.Automation.PSCustomObject]) {
    throw "Maester 3.0 $Source evidence root must be a PSCustomObject."
  }
  $selection = $Evidence.Selection
  if ($null -eq $selection -or $selection.GetType() -ne [System.Management.Automation.PSCustomObject]) {
    throw "Maester 3.0 $Source Selection must be a PSCustomObject."
  }
  $tests = $Evidence.Tests
  if ($tests -isnot [array] -or $tests.Rank -ne 1) {
    throw "Maester 3.0 $Source Tests must be a rank-one array."
  }

  $ordinal = [StringComparer]::Ordinal
  if ($Evidence.SchemaVersion -isnot [string] -or -not $ordinal.Equals($Evidence.SchemaVersion, '2.1') -or
      $Evidence.CatalogVersion -isnot [string] -or -not $ordinal.Equals($Evidence.CatalogVersion, '3.0.0') -or
      $selection.DryRun -isnot [bool] -or $selection.DryRun -or
      $Evidence.ExecutedAt -isnot [datetime]) {
    throw "Maester 3.0 $Source returned invalid or failed assessment metadata."
  }

  $tenant = $Evidence.PSObject.Properties['TenantId']
  if (-not $ordinal.Equals(${tenant}?.Name, 'TenantId')) { throw "assessment.tenantMismatch:$Source" }
  Assert-Maester300Tenant $ExpectedTenantId $tenant.Value $Source

  $formats = [Collections.Generic.HashSet[string]]::new([string[]]@('Native', 'Pester'), $ordinal)
  $executedResults = [Collections.Generic.HashSet[string]]::new([string[]]@('Passed', 'Failed', 'Investigate'), $ordinal)
  $results = [Collections.Generic.HashSet[string]]::new($executedResults, $ordinal)
  $results.UnionWith([string[]]@('Skipped', 'NotRun', 'Error'))
  # Maester 3.0 recounts every emitted row, including skipped and unrun controls.
  $counts = [ordered]@{
    PassedCount = 0
    FailedCount = 0
    InvestigateCount = 0
    SkippedCount = 0
    NotRunCount = 0
    ErrorCount = 0
    TotalCount = $tests.Length
  }
  $rows = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
  $hasExecutedRow = $false
  for ($index = $tests.GetLowerBound(0); $index -le $tests.GetUpperBound(0); $index++) {
    $row = $tests.GetValue($index)
    if ($null -eq $row -or $row.GetType() -ne [System.Management.Automation.PSCustomObject]) {
      throw "Maester 3.0 $Source Tests[$index] must be a PSCustomObject."
    }
    if ($row.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($row.Id) -or
        $row.Format -isnot [string] -or -not $formats.Contains($row.Format) -or
        $row.Result -isnot [string] -or -not $results.Contains($row.Result) -or
        $null -eq $row.PSObject.Properties['ReasonCode'] -or
        ($null -ne $row.ReasonCode -and $row.ReasonCode -isnot [string]) -or
        -not $rows.TryAdd($row.Id, $row)) {
      throw "Maester 3.0 $Source returned an invalid, duplicate, or failed result row."
    }
    $counts["$($row.Result)Count"]++
    $hasExecutedRow = $hasExecutedRow -or $executedResults.Contains($row.Result)
  }
  foreach ($name in $counts.Keys) {
    $property = $Evidence.PSObject.Properties[$name]
    $count = $null
    if ($null -ne $property) { $count = $property.Value }
    if (($count -isnot [int] -and $count -isnot [long]) -or $count -ne $counts[$name]) {
      throw "Maester 3.0 $Source $name must be an integer matching the decoded rows (expected $($counts[$name]))."
    }
  }
  if ($counts.ErrorCount -ne 0) {
    throw "Maester 3.0 $Source returned execution errors."
  }
  if (-not $hasExecutedRow) {
    throw "Maester 3.0 $Source returned no executed controls."
  }

  [pscustomobject]@{ ExecutedAt = $Evidence.ExecutedAt; Rows = $rows; RunId = $Evidence.PSObject.Properties['RunMetadata']?.Value?.RunId }
}

function Get-Maester300Catalog {
  param([string]$ModuleBase)
  $catalogPath = Join-Path $ModuleBase 'Maester.TestCatalog.json'
  $catalogBytes = [IO.File]::ReadAllBytes($catalogPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($catalogBytes)) -cne
      'DC4546EECD832CA249893D7FF64211AA89FFCF7DB6FEF7194CB0300964AAED0A') {
    throw 'assessment.coverageCatalogMismatch'
  }
  $catalog = [Text.Encoding]::UTF8.GetString($catalogBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
  return $catalog.Tests
}

function Get-Maester300Exclusions {
  param($Catalog, [string[]]$EnabledWorkloads)
  $disabled = @('Azure', 'ExchangeOnline', 'SecurityCompliance', 'Teams').Where({ $_ -cnotin $EnabledWorkloads })
  foreach ($entry in $Catalog) {
    if ($entry.Id -ceq 'MT.1060' -or @($entry.Service).Where({ $_ -cin $disabled }, 'First').Count) {
      $entry.Id
    }
  }
}

# Observe the pinned engine only in this invocation's scope. Keep scalar
# evidence before projection, never rerun instance providers or retain objects.
function Invoke-Maester300Engine {
  param($Parameters, $Capture)
  $module = Get-Module Maester
  & $module {
    param($capture, $options)
    $invokePlan = (Get-Command Invoke-MtNativePlan -CommandType Function).ScriptBlock
    $expandFamily = (Get-Command Expand-MtTestFamily -CommandType Function).ScriptBlock
    function Invoke-MtNativePlan {
      param($Plan, $RunConfig, $Selection, $Verbosity)
      if ($RunConfig.Metadata.RunId -cne $capture.RunId -or $capture.Controls.Count) { throw 'assessment.nativeRunMismatch' }
      foreach ($item in $Plan) {
        if ($capture.Excluded.Contains($item.Test.Id) -and
            ($item.Disposition -cne 'NotRun' -or $item.ReasonCode -cne 'ExcludedById')) {
          throw 'assessment.nativeExclusionMismatch'
        }
        if ($item.Test.BuiltIn) {
          $capture.Controls.Add($item.Test.Id, @{
            Source = $item.Test.Source
            File = $item.Test.File
            Disposition = $item.Disposition
            Reason = $item.ReasonCode
            ExactlyNamed = $item.ExactlyNamed
            InstanceSource = $item.Test.InstanceSource
          })
        }
      }
      foreach ($result in (& $invokePlan @PSBoundParameters)) {
        $capture.Outcomes.Add($result.Id, @{ Result = $result.Result; Reason = $result.ReasonCode })
        $result
      }
    }
    function Expand-MtTestFamily {
      param($PlanRow, $Module, $RunConfig, $Selection)
      $expanded = & $expandFamily @PSBoundParameters
      if ($PlanRow.Test.BuiltIn) {
        $parent = $PlanRow.Test.Id
        $ids = [string[]]@(foreach ($instance in $expanded.Instances) { "$parent.$($instance.Id)" })
        # An instance disabled by config, an error or a provider skip must
        # never shrink membership, even if every remaining child passes.
        $empty = $ids.Count -eq 0 -and $expanded.Rows.Count -eq 1 -and
          $expanded.Rows[0].Id -ceq $parent -and $expanded.Rows[0].Result -ceq 'Skipped' -and
          $expanded.Rows[0].ReasonCode -ceq 'NoInstances'
        $capture.Families.Add($parent, @{
          Ids = $ids
          Empty = $empty
          Complete = $empty -or ($ids.Count -gt 0 -and $expanded.Rows.Count -eq 0)
        })
      }
      return $expanded
    }
    Invoke-Maester @options
  } $Capture $Parameters
}

function Assert-Maester300Profile {
  param($Root, $Rows, $File)
  $suite = 'Function candidate package integrity'
  $expected = @{
    'FUNCTION.3001' = 'FUNCTION.3001: The packaged native catalog matches the reviewed Maester release'
    'FUNCTION.3002' = 'FUNCTION.3002: The packaged HTML template matches the reviewed Maester release'
  }
  $ordinal = [StringComparer]::Ordinal
  $assembly = $Root.SelectSingleNode('./test-suite[@type="Assembly"]')
  $fixture = $Root.SelectSingleNode('./test-suite/test-suite[@type="TestFixture"]')
  if ($Root.GetAttribute('result') -cne 'Passed' -or $Root.GetAttribute('testcasecount') -cne '2' -or
      $Root.SelectNodes('.//test-suite').Count -ne 2 -or $Root.SelectNodes('.//test-case').Count -ne 2 -or
      $Root.SelectSingleNode('.//failure | .//reason') -or -not $assembly -or -not $fixture -or
      -not $ordinal.Equals($assembly.GetAttribute('fullname'), $File) -or
      -not $ordinal.Equals($fixture.GetAttribute('fullname'), $suite)) { throw 'assessment.profileMismatch' }
  foreach ($node in $assembly, $fixture) {
    if ($node.GetAttribute('result') -cne 'Passed' -or $node.GetAttribute('passed') -cne '2' -or
        $node.GetAttribute('total') -cne '2') { throw 'assessment.profileMismatch' }
  }
  foreach ($id in $expected.Keys) {
    $name = $expected[$id]
    $cases = @($fixture.SelectNodes('./test-case').Where({ $ordinal.Equals($_.GetAttribute('methodname'), $name) }))
    $row = $Rows[$id]
    if ($cases.Count -ne 1 -or $cases[0].GetAttribute('result') -cne 'Passed' -or
        $cases[0].GetAttribute('runstate') -cne 'Runnable' -or
        -not $ordinal.Equals($cases[0].GetAttribute('fullname'), "$suite.$name") -or
        -not $ordinal.Equals($cases[0].GetAttribute('name'), "$suite.$name") -or
        -not $row -or -not $ordinal.Equals($row.Id, $id) -or -not $ordinal.Equals($row.Name, $name) -or
        $row.Format -cne 'Pester' -or $row.Result -cne 'Passed' -or $null -ne $row.ReasonCode -or
        -not $ordinal.Equals($row.Source, 'Custom') -or -not $ordinal.Equals($row.ScriptBlockFile, $File)) {
      throw 'assessment.profileMismatch'
    }
  }
}

function Assert-Maester300Plan {
  param($Catalog, $Capture)
  $ordinal = [StringComparer]::Ordinal
  if ($Capture.Controls.Count -ne $Catalog.Count) { throw 'assessment.nativePlanMismatch' }
  foreach ($entry in $Catalog) {
    $decision = $Capture.Controls[$entry.Id]
    if (-not $decision -or $decision.ExactlyNamed -or -not $ordinal.Equals($decision.Source, $entry.Source) -or
        -not $ordinal.Equals($decision.File, $entry.File) -or
        -not $ordinal.Equals([string]$decision.InstanceSource, [string]$entry.InstanceSource)) {
      throw 'assessment.nativePlanMismatch'
    }
    $run = $decision.Disposition -ceq 'Run'
    if ($Capture.Excluded.Contains($entry.Id)) {
      if ($decision.Disposition -cne 'NotRun' -or $decision.Reason -cne 'ExcludedById') { throw 'assessment.nativeExclusionMismatch' }
    } elseif ('ActiveDirectory' -cin $entry.Service) {
      # The engine gates disconnected AD before evaluating LongRunning.
      if ($decision.Disposition -cne 'NotRun' -or $decision.Reason -cne 'OptInServiceNotConnected') {
        throw 'assessment.nativePlanMismatch'
      }
    } elseif ($entry.Lifecycle -ceq 'Preview' -or $entry.LongRunning) {
      $reason = if ($entry.Lifecycle -ceq 'Preview') { 'Preview' } else { 'LongRunning' }
      if ($decision.Disposition -cne 'NotRun' -or $decision.Reason -cne $reason) { throw 'assessment.nativeDefaultMismatch' }
    } elseif (-not $run) {
      # Services with no Function switch are outside this pilot. Never
      # reclassify a selected service's missing license or connection as opt-out.
      $outside = @($entry.Service).Where({ $_ -cin 'AzureDevOps','GitHub','SharePointOnline' }).Count
      if (-not $outside -or $decision.Disposition -cne 'Skipped' -or $decision.Reason -cne 'ServiceNotConnected') {
        throw "assessment.nativePrerequisite:$($entry.Id):$($decision.Reason)"
      }
    }
  }
}

function Assert-Maester300Native {
  param($Rows, $Catalog, $Capture, $RunId)
  $ordinal = [StringComparer]::Ordinal
  if (-not $ordinal.Equals($RunId, $Capture.RunId)) { throw 'assessment.nativeRunMismatch' }
  $expected = [Collections.Generic.HashSet[string]]::new($ordinal)
  $families = 0
  foreach ($entry in $Catalog) {
    $decision = $Capture.Controls[$entry.Id]
    $ids = @($entry.Id)
    $empty = $false
    $run = $decision.Disposition -ceq 'Run'
    if ($run -and $entry.InstanceSource) {
      $families++
      $family = $Capture.Families[$entry.Id]
      if (-not $family -or -not $family.Complete) { throw 'assessment.familyExpansionInvalid' }
      $empty = $family.Empty
      if (-not $empty) { $ids = $family.Ids }
    }
    foreach ($id in $ids) {
      $row = $Rows[$id]
      $outcome = $Capture.Outcomes[$id]
      if (-not $expected.Add($id) -or -not $row -or -not $ordinal.Equals($row.Id, $id) -or
          $row.Format -cne 'Native' -or -not $ordinal.Equals($row.Source, $entry.Source) -or
          -not $ordinal.Equals($row.ScriptBlockFile, $entry.File)) { throw 'assessment.nativeMembershipMismatch' }
      $parent = if ($entry.InstanceSource) { $entry.Id }
      $instance = if ($entry.InstanceSource -and $run -and -not $empty) { $id }
      if (-not [object]::Equals($row.ParentId, $parent) -or -not [object]::Equals($row.InstanceId, $instance) -or
          ($empty -and ($row.Result -cne 'Skipped' -or $row.ReasonCode -cne 'NoInstances'))) {
        throw 'assessment.familyMembershipMismatch'
      }
      if (-not $outcome -or -not $ordinal.Equals($outcome.Result, $row.Result) -or
          -not [object]::Equals($outcome.Reason, $row.ReasonCode) -or
          (-not $run -and ($row.Result -cne $decision.Disposition -or $row.ReasonCode -cne $decision.Reason))) {
        throw 'assessment.nativeOutcomeMismatch'
      }
      if ($run -and -not $empty -and $row.Result -cnotin 'Passed','Failed') {
        throw "assessment.nativeNotExecuted:$id"
      }
    }
  }
  if ($families -ne $Capture.Families.Count -or $expected.Count -ne $Capture.Outcomes.Count -or
      $Rows.Count -ne ($expected.Count + 2)) { throw 'assessment.nativeMembershipMismatch' }
}

function Get-Maester300Coverage {
  param($Rows, [string[]]$EnabledWorkloads, $Catalog)
  $entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($entry in $Catalog) {
    if ($entry.Format -ceq 'Native' -and -not $entry.InstanceSource) { $entries.Add($entry.Id, $entry) }
  }
  $core = [ordered]@{}
  $workloads = [ordered]@{}
  foreach ($workload in $EnabledWorkloads) { $workloads[$workload] = 0 }
  foreach ($row in $Rows.Values) {
    $entry = $null
    if (-not $entries.TryGetValue($row.Id, [ref]$entry)) { continue }
    if (-not [string]::Equals($row.Format, $entry.Format, [StringComparison]::Ordinal) -or
        $row.PSObject.Properties['Source']?.Value -isnot [string] -or
        -not [string]::Equals($row.Source, $entry.Source, [StringComparison]::Ordinal) -or
        $row.PSObject.Properties['ScriptBlockFile']?.Value -isnot [string] -or
        -not [string]::Equals($row.ScriptBlockFile, $entry.File, [StringComparison]::Ordinal)) {
      throw 'assessment.coverageProvenanceMismatch'
    }
    if ($row.Result -cnotin @('Passed', 'Failed')) { continue }
    if ($row.Id -cin @('MT.1068', 'MT.1069')) { $core[$row.Id] = $row.Result }
    foreach ($workload in $EnabledWorkloads) {
      if ($workload -cin @($entry.Service)) { $workloads[$workload]++ }
    }
  }
  if ($core.Count -ne 2) { throw 'assessment.coreCoverageMissing' }
  foreach ($workload in $EnabledWorkloads) {
    if ($workloads[$workload] -eq 0) { throw "assessment.workloadCoverageMissing:$workload" }
  }
  [pscustomobject]@{ Core = $core; Workloads = $workloads }
}

function Invoke-Maester300Assessment {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$OutputDirectory, [Parameter(Mandatory)]$ExpectedTenantId,
        [string[]]$EnabledWorkloads = @())

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'
  Assert-Maester300Tenant $ExpectedTenantId $ExpectedTenantId 'worker'
  $outputRoot = Get-Item -LiteralPath $OutputDirectory -Force
  if ($outputRoot -isnot [IO.DirectoryInfo] -or ($outputRoot.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'assessment.outputDirectoryInvalid'
  }
  if (Get-ChildItem -LiteralPath $outputRoot.FullName -Force | Select-Object -First 1) {
    throw 'assessment.outputDirectoryNotEmpty'
  }
  $OutputDirectory = $outputRoot.FullName
  $maester = @(Get-Module -Name Maester)
  if ($maester.Count -ne 1 -or $maester[0].Version -ne [version]'3.0.0') { throw 'assessment.invalidModule' }
  $catalog = @(Get-Maester300Catalog -ModuleBase $maester[0].ModuleBase)
  $excluded = [string[]]@(Get-Maester300Exclusions -Catalog $catalog -EnabledWorkloads $EnabledWorkloads)
  $capture = @{
    RunId = [guid]::NewGuid().ToString('D')
    Excluded = [Collections.Generic.HashSet[string]]::new($excluded, [StringComparer]::Ordinal)
    Controls = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    Families = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
    Outcomes = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  }
  $profile = Join-Path $PSScriptRoot 'Integrity/Custom'
  $file = Join-Path $profile 'Integrity.Tests.ps1'
  if ((Get-Item -LiteralPath (Split-Path $profile)).LinkType -or (Get-Item -LiteralPath $profile).LinkType -or
      @(Get-ChildItem -LiteralPath $profile -Force).Count -ne 1 -or (Get-Item -LiteralPath $file).LinkType -or
      (Get-FileHash -LiteralPath $file).Hash -cne 'E172D57D5C400C7FC29F83D9ABDD15F17BDE58BCDD3F59E6911DBA0038E8680F') {
    throw 'assessment.profileDigestMismatch'
  }
  # Maester 3.0 substitutes a merged file for JUnit. NUnit3 is passed through
  # to Pester and exposes container discovery and setup failures.
  $enginePath = Join-Path $OutputDirectory 'pester-engine.xml'
  $parameters = @{
    Path                 = $profile
    Config               = @{ Metadata = @{ RunId = $capture.RunId } }
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    ExcludeTestId        = $excluded
    SkipPack             = $true
    SkipGraphConnect     = $true
    SkipVersionCheck     = $true
    DisableTelemetry     = $true
    NonInteractive       = $true
    PassThru             = $true
    PesterConfiguration  = @{ TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $enginePath; OutputEncoding = 'UTF8' } }
  }

  # Ambient drift state is shared by all worker runspaces.
  $assessmentLock = [AppDomain]::CurrentDomain
  $assessmentLockHeld = $false
  try {
    [Threading.Monitor]::Enter($assessmentLock, [ref]$assessmentLockHeld)
    $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    try {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [Management.Automation.Language.NullString]::Value, 'Process')
      $output = @(Invoke-Maester300Engine -Parameters $parameters -Capture $capture 2>&1)
    }
    finally {
      $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
    }
  }
  finally {
    if ($assessmentLockHeld) { [Threading.Monitor]::Exit($assessmentLock) }
  }
  if ($output.Count -ne 1 -or $output[0] -is [Management.Automation.ErrorRecord]) {
    throw 'Maester 3.0 returned unexpected output or a PowerShell error.'
  }
  # JUnit can represent native runtime errors as skips. Validate both typed sources.
  $result = ConvertFrom-Maester300Evidence -Evidence $output[0] -Source 'pass-through' -ExpectedTenantId $ExpectedTenantId
  $jsonPath = Join-Path $OutputDirectory 'assessment.json'
  $jsonText = Get-Content -LiteralPath $jsonPath -Raw
  # Reject duplicate members before PowerShell can silently collapse a tenant assertion.
  $options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false }
  $document = [Text.Json.JsonDocument]::Parse($jsonText, $options)
  $document.Dispose()
  $jsonEvidence = ConvertFrom-Json -InputObject $jsonText -NoEnumerate
  $json = ConvertFrom-Maester300Evidence -Evidence $jsonEvidence -Source 'JSON' -ExpectedTenantId $ExpectedTenantId
  if ($result.Rows.Count -ne $json.Rows.Count -or $result.ExecutedAt -ne $json.ExecutedAt) {
    throw 'Maester 3.0 pass-through and JSON run metadata disagree.'
  }
  $ordinal = [StringComparer]::Ordinal
  foreach ($row in $json.Rows.Values) {
    $expected = $null
    if (-not $result.Rows.TryGetValue($row.Id, [ref]$expected) -or
        -not $ordinal.Equals($row.Id, $expected.Id) -or
        -not $ordinal.Equals($row.Format, $expected.Format) -or
        -not $ordinal.Equals($row.Result, $expected.Result) -or
        (($null -eq $row.ReasonCode) -xor ($null -eq $expected.ReasonCode)) -or
        ($null -ne $row.ReasonCode -and -not $ordinal.Equals($row.ReasonCode, $expected.ReasonCode))) {
      throw "Maester 3.0 JSON disagrees with pass-through for '$($row.Id)'."
    }
  }

  # Classify contradictory projections before interpreting their operational
  # records. Both matching projections must still independently pass health.
  foreach ($evidence in $result, $json) {
    foreach ($row in $evidence.Rows.Values) {
      Assert-MaesterAssessmentRowHealth -Row $row -Format $row.Format
    }
  }

  $witness = Assert-MaesterPesterEngineEvidence -PassThru -Path $enginePath -Rows @($result.Rows.Values)

  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  foreach ($evidence in $output[0], $jsonEvidence) {
    if ($evidence.OutputFiles.OutputHtmlFile -isnot [string] -or
        [IO.Path]::GetFullPath($evidence.OutputFiles.OutputHtmlFile) -cne [IO.Path]::GetFullPath($reportPath)) {
      throw 'assessment.reportMismatch'
    }
  }
  $report = Get-Item -LiteralPath $reportPath -ErrorAction Stop
  if ($report -isnot [IO.FileInfo] -or ($report.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $report.Length -le 0) {
    throw 'Maester 3.0 generated no nonempty HTML report.'
  }
  $maester = @(Get-Module -Name Maester)
  $templateSha256 = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22'
  if ($maester.Count -ne 1 -or $maester[0].Version -ne [version]'3.0.0' -or
      (Get-FileHash -LiteralPath (Join-Path $maester[0].ModuleBase 'assets/ReportTemplate.html')).Hash -cne $templateSha256) {
    throw 'assessment.reportTemplateMismatch'
  }
  $rendered = Maester\Get-MtHtmlReport -MaesterResults $output[0] -RedactUserIdentity None
  $expected = [Text.Encoding]::UTF8.GetBytes($rendered + [Environment]::NewLine)
  $bytes = [IO.File]::ReadAllBytes($reportPath)
  if (-not [Linq.Enumerable]::SequenceEqual[byte]($bytes, $expected)) { throw 'assessment.reportBytesMismatch' }
  # Compare source and file identity for each catalog-backed execution, not just the tallies.
  foreach ($row in $result.Rows.Values) {
    if ($row.Format -ne 'Native') { continue }
    $jsonRow = $json.Rows[$row.Id]
    foreach ($name in 'Source', 'ScriptBlockFile') {
      if (-not $ordinal.Equals([string]$row.PSObject.Properties[$name]?.Value, [string]$jsonRow.PSObject.Properties[$name]?.Value)) { throw 'assessment.coverageEvidenceMismatch' }
    }
  }
  Assert-Maester300Plan -Catalog $catalog -Capture $capture
  $coverage = Get-Maester300Coverage -Rows $result.Rows -EnabledWorkloads $EnabledWorkloads -Catalog $catalog
  $null = Get-Maester300Coverage -Rows $json.Rows -EnabledWorkloads $EnabledWorkloads -Catalog $catalog
  foreach ($projection in $result, $json) {
    $rows = $projection.Rows
    Assert-Maester300Profile -Root $witness -Rows $rows -File $file
    Assert-Maester300Native -Rows $rows -Catalog $catalog -Capture $capture -RunId $projection.RunId
  }
  [pscustomobject]@{
    ReportBytes = $bytes
    ReportSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    Coverage = $coverage
  }
}
