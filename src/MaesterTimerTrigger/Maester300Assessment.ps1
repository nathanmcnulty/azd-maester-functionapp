#Requires -Version 7.6
Set-StrictMode -Version Latest

# Deliberately separate framework health from policy compliance. These are two
# unconditional core native tests in the locked Maester 3.0.0 suite.
$script:Maester300CoreCases = [ordered]@{
  'MT.1068' = 'tests/maester/entra/Test.MT.1068.ps1'
  'MT.1069' = 'tests/maester/entra/Test.MT.1069.ps1'
}

$script:Maester300ReportTemplateSha256 = '7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22'

function Get-Maester300CatalogTests {
  param($Catalog)

  if ($null -ne $Catalog) {
    if ($Catalog -is [array]) { return $Catalog }
    if ($Catalog.PSObject.Properties['Tests']) { return @($Catalog.Tests) }
    throw 'assessment.v3.invalidCatalog'
  }
  $maester = Get-Module -Name Maester
  if (@($maester).Count -ne 1 -or $maester.Version -ne [version]'3.0.0') {
    throw 'assessment.v3.invalidModule'
  }
  $catalogPath = Join-Path $maester.ModuleBase 'Maester.TestCatalog.json'
  if (-not (Test-Path -LiteralPath $catalogPath -PathType Leaf)) {
    throw 'assessment.v3.missingCatalog'
  }
  $parsed = Get-Content -LiteralPath $catalogPath -Raw -ErrorAction Stop | ConvertFrom-Json
  if ($null -eq $parsed -or -not $parsed.PSObject.Properties['Tests']) {
    throw 'assessment.v3.invalidCatalog'
  }
  return @($parsed.Tests)
}

