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

  foreach ($row in $rows.Values) {
    Assert-MaesterAssessmentRowHealth -Row $row -Format $row.Format
  }
  [pscustomobject]@{ ExecutedAt = $Evidence.ExecutedAt; Rows = $rows; Counts = $counts }
}

function Invoke-Maester300Assessment {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$OutputDirectory)

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'
  $emptyTests = Join-Path $OutputDirectory 'no-custom-tests'
  $null = New-Item -ItemType Directory -Path $emptyTests
  $junitPath = Join-Path $OutputDirectory 'pester-junit.xml'
  $parameters = @{
    Path                 = $emptyTests
    Config               = @{}
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    SkipPack             = $true
    SkipGraphConnect     = $true
    SkipVersionCheck     = $true
    DisableTelemetry     = $true
    NonInteractive       = $true
    PassThru             = $true
    PesterConfiguration  = @{ TestResult = @{ Enabled = $true; OutputFormat = 'JUnitXml'; OutputPath = $junitPath; OutputEncoding = 'UTF8' } }
  }

  $output = @(Invoke-Maester @parameters 2>&1)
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

  $junit = Get-MaesterAssessmentJUnit -JunitPath $junitPath -Merged
  Assert-MaesterAssessmentJUnitCounts -JUnit $junit -Counts $result.Counts

  $report = Get-Item -LiteralPath (Join-Path $OutputDirectory 'assessment.html') -ErrorAction Stop
  if ($report.PSIsContainer -or $report.Length -le 0) { throw 'Maester 3.0 generated no nonempty HTML report.' }
  return $report.FullName
}
