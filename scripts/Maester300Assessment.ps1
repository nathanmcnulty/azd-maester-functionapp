#Requires -Version 7.6
function ConvertFrom-Maester300Evidence {
  param($Evidence, [string]$Source)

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

  [pscustomobject]@{ ExecutedAt = $Evidence.ExecutedAt; Rows = $rows }
}

function Get-Maester300Coverage {
  param($Rows, [string[]]$EnabledWorkloads, [string]$ModuleBase)

  $catalogPath = Join-Path $ModuleBase 'Maester.TestCatalog.json'
  $catalogBytes = [IO.File]::ReadAllBytes($catalogPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($catalogBytes)) -cne
      'DC4546EECD832CA249893D7FF64211AA89FFCF7DB6FEF7194CB0300964AAED0A') {
    throw 'assessment.coverageCatalogMismatch'
  }
  $catalog = [Text.Encoding]::UTF8.GetString($catalogBytes).TrimStart([char]0xFEFF) | ConvertFrom-Json
  $entries = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::Ordinal)
  foreach ($entry in $catalog.Tests) {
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
  param([Parameter(Mandatory)][string]$OutputDirectory, [string[]]$EnabledWorkloads = @())

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'
  $outputRoot = Get-Item -LiteralPath $OutputDirectory -Force
  if ($outputRoot -isnot [IO.DirectoryInfo] -or ($outputRoot.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
    throw 'assessment.outputDirectoryInvalid'
  }
  if (Get-ChildItem -LiteralPath $outputRoot.FullName -Force | Select-Object -First 1) {
    throw 'assessment.outputDirectoryNotEmpty'
  }
  $OutputDirectory = $outputRoot.FullName
  $emptyTests = Join-Path $OutputDirectory 'no-custom-tests'
  $null = New-Item -ItemType Directory -Path $emptyTests
  # Maester 3.0 substitutes a merged file for JUnit. NUnit3 is passed through
  # to Pester and exposes container discovery and setup failures.
  $enginePath = Join-Path $OutputDirectory 'pester-engine.xml'
  $parameters = @{
    Path                 = $emptyTests
    Config               = @{}
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    ExcludeTestId        = @('MT.1060')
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
      $output = @(Invoke-Maester @parameters 2>&1)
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
  $result = ConvertFrom-Maester300Evidence -Evidence $output[0] -Source 'pass-through'
  $jsonPath = Join-Path $OutputDirectory 'assessment.json'
  $jsonEvidence = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $jsonPath -Raw) -NoEnumerate
  $json = ConvertFrom-Maester300Evidence -Evidence $jsonEvidence -Source 'JSON'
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

  Assert-MaesterPesterEngineEvidence -Path $enginePath -Rows @($result.Rows.Values)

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
  $coverage = Get-Maester300Coverage -Rows $result.Rows -EnabledWorkloads $EnabledWorkloads -ModuleBase $maester[0].ModuleBase
  $null = Get-Maester300Coverage -Rows $json.Rows -EnabledWorkloads $EnabledWorkloads -ModuleBase $maester[0].ModuleBase
  [pscustomobject]@{
    ReportBytes = $bytes
    ReportSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    Coverage = $coverage
  }
}