function ConvertFrom-Maester300Evidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Evidence,
    [Parameter(Mandatory)][string]$Source,
    [string]$RunId,
    [string[]]$ExpectedTenantIds,
    [string[]]$EnabledWorkloads = @(),
    $Catalog
  )

  $equals = [StringComparer]::Ordinal
  $objectType = [System.Management.Automation.PSCustomObject]
  if ($null -eq $Evidence -or $Evidence.GetType() -ne $objectType) {
    throw "Maester 3.0 $Source evidence root must be a PSCustomObject."
  }
  $selectionProp = $Evidence.PSObject.Properties['Selection']
  if (-not $selectionProp -or $null -eq $selectionProp.Value -or $selectionProp.Value.GetType() -ne $objectType) {
    throw "Maester 3.0 $Source Selection must be a PSCustomObject."
  }
  $selection = $selectionProp.Value
  $runMetaProp = $Evidence.PSObject.Properties['RunMetadata']
  if (-not $runMetaProp -or $null -eq $runMetaProp.Value -or $runMetaProp.Value.GetType() -ne $objectType) {
    throw "Maester 3.0 $Source RunMetadata must be a PSCustomObject."
  }
  $runMeta = $runMetaProp.Value
  $testsProp = $Evidence.PSObject.Properties['Tests']
  $tests = $null
  if ($testsProp) { $tests = $testsProp.Value }
  if ($tests -isnot [array] -or $tests.Rank -ne 1) {
    throw "Maester 3.0 $Source Tests must be a rank-one array."
  }

  foreach ($field in 'SchemaVersion', 'CatalogVersion', 'EndOfJson', 'Result', 'TenantId') {
    $prop = $Evidence.PSObject.Properties[$field]
    if (-not $prop -or $prop.Value -isnot [string]) {
      throw "Maester 3.0 $Source returned invalid or missing metadata field '$field'."
    }
  }
  if (-not $equals.Equals($Evidence.SchemaVersion, '2.1') -or
      -not $equals.Equals($Evidence.CatalogVersion, '3.0.0') -or
      -not $equals.Equals($Evidence.EndOfJson, 'EndOfJson') -or
      (-not $equals.Equals($Evidence.Result, 'Passed') -and -not $equals.Equals($Evidence.Result, 'Failed')) -or
      $selection.DryRun -isnot [bool] -or $selection.DryRun -or
      $Evidence.ExecutedAt -isnot [datetime]) {
    throw "Maester 3.0 $Source returned invalid or failed assessment metadata."
  }
  $runIdProp = $runMeta.PSObject.Properties['RunId']
  $actualRunId = if ($runIdProp) { $runIdProp.Value } else { $null }
  $runGuid = [guid]::Empty
  if ($actualRunId -isnot [string] -or $actualRunId.Length -ne 36 -or
      -not [guid]::TryParseExact($actualRunId, 'D', [ref]$runGuid) -or $runGuid -eq [guid]::Empty) {
    throw "Maester 3.0 $Source returned invalid RunMetadata.RunId."
  }
  if (-not [string]::IsNullOrWhiteSpace($RunId) -and -not $equals.Equals($actualRunId, $RunId)) {
    throw "Maester 3.0 $Source RunMetadata.RunId '$actualRunId' did not match expected '$RunId'."
  }

  $tenantGuid = [guid]::Empty
  $hasTenant = $Evidence.TenantId.Length -eq 36 -and
    [guid]::TryParseExact($Evidence.TenantId, 'D', [ref]$tenantGuid) -and $tenantGuid -ne [guid]::Empty
  if (-not $hasTenant -and -not $equals.Equals($Evidence.TenantId, 'TenantId (not connected to Graph)')) {
    throw "Maester 3.0 $Source returned invalid TenantId."
  }
  $contextTenantIds = foreach ($name in 'MgContext', 'TenantContext') {
    $context = $Evidence.PSObject.Properties[$name]
    if ($context -and $null -ne $context.Value) {
      $idProperty = $context.Value.PSObject.Properties['TenantId']
      if ($context.Value.GetType() -ne $objectType -or -not $idProperty) {
        throw "Maester 3.0 $Source returned invalid $name tenant context."
      }
      , $idProperty.Value
    }
  }
  foreach ($id in @($ExpectedTenantIds) + @($contextTenantIds)) {
    if ($null -eq $id -or $equals.Equals($id, '')) { continue }
    $expectedGuid = [guid]::Empty
    if (-not $hasTenant -or $id -isnot [string] -or $id.Length -ne 36 -or
        -not [guid]::TryParseExact($id, 'D', [ref]$expectedGuid) -or $expectedGuid -ne $tenantGuid) {
      throw "Maester 3.0 $Source TenantId disagreed with expected tenant context."
    }
  }

  $formats = [Collections.Generic.HashSet[string]]::new([string[]]@('Native', 'Pester'), $equals)
  $executedResults = [Collections.Generic.HashSet[string]]::new([string[]]@('Passed', 'Failed', 'Investigate'), $equals)
  $results = [Collections.Generic.HashSet[string]]::new($executedResults, $equals)
  $results.UnionWith([string[]]@('Skipped', 'NotRun', 'Error'))
  $counts = [ordered]@{
    PassedCount      = 0
    FailedCount      = 0
    InvestigateCount = 0
    SkippedCount     = 0
    NotRunCount      = 0
    ErrorCount       = 0
    TotalCount       = $tests.Length
  }
  $rows = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::OrdinalIgnoreCase)
  $hasExecutedRow = $false
  for ($index = $tests.GetLowerBound(0); $index -le $tests.GetUpperBound(0); $index++) {
    $row = $tests.GetValue($index)
    if ($null -eq $row -or $row.GetType() -ne $objectType) {
      throw "Maester 3.0 $Source Tests[$index] must be a PSCustomObject."
    }
    foreach ($field in 'Id', 'Format', 'Result', 'Block', 'Name') {
      $prop = $row.PSObject.Properties[$field]
      if (-not $prop -or $prop.Value -isnot [string] -or [string]::IsNullOrWhiteSpace($prop.Value)) {
        throw "Maester 3.0 $Source returned an invalid result row missing '$field'."
      }
    }
    if (-not $formats.Contains($row.Format) -or
        -not $results.Contains($row.Result) -or
        -not $rows.TryAdd($row.Id, $row)) {
      throw "Maester 3.0 $Source returned an invalid, duplicate, or failed result row."
    }
    foreach ($field in 'ReasonCode', 'ReasonDetail') {
      $prop = $row.PSObject.Properties[$field]
      if (-not $prop -or ($null -ne $prop.Value -and $prop.Value -isnot [string])) {
        throw "Maester 3.0 $Source returned an invalid '$field' field."
      }
    }
    $counts["$($row.Result)Count"]++
    $hasExecutedRow = $hasExecutedRow -or $executedResults.Contains($row.Result)
  }
  foreach ($name in $counts.Keys) {
    $property = $Evidence.PSObject.Properties[$name]
    $count = if ($null -ne $property) { $property.Value } else { $null }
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

  $coreCases = [ordered]@{}
  foreach ($id in $script:Maester300CoreCases.Keys) {
    $row = $null
    if (-not $rows.TryGetValue($id, [ref]$row) -or -not $equals.Equals($row.Id, $id)) {
      throw "Maester 3.0 $Source is missing required shipped core control '$id'."
    }
    $sourceProp = $row.PSObject.Properties['Source']
    $fileProp = $row.PSObject.Properties['ScriptBlockFile']
    if (-not $equals.Equals($row.Format, 'Native') -or
        (-not $equals.Equals($row.Result, 'Passed') -and -not $equals.Equals($row.Result, 'Failed')) -or
        -not $sourceProp -or $sourceProp.Value -isnot [string] -or -not $equals.Equals($sourceProp.Value, 'Maester') -or
        -not $fileProp -or $fileProp.Value -isnot [string] -or -not $equals.Equals($fileProp.Value, $script:Maester300CoreCases[$id])) {
      throw "Maester 3.0 $Source shipped core control '$id' did not execute with a valid outcome."
    }
    $coreCases[$id] = $row.Result
  }

  $workloads = [ordered]@{}
  $activeWorkloads = @($EnabledWorkloads | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
  if ($activeWorkloads.Count -gt 0) {
    $catalogTests = Get-Maester300CatalogTests -Catalog $Catalog
    foreach ($workload in $activeWorkloads) {
      $catalogForWorkload = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
      foreach ($entry in $catalogTests) {
        if ($null -ne $entry -and $entry.Id -is [string] -and @($entry.Service) -contains $workload) {
          $catalogForWorkload[$entry.Id] = $entry
        }
      }
      if ($catalogForWorkload.Count -eq 0) {
        throw "Maester 3.0 $Source catalog contains no shipped controls for enabled workload '$workload'."
      }
      $executedForWorkload = [Collections.Generic.List[string]]::new()
      foreach ($row in $rows.Values) {
        $catEntry = $null
        if (-not $catalogForWorkload.TryGetValue($row.Id, [ref]$catEntry)) { continue }
        if (-not $equals.Equals($row.Result, 'Passed') -and -not $equals.Equals($row.Result, 'Failed')) { continue }
        $sourceProp = $row.PSObject.Properties['Source']
        $fileProp = $row.PSObject.Properties['ScriptBlockFile']
        $expectedSource = [string]$catEntry.Source
        $expectedFile = [string]$catEntry.File
        if (-not $sourceProp -or $sourceProp.Value -isnot [string] -or -not $equals.Equals($sourceProp.Value, $expectedSource)) { continue }
        if (-not [string]::IsNullOrWhiteSpace($expectedFile) -and
            (-not $fileProp -or $fileProp.Value -isnot [string] -or -not $equals.Equals($fileProp.Value, $expectedFile))) { continue }
        $executedForWorkload.Add($row.Id)
      }
      if ($executedForWorkload.Count -eq 0) {
        throw "Maester 3.0 $Source returned no executed shipped controls for enabled workload '$workload'."
      }
      $sortedIds = @($executedForWorkload | Sort-Object)
      $workloads[$workload] = [ordered]@{
        ExecutedCount = $sortedIds.Count
        SampleControls = @($sortedIds | Select-Object -First 5)
      }
    }
  }

  [pscustomobject]@{
    ExecutedAt = $Evidence.ExecutedAt
    RunId      = $actualRunId
    Counts     = $counts
    CoreCases  = $coreCases
    Workloads  = $workloads
    Rows       = $rows
  }
}

function Assert-Maester300ArtifactHash {
  param(
    [Parameter(Mandatory)][string]$Path,
    [Parameter(Mandatory)][string]$ExpectedHash,
    [Parameter(Mandatory)][string]$FailureMessage
  )

  $file = Get-Item -LiteralPath $Path -ErrorAction Stop
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -le 0) {
    throw "Maester 3.0 artifact '$Path' is missing, empty, or not a regular file."
  }
  $actualHash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
  if (-not [StringComparer]::OrdinalIgnoreCase.Equals($actualHash, $ExpectedHash)) {
    throw $FailureMessage
  }
  return $actualHash.ToLowerInvariant()
}

