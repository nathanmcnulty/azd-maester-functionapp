#Requires -Version 7.6
Set-StrictMode -Version Latest

function Assert-Maester300RowHealth {
  param([Parameter(Mandatory)]$Row)
  if (-not $Row.PSObject.Properties['ErrorRecord']) { throw 'assessment.v3.errorRecordsMissing' }
  $records = @($Row.ErrorRecord | Where-Object { $null -ne $_ })
  if ($Row.Format -ceq 'Native') {
    if ($records.Count -ne 0 -or ($Row.Result -cin @('Passed','Failed') -and $null -ne $Row.ReasonCode)) {
      throw 'assessment.v3.unclassifiedFailure'
    }
    if ($Row.Diagnostics -isnot [array]) { throw 'assessment.v3.invalidNativeDiagnostics' }
    foreach ($diagnostic in $Row.Diagnostics) {
      # The locked native result writer distinguishes the engine's error stream
      # with a fixed channel prefix in the structured Diagnostics field.
      if ($diagnostic -isnot [string] -or $diagnostic.StartsWith('ERROR: ', [StringComparison]::Ordinal)) {
        throw 'assessment.v3.invalidNativeDiagnostics'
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
  if ($Row.Result -ceq 'Failed' -and $records.Count -eq 0) { throw 'assessment.v3.unclassifiedFailure' }
  foreach ($record in $records) {
    if ($record.FullyQualifiedErrorId -isnot [string] -or $record.FullyQualifiedErrorId -cnotin $allowed) {
      throw 'assessment.v3.unclassifiedFailure'
    }
  }
}

function Assert-DiscoveryJsonKeys($Element) {
  if ($Element.ValueKind -eq 'Object') {
    $keys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($property in $Element.EnumerateObject()) {
      if (-not $keys.Add($property.Name)) { throw 'ambiguousJson' }
      Assert-DiscoveryJsonKeys $property.Value
    }
  } elseif ($Element.ValueKind -eq 'Array') {
    foreach ($item in $Element.EnumerateArray()) { Assert-DiscoveryJsonKeys $item }
  }
}

function Read-MaesterDiscoveryCollection {
  param([uri]$Endpoint, [string]$Path, [string]$Query, [switch]$FirstPage)
  $uri = [uri]::new($Endpoint, $Path + $Query)
  $pages = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  do {
    if ($pages.Count -ge 256 -or -not $pages.Add($uri.AbsoluteUri)) { throw 'invalidPagination' }
    $statusCode = $null
    $parameters = @{
      Method = 'GET'; Uri = $uri; Headers = @{ ConsistencyLevel = 'eventual' }
      OutputType = 'HttpResponseMessage'; StatusCodeVariable = 'statusCode'; SkipHttpErrorCheck = $true; ErrorAction = 'Stop'
    }
    try { $response = Invoke-MgGraphRequest @parameters } catch { throw 'requestFailed' }
    try {
      if ($response -is [Net.Http.HttpResponseMessage]) { $statusCode = [int]$response.StatusCode }
      if ($statusCode -is [int] -and $statusCode -ne 200) { throw "http$statusCode" }
      if ($response -isnot [Net.Http.HttpResponseMessage] -or $statusCode -ne 200) { throw 'invalidResponse' }
      $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
      $document = [Text.Json.JsonDocument]::Parse($body)
      try {
        Assert-DiscoveryJsonKeys $document.RootElement
        $page = ConvertFrom-Json -InputObject $body -AsHashtable -NoEnumerate -DateKind String
      } finally { $document.Dispose() }
      if ($page -isnot [Collections.IDictionary] -or $page['value'] -isnot [array] -or
          @($page.Keys | Where-Object { $_ -ieq 'error' -or ($_ -ieq '@odata.nextLink' -and $_ -cne '@odata.nextLink') }).Count) {
        throw 'invalidCollection'
      }
      foreach ($entry in $page['value']) {
        if ($entry -isnot [Collections.IDictionary]) { throw 'invalidCollection' }
        $entry
      }
      $next = $null
      if ($page.Contains('@odata.nextLink') -and
          ($page['@odata.nextLink'] -isnot [string] -or
           -not [uri]::TryCreate($page['@odata.nextLink'], [UriKind]::Absolute, [ref]$next) -or
           $next.Scheme -cne 'https' -or $next.Authority -ine $Endpoint.Authority -or
           $next.AbsolutePath -cne $Path -or $next.UserInfo -or $next.Fragment)) {
        throw 'invalidNextLink'
      }
      $uri = $next
    } finally {
      if ($response -is [Net.Http.HttpResponseMessage]) { $response.Dispose() }
    }
  } while ($uri -and -not $FirstPage)
}

function Get-MaesterDiscoveryWitness {
  $context = Get-MgContext -ErrorAction Stop
  $address = (Get-MgEnvironment -Name $context.Environment -ErrorAction Stop).GraphEndpoint
  $endpoint = $null
  if ($address -isnot [string] -or -not [uri]::TryCreate($address, [UriKind]::Absolute, [ref]$endpoint) -or
      $endpoint.Scheme -cne 'https' -or $endpoint.AbsolutePath -cne '/' -or $endpoint.UserInfo -or $endpoint.Query -or $endpoint.Fragment) {
    throw 'assessment.discoveryEndpointInvalid'
  }

  $expected = [ordered]@{}
  $family = 'MT.1024'
  try {
    $recommendations = @(Read-MaesterDiscoveryCollection $endpoint '/beta/directory/recommendations' '?$expand=impactedResources')
    $ids = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $expected[$family] = @(foreach ($entry in $recommendations) {
      if ($entry['id'] -isnot [string] -or [string]::IsNullOrWhiteSpace($entry['id']) -or
          $entry['displayName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($entry['displayName']) -or
          -not $ids.Add($entry['id'])) { throw 'invalidRecommendation' }
      "$family.$($entry['id'] -creplace '^[^_]+_', '')"
    })

    $family = 'MT.1059'
    $issues = @(Read-MaesterDiscoveryCollection $endpoint '/beta/security/identities/healthIssues')
    foreach ($issue in $issues) {
      foreach ($field in 'displayName','status','severity') {
        if ($issue[$field] -isnot [string] -or [string]::IsNullOrWhiteSpace($issue[$field])) { throw 'invalidHealthIssue' }
      }
      if ($issue['status'] -notin 'Open','Closed','Dismissed','Suppressed') { throw 'unrecognizedHealthIssueStatus' }
    }
    $expected[$family] = @(foreach ($group in ($issues | Group-Object -Property displayName)) {
      # This is the upstream result ID encoding, used only to account for rows.
      $hash = [Security.Cryptography.MD5]::HashData([Text.Encoding]::UTF8.GetBytes($group.Name))
      "$family.$([Convert]::ToHexString($hash).ToLowerInvariant())"
    })

    $family = 'MT.1033/1034'
    $members = @(Read-MaesterDiscoveryCollection $endpoint '/beta/users' '?$select=id,userPrincipalName,userType&$filter=userType%20eq%20%27Member%27&$top=5' -FirstPage)
    $policies = @(Read-MaesterDiscoveryCollection $endpoint '/beta/identity/conditionalAccess/policies')
    foreach ($member in $members) {
      if ($member['id'] -isnot [string] -or [string]::IsNullOrWhiteSpace($member['id']) -or
          $member['userPrincipalName'] -isnot [string] -or [string]::IsNullOrWhiteSpace($member['userPrincipalName']) -or
          $member['userType'] -cne 'Member') { throw 'invalidMemberUser' }
    }
    foreach ($policy in $policies) {
      if ($policy['id'] -isnot [string] -or [string]::IsNullOrWhiteSpace($policy['id']) -or
          $policy['conditions'] -isnot [Collections.IDictionary]) { throw 'invalidConditionalAccessPolicy' }
    }
  } catch {
    $reason = $_.Exception.Message
    if ($reason -cnotmatch '^http[0-9]{3}$' -and $reason -cnotin @('ambiguousJson','invalidPagination','requestFailed','invalidCollection','invalidNextLink','invalidRecommendation','invalidHealthIssue','unrecognizedHealthIssueStatus','invalidMemberUser','invalidConditionalAccessPolicy')) {
      $reason = 'invalidResponse'
    }
    throw "assessment.discoveryFailed family=$family reason=$reason"
  }
  $expected
}

function Assert-MaesterDiscoveryWitness {
  param($Witness, [object[]]$Tests)
  foreach ($family in $Witness.Keys) {
    $rows = @($Tests | Where-Object { $_.Id.StartsWith("$family.", [StringComparison]::Ordinal) -and $_.Result -cne 'NotRun' })
    $expected = @($Witness[$family])
    if ($rows.Count -ne $expected.Count -or @($rows | ForEach-Object Id | Sort-Object -Unique).Count -ne $expected.Count -or
        @($rows | Where-Object { $_.Id -cnotin $expected -or $_.Source -cne 'Maester' -or $_.Format -cne 'Native' }).Count) {
      throw "assessment.discoveryCoverageIncomplete family=$family"
    }
  }
}

function Get-MaesterHostedExclusions {
  param(
    [Parameter(Mandatory)][string]$CatalogPath,
    [bool]$IncludeAzure,
    [bool]$IncludeExchange,
    [bool]$IncludeTeams,
    [switch]$IncludeAdditionalGraphChecks,
    [switch]$IncludeApprovedDrift
  )

  $catalog = Get-Content -LiteralPath $CatalogPath -Raw | ConvertFrom-Json -ErrorAction Stop
  if ($catalog.CatalogVersion -cne '3.0.0' -or !$catalog.Tests.Count) { throw 'assessment.catalogInvalid' }
  # Drift requires separately reviewed baseline data. Leave the general run on
  # Maester's built-in selection, including the host's enabled workloads.
  $excluded = @('MT.1060', 'MT.1060.*')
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
  if ($IncludeApprovedDrift) { $excluded = @($excluded | Where-Object { $_ -cnotin 'MT.1060','MT.1060.*' }) }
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
    [object]$CustomPackage,
    [object]$ApprovedDrift,
    [string]$CatalogPath
  )

  $ErrorActionPreference = 'Stop'
  $maesterModule = (Get-Command 'Maester\Invoke-Maester' -CommandType Function -ErrorAction Stop).Module
  if (-not $CatalogPath) { $CatalogPath = Join-Path $maesterModule.ModuleBase 'Maester.TestCatalog.json' }
  $coreIds = @('MT.1068', 'MT.1069')
  $excluded = @(Get-MaesterHostedExclusions -CatalogPath $CatalogPath -IncludeAzure $IncludeAzure `
    -IncludeExchange $IncludeExchange -IncludeTeams $IncludeTeams -IncludeAdditionalGraphChecks:$IncludeAdditionalGraphChecks -IncludeApprovedDrift:($null -ne $ApprovedDrift))
  Write-Host "Maester 3.0 built-in assessment. Azure=$IncludeAzure, Exchange=$IncludeExchange, Teams=$IncludeTeams, additional Graph checks=$IncludeAdditionalGraphChecks."

  $output = Get-Item -LiteralPath $OutputDirectory -Force
  if ($output -isnot [IO.DirectoryInfo] -or $output.LinkType -or @(Get-ChildItem -LiteralPath $OutputDirectory -Force).Count) {
    throw 'assessment.outputDirectoryInvalid'
  }
  $OutputDirectory = $output.FullName
  $enginePath = Join-Path $OutputDirectory 'pester-engine.nunit3.xml'
  $testRoot = (New-Item -ItemType Directory -Path (Join-Path $OutputDirectory 'assessment-input')).FullName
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
  if ($CustomPackage -and $ApprovedDrift) { throw 'assessment.incompatibleApprovalModes' }
  if ($CustomPackage) {
    Import-Module (Join-Path $PSScriptRoot 'Maester.CustomTests.psm1') -ErrorAction Stop
    $inventory = Add-MaesterCustomTests -Package $CustomPackage -TestsPath $testRoot
    Assert-MaesterCustomComposite -TestsPath $testRoot -ExpectedInventory $inventory
  }
  if ($ApprovedDrift) { $parameters.DriftRoot = $ApprovedDrift.StageRoot }
  $discoveryWitness = Get-MaesterDiscoveryWitness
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
  if ([string]$result.CurrentVersion -cne '3.0.0' -or $result.CatalogVersion -cne '3.0.0' -or $result.SchemaVersion -cne '2.1' -or
      $result.EndOfJson -cne 'EndOfJson' -or $result.Selection.DryRun -ne $false) {
    throw 'assessment.resultInvalid'
  }

  # Native-only runs need no raw Pester file. Any Pester discovery must have
  # independent evidence rather than relying on Maester's converted JUnit.
  $rows = @($result.Tests)
  Assert-MaesterDiscoveryWitness -Witness $discoveryWitness -Tests $rows
  if (Test-Path -LiteralPath $enginePath) {
    $witness = Get-Item -LiteralPath $enginePath -Force
    if ($witness -isnot [IO.FileInfo] -or $witness.LinkType -or $witness.Length -gt 20MB) { throw 'assessment.pesterEngineInvalid' }
    $engine = [Xml.XmlDocument]::new()
    $engine.XmlResolver = $null
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = [Xml.DtdProcessing]::Prohibit
    $settings.MaxCharactersInDocument = 20MB
    $reader = [Xml.XmlReader]::Create($enginePath, $settings)
    try { $engine.Load($reader) } finally { $reader.Dispose() }
    if ($engine.DocumentElement.LocalName -cne 'test-run' -or
        $engine.SelectSingleNode("//test-suite[failure or @runstate='NotRunnable' or @result='Error'] | //test-case[@result='Error' or @label='Error'] | //error")) {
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
    Assert-Maester300RowHealth -Row $row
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

  $customEvidence = if ($CustomPackage) {
    Assert-MaesterCustomComposite -TestsPath $testRoot -ExpectedInventory $inventory
    Get-MaesterCustomEvidence -Package $CustomPackage -Output @($result) -TestsPath $testRoot
  }

  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $file = Get-Item -LiteralPath $reportPath -Force
  if ($result.OutputFiles.OutputHtmlFile -cne $reportPath -or $file -isnot [IO.FileInfo] -or $file.LinkType -or !$file.Length) {
    throw 'assessment.reportOutputInvalid'
  }
  $null = & $maesterModule {
    param($Result, $Path)
    Export-MtTestResultXml -MaesterResults $Result -Path $Path -Format JUnitXml -ErrorAction Stop
  } $result $JUnitPath
  [pscustomobject]@{
    Result = $result
    ReportPath = $reportPath
    CustomEvidence = $customEvidence
    Evidence = [ordered]@{
      Outcome = 'Completed'; Counts = $counts; CoreCases = $core
      JunitErrors = 0; JunitTests = $selectedRows.Count
      ReportSha256 = (Get-FileHash -LiteralPath $reportPath).Hash.ToLowerInvariant()
      JunitSha256 = (Get-FileHash -LiteralPath $JUnitPath).Hash.ToLowerInvariant()
    }
  }
}

Export-ModuleMember -Function Get-MaesterHostedExclusions, Invoke-MaesterHostedAssessment
