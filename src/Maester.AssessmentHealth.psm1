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

function Read-MaesterAssessmentXml {
  param([Parameter(Mandatory)][string]$Path)
  $reader = $null
  try {
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 16777216
    $reader = [Xml.XmlReader]::Create($Path, $settings)
    $document = [Xml.XmlDocument]::new()
    $document.XmlResolver = $null
    $document.Load($reader)
    return $document.DocumentElement
  }
  catch { throw 'assessment.engineEvidenceInvalid' }
  finally { if ($null -ne $reader) { $reader.Dispose() } }
}

function Get-MaesterXmlCounts {
  param([Parameter(Mandatory)][Xml.XmlElement]$Root, [string[]]$Attributes)
  $counts = [ordered]@{}
  foreach ($name in $Attributes) {
    $number = 0
    if (-not $Root.HasAttribute($name) -or $Root.GetAttribute($name) -cnotmatch '^(0|[1-9][0-9]*)\z' -or
        -not [int]::TryParse($Root.GetAttribute($name), [ref]$number)) { throw 'assessment.engineEvidenceInvalid' }
    $counts[$name] = $number
  }
  return $counts
}

function Get-MaesterAssessmentJUnit {
  param([Parameter(Mandatory)][string]$JunitPath)
  try {
    $root = Read-MaesterAssessmentXml -Path $JunitPath
    if ($null -eq $root -or $root.get_Name() -cne 'testsuites') { throw 'assessment.junitInvalid' }
    $junit = Get-MaesterXmlCounts -Root $root -Attributes 'tests','errors','failures','disabled'
  }
  catch { throw 'assessment.junitInvalid' }
  if ($junit.errors -ne 0 -or $root.SelectSingleNode('.//error')) { throw 'assessment.junitErrors' }
  return $junit
}

function Assert-MaesterPesterEngineEvidence {
  param([Parameter(Mandatory)][string]$Path, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Rows)
  $root = Read-MaesterAssessmentXml -Path $Path
  if ($null -eq $root -or $root.get_Name() -cne 'test-run') { throw 'assessment.engineEvidenceInvalid' }

  # Pester 6.2 records failed discovery on a container and setup/teardown
  # errors on a suite. A regular assertion fails a test case instead.
  if ($root.SelectSingleNode('.//test-suite/failure | .//error')) { throw 'assessment.pesterEngineFailure' }
  $counts = Get-MaesterXmlCounts -Root $root -Attributes 'total','passed','failed','skipped','inconclusive'
  $expected = [ordered]@{ Passed = 0; Failed = 0; Skipped = 0; NotRun = 0; Investigate = 0 }
  foreach ($row in $Rows) {
    if ($row.Format -ceq 'Pester') { $expected[$row.Result]++ }
  }
  $executed = $expected.Passed + $expected.Failed + $expected.Skipped + $expected.Investigate
  if ($counts.total -ne $executed -or $root.SelectNodes('.//test-case').Count -ne $counts.total -or
      $counts.passed -lt $expected.Passed -or $counts.failed -lt $expected.Failed -or
      ($counts.skipped + $counts.inconclusive) -lt $expected.Skipped -or
      ($counts.passed + $counts.failed + $counts.skipped + $counts.inconclusive) -ne $counts.total) {
    throw 'assessment.pesterEngineCountMismatch'
  }
}