function Get-Maester300AssessmentEvidence {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Output,
    [Parameter(Mandatory)][string]$RunId,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string[]]$ExpectedTenantIds = @(),
    [string[]]$EnabledWorkloads = @(),
    [ref]$VerifiedReportBytes
  )

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'

  if ($Output.Count -ne 1 -or $Output[0] -is [Management.Automation.ErrorRecord]) {
    throw 'Maester 3.0 returned unexpected output or a PowerShell error.'
  }

  $result = $Output[0]
  $decoded = ConvertFrom-Maester300Evidence -Evidence $result -Source 'pass-through' `
    -RunId $RunId -ExpectedTenantIds $ExpectedTenantIds -EnabledWorkloads $EnabledWorkloads

  $jsonPath = Join-Path $OutputDirectory 'assessment.json'
  $reportPath = Join-Path $OutputDirectory 'assessment.html'
  $equals = [StringComparer]::Ordinal
  $outputFiles = $result.PSObject.Properties['OutputFiles']
  if (-not $outputFiles -or $null -eq $outputFiles.Value -or
      $outputFiles.Value.GetType() -ne [System.Management.Automation.PSCustomObject] -or
      $result.PSObject.Properties['Tenants'] -or $result.PSObject.Properties['Attachments']) {
    throw 'Maester 3.0 result OutputFiles metadata is missing or invalid.'
  }
  $expectedFiles = @{
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    OutputJsonFile       = $jsonPath
    OutputHtmlFile       = $reportPath
  }
  foreach ($name in $expectedFiles.Keys) {
    $field = $outputFiles.Value.PSObject.Properties[$name]
    if (-not $field -or $field.Value -isnot [string] -or -not $equals.Equals($field.Value, $expectedFiles[$name])) {
      throw "Maester 3.0 result OutputFiles.$name did not match expected path."
    }
  }

  # Bind assessment.json directly to the typed run result.
  $expectedJson = ConvertTo-Json -InputObject $result -Depth 5 -WarningAction SilentlyContinue
  $expectedJsonHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
    [Text.Encoding]::UTF8.GetBytes($expectedJson + [Environment]::NewLine)))
  $jsonHash = Assert-Maester300ArtifactHash -Path $jsonPath -ExpectedHash $expectedJsonHash `
    -FailureMessage 'Maester 3.0 assessment.json bytes disagreed with the typed pass-through result.'

  # Bind assessment.html to the pinned ReportTemplate.html and exact Get-MtHtmlReport output.
  $maester = Get-Module -Name Maester
  if (@($maester).Count -ne 1 -or $maester.Version -ne [version]'3.0.0' -or
      (Get-FileHash -LiteralPath (Join-Path $maester.ModuleBase 'assets/ReportTemplate.html') -Algorithm SHA256).Hash -cne $script:Maester300ReportTemplateSha256) {
    throw 'Maester 3.0 report template failed pinned SHA-256 verification.'
  }
  $expectedHtml = Maester\Get-MtHtmlReport -MaesterResults $result -RedactUserIdentity None
  $expectedHtmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData(
    [Text.Encoding]::UTF8.GetBytes($expectedHtml + [Environment]::NewLine)))
  $reportFile = Get-Item -LiteralPath $reportPath -ErrorAction Stop
  if ($reportFile -isnot [IO.FileInfo] -or $reportFile.LinkType -or $reportFile.Length -le 0) {
    throw 'Maester 3.0 generated no nonempty regular HTML report file.'
  }
  $htmlBytes = [IO.File]::ReadAllBytes($reportPath)
  $htmlHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($htmlBytes))
  if ($htmlHash -cne $expectedHtmlHash) {
    throw 'Maester 3.0 assessment.html bytes disagreed with the verified run rendering.'
  }

  if ($null -ne $VerifiedReportBytes) { $VerifiedReportBytes.Value = $htmlBytes }
  return [ordered]@{
    Outcome      = 'Completed'
    RunId        = $decoded.RunId
    Counts       = $decoded.Counts
    CoreCases    = $decoded.CoreCases
    Workloads    = $decoded.Workloads
    ReportSha256 = $htmlHash.ToLowerInvariant()
    JsonSha256   = $jsonHash
  }
}

