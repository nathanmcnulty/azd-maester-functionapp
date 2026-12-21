#Requires -Version 7.6
Set-StrictMode -Version Latest

# Deliberately separate framework health from policy compliance. These are two
# unconditional core tests in the locked Maester 2.2.0 suite, not a coverage claim.
$script:CoreCases = [ordered]@{
  'MT.1068' = 'Maester/Entra/Test-MtTenantCreationRestricted.Tests.ps1'
  'MT.1069' = 'Maester/Entra/Test-MtSecurityGroupCreationRestricted.Tests.ps1'
}

function Get-EvidenceCount {
  param($Value)
  if ($null -eq $Value -or $Value -is [bool] -or $Value -is [string] -or
      $Value -isnot [ValueType] -or $Value -lt 0 -or $Value -gt [int]::MaxValue -or
      [decimal]$Value -ne [math]::Truncate([decimal]$Value)) { throw 'assessment.invalidCount' }
  [int]$Value
}

function Assert-MaesterAssessmentRowHealth {
  param([Parameter(Mandatory)]$Row, [ValidateSet('Pester','Native')][string]$Format = 'Pester')
  if (-not $Row.PSObject.Properties['ErrorRecord']) { throw 'assessment.errorRecordsMissing' }
  $records = @($Row.ErrorRecord | Where-Object { $null -ne $_ })
  if ($Format -ceq 'Native') {
    if ($records.Count -ne 0 -or ($Row.Result -cin @('Passed','Failed') -and $null -ne $Row.ReasonCode)) {
      throw 'assessment.unclassifiedFailure'
    }
    if ($Row.Diagnostics -isnot [array]) { throw 'assessment.invalidNativeDiagnostics' }
    foreach ($diagnostic in $Row.Diagnostics) {
      # The locked native result writer distinguishes the engine's error stream
      # with a fixed channel prefix in the structured Diagnostics field.
      if ($diagnostic -isnot [string] -or $diagnostic.StartsWith('ERROR: ', [StringComparison]::Ordinal)) {
        throw 'assessment.invalidNativeDiagnostics'
      }
    }
    return
  }
  # Pester's assertion marker identifies policy findings. Inspect every record:
  # some Maester releases classify an operational error after an assertion as Failed.
  $allowed = switch ($Row.Result) {
    'Failed' { @('PesterAssertionFailed') }
    'Skipped' { @('PesterTestSkipped','PesterTestInconclusive') }
    'Investigate' { @('PesterAssertionFailed','PesterTestSkipped','PesterTestInconclusive') }
    default { @() }
  }
  if ($Row.Result -ceq 'Failed' -and $records.Count -eq 0) { throw 'assessment.unclassifiedFailure' }
  foreach ($record in $records) {
    if ($record.FullyQualifiedErrorId -isnot [string] -or $record.FullyQualifiedErrorId -cnotin $allowed) {
      throw 'assessment.unclassifiedFailure'
    }
  }
}