function Assert-MaesterAssessmentJUnitCounts {
  param([Parameter(Mandatory)]$JUnit, [Parameter(Mandatory)]$Counts)
  # Pester 6.3.0 root errors = FailedContainersCount + FailedBlocksCount.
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

function Assert-Maester22EntitlementReads {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$TestsPath,
    [AllowNull()][AllowEmptyCollection()][object[]]$InvocationErrors
  )

  if (-not $InvocationErrors) { return }
  $module = Get-Module Maester | Where-Object Version -EQ ([version]'2.2.0')
  if (-not $module) { return }
  $suitePath = [IO.Path]::GetFullPath((Join-Path $TestsPath 'Maester/Entra'))
  $modulePath = [regex]::Escape((Join-Path $module.ModuleBase 'Maester.psm1'))
  $suitePrefix = [regex]::Escape($suitePath + [IO.Path]::DirectorySeparatorChar)
  $pathOptions = if ($IsWindows) { '(?im)' } else { '(?m)' }
  $testName = 'Test-MtEntitlementManagement(?:ValidResourceRoles|DeletedGroups|InactivePolicies|OrphanedResources)'
  $wrapperFrame = "$pathOptions^at <ScriptBlock>, $suitePrefix(?<test>$testName)\.Tests\.ps1: line 3\r?$"
  $requestFrame = "$pathOptions^at (?:Invoke-MtGraphRequestCache|Invoke-MtGraphRequest), ${modulePath}: line \d+\r?$"
  $pagingFrame = "$pathOptions^at Complete-Result, ${modulePath}: line \d+\r?$"
  # These exact Maester 2.2.0 lines read a single object the test can report
  # as missing. A missing collection or continuation is incomplete evidence.
  $missingObjectLines = @{
    'Test-MtEntitlementManagementValidResourceRoles' = @(57939, 58018)
    'Test-MtEntitlementManagementDeletedGroups' = @(56733, 56786, 56793, 56854, 56860)
  }

  foreach ($record in $InvocationErrors) {
    if ($record -isnot [Management.Automation.ErrorRecord] -or $record.ScriptStackTrace -cnotmatch $requestFrame) { continue }
    $wrapper = [regex]::Match($record.ScriptStackTrace, $wrapperFrame)
    if (-not $wrapper.Success) { continue }
    $test = $wrapper.Groups['test'].Value
    $exception = $record.Exception
    $status = if ($exception -is [Net.Http.HttpRequestException]) { $exception.StatusCode }
    if ($null -eq $status -and $exception.GetType().FullName -ceq 'Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException') {
      $status = $exception.Response?.StatusCode
    }
    if ($status -eq [Net.HttpStatusCode]::NotFound -and $missingObjectLines.ContainsKey($test) -and
        $record.ScriptStackTrace -cnotmatch $pagingFrame -and
        $record.ScriptStackTrace -cmatch "$pathOptions^at ${test}, ${modulePath}: line (?<line>\d+)\r?$" -and
        [int]$Matches.line -in $missingObjectLines[$test]) { continue }
    throw 'assessment.entitlementReadIncomplete'
  }
}

function Get-MaesterHostedExclusions {
  param(
    [Parameter(Mandatory)][string]$CatalogPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks
  )

  $catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json -ErrorAction Stop
  if ($catalog.CatalogVersion -cne '3.0.0' -or !$catalog.Tests.Count) { throw 'assessment.catalogInvalid' }
  # Drift requires separately reviewed baseline data. Leave the general run on
  # Maester's built-in selection, including the host's enabled workloads.
  $excluded = @('MT.1060')
  if (-not $IncludeAdditionalGraphChecks) {
    $excluded += @('CIS.M365.5.3.2', 'CIS.M365.5.3.3') + (1238..1251 | ForEach-Object { "MT.$_" })
  }
  $disabledServices = @(
    if (-not $IncludeAzure) { 'Azure' }
    if (-not $IncludeExchange) { 'ExchangeOnline'; 'SecurityCompliance' }
    if (-not $IncludeTeams) { 'Teams' }
  )
  foreach ($test in $catalog.Tests) {
    if (@($test.Service | Where-Object { $_ -cin $disabledServices }).Count) {
      $excluded += $test.Id
      if ($test.InstanceSource) { $excluded += "$($test.Id).*" }
    }
  }
  $excluded | Sort-Object -Unique
}