function Send-Maester300Mail {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$MaesterResults,
    [Parameter(Mandatory)][string]$Sender,
    [Parameter(Mandatory)][string]$Recipient,
    [string]$Subject = 'Maester Test Results'
  )

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'

  $trimmedSender = $Sender.Trim()
  $trimmedRecipient = $Recipient.Trim()
  if ([string]::IsNullOrWhiteSpace($trimmedSender)) {
    throw 'Dedicated authorized MAIL_SENDER is required.'
  }
  if ([string]::IsNullOrWhiteSpace($trimmedRecipient)) {
    throw 'Mail recipient is required.'
  }
  if ([StringComparer]::OrdinalIgnoreCase.Equals($trimmedSender, $trimmedRecipient)) {
    throw 'MAIL_SENDER must be a dedicated authorized sender mailbox separate from MAIL_RECIPIENT.'
  }

  # Use Maester's own body builder (-CreateBodyOnly) to avoid Test-MtContext -SendMail
  # silently returning on app-only identities that intentionally omit unrelated broad read roles.
  $mailRequestBody = Maester\Send-MtMail -MaesterResults $MaesterResults -Recipient $trimmedRecipient -UserId $trimmedSender -Subject $Subject -CreateBodyOnly -ErrorAction Stop
  if ($mailRequestBody -isnot [Collections.IDictionary] -or
      -not $mailRequestBody.Contains('message') -or
      $mailRequestBody['message'] -isnot [Collections.IDictionary] -or
      [string]::IsNullOrWhiteSpace([string]$mailRequestBody['message']['subject']) -or
      $null -eq $mailRequestBody['message']['body'] -or
      [string]::IsNullOrWhiteSpace([string]$mailRequestBody['message']['body']['content'])) {
    throw 'Maester 3.0 mail payload builder returned an invalid message body.'
  }

  $toRecipients = @($mailRequestBody['message']['toRecipients'])
  if ($toRecipients.Count -ne 1 -or
      $null -eq $toRecipients[0] -or
      $null -eq $toRecipients[0]['emailAddress'] -or
      -not [StringComparer]::OrdinalIgnoreCase.Equals([string]$toRecipients[0]['emailAddress']['address'], $trimmedRecipient)) {
    throw "Maester 3.0 mail payload recipient did not exactly match intended recipient '$trimmedRecipient'."
  }
  foreach ($extraRecipientField in 'ccRecipients', 'bccRecipients') {
    if ($mailRequestBody['message'].Contains($extraRecipientField) -and @($mailRequestBody['message'][$extraRecipientField]).Count -gt 0) {
      throw "Maester 3.0 mail payload contained unexpected $extraRecipientField."
    }
  }

  $escapedSender = [uri]::EscapeDataString($trimmedSender)
  $sendMailUri = "https://graph.microsoft.com/v1.0/users/$escapedSender/sendMail"
  $response = Invoke-MgGraphRequest -Method POST -Uri $sendMailUri -Body $mailRequestBody -ContentType 'application/json' -OutputType HttpResponseMessage -ErrorAction Stop
  if ($null -eq $response -or -not $response.PSObject.Properties['StatusCode']) {
    throw 'Graph sendMail returned no HTTP response status; cannot confirm Graph acceptance.'
  }
  $statusCode = [int]$response.StatusCode
  if ($statusCode -ne 202) {
    throw "Graph sendMail returned unexpected HTTP status $statusCode (expected 202 Accepted)."
  }

  return [pscustomobject]@{
    Status         = 'GraphAccepted'
    HttpStatusCode = $statusCode
    Sender         = $trimmedSender
    Recipient      = $trimmedRecipient
  }
}