function Get-MaesterAssessmentJUnit {
  param([Parameter(Mandatory)][string]$JunitPath, [switch]$Merged)
  $reader = $null
  try {
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 16777216
    $reader = [Xml.XmlReader]::Create($JunitPath, $settings)
    $document = [Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    $document.Load($reader)
    $root = $document.DocumentElement
    if ($null -eq $root -or $root.get_Name() -cne 'testsuites') { throw 'assessment.junitInvalid' }
    $junit = [ordered]@{}
    $attributes = if ($Merged) { @('tests','failures','skipped') } else { @('tests','errors','failures','disabled') }
    if ($Merged -and $root.HasAttribute('errors')) { $attributes += 'errors' }
    foreach ($name in $attributes) {
      $n = 0
      if (-not $root.HasAttribute($name) -or $root.GetAttribute($name) -cnotmatch '^(0|[1-9][0-9]*)\z' -or
          -not [int]::TryParse($root.GetAttribute($name), [ref]$n)) { throw 'assessment.junitInvalid' }
      $junit[$name] = $n
    }
  }
  catch { throw 'assessment.junitInvalid' }
  finally { if ($null -ne $reader) { $reader.Dispose() } }
  if (($junit.Contains('errors') -and $junit.errors -ne 0) -or $root.SelectSingleNode('.//error')) {
    throw 'assessment.junitErrors'
  }
  if ($Merged) {
    $junit.disabled = $junit.skipped
    if ($root.SelectNodes('.//testcase').Count -ne $junit.tests -or
        $root.SelectNodes('.//testcase[failure]').Count -ne $junit.failures -or
        $root.SelectNodes('.//testcase[skipped]').Count -ne $junit.disabled) {
      throw 'assessment.junitCountMismatch'
    }
  }
  return $junit
}

function Assert-MaesterAssessmentJUnitCounts {
  param([Parameter(Mandatory)]$JUnit, [Parameter(Mandatory)]$Counts)
  # Pester 6.2.0 root errors = FailedContainersCount + FailedBlocksCount.
  # Maester can reclassify Pester failures/skips as Investigate, so do not equate
  # every Pester failure with a policy finding or reject expected exclusions.
  if ($junit.tests -ne $counts.TotalCount -or
      $junit.failures -lt $counts.FailedCount -or $junit.failures -gt ($counts.FailedCount + $counts.InvestigateCount) -or
      $junit.disabled -lt ($counts.SkippedCount + $counts.NotRunCount) -or
      $junit.disabled -gt ($counts.SkippedCount + $counts.NotRunCount + $counts.InvestigateCount) -or
      (($junit.failures - $counts.FailedCount) + ($junit.disabled - $counts.SkippedCount - $counts.NotRunCount)) -gt $counts.InvestigateCount -or
      ($junit.failures + $junit.disabled) -gt $junit.tests) { throw 'assessment.junitCountMismatch' }
}

function Get-MaesterAssessmentEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowNull()][AllowEmptyCollection()][object[]]$Output,
    [Parameter(Mandatory)][string]$JunitPath,
    [Parameter(Mandatory)][string]$TestsPath,
    [Parameter(Mandatory)][string]$ReportPath
  )
  $ErrorActionPreference = 'Stop'
  # Ignore incidental success-stream strings, but never select one of multiple
  # result objects. No HTML/JavaScript is evaluated to recover missing evidence.
  $results = @($Output | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] })
  if ($results.Count -ne 1) { throw 'assessment.resultMissingOrAmbiguous' }
  $result = $results[0]
  if ($result.EndOfJson -isnot [string] -or $result.EndOfJson -cne 'EndOfJson' -or
      ($result.CurrentVersion -isnot [string] -and $result.CurrentVersion -isnot [version]) -or
      [string]$result.CurrentVersion -cne '2.2.0') { throw 'assessment.resultInvalid' }
  $tests = @($result.Tests)
  foreach ($test in $tests) {
    if ($null -eq $test -or $test.Result -isnot [string]) { throw 'assessment.resultInvalid' }
  }
  $counts = [ordered]@{}
  foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') {
    $name = $state + 'Count'
    $counts[$name] = Get-EvidenceCount $result.$name
    if ($counts[$name] -ne @($tests | Where-Object Result -CEQ $state).Count) { throw 'assessment.countMismatch' }
  }
  $counts.TotalCount = Get-EvidenceCount $result.TotalCount
  $sum = 0L
  foreach ($state in 'Passed','Failed','Error','Investigate','Skipped','NotRun') { $sum += $counts[$state + 'Count'] }
  if ($sum -ne $counts.TotalCount -or $tests.Count -ne $counts.TotalCount -or $sum -eq 0) { throw 'assessment.countMismatch' }
  if ($counts.ErrorCount -ne 0) { throw 'assessment.maesterErrors' }
  foreach ($test in $tests) {
    Assert-MaesterAssessmentRowHealth -Row $test
  }
  $core = [ordered]@{}
  foreach ($id in $script:CoreCases.Keys) {
    $matches = @($tests | Where-Object Id -CEQ $id)
    $expectedPath = [IO.Path]::GetFullPath((Join-Path $TestsPath $script:CoreCases[$id]))
    if ($matches.Count -ne 1 -or $matches[0].Result -cnotin @('Passed','Failed') -or
        $matches[0].ScriptBlockFile -isnot [string] -or [string]::IsNullOrWhiteSpace($matches[0].ScriptBlockFile) -or
        [IO.Path]::GetFullPath($matches[0].ScriptBlockFile) -cne $expectedPath) { throw 'assessment.coreNotExecuted' }
    $core[$id] = $matches[0].Result
  }
  $junit = Get-MaesterAssessmentJUnit -JunitPath $JunitPath
  Assert-MaesterAssessmentJUnitCounts -JUnit $junit -Counts $counts
  if ($result.OutputFiles.OutputHtmlFile -isnot [string] -or [string]::IsNullOrWhiteSpace($result.OutputFiles.OutputHtmlFile) -or [IO.Path]::GetFullPath($result.OutputFiles.OutputHtmlFile) -cne [IO.Path]::GetFullPath($ReportPath)) { throw 'assessment.reportMismatch' }
  if (-not (Test-Path -LiteralPath $ReportPath -PathType Leaf) -or (Get-Item -LiteralPath $ReportPath).Length -le 0) { throw 'assessment.reportMissing' }
  [ordered]@{
    Outcome = 'Completed'; Counts = $counts; CoreCases = $core
    JunitErrors = $junit.errors; JunitTests = $junit.tests
    ReportSha256 = (Get-FileHash -LiteralPath $ReportPath -Algorithm SHA256).Hash.ToLowerInvariant()
    JunitSha256 = (Get-FileHash -LiteralPath $JunitPath -Algorithm SHA256).Hash.ToLowerInvariant()
  }
}

Export-ModuleMember -Function Assert-MaesterAssessmentRowHealth, Get-MaesterAssessmentJUnit, Assert-MaesterAssessmentJUnitCounts, Get-MaesterAssessmentEvidence