function Invoke-MaesterHostedAssessment {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [Parameter(Mandatory)][string]$JUnitPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks,
    [string]$CatalogPath = (Join-Path (Get-Module Maester).ModuleBase 'Maester.TestCatalog.json')
  )

  $ErrorActionPreference = 'Stop'
  $coreIds = @('MT.1068', 'MT.1069')
  $excluded = @(Get-MaesterHostedExclusions -CatalogPath $CatalogPath -IncludeAzure $IncludeAzure `
    -IncludeExchange $IncludeExchange -IncludeTeams $IncludeTeams -IncludeAdditionalGraphChecks:$IncludeAdditionalGraphChecks)
  Write-Host "Maester 3.0 built-in assessment. Azure=$IncludeAzure, Exchange=$IncludeExchange, Teams=$IncludeTeams, additional Graph checks=$IncludeAdditionalGraphChecks."

  $output = Get-Item -LiteralPath $OutputDirectory -Force
  if ($output -isnot [IO.DirectoryInfo] -or $output.LinkType -or @(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count) {
    throw 'assessment.outputDirectoryInvalid'
  }
  $OutputDirectory = $output.FullName
  $enginePath = Join-Path $OutputDirectory 'pester-engine.nunit3.xml'
  $testRoot = (New-Item -ItemType Directory -Path (Join-Path $OutputDirectory 'no-custom-tests')).FullName
  $parameters = @{
    Path = $testRoot
    Config = @{}
    ExcludeTestId = $excluded
    OutputFolder = $OutputDirectory
    OutputFolderFileName = 'assessment'
    PesterConfiguration = @{ TestResult = @{ Enabled = $true; OutputFormat = 'NUnit3'; OutputPath = $enginePath } }
    SkipGraphConnect = $true
    SkipPack = $true
    SkipVersionCheck = $true
    DisableTelemetry = $true
    NonInteractive = $true
    PassThru = $true
    ErrorAction = 'Continue'
  }
  $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
  try {
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [Management.Automation.Language.NullString]::Value, 'Process')
    $run = @(Maester\Invoke-Maester @parameters 2>&1)
  } finally {
    $restoredDriftRoot = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
    [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoredDriftRoot, 'Process')
  }
  if ($run.Count -ne 1 -or $run[0] -is [Management.Automation.ErrorRecord]) { throw 'assessment.invocationErrors' }
  $result = $run[0]
  if ($result.CatalogVersion -cne '3.0.0' -or $result.SchemaVersion -cne '2.1' -or
      $result.EndOfJson -cne 'EndOfJson' -or $result.Selection.DryRun -ne $false) {
    throw 'assessment.resultInvalid'
  }

  # Native-only runs need no raw Pester file. Any Pester discovery must have
  # independent evidence rather than relying on Maester's converted JUnit.
  $rows = @($result.Tests)
  if (Test-Path -LiteralPath $enginePath) {
    $engine = [Xml.XmlDocument]::new()
    $engine.XmlResolver = $null
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $reader = [Xml.XmlReader]::Create($enginePath, $settings)
    try { $engine.Load($reader) } finally { $reader.Dispose() }
    if ($engine.DocumentElement.LocalName -cne 'test-run' -or
        $engine.SelectSingleNode("//test-suite[failure or @runstate='NotRunnable' or @result='Error'] | //error")) {
      throw 'assessment.pesterEngineFailure'
    }
  }
  $counts = [ordered]@{ TotalCount = $rows.Count }
  foreach ($state in 'Passed','Failed','Investigate','Skipped','NotRun','Error') {
    $key = $state + 'Count'
    $counts[$key] = @($rows | Where-Object Result -CEQ $state).Count
    if ($result.$key -ne $counts[$key]) { throw 'assessment.countMismatch' }
  }
  if ($result.TotalCount -ne $rows.Count -or $counts.ErrorCount -or
      ($counts.Values | Measure-Object -Sum).Sum -ne 2 * $rows.Count) {
    throw 'assessment.executionErrors'
  }
  $selectedRows = @($rows | Where-Object Result -CNE 'NotRun')
  if (@($selectedRows | Where-Object Format -CEQ 'Pester').Count -and
      -not (Test-Path -LiteralPath $enginePath -PathType Leaf)) {
    throw 'assessment.pesterEngineMissing'
  }
  $excludedMatchers = @($excluded | ForEach-Object { [WildcardPattern]::new($_, 'IgnoreCase') })
  foreach ($row in $selectedRows) {
    if ($row.Result -cin @('Passed', 'Failed', 'Investigate') -and $excludedMatchers.Where({ $_.IsMatch($row.Id) }, 'First').Count) {
      throw 'assessment.selectionMismatch'
    }
  }
  if (($counts.PassedCount + $counts.FailedCount + $counts.InvestigateCount) -le $coreIds.Count) {
    throw 'assessment.coverageIncomplete'
  }
  $core = [ordered]@{}
  foreach ($id in $coreIds) {
    $row = @($selectedRows | Where-Object Id -CEQ $id)
    if ($row.Count -ne 1 -or $row[0].Result -cnotin @('Passed', 'Failed')) { throw 'assessment.coreNotExecuted' }
    $core[$id] = $row[0].Result
  }

  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $file = Get-Item -LiteralPath $reportPath -Force
  if ($result.OutputFiles.OutputHtmlFile -cne $reportPath -or $file -isnot [IO.FileInfo] -or $file.LinkType -or !$file.Length) {
    throw 'assessment.reportOutputInvalid'
  }
  $null = & (Get-Module Maester) {
    param($Result, $Path)
    Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
  } $result $JUnitPath
  [pscustomobject]@{
    Result = $result
    ReportPath = $reportPath
    Evidence = [ordered]@{
      Outcome = 'Completed'; Counts = $counts; CoreCases = $core
      JunitErrors = 0; JunitTests = $selectedRows.Count
      ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
      JunitSha256 = (Get-FileHash -LiteralPath $JUnitPath).Hash.ToLowerInvariant()
    }
  }
}

Export-ModuleMember -Function Get-MaesterHostedExclusions, Invoke-MaesterHostedAssessment, Assert-MaesterAssessmentRowHealth, Assert-MaesterPesterEngineEvidence, Get-MaesterAssessmentEvidence, Assert-Maester22EntitlementReads