function Invoke-Maester300Assessment {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$OutputDirectory,
    [string[]]$ExpectedTenantIds = @(),
    [string[]]$EnabledWorkloads = @()
  )

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'

  $emptyTests = Join-Path $OutputDirectory 'no-custom-tests'
  $null = New-Item -ItemType Directory -Path $emptyTests
  $runId = [guid]::NewGuid().ToString('D')
  $parameters = @{
    Path                 = $emptyTests
    Config               = @{ Metadata = @{ RunId = $runId } }
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    ExcludeTestId        = @('MT.1060')
    SkipPack             = $true
    SkipGraphConnect     = $true
    SkipVersionCheck     = $true
    DisableTelemetry     = $true
    NonInteractive       = $true
    PassThru             = $true
  }

  # Maester reads this process-wide value in shared worker runspaces.
  $assessmentLock = [AppDomain]::CurrentDomain
  $assessmentLockHeld = $false
  try {
    [Threading.Monitor]::Enter($assessmentLock, [ref]$assessmentLockHeld)
    $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    try {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $null, 'Process')
      $output = @(Invoke-Maester @parameters 2>&1)
    }
    finally {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $previousDriftRoot, 'Process')
    }
  }
  finally {
    if ($assessmentLockHeld) { [Threading.Monitor]::Exit($assessmentLock) }
  }
  $verifiedReportBytes = $null
  $evidence = Get-Maester300AssessmentEvidence -Output $output -RunId $runId `
    -OutputDirectory $OutputDirectory -ExpectedTenantIds $ExpectedTenantIds `
    -EnabledWorkloads $EnabledWorkloads -VerifiedReportBytes ([ref]$verifiedReportBytes)

  return [pscustomobject]@{
    ReportPath          = Join-Path $OutputDirectory 'assessment.html'
    VerifiedReportBytes = $verifiedReportBytes
    Evidence            = $evidence
    Result              = $output[0]
  }
}
