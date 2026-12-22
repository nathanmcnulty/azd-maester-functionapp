param($Package, $LockedTests, $Work)

$ErrorActionPreference = 'Stop'
$root = Join-Path $Work 'locked-compatibility'
$whatIf = 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1'
$mdi = 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
$recommendations = 'Maester/Entra/Test-EntraRecommendations.Tests.ps1'
$core = 'Maester/Entra/Test-MtTenantCreationRestricted.Tests.ps1', 'Maester/Entra/Test-MtSecurityGroupCreationRestricted.Tests.ps1'
foreach ($relative in @($whatIf, $mdi, $recommendations) + $core) {
  $destination = Join-Path $root $relative
  $null = New-Item -ItemType Directory -Path (Split-Path $destination) -Force
  Copy-Item -LiteralPath (Join-Path $LockedTests $relative) -Destination $destination
}

# Keep the real locked core wrappers while replacing their service calls.
foreach ($relative in $core) {
  $path = Join-Path $root $relative
  $stub = 'BeforeAll { function Test-MtTenantCreationRestricted { $true }; function Test-MtSecurityGroupCreationRestricted { $true } }'
  [IO.File]::WriteAllText($path, $stub + "`n" + [IO.File]::ReadAllText($path))
}

$caCommands = 'Get-MtLicenseInformation', 'Get-MtUser', 'Test-MtCaWIFBlockLegacyAuthentication', 'Test-MtConditionalAccessWhatIf'
$commands = @('Get-MgContext', 'Get-MgEnvironment', 'Invoke-MgGraphRequest') + $caCommands
$saved = @{}
foreach ($name in $commands) { $saved[$name] = (Get-Item "function:$name" -ErrorAction Ignore).ScriptBlock }

function global:Get-MgContext {
  @{ Environment = 'Global'; AuthType = 'AppOnly'; TenantId = '11111111-1111-4111-8111-111111111111' }
}
function global:Get-MgEnvironment { param($Name) @{ GraphEndpoint = 'https://graph.microsoft.com' } }
function global:Get-MtLicenseInformation { 'P2' }
function global:Get-MtUser {
  param($Count, $UserType)
  $ids = switch ($UserType) {
    Member { $global:LockedAssessmentCase['Members'] }
    EmergencyAccess { $global:LockedAssessmentCase['Emergency'] }
  }
  foreach ($id in $ids) { @{ id = $id; userPrincipalName = "$id@example.invalid" } }
}
function global:Test-MtCaWIFBlockLegacyAuthentication {
  param($UserId)
  $global:LockedAssessmentCaCalls.Add("member:$UserId")
  $true
}
function global:Test-MtConditionalAccessWhatIf {
  param($UserId, $IncludeApplications, $ClientAppType)
  if ($IncludeApplications -cne '00000002-0000-0ff1-ce00-000000000000' -or $ClientAppType -cne 'exchangeActiveSync') {
    throw 'Unexpected What If request.'
  }
  $global:LockedAssessmentCaCalls.Add("emergency:$UserId")
}
function global:Invoke-MgGraphRequest {
  [CmdletBinding()]
  param([string]$Method, [uri]$Uri, $Headers, $OutputType, [switch]$SkipHttpErrorCheck, $StatusCodeVariable, $Body)
  if ($Uri.AbsoluteUri -ceq 'https://graph.microsoft.com/v1.0/organization') {
    return @{ value = @(@{ displayName = 'Synthetic organization' }) }
  }
  if ($Uri.AbsoluteUri -ceq 'https://graph.microsoft.com/v1.0/organization/11111111-1111-4111-8111-111111111111/branding/localizations/default/bannerLogo') {
    return
  }
  if ($Uri.Authority -ceq 'graph.microsoft.com' -and $Uri.AbsolutePath -ceq '/beta/directory/recommendations' -and
      $Method -ceq 'GET' -and $OutputType -ceq 'Hashtable') { return @{ value = @() } }
  if ($Uri.Authority -cne 'graph.microsoft.com' -or $Uri.AbsolutePath -cne '/beta/security/identities/healthIssues' -or
      $Method -cne 'GET' -or $Headers.ConsistencyLevel -cne 'eventual') {
    $global:FunctionCustomTransportAttempts++
    throw 'Unexpected Graph request.'
  }
  $global:LockedAssessmentMdiCalls.Add($Uri.Query)
  $case = $global:LockedAssessmentCase
  if ($case['Throw']) { throw $case['Throw'] }
  if ($case['ReturnNothing']) { return }
  $status = if ($Uri.Query -and $case['NextStatus']) { $case['NextStatus'] } elseif ($case['Status']) { $case['Status'] } else { 200 }
  $json = if ($Uri.Query) { $case['NextBody'] } else { $case['Body'] }
  if ($case['Original']) {
    if ($OutputType -cne 'Hashtable' -or $SkipHttpErrorCheck) { throw 'Unexpected original Graph request options.' }
    return (ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate)
  }
  if ($OutputType -cne 'HttpResponseMessage' -or -not $SkipHttpErrorCheck -or -not $StatusCodeVariable) {
    throw 'Raw response and status were not requested.'
  }
  $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
  $response.Content = [Net.Http.StringContent]::new($json)
  if ($case['RequestIdHeaders']) {
    if (-not $response.Headers.TryAddWithoutValidation('request-id', [string[]]$case['RequestIdHeaders'])) {
      throw 'Could not add synthetic request-id headers.'
    }
  }
  $response
}

$empty = '{"value":[]}'
$nextLink = 'https://graph.microsoft.com/beta/security/identities/healthIssues?$skiptoken=fixture'
$closed = @{
  displayName = 'Synthetic sensor health'; status = 'closed'; severity = 'medium'
  domainNames = @('example.invalid'); sensorDNSNames = @('sensor.example.invalid')
  recommendations = @('Synthetic recommendation'); createdDateTime = '2026-01-01T00:00:00Z'
}
function New-IssuePage {
  param([hashtable[]]$Values, [string]$NextLink)
  $page = @{ value = $Values }
  if ($NextLink) { $page['@odata.nextLink'] = $NextLink }
  $page | ConvertTo-Json -Depth 6 -Compress
}
$open = $closed.Clone()
$open.status = 'open'
$open.createdDateTime = '2026-01-02T00:00:00Z'
$suppressed = $closed.Clone()
$suppressed.status = 'suppressed'
$future = $closed.Clone()
$future.status = 'unknownFutureValue'
$future.sensorDNSNames = @('future.example.invalid')
$baselineError = 'custom.assessmentInvalid.junitErrors'
$providerRequestId = '4b4b4b4b-1111-4111-8111-111111111111'
$cases = @(
  @{ Name = 'original-empty'; Original = $true; Body = $empty; Failure = $baselineError; Calls = 1 }
  @{ Name = 'original-unavailable'; Original = $true; Throw = [IO.IOException]::new('private fixture exception'); Failure = $baselineError; Calls = 1 }
  @{ Name = 'original-malformed'; Original = $true; Body = '{"value":null}'; Failure = $baselineError; Calls = 1 }
  @{ Name = 'original-ca-singleton'; Original = $true; Body = $empty; Members = 'm1'; Emergency = 'e1'; Failure = $baselineError; Calls = 1 }
  @{ Name = 'empty'; Body = $empty; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'empty-with-keys-member'; Body = '{"value":[],"Keys":[]}'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'error-case-alias'; Body = '{"value":[],"ERROR":{"code":"SyntheticFailure"}}'; Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'continuation-case-alias'; Body = ('{"value":[],"@odata.NextLink":"' + $nextLink + '"}'); Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'keys-shadowing-error'; Body = '{"value":[],"Keys":[],"ERROR":{"code":"SyntheticFailure"}}'; Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'keys-shadowing-continuation'; Body = ('{"value":[],"Keys":[],"@odata.NextLink":"' + $nextLink + '"}'); Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'singleton'; Body = $empty; Members = 'm1'; Emergency = 'e1'; Ca = 'member:m1,emergency:e1'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'member-only'; Body = $empty; Members = 'm1'; Ca = 'member:m1'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'emergency-only'; Body = $empty; Emergency = 'e1'; Ca = 'emergency:e1'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'filtered-singleton'; Body = $empty; Members = 'm1', 'e1'; Emergency = 'e1'; Ca = 'member:m1,emergency:e1'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'multiple'; Body = $empty; Members = 'm1', 'm2'; Emergency = 'e1', 'e2'; Ca = 'member:m1,member:m2,emergency:e1,emergency:e2'; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 1 }
  @{ Name = 'closed'; Body = (New-IssuePage @($closed)); Mdi = 'Passed'; Calls = 1 }
  @{ Name = 'open-paged'; Body = (New-IssuePage @($closed) $nextLink); NextBody = (New-IssuePage @($open)); Mdi = 'Failed'; Calls = 2 }
  @{ Name = 'suppressed'; Body = (New-IssuePage @($suppressed)); Mdi = 'Skipped'; Calls = 1 }
  @{ Name = 'future-only'; Body = (New-IssuePage @($future)); Mdi = 'Skipped'; Calls = 1 }
  @{ Name = 'future-status'; Body = (New-IssuePage @($open, $future)); Mdi = 'Failed'; Calls = 1 }
  @{ Name = 'empty-paged'; Body = (New-IssuePage @() $nextLink); NextBody = $empty; Mdi = 'Skipped'; Reason = 'confirmedEmpty'; Calls = 2 }
  @{ Name = 'http401'; Status = 401; Body = '{"error":{"message":"private fixture body"}}'; Reason = 'http401'; Calls = 1
     RequestIdHeaders = $providerRequestId; ExpectedRequestId = $providerRequestId }
  @{ Name = 'http401-missing-request-id'; Status = 401; Body = $empty; Reason = 'http401'; Calls = 1; ExpectedRequestId = 'unavailable' }
  @{ Name = 'http401-malformed-request-id'; Status = 401; Body = $empty; Reason = 'http401'; Calls = 1
     RequestIdHeaders = 'private fixture header'; ExpectedRequestId = 'unavailable' }
  @{ Name = 'http401-repeated-request-id'; Status = 401; Body = $empty; Reason = 'http401'; Calls = 1
     RequestIdHeaders = $providerRequestId, '5b5b5b5b-1111-4111-8111-111111111111'; ExpectedRequestId = 'unavailable' }
  @{ Name = 'http403'; Status = 403; Body = $empty; Reason = 'http403'; Calls = 1; RequestIdHeaders = $providerRequestId }
  @{ Name = 'http404'; Status = 404; Body = $empty; Reason = 'http404'; Calls = 1 }
  @{ Name = 'http429'; Status = 429; Body = $empty; Reason = 'http429'; Calls = 1 }
  @{ Name = 'http503'; Status = 503; Body = $empty; Reason = 'http5xx'; Calls = 1 }
  @{ Name = 'transport'; Throw = [Net.Http.HttpRequestException]::new('private fixture exception'); Reason = 'transport'; Calls = 1 }
  @{ Name = 'request'; Throw = [IO.IOException]::new('private fixture exception'); Reason = 'request'; Calls = 1 }
  @{ Name = 'missing-response'; ReturnNothing = $true; Reason = 'missingResponse'; Calls = 1 }
  @{ Name = 'invalid-json'; Body = '{private fixture body'; Reason = 'invalidJson'; Calls = 1 }
  @{ Name = 'missing-value'; Body = '{"error":{"message":"private fixture body"}}'; Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'null-value'; Body = '{"value":null}'; Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'scalar-value'; Body = '{"value":{}}'; Reason = 'invalidCollection'; Calls = 1 }
  @{ Name = 'invalid-row'; Body = '{"value":[null]}'; Reason = 'invalidIssue'; Calls = 1 }
  @{ Name = 'invalid-status'; Body = '{"value":[{"displayName":"private fixture body","severity":"high","status":["open"]}]}'; Reason = 'invalidIssue'; Calls = 1 }
  @{ Name = 'duplicate-row-status'; Body = '{"value":[{"displayName":"Synthetic health issue","severity":"high","status":"open","stat\u0075s":"closed"}]}'; Reason = 'invalidJson'; Calls = 1 }
  @{ Name = 'duplicate-nested-key'; Body = '{"value":[{"displayName":"Synthetic health issue","severity":"high","status":"closed","additionalInformation":{"flag":1,"FLAG":2}}]}'; Reason = 'invalidJson'; Calls = 1 }
  @{ Name = 'duplicate-value'; Body = '{"value":[{}],"value":[]}'; Reason = 'invalidJson'; Calls = 1 }
  @{ Name = 'next-denied'; Body = (New-IssuePage @($closed) $nextLink); NextBody = $empty; NextStatus = 403; Reason = 'http403'; Calls = 2 }
  @{ Name = 'null-next'; Body = '{"value":[],"@odata.nextLink":null}'; Reason = 'invalidNextLink'; Calls = 1 }
  @{ Name = 'wrong-path-next'; Body = (New-IssuePage @() 'https://graph.microsoft.com/beta/security/identities/sensors'); Reason = 'invalidNextLink'; Calls = 1 }
  @{ Name = 'invalid-next-page'; Body = (New-IssuePage @($closed) $nextLink); NextBody = '{"value":null}'; Reason = 'invalidCollection'; Calls = 2 }
  @{ Name = 'cross-origin-next'; Body = (New-IssuePage @() 'https://example.invalid/beta/security/identities/healthIssues'); Reason = 'invalidNextLink'; Calls = 1 }
  @{ Name = 'repeated-next'; Body = (New-IssuePage @() $nextLink); NextBody = (New-IssuePage @() $nextLink); Reason = 'invalidNextLink'; Calls = 2 }
)
$maester = Get-Module Maester
$caMocks = @{}
foreach ($name in $caCommands) { $caMocks[$name] = (Get-Item "function:$name").ScriptBlock }
$originalCa = & $maester {
  param($Mocks)
  $originals = @{}
  foreach ($name in $Mocks.Keys) {
    $originals[$name] = (Get-Item "function:$name").ScriptBlock
    Set-Item "function:script:$name" $Mocks[$name]
  }
  $originals
} $caMocks
try {
  $populatedId = $null
  foreach ($case in $cases) {
    $global:LockedAssessmentCase = $case
    $global:LockedAssessmentCaCalls = [Collections.Generic.List[string]]::new()
    $global:LockedAssessmentMdiCalls = [Collections.Generic.List[string]]::new()
    $options = @{
      OutputFolder = Join-Path $Work "locked-$($case.Name)"
      NonInteractive = $true
      SkipGraphConnect = $true
      IncludeLongRunning = $true
      OutputFolderFileName = 'assessment'
      Verbosity = 'Detailed'
      PesterConfiguration = [PesterConfiguration]@{ TestRegistry = @{ Enabled = $false } }
    }
    $failure = $null
    $messages = @(& {
      try {
        $assessment = Invoke-MaesterFunctionCustomAssessment $Package $root $options -UseLockedTestCompatibility:(-not $case.Original)
        if ($assessment.Evidence.ExecutedCount -ne 1) { throw 'The fixture custom case was not executed.' }
      } catch { Set-Variable -Name failure -Value $_.Exception.Message -Scope 1 }
    } 6>&1 | ForEach-Object { [string]$_ })
    $expectedFailure = if ($case.Failure) { $case.Failure } elseif (-not $case.Mdi) { $baselineError }
    if ($failure -cne $expectedFailure) {
      throw "$($case.Name) failed with '$failure'. Expected '$expectedFailure'. $($messages -join "`n")"
    }
    $expectedQuery = if ($case.Calls -eq 2) { ',?$skiptoken=fixture' } else { '' }
    if (($global:LockedAssessmentCaCalls -join ',') -cne [string]$case.Ca -or
        $global:LockedAssessmentMdiCalls.Count -ne $case.Calls -or
        ($global:LockedAssessmentMdiCalls -join ',') -cne $expectedQuery -or
        ($messages -join "`n") -match 'private fixture') { throw "Unexpected requests or disclosure for $($case.Name)." }
    $markers = @($messages -clike 'custom.mdiDiagnostic *')
    $expectedMarker = if ($case.Reason) { "custom.mdiDiagnostic reason=$($case.Reason)" } else { '' }
    if (($markers -join "`n") -cne $expectedMarker) { throw "Unexpected MDI diagnostic for $($case.Name)." }
    $authorization = @($messages -clike 'custom.mdiAuthorization *')
    if ($case.ExpectedRequestId) {
      $expectedAuthorization = '^custom\.mdiAuthorization requestId=' + [regex]::Escape($case.ExpectedRequestId) +
        ' observedAtUtc=\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{7}\+00:00\. MT\.1059 received HTTP 401'
      if ($authorization.Count -ne 1 -or $authorization[0] -cnotmatch $expectedAuthorization -or
          $authorization[0] -cnotmatch 'SecurityIdentitiesHealth\.Read\.All.*Defender for Identity workspace and API entitlement') {
        throw "Missing bounded MDI authorization guidance for $($case.Name)."
      }
    } elseif ($authorization.Count) {
      throw "MDI authorization guidance was emitted for $($case.Name)."
    }
    $junit = @($messages -match '^custom.junitDiagnostic .*defenderMdi=1')
    if ($expectedFailure) {
      if ($junit.Count -ne 1) { throw "Missing MDI JUnit failure for $($case.Name)." }
    } else {
      $result = Get-Content (Join-Path $options.OutputFolder '*.json') -Raw | ConvertFrom-Json
      $mdiCases = @($result.Tests | Where-Object Id -Like 'MT.1059*')
      if ($mdiCases.Count -ne 1 -or $mdiCases[0].Result -cne $case.Mdi -or $result.ErrorCount -ne 0) {
        throw "Unexpected MDI assessment for $($case.Name)."
      }
      if ($case.Reason -ceq 'confirmedEmpty') {
        if ($mdiCases[0].Id -cne 'MT.1059' -or ($mdiCases[0] | ConvertTo-Json -Depth 5) -notmatch 'returned an empty Defender for Identity health issues collection') {
          throw 'The confirmed-empty report did not retain its named skip and reason.'
        }
      } else {
        if ($case.Name -ceq 'future-only' -and ($mdiCases[0] | ConvertTo-Json -Depth 5) -notmatch 'unrecognized Defender for Identity health issue status') {
          throw 'The unknown-state report did not retain its named skip reason.'
        }
        if ($mdiCases[0].Id -cnotmatch '^MT\.1059\.[0-9a-f]{32}$' -or ($populatedId -and $mdiCases[0].Id -cne $populatedId)) {
          throw 'Populated issue grouping did not retain its stable case ID.'
        }
        $populatedId = $mdiCases[0].Id
      }
    }
    [pscustomobject]@{ Case = $case.Name; Failure = $failure; Mdi = $case.Mdi; Reason = $case.Reason; GraphCalls = $case.Calls; JUnit = $junit }
  }

  foreach ($relative in $whatIf, $mdi, $recommendations) {
    $source = Join-Path $root $relative
    if ((Get-FileHash $source).Hash -cne (Get-FileHash (Join-Path $LockedTests $relative)).Hash) {
      throw 'Compatibility modified the caller-owned test tree.'
    }
    Add-Content -LiteralPath $source '# Unexpected source bytes'
    try {
      $failure = $null
      try { Invoke-MaesterFunctionCustomAssessment $Package $root $options -UseLockedTestCompatibility | Out-Null }
      catch { $failure = $_.Exception.Message }
      $expectedSourceError = switch ($relative) {
        $whatIf { 'assessment.whatIfSourceUnrecognized' }
        $recommendations { 'assessment.recommendationSourceUnrecognized' }
        default { 'assessment.mdiSourceUnrecognized' }
      }
      if ($failure -cne $expectedSourceError) { throw "Changed source was not rejected before discovery: $failure" }
    } finally { Copy-Item (Join-Path $LockedTests $relative) $source -Force }
  }
} finally {
  & $maester {
    param($Originals)
    foreach ($name in $Originals.Keys) { Set-Item "function:script:$name" $Originals[$name] }
  } $originalCa
  foreach ($name in $commands) {
    if ($saved[$name]) { Set-Item "function:global:$name" $saved[$name] }
    else { Remove-Item "function:global:$name" -ErrorAction Ignore }
  }
  Remove-Variable LockedAssessmentCase, LockedAssessmentCaCalls, LockedAssessmentMdiCalls -Scope Global -ErrorAction Ignore
}
