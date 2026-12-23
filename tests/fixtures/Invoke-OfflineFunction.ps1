param(
  [Parameter(Mandatory)][string]$App,
  [Parameter(Mandatory)][string]$Workspace,
  [Parameter(Mandatory)][string]$Scenario,
  [switch]$CoreModulesOnly
)

$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$App/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_CONFIG = $null
$env:MAESTER_PACK_LOCK = $null
$env:MAESTER_PACK_POLICY = $null
$env:MAESTER_PACK_HOME = "$Workspace/packs"
$env:STORAGE_ACCOUNT_NAME = 'offlinefixture'
$env:WEBSITE_SITE_NAME = 'offlinefixture'
$env:WEB_APP_NAME = 'offlinefixture'
$env:WEB_APP_RESOURCE_GROUP_NAME = 'offline'
$env:INCLUDE_EXCHANGE = (-not $CoreModulesOnly).ToString().ToLowerInvariant()
$env:INCLUDE_TEAMS = $env:INCLUDE_EXCHANGE
$env:INCLUDE_AZURE = ($Scenario -ceq 'CandidateAzureCoverage').ToString().ToLowerInvariant()
$env:MAIL_RECIPIENT = ''
$transport = [Collections.Generic.List[object]]::new()
$priorLatest = [Text.Encoding]::UTF8.GetBytes('previous complete report')
$script:latest = $priorLatest
$blockedTransport = [Collections.Generic.List[string]]::new()
$assessmentAttempts = [Collections.Generic.List[string]]::new()
$fixtureOutputFolders = [Collections.Generic.List[string]]::new()
$staleEvidence = switch ($Scenario) {
  'CandidateStaleEngine' { @{ Name = 'pester-engine.xml'; Content = '<test-run total="0" passed="0" failed="0" skipped="0" inconclusive="0" />' } }
  'CandidateStaleJson' { @{ Name = 'assessment.json'; Content = '{"previousRun":true}' } }
  'CandidateStaleHtml' { @{ Name = 'assessment.html'; Content = '<p>Previous report</p>' } }
}
$version = if ($Scenario -eq 'Rollback' -or $Scenario -like 'Legacy*') { '2.2.0' } else { '3.0.0' }
$recommendationScenario = $Scenario -clike 'LegacyRecommendation*'
$mdiScenario = $Scenario -clike 'LegacyMdi*'
$mdiRelative = 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1'
$mdiSource = Join-Path "$App/Modules/Maester/2.2.0/maester-tests" $mdiRelative
$recommendationSource = "$App/Modules/Maester/2.2.0/maester-tests/Maester/Entra/Test-EntraRecommendations.Tests.ps1"
if ($version -eq '2.2.0') {
  $originalRecommendationHash = (Get-FileHash -LiteralPath $recommendationSource).Hash
  $originalMdiHash = (Get-FileHash -LiteralPath $mdiSource).Hash
}
$global:FixtureRecommendationScenario = $Scenario
$global:FixtureRecommendationPages = [Collections.Generic.List[string]]::new()
$global:FixtureMdiMode = $Scenario
$global:FixtureMdiPages = [Collections.Generic.List[string]]::new()
$validationId = [guid]::NewGuid().ToString('D')
$invocationId = [guid]::NewGuid().ToString('D')

. (Join-Path $PSScriptRoot 'WorkerIdentityFixture.ps1')
$fixtureIdentity = New-FixtureWorkerIdentity
$fixtureProfile = New-FixtureWorkerArmProfile $fixtureIdentity -TenantOnly:($Scenario -ceq 'LegacyIdentityTenantOnly')
if ($Scenario -ceq 'LegacyIdentityForeignSubscription') {
  $fixtureProfile.Context.Subscription.Id = '00000000-0000-4000-8000-000000000009'
}
$env:MAESTER_WORKER_IDENTITY = ConvertTo-FixtureWorkerBinding $fixtureIdentity
if ($Scenario -ceq 'LegacyIdentityMissingBinding') { $env:MAESTER_WORKER_IDENTITY = $null }
$global:fixtureArmConnected = $false
function Connect-FixtureAzAccount {
  param([switch]$Identity, $Tenant, $Scope, [switch]$SkipContextPopulation, $ErrorAction)
  if (-not $Identity -or $Tenant -cne $fixtureIdentity.tenantId -or $Scope -cne 'Process' -or
      -not $SkipContextPopulation -or -not [Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment')) -or $ErrorAction -ne 'Stop') { throw 'Unsafe fixture ARM connection.' }
  $global:fixtureArmConnected = $true
  $fixtureProfile
}
function Get-FixtureAzContext {
  if (-not $global:fixtureArmConnected -or -not [Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) {
    Invoke-UnexpectedTransport
  }
  $fixtureProfile.Context
}
function Get-FixtureToken {
  param($ResourceUrl, $DefaultProfile, [switch]$AsSecureString, $ErrorAction)
  if (-not [object]::ReferenceEquals($DefaultProfile, $fixtureProfile) -or -not $AsSecureString -or $ErrorAction -ne 'Stop') {
    throw 'Fixture requested a token outside the bound profile.'
  }
  if ($ResourceUrl -ceq 'https://management.azure.com/') {
    $claims = switch -Exact ($Scenario) {
      'LegacyIdentityForeignArmPrincipal' { @{ oid = '00000000-0000-4000-8000-000000000009' } }
      'LegacyIdentityForeignArmAudience' { @{ aud = 'https://graph.microsoft.com/' } }
      default { @{} }
    }
    return New-FixtureWorkerArmToken $fixtureIdentity $claims
  }
  $token = [Security.SecureString]::new()
  foreach ($character in 'offline'.ToCharArray()) { $token.AppendChar($character) }
  @{ Token = $token }
}
function Invoke-FixtureConnection {}
function Connect-FixtureExchange {
  param([switch]$ManagedIdentity, $ShowBanner, $Organization, $ConnectionUri)
  if ($Scenario -eq 'CandidateExchangeConnectionFailure' -or
      ($Scenario -eq 'CandidateComplianceConnectionFailure' -and $ConnectionUri)) {
    throw 'Synthetic Exchange workload connection failure.'
  }
}
function Connect-FixtureTeams {
  param([switch]$Identity, $TenantId)
  if ($Scenario -eq 'CandidateTeamsConnectionFailure') { throw 'Synthetic Teams workload connection failure.' }
}
function Invoke-UnexpectedTransport {
  $blockedTransport.Add($MyInvocation.InvocationName)
  throw 'Unplanned transport attempted.'
}
function Invoke-FixturePut {
  [CmdletBinding()]
  param($Method, $Uri, $Headers, $InFile, [byte[]]$Body, $ContentType)
  $target = [uri]$Uri
  $expectedToken = switch -CaseSensitive ($target.Host) {
    'offlinefixture.blob.core.windows.net' { 'offline' }
    'offlinefixture.scm.azurewebsites.net' { (New-FixtureWorkerArmToken $fixtureIdentity).Token | ConvertFrom-SecureString -AsPlainText }
  }
  if ($Method -ne 'Put' -or -not $expectedToken -or $Headers.Authorization -cne "Bearer $expectedToken") {
    throw 'Unexpected report request.'
  }
  $content = if ($PSBoundParameters.ContainsKey('Body')) { ,$Body } else { ,[IO.File]::ReadAllBytes($InFile) }
  if ($target.AbsolutePath -like '/archive/*') {
    if ($version -eq '3.0.0' -and ($Headers['If-None-Match'] -cne '*' -or
        $target.AbsolutePath -cnotmatch '/maester-report-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-[a-f0-9]{32}\.html\.gz$')) {
      throw 'Candidate archive lost its unique create-only binding.'
    }
    if ($ContentType -cne 'application/gzip' -or $Headers['x-ms-blob-content-encoding'] -cne 'gzip') {
      throw 'Archive request lost its GZip metadata.'
    }
    $stream = [IO.MemoryStream]::new($content)
    $gzip = [IO.Compression.GzipStream]::new($stream, [IO.Compression.CompressionMode]::Decompress)
    $decoded = [IO.MemoryStream]::new()
    try {
      $gzip.CopyTo($decoded)
      $content = $decoded.ToArray()
    }
    finally {
      $gzip.Dispose()
      $stream.Dispose()
      $decoded.Dispose()
    }
  }
  $transport.Add(@{ Path = $target.AbsolutePath; ContentType = $ContentType; Content = $content; Source = $InFile })
  if ($Scenario -eq 'CandidateArchiveFailure' -and $target.AbsolutePath -like '/archive/*') { throw 'Synthetic archive upload failure.' }
  if ($target.AbsolutePath -eq '/latest/latest.html') {
    if ($Scenario -eq 'UploadFailure') { throw 'Synthetic latest upload failure.' }
    $script:latest = $content
  }
}

Set-Alias -Name Get-AzContext -Value Get-FixtureAzContext
Set-Alias -Name Get-AzAccessToken -Value Get-FixtureToken
foreach ($command in 'Disable-AzContextAutosave', 'Invoke-MgGraphRequest') {
  Set-Alias -Name $command -Value Invoke-FixtureConnection
}
Set-Alias -Name Connect-ExchangeOnline -Value Connect-FixtureExchange
Set-Alias -Name Connect-MicrosoftTeams -Value Connect-FixtureTeams
if ($Scenario -clike 'Candidate*ConnectionFailure') { Set-Alias -Name Start-Sleep -Value Invoke-FixtureConnection }
Set-Alias -Name Connect-AzAccount -Value Connect-FixtureAzAccount
Set-Alias -Name Connect-MgGraph -Value Connect-FixtureGraph
Set-Alias -Name Get-MgContext -Value Get-FixtureGraphContext
Set-Alias -Name Invoke-WebRequest -Value Invoke-UnexpectedTransport
Set-Alias -Name Invoke-RestMethod -Value Invoke-FixturePut

function Connect-FixtureGraph {
  param([switch]$Identity, $Environment, $ContextScope, [switch]$NoWelcome, $ErrorAction)
  if ($Scenario -cin 'LegacyIdentityMissingBinding', 'LegacyIdentityForeignArmPrincipal', 'LegacyIdentityForeignArmAudience',
      'LegacyIdentityForeignSubscription') {
    Invoke-UnexpectedTransport
  }
  if (-not $Identity -or $Environment -cne 'Global' -or $ContextScope -cne 'Process' -or
      -not $NoWelcome -or -not [Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment')) -or $ErrorAction -ne 'Stop') { throw 'Unsafe fixture Graph connection.' }
}
$global:fixtureGraphDisconnected = $false
function global:Get-FixtureGraphContext {
  if ($global:fixtureGraphDisconnected) { return }
  $override = switch -Exact ($Scenario) {
    'LegacyIdentityForeignGraphClient' { @{ ClientId = '00000000-0000-4000-8000-000000000009' } }
    'LegacyIdentityForeignGraphTenant' { @{ TenantId = '00000000-0000-4000-8000-000000000009' } }
    'LegacyIdentityDelegatedGraph' { @{ AuthType = 'Delegated' } }
    default { @{} }
  }
  New-FixtureWorkerGraphContext $fixtureIdentity $override
}
function global:Get-FixtureGraphEnvironment { param($Name) @{ GraphEndpoint = 'https://graph.microsoft.com' } }
function global:Invoke-FixtureDiscoveryGraph {
  [CmdletBinding()]
  param([uri]$Uri, $Method, $Headers, $OutputType, [switch]$SkipHttpErrorCheck, $StatusCodeVariable)
  if ($Method -cne 'GET' -or $Uri.Host -cne 'graph.microsoft.com') { throw 'Unexpected Graph fixture destination.' }
  switch -Exact ($Uri.AbsolutePath) {
    '/beta/directory/recommendations' {
      $global:FixtureRecommendationPages.Add($Uri.Query)
      if ($OutputType -cne 'Hashtable') { throw 'Unexpected recommendation response shape requested.' }
      $finding = @{ id = 'fixture_first'; displayName = 'Synthetic active finding'; recommendationType = 'fixture'
        status = 'active'; priority = 'low'; insights = 'Synthetic detail'; benefits = 'Synthetic policy'
        remediationImpact = 'None'; actionSteps = @() }
      if ($Uri.Query -ceq '?$skiptoken=two') {
        if ($global:FixtureRecommendationScenario -ceq 'LegacyRecommendationLateDenied') {
          throw [Net.Http.HttpRequestException]::new('Synthetic second page forbidden.', $null, [Net.HttpStatusCode]::Forbidden)
        }
        if ($global:FixtureRecommendationScenario -ceq 'LegacyRecommendationRepeatedPage') {
          return @{ value = @(); '@odata.nextLink' = $Uri.AbsoluteUri }
        }
        if ($global:FixtureRecommendationScenario -ceq 'LegacyRecommendationComplete') { return @{ value = @($finding) } }
        return @{ value = @() }
      }
      if ($Uri.Query -cne '?$expand=impactedResources') { throw 'Unexpected recommendation query.' }
      switch ($global:FixtureRecommendationScenario) {
        'LegacyRecommendationFirstDenied' {
          throw [Net.Http.HttpRequestException]::new('Synthetic first page unauthorized.', $null, [Net.HttpStatusCode]::Unauthorized)
        }
        'LegacyRecommendationEmpty' { return @{ value = @() } }
        'LegacyRecommendationMalformed' { return @{ value = $null } }
      }
      $next = if ($global:FixtureRecommendationScenario -ceq 'LegacyRecommendationForeignContinuation') {
        'https://fixture.invalid/beta/directory/recommendations?$skiptoken=two'
      } else { 'https://graph.microsoft.com/beta/directory/recommendations?$skiptoken=two' }
      return @{
        value = @(if ($global:FixtureRecommendationScenario -cne 'LegacyRecommendationComplete') { $finding })
        '@odata.nextLink' = $next
      }
    }
    '/beta/security/identities/healthIssues' {
      if ($OutputType -cne 'HttpResponseMessage' -or -not $SkipHttpErrorCheck -or
          -not $StatusCodeVariable -or $Headers.ConsistencyLevel -cne 'eventual' -or
          $Uri.Query -cnotin @('', '?$skiptoken=fixture')) {
        throw 'Unexpected MDI response shape requested.'
      }
      $global:FixtureMdiPages.Add($Uri.Query)
      $code = 200
      $page = @{ value = @() }
      switch ($global:FixtureMdiMode) {
        'LegacyMdiFinding' {
          $page.value = @(@{ displayName = 'Synthetic MDI finding'; status = 'open'; severity = 'high'
              domainNames = @('example.invalid'); sensorDNSNames = @('sensor.example.invalid')
              createdDateTime = '2026-01-01T00:00:00Z'; recommendations = @() })
        }
        'LegacyMdiLateDenied' {
          if ($Uri.Query) { $code = 403 }
          else { $page['@odata.nextLink'] = 'https://graph.microsoft.com/beta/security/identities/healthIssues?$skiptoken=fixture' }
        }
        'LegacyMdiMalformed' { $page.value = $null }
        'LegacyMdiFutureOnly' {
          $page.value = @(@{ displayName = 'Synthetic future status'; status = 'unknownFutureValue'; severity = 'high'
              createdDateTime = '2026-01-01T00:00:00Z'; recommendations = @() })
        }
        'LegacyMdiTransport' { throw [Net.Http.HttpRequestException]::new('private provider details') }
      }
      $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$code)
      $body = if ($global:FixtureMdiMode -eq 'LegacyMdiDuplicateStatus') {
        '{"value":[{"displayName":"Synthetic contradictory status","severity":"high","status":"open","status":"closed"}]}'
      } else { $page | ConvertTo-Json -Depth 6 -Compress }
      $response.Content = [Net.Http.StringContent]::new($body)
      return $response
    }
    '/v1.0/organization' { return [pscustomobject]@{ value = @([pscustomobject]@{ DisplayName = 'Fixture' }) } }
    '/v1.0/subscribedSkus' {
      if ($global:FixtureRecommendationScenario -ceq 'LegacyRecommendationLicenseDenied') {
        throw [Net.Http.HttpRequestException]::new('Synthetic license read forbidden.', $null, [Net.HttpStatusCode]::Forbidden)
      }
      return [pscustomobject]@{ value = @() }
    }
    '/v1.0/organization/00000000-0000-4000-8000-000000000001/branding/localizations/default/bannerLogo' {
      return [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound)
    }
    default { throw "Unexpected Graph fixture request '$Uri'." }
  }
}
if ($recommendationScenario -or $mdiScenario) {
  Set-Alias -Scope Global Get-MgContext Get-FixtureGraphContext
  Set-Alias -Scope Global Get-MgEnvironment Get-FixtureGraphEnvironment
  Set-Alias Invoke-MgGraphRequest Invoke-FixtureDiscoveryGraph
}

function Invoke-FixtureLegacyTenantCheck {
  if ($Scenario -eq 'LegacyAuthorization') { throw [UnauthorizedAccessException]::new('Synthetic provider denied the request.') }
  if ($Scenario -eq 'LegacyStructuredError') { throw [Net.Http.HttpRequestException]::new('Synthetic provider runtime error.') }
  return $false
}
function Invoke-FixtureLegacyGroupCheck { return $true }

function Invoke-FixtureAssessment {
  param($Path, $Config, $OutputFolder, $OutputFolderFileName, [switch]$SkipPack,
    [switch]$SkipGraphConnect, [switch]$SkipVersionCheck, [switch]$DisableTelemetry,
    [switch]$NonInteractive, [switch]$PassThru, $PesterConfiguration, [string[]]$ExcludeTestId)

  $assessmentAttempts.Add($Scenario)
  $fixtureOutputFolders.Add($OutputFolder)
  $expectedModules = @{
    'Az.Accounts' = '5.5.3'; 'Microsoft.Graph.Authentication' = '2.41.0'; Maester = $version
    Pester = '6.2.0'; 'DnsClient-PS' = '1.2.1'
  }
  if (-not $CoreModulesOnly) {
    $expectedModules += @{ ExchangeOnlineManagement = '3.10.1'; PackageManagement = '1.4.8.1'; PowerShellGet = '2.2.5'; MicrosoftTeams = '8.0.0' }
  }
  foreach ($name in $expectedModules.Keys) {
    $loaded = @(Get-Module -Name $name)
    if ($loaded.Count -ne 1 -or $loaded[0].Version.ToString() -cne $expectedModules[$name] -or
        -not $loaded[0].Path.StartsWith("$App/Modules/$name/$($expectedModules[$name])/", [StringComparison]::Ordinal)) {
      throw "Unexpected loaded module '$name': $($loaded.Path)."
    }
  }
  & (Get-Module Maester) {
    param($Attempts)
    $script:OfflineAttempts = $Attempts
    foreach ($command in 'Invoke-WebRequest', 'Invoke-RestMethod', 'Invoke-MgGraphRequest', 'Connect-MgGraph', 'Send-MtMail', 'Install-MtPack', 'Restore-MtPack') {
      Set-Item "function:script:$command" -Value {
        $script:OfflineAttempts.Add($MyInvocation.MyCommand.Name)
        throw 'Maester transport is forbidden in the offline fixture.'
      }
    }
  } $blockedTransport

  $custom = Join-Path $Workspace 'Custom'
  $null = New-Item -ItemType Directory -Path $custom
  @'
Describe 'Offline controls' {
    It 'FIXTURE.1001: policy finding' { 42 | Should -Be 7 }
}
'@ | Set-Content -LiteralPath "$custom/Fixture.Tests.ps1"

  if ($version -eq '2.2.0') {
    if ($Path -cne (Join-Path $OutputFolder 'maester-tests') -or
        (Get-FileHash -LiteralPath (Join-Path $Path 'Maester/Entra/Test-EntraRecommendations.Tests.ps1')).Hash -ceq $originalRecommendationHash -or
        (Get-FileHash -LiteralPath (Join-Path $Path $mdiRelative)).Hash -ceq $originalMdiHash -or
        -not ($PassThru -and $DisableTelemetry -and $SkipVersionCheck -and $NonInteractive) -or
        $OutputFolderFileName -cne 'assessment') {
      throw 'The default runner did not request locked-suite evidence.'
    }
    Set-Alias -Scope Global -Name Test-MtTenantCreationRestricted -Value Invoke-FixtureLegacyTenantCheck
    Set-Alias -Scope Global -Name Test-MtSecurityGroupCreationRestricted -Value Invoke-FixtureLegacyGroupCheck
    $keep = @('Test-MtTenantCreationRestricted.Tests.ps1', 'Test-MtSecurityGroupCreationRestricted.Tests.ps1')
    if ($recommendationScenario) { $keep += 'Test-EntraRecommendations.Tests.ps1' }
    if ($mdiScenario) { $keep += 'Test-MtMdiHealthIssues.Tests.ps1' }
    if ($recommendationScenario -or $mdiScenario) {
      & (Get-Module Maester) {
        Set-Alias -Scope Script Invoke-MgGraphRequest Invoke-FixtureDiscoveryGraph
      }
    }
    if ($Scenario -eq 'LegacyIncomplete') { $keep = @($keep[0]) }
    $PesterConfiguration.Run.ExcludePath = @(Get-ChildItem -LiteralPath $Path -Recurse -Filter '*.Tests.ps1' |
      Where-Object Name -CNotIn $keep | ForEach-Object FullName)
    $legacyOptions = @{
      Path = $Path; OutputFolder = $OutputFolder; OutputFolderFileName = $OutputFolderFileName
      NonInteractive = $true; SkipGraphConnect = $true; SkipVersionCheck = $true
      DisableTelemetry = $true; PesterConfiguration = $PesterConfiguration; PassThru = $true
    }
    $legacy = Maester\Invoke-Maester @legacyOptions
    $expectedTotal = $keep.Count
    if ($recommendationScenario) {
      $rows = @($legacy.Tests | Where-Object Id -like 'MT.1024*')
      $expectedRecommendationResult = switch ($Scenario) {
        'LegacyRecommendationComplete' { 'Failed' }
        'LegacyRecommendationLicenseDenied' { 'Error' }
      }
      if ($expectedRecommendationResult) {
        if ($rows.Count -ne 1 -or $rows[0].Id -cne 'MT.1024.first' -or $rows[0].Result -cne $expectedRecommendationResult) {
          throw 'The genuine recommendation row changed.'
        }
      } else {
        if ($rows.Count -ne 0) { throw 'Empty or incomplete discovery produced recommendation rows.' }
        $expectedTotal--
      }
    }
    if ($mdiScenario) {
      $rows = @($legacy.Tests | Where-Object Id -like 'MT.1059*')
      switch ($Scenario) {
        'LegacyMdiEmpty' {
          if ($rows.Count -ne 1 -or $rows[0].Id -cne 'MT.1059' -or $rows[0].Result -cne 'Skipped') {
            throw 'Authorized empty MDI did not produce a named skip.'
          }
        }
        'LegacyMdiFutureOnly' {
          if ($rows.Count -ne 1 -or $rows[0].Id -cnotmatch '^MT\.1059\.[0-9a-f]{32}$' -or $rows[0].Result -cne 'Skipped') {
            throw 'An unrecognized MDI status did not produce a named skip.'
          }
        }
        'LegacyMdiFinding' {
          if ($rows.Count -ne 1 -or $rows[0].Id -cnotmatch '^MT\.1059\.[0-9a-f]{32}$' -or $rows[0].Result -cne 'Failed') {
            throw 'The genuine MDI policy finding changed.'
          }
        }
        default {
          if ($rows.Count -ne 0) { throw 'Incomplete MDI discovery produced assessment rows.' }
          $expectedTotal--
        }
      }
    }
    if ($legacy.TotalCount -ne $expectedTotal) { throw 'The expected packaged controls did not produce results.' }
    if ($Scenario -eq 'LegacyEmittedError') { Write-Error 'Synthetic emitted Continue error.' -ErrorAction Continue }
    return $legacy
  }

  if (-not ($SkipPack -and $SkipGraphConnect -and $SkipVersionCheck -and $DisableTelemetry -and $NonInteractive -and $PassThru) -or
      $Config -isnot [hashtable] -or $Config.Count -ne 0 -or @(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0 -or
      $OutputFolderFileName -cne 'assessment' -or $ExcludeTestId.Count -ne 1 -or
      $ExcludeTestId[0] -cne 'MT.1060' -or
      $null -ne [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')) {
    throw 'Candidate did not select the isolated native baseline.'
  }

  if ($Scenario -eq 'Finding') {
    $pack = @(Get-MtPack -Id 'maester.zero-trust-assessment')
    if ($pack.Count -ne 1 -or -not $pack[0].BuiltIn -or $pack[0].Status -cne 'Ready' -or $pack[0].Tests -le 0) {
      throw 'The packaged Zero Trust pack was not discovered.'
    }
    $global:fixtureGraphDisconnected = $true
    try { $builtIn = Maester\Invoke-Maester @PSBoundParameters -DryRun -TestId 'MT.1068', 'MT.1069' }
    finally { $global:fixtureGraphDisconnected = $false }
    foreach ($id in 'MT.1068', 'MT.1069') {
      $row = @($builtIn.Tests | Where-Object Id -CEQ $id)
      if ($row.Count -ne 1 -or $row[0].Format -cne 'Native' -or $row[0].ReasonCode -cne 'ServiceNotConnected') {
        throw "Packaged native control '$id' was not discovered with the expected service gate."
      }
    }
    Remove-Item -LiteralPath "$OutputFolder/assessment.html", "$OutputFolder/assessment.json"
  }

  $hasNativeError = $Scenario -in 'RuntimeError', 'JsonForgedErrorCount', 'TypedForgedErrorCount'
  $oneRow = $Scenario -like '*OneRow*'
  if (-not $oneRow) {
    $null = New-MtTest -Id 'FIXTURE.1002' -Title 'Native fixture' -Path $custom
    $outcome = if ($hasNativeError) { "throw [IO.IOException]::new('Synthetic native runtime error.')" } else { 'return $true' }
    @"
function Test-Fixture1002 {
    [MaesterTest(Id = 'FIXTURE.1002', Title = 'Native fixture', Service = 'None')]
    [CmdletBinding()]
    param()
    $outcome
}
"@ | Set-Content -LiteralPath "$custom/Test.FIXTURE.1002.ps1"
  }
  $junitPath = $PesterConfiguration.TestResult.OutputPath
  if ($junitPath -cne (Join-Path $OutputFolder 'pester-engine.xml') -or $PesterConfiguration.TestResult.OutputFormat -cne 'NUnit3') {
    throw 'Candidate did not request a raw, request-local Pester engine witness.'
  }
  if ($Scenario -eq 'CandidateDiscoveryFailure') {
    "BeforeDiscovery { throw [IO.IOException]::new('Synthetic discovery failure.') }" |
      Set-Content -LiteralPath "$custom/FailedDiscovery.Tests.ps1"
  }
  $PSBoundParameters.Path = $custom
  if ($Scenario -in 'CandidateEngineNotRun', 'CandidateStaleEngine') {
    Remove-Item -LiteralPath "$custom/Fixture.Tests.ps1"
    $global:LASTEXITCODE = 0
    $assessment = Maester\Invoke-Maester @PSBoundParameters -SkipBuiltIn
    if ($assessment.TotalCount -ne 1 -or $assessment.PassedCount -ne 1 -or
        $assessment.Tests[0].Format -cne 'Native' -or
        (Get-Item -LiteralPath "$OutputFolder/assessment.html").Length -le 0 -or
        ($Scenario -eq 'CandidateEngineNotRun' -and (Test-Path -LiteralPath $junitPath))) {
      throw 'Expected a complete native result without a current Pester engine witness.'
    }
    return $assessment
  }
  $assessment = Maester\Invoke-Maester @PSBoundParameters -SkipBuiltIn
  $typed = if ($hasNativeError) { 'Error' } else { 'Passed' }
  $errorCount = if ($hasNativeError) { 1 } else { 0 }
  $jsonPath = Join-Path $OutputFolder 'assessment.json'
  $json = ConvertFrom-Json -InputObject (Get-Content -LiteralPath $jsonPath -Raw) -NoEnumerate
  $expectedNativeCount = if ($oneRow) { 0 } else { 1 }
  foreach ($evidence in $assessment, $json) {
    $policy = @($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1001')
    $native = @($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1002')
    if ($evidence.SchemaVersion -cne '2.1' -or $evidence.TotalCount -ne (1 + $expectedNativeCount) -or
        $evidence.Tests -isnot [array] -or $evidence.ErrorCount -ne $errorCount -or
        $policy.Count -ne 1 -or $policy[0].Format -cne 'Pester' -or $policy[0].Result -cne 'Failed' -or
        $native.Count -ne $expectedNativeCount -or
        ($expectedNativeCount -and ($native[0].Format -cne 'Native' -or $native[0].Result -cne $typed))) {
      throw "Unexpected typed outputs: $($evidence.Tests | Select-Object Id, Format, Result, ReasonCode, ReasonDetail, Diagnostics | ConvertTo-Json -Compress)."
    }
  }
  if ((Get-Item -LiteralPath "$OutputFolder/assessment.md").Length -le 0) {
    throw 'The assessment Markdown report is empty.'
  }
  if ($Scenario -eq 'CandidateAuthorizationLabelledFailed') {
    $policy = $assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1001'
    $providerError = [Management.Automation.ErrorRecord]::new(
      [UnauthorizedAccessException]::new('Synthetic provider request denied.'), 'Authorization_RequestDenied',
      [Management.Automation.ErrorCategory]::PermissionDenied, $null)
    $policy.ErrorRecord = @($policy.ErrorRecord) + $providerError
  }
  if ($Scenario -eq 'CandidateEmittedError') { Write-Error 'Synthetic emitted Continue error.' -ErrorAction Continue }
  if ($Scenario -eq 'CandidateNativeDiagnostic') {
    $native = $assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1002'
    $native.Diagnostics = @('ERROR: Synthetic native provider authorization error.')
  }
  if ($Scenario -eq 'CandidateJUnitErrorNode') {
    $junit = [xml](Get-Content -LiteralPath $junitPath -Raw)
    $case = $junit.SelectSingleNode('//test-case')
    $null = $case.AppendChild($junit.CreateElement('error'))
    $junit.Save($junitPath)
  }
  if ($Scenario -eq 'CandidateIncompleteJUnit') {
    $junit = [xml](Get-Content -LiteralPath $junitPath -Raw)
    $junit.DocumentElement.SetAttribute('total', '0')
    $junit.Save($junitPath)
  }
  $writeJson = $false
  if ($Scenario -match '^(Json|Typed)(.+)$') {
    $mutation = $Matches[2]
    $writeJson = $Matches[1] -eq 'Json'
    $evidence = $assessment
    if ($writeJson) { $evidence = $json }
    switch ($mutation) {
      'ArrayRoot' { $evidence = ,$evidence }
      'ScalarRoot' { $evidence = 'report' }
      'NullRoot' { $evidence = $null }
      'ArraySelection' { $evidence.Selection = ,$evidence.Selection }
      'ScalarSelection' { $evidence.Selection = $false }
      'NullSelection' { $evidence.Selection = $null }
      'ScalarTests' {
        $evidence.Tests = $evidence.Tests[0]
        $evidence.TotalCount = 1
      }
      'NullTests' { $evidence.Tests = $null }
      'RankTwoTests' {
        $rankTwo = [object[,]]::new(1, 2)
        $rankTwo[0, 0] = $evidence.Tests[0]
        $rankTwo[0, 1] = $evidence.Tests[1]
        $evidence.Tests = $rankTwo
      }
      'ArrayRow' { $evidence.Tests[0] = ,$evidence.Tests[0] }
      'ScalarRow' { $evidence.Tests[0] = 42 }
      'NullRow' { $evidence.Tests[0] = $null }
      'BooleanResult' { $evidence.Tests[0].Result = $true }
      'ArrayFormat' { $evidence.Tests[0].Format = ,$evidence.Tests[0].Format }
      'ArrayReasonCode' { $evidence.Tests[0].ReasonCode = ,$evidence.Tests[0].ReasonCode }
      'ArraySchemaVersion' { $evidence.SchemaVersion = ,$evidence.SchemaVersion }
      'ArrayCatalogVersion' { $evidence.CatalogVersion = ,$evidence.CatalogVersion }
      'ArrayExecutedAt' { $evidence.ExecutedAt = ,$evidence.ExecutedAt }
      'StringDryRun' { $evidence.Selection.DryRun = 'false' }
      'StringTotalCount' { $evidence.TotalCount = '2' }
      'BooleanErrorCount' { $evidence.ErrorCount = $false }
      'OneRowPassedInsteadOfFailed' {
        $evidence.PassedCount = 1
        $evidence.FailedCount = 0
      }
      'OneRowMissingFailedCount' { $evidence.PSObject.Properties.Remove('FailedCount') }
      'OneRowStringFailedCount' { $evidence.FailedCount = '1' }
      { $_ -match '^OneRowWrong(.+Count)$' } {
        $name = $mutation.Substring('OneRowWrong'.Length)
        $evidence.$name++
      }
      'MissingReasonCode' { $evidence.Tests[0].PSObject.Properties.Remove('ReasonCode') }
      'NulSchemaVersion' { $evidence.SchemaVersion = $evidence.SchemaVersion.Insert(1, "`0") }
      'NulCatalogVersion' { $evidence.CatalogVersion = $evidence.CatalogVersion.Insert(1, "`0") }
      'NulFormat' { $evidence.Tests[0].Format = $evidence.Tests[0].Format.Insert(1, "`0") }
      'NulResult' { $evidence.Tests[0].Result = $evidence.Tests[0].Result.Insert(1, "`0") }
      'FormatCase' { $evidence.Tests[0].Format = $evidence.Tests[0].Format.ToLowerInvariant() }
      'ResultCase' { $evidence.Tests[0].Result = $evidence.Tests[0].Result.ToLowerInvariant() }
      'DuplicateId' { $evidence.Tests[1].Id = $evidence.Tests[0].Id.ToLowerInvariant() }
      'NoExecutedRows' {
        ($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1001').Result = 'Skipped'
        ($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1002').Result = 'NotRun'
        $evidence.FailedCount = 0
        $evidence.PassedCount = 0
        $evidence.SkippedCount = 1
        $evidence.NotRunCount = 1
      }
      'ForgedErrorCount' {
        # Forge a zero summary over a real native Error row in the source under test.
        $evidence.ErrorCount = 0
        if ($writeJson) {
          $assessment.ErrorCount = 0
          $assessment.PassedCount = 1
          ($assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1002').Result = 'Passed'
        }
      }
      default { throw "Unknown evidence mutation '$mutation'." }
    }
    if ($writeJson) { $json = $evidence } else { $assessment = $evidence }
  }
  else {
    switch ($Scenario) {
      'Finding' {}
      { $_ -cin 'CandidateCoreMissing', 'CandidateWorkloadMissing', 'CandidateWorkloadSkipped', 'CandidateCoverageConflict', 'CandidateCatalogConflict', 'CandidateAzureCoverage' } {}
      'OneRow' {}
      'RuntimeError' {}
      'UploadFailure' {}
      { $_ -in @('CandidateAuthorizationLabelledFailed', 'CandidateEmittedError', 'CandidateIncompleteJUnit',
          'CandidateJUnitErrorNode', 'CandidateDiscoveryFailure', 'CandidateNativeDiagnostic', 'CandidateArchiveFailure') } {}
      'CandidateSubstitutedHtml' { [IO.File]::WriteAllText("$OutputFolder/assessment.html", '<p>Unrelated report</p>') }
      'EmptyHtml' { [IO.File]::WriteAllText("$OutputFolder/assessment.html", '') }
      default {
        $writeJson = $true
        switch ($Scenario) {
          'ReorderedJson' { [array]::Reverse($json.Tests) }
          'BothOneRowPassedInsteadOfFailed' {
            foreach ($evidence in $assessment, $json) {
              $evidence.PassedCount = 1
              $evidence.FailedCount = 0
            }
          }
          'MismatchedJson' {
            ($json.Tests | Where-Object Id -CEQ 'FIXTURE.1001').Result = 'Skipped'
            $json.FailedCount = 0
            $json.SkippedCount = 1
          }
          'CandidateMatchingInvalidSkip' {
            foreach ($evidence in $assessment, $json) {
              ($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1001').Result = 'Skipped'
              $evidence.FailedCount = 0
              $evidence.SkippedCount = 1
            }
          }
          'CandidateJsonAuthorizationLabelledFailed' {
            $row = $json.Tests | Where-Object Id -CEQ 'FIXTURE.1001'
            $row.ErrorRecord = @($row.ErrorRecord) + [pscustomobject]@{ FullyQualifiedErrorId = 'Authorization_RequestDenied' }
          }
          'CandidateUnknownResult' {
            foreach ($evidence in $assessment, $json) {
              ($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1001').Result = 'UnknownFutureValue'
            }
          }
          'MismatchedFormat' { ($json.Tests | Where-Object Id -CEQ 'FIXTURE.1002').Format = 'Pester' }
          'MismatchedId' { $json.Tests[0].Id = 'FIXTURE.9999' }
          'IdCase' { $json.Tests[0].Id = $json.Tests[0].Id.ToLowerInvariant() }
          'IdNul' { $json.Tests[0].Id = $json.Tests[0].Id.Insert(1, "`0") }
          'ReasonCase' {
            $assessment.Tests[0].ReasonCode = 'FixtureReason'
            $json.Tests[0].ReasonCode = 'fixturereason'
          }
          'ReasonNul' {
            $assessment.Tests[0].ReasonCode = 'FixtureReason'
            $json.Tests[0].ReasonCode = "Fixture`0Reason"
          }
          'NullVsEmptyReason' {
            $assessment.Tests[0].ReasonCode = $null
            $json.Tests[0].ReasonCode = ''
          }
          'MismatchedTime' { $json.ExecutedAt = $json.ExecutedAt.AddSeconds(1) }
          default { throw "Unknown cross-source scenario '$Scenario'." }
        }
      }
    }
  }
  if ($writeJson) {
    ConvertTo-Json -InputObject $json -Depth 30 | Set-Content -LiteralPath $jsonPath
  }
  # The package fixture runs real locked Maester/Pester with synthetic controls.
  # Mock provider-derived native rows from the same pinned catalog for coverage checks.
  if ($Scenario -cin @('Finding', 'OneRow', 'ReorderedJson', 'UploadFailure', 'CandidateArchiveFailure',
      'CandidateCoreMissing', 'CandidateWorkloadMissing', 'CandidateWorkloadSkipped', 'CandidateCoverageConflict', 'CandidateCatalogConflict', 'CandidateAzureCoverage')) {
    $catalog = Get-Content -LiteralPath "$App/Modules/Maester/3.0.0/Maester.TestCatalog.json" -Raw | ConvertFrom-Json
    $ids = @('MT.1068', 'MT.1069')
    if (-not $CoreModulesOnly) { $ids += @('CIS.M365.1.3.3', 'CIS.M365.3.2.1', 'CIS.M365.8.1.1') }
    if ($Scenario -ceq 'CandidateAzureCoverage') { $ids += 'CIS.M365.9.1.1' }
    if ($Scenario -ceq 'CandidateCoreMissing') { $ids = @($ids | Where-Object { $_ -cne 'MT.1069' }) }
    if ($Scenario -ceq 'CandidateWorkloadMissing') { $ids = @($ids | Where-Object { $_ -cne 'CIS.M365.8.1.1' }) }
    foreach ($projection in $assessment, $json) {
      foreach ($id in $ids) {
        $entry = $catalog.Tests | Where-Object Id -CEQ $id
        $origin = if ([object]::ReferenceEquals($projection, $json) -and $Scenario -ceq 'CandidateCoverageConflict' -and $id -ceq 'MT.1068') {
          'ConflictingSource'
        } elseif ($Scenario -ceq 'CandidateCatalogConflict' -and $id -ceq 'MT.1068') {
          $entry.Source.Insert(1, "`0")
        } else { $entry.Source }
        $skipped = $Scenario -ceq 'CandidateWorkloadSkipped' -and $id -ceq 'CIS.M365.8.1.1'
        $projection.Tests += [pscustomobject]@{
          Id = $id; Title = $entry.Title; Result = $(if ($skipped) { 'Skipped' } else { 'Passed' }); Format = 'Native'
          ReasonCode = $(if ($skipped) { 'ServiceNotConnected' }); Source = $origin; ScriptBlockFile = $entry.File
          Diagnostics = @(); ErrorRecord = @()
        }
        if ($skipped) { $projection.SkippedCount++ } else { $projection.PassedCount++ }
        $projection.TotalCount++
      }
    }
    ConvertTo-Json -InputObject $json -Depth 30 | Set-Content -LiteralPath $jsonPath
    Maester\Get-MtHtmlReport -MaesterResults $assessment -RedactUserIdentity None |
      Set-Content -LiteralPath "$OutputFolder/assessment.html"
  }
  # Emit exactly one pipeline item even for an array or null root.
  return ,$assessment
}
Set-Alias Invoke-Maester Invoke-FixtureAssessment

$expectedFailure = if ($Scenario -match '^(Json|Typed)(.+)$') {
  $mutation = $Matches[2]
  $source = if ($Matches[1] -eq 'Json') { 'JSON' } else { 'pass-through' }
  $detail = switch -Regex ($mutation) {
    'Root$' { 'evidence root must be a PSCustomObject.' }
    'Selection$' { 'Selection must be a PSCustomObject.' }
    'Tests$' { 'Tests must be a rank-one array.' }
    '^(Array|Scalar|Null)Row$' { 'Tests[0] must be a PSCustomObject.' }
    '^(Array(SchemaVersion|CatalogVersion|ExecutedAt)|Nul(SchemaVersion|CatalogVersion)|StringDryRun)$' {
      'returned invalid or failed assessment metadata.'
    }
    '^OneRowPassedInsteadOfFailed$' { 'PassedCount must be an integer matching the decoded rows (expected 0).' }
    '^OneRow(?:Missing|String)FailedCount$' { 'FailedCount must be an integer matching the decoded rows (expected 1).' }
    '^OneRowWrong(.+Count)$' { "$($Matches[1]) must be an integer matching the decoded rows" }
    '^StringTotalCount$' { 'TotalCount must be an integer matching the decoded rows' }
    '^(BooleanErrorCount|ForgedErrorCount)$' { 'ErrorCount must be an integer matching the decoded rows' }
    '^NoExecutedRows$' { 'returned no executed controls.' }
    default { 'returned an invalid, duplicate, or failed result row.' }
  }
  "Maester 3.0 $source $detail"
}
else {
  switch ($Scenario) {
    'RuntimeError' { 'Maester 3.0 pass-through returned execution errors.' }
    'LegacyEmittedError' { 'assessment.invocationErrors' }
    'LegacyAuthorization' { 'assessment.unclassifiedFailure' }
    'LegacyStructuredError' { 'assessment.maesterErrors' }
    'LegacyIncomplete' { 'assessment.coreNotExecuted' }
    'LegacyIdentityMissingBinding' { 'identity.invalidDeploymentBinding' }
    'LegacyIdentityForeignSubscription' { 'identity.armContextMismatch' }
    { $_ -cin 'LegacyIdentityForeignArmPrincipal', 'LegacyIdentityForeignArmAudience' } { 'identity.armTokenMismatch' }
    { $_ -cin 'LegacyIdentityForeignGraphClient', 'LegacyIdentityForeignGraphTenant', 'LegacyIdentityDelegatedGraph' } { 'identity.graphContextMismatch' }
    'LegacyRecommendationLicenseDenied' { 'assessment.maesterErrors' }
    { $_ -in 'LegacyMdiLateDenied', 'LegacyMdiMalformed', 'LegacyMdiTransport', 'LegacyMdiDuplicateStatus' } { 'assessment.junitErrors' }
    { $_ -in 'LegacyRecommendationFirstDenied', 'LegacyRecommendationLateDenied', 'LegacyRecommendationMalformed',
        'LegacyRecommendationForeignContinuation', 'LegacyRecommendationRepeatedPage' } { 'assessment.junitErrors' }
    { $_ -in 'CandidateAuthorizationLabelledFailed', 'CandidateJsonAuthorizationLabelledFailed', 'CandidateMatchingInvalidSkip' } {
      'assessment.unclassifiedFailure'
    }
    'CandidateUnknownResult' { 'Maester 3.0 pass-through returned an invalid, duplicate, or failed result row.' }
    'CandidateEmittedError' { 'Maester 3.0 returned unexpected output or a PowerShell error.' }
    'CandidateIncompleteJUnit' { 'assessment.pesterEngineCountMismatch' }
    'CandidateNativeDiagnostic' { 'assessment.invalidNativeDiagnostics' }
    'CandidateJUnitErrorNode' { 'assessment.pesterEngineFailure' }
    'CandidateDiscoveryFailure' { 'assessment.pesterEngineFailure' }
    'CandidateEngineNotRun' { 'assessment.engineEvidenceInvalid' }
    { $_ -in @('CandidateStaleEngine', 'CandidateStaleJson', 'CandidateStaleHtml') } { 'assessment.outputDirectoryNotEmpty' }
    'CandidateExchangeConnectionFailure' { 'assessment.candidateExchangeUnavailable' }
    'CandidateComplianceConnectionFailure' { 'assessment.candidateComplianceUnavailable' }
    'CandidateTeamsConnectionFailure' { 'assessment.candidateTeamsUnavailable' }
    'CandidateArchiveFailure' { 'Synthetic archive upload failure.' }
    'BothOneRowPassedInsteadOfFailed' { 'Maester 3.0 pass-through PassedCount must be an integer matching the decoded rows (expected 0).' }
    'CandidateSubstitutedHtml' { 'assessment.reportBytesMismatch' }
    'CandidateCoreMissing' { 'assessment.coreCoverageMissing' }
    { $_ -cin 'CandidateWorkloadMissing', 'CandidateWorkloadSkipped' } { 'assessment.workloadCoverageMissing:Teams' }
    'CandidateCoverageConflict' { 'assessment.coverageEvidenceMismatch' }
    'CandidateCatalogConflict' { 'assessment.coverageProvenanceMismatch' }
    'EmptyHtml' { 'Maester 3.0 generated no nonempty HTML report.' }
    'UploadFailure' { 'Synthetic latest upload failure' }
    'MismatchedTime' { 'Maester 3.0 pass-through and JSON run metadata disagree.' }
    { $_ -in 'MismatchedJson', 'MismatchedFormat', 'MismatchedId', 'IdCase', 'IdNul', 'ReasonCase', 'ReasonNul', 'NullVsEmptyReason' } {
      'Maester 3.0 JSON disagrees with pass-through'
    }
  }
}

$ambientDriftFixture = Join-Path $Workspace 'unapproved-drift-path'
[Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $ambientDriftFixture, 'Process')
try {
  & "$App/MaesterValidationTrigger/run.ps1" -ValidationRequest $validationId -TriggerMetadata @{
    FunctionName = 'MaesterValidationTrigger'
    InvocationId = $invocationId
  } | ForEach-Object {
    if ($staleEvidence -and $_ -match '^\[\d+:\d+\] Temp output folder: (.+)$') {
      $script:seededEvidencePath = Join-Path $Matches[1] $staleEvidence.Name
      [IO.File]::WriteAllText($script:seededEvidencePath, $staleEvidence.Content)
    }
    $_
  }
  if ($expectedFailure) { throw 'Expected the Function invocation to fail.' }
}
catch {
  # The source and shape in the decoder error prove that malformed wrappers
  # survived serialization or pipeline output and reached the intended check.
  if (-not $expectedFailure -or -not $_.Exception.Message.Contains($expectedFailure, [StringComparison]::Ordinal)) { throw }
}

if ([Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') -cne $ambientDriftFixture) {
  throw 'The assessment did not restore the inherited process drift value.'
}
if ($Scenario -clike 'Candidate*ConnectionFailure' -and $assessmentAttempts.Count) {
  throw 'An unavailable candidate workload reached the assessment.'
}
if ($blockedTransport.Count) { throw "Unexpected transport: $($blockedTransport -join ', ')." }
if ($Scenario -clike 'LegacyIdentity*' -and $expectedFailure) {
  if ($transport.Count -or $assessmentAttempts.Count -or -not [Linq.Enumerable]::SequenceEqual[byte]($priorLatest, $script:latest)) {
    throw 'An unbound identity reached assessment, receipt or report publication.'
  }
  return
}
if ($version -eq '2.2.0' -and ((Get-FileHash -LiteralPath $recommendationSource).Hash -cne $originalRecommendationHash -or
    (Get-FileHash -LiteralPath $mdiSource).Hash -cne $originalMdiHash)) {
  throw 'The installed Maester test was modified.'
}
if ($recommendationScenario) {
  $expectedPageCount = if ($Scenario -in 'LegacyRecommendationComplete', 'LegacyRecommendationLateDenied',
      'LegacyRecommendationLicenseDenied', 'LegacyRecommendationRepeatedPage') { 2 } else { 1 }
  [string[]]$expectedQueries = @('?$expand=impactedResources')
  if ($expectedPageCount -eq 2) { $expectedQueries += '?$skiptoken=two' }
  if (-not [Linq.Enumerable]::SequenceEqual[string]($expectedQueries, $global:FixtureRecommendationPages)) {
    throw 'Unexpected recommendation page requests.'
  }
  if ($fixtureOutputFolders.Count -ne 1) { throw 'Expected exactly one assessment output directory.' }
  $junit = [IO.File]::ReadAllText((Join-Path $fixtureOutputFolders[0] 'pester-junit.xml'))
  $expectedDiagnostic = switch ($Scenario) {
    'LegacyRecommendationFirstDenied' { 'Synthetic first page unauthorized.' }
    'LegacyRecommendationLateDenied' { 'Synthetic second page forbidden.' }
    'LegacyRecommendationLicenseDenied' { 'Synthetic license read forbidden.' }
    'LegacyRecommendationMalformed' { 'assessment.recommendationResponseInvalid' }
    'LegacyRecommendationForeignContinuation' { 'assessment.recommendationContinuationInvalid' }
    'LegacyRecommendationRepeatedPage' { 'assessment.recommendationPageRepeated' }
  }
  if ($expectedDiagnostic -and -not $junit.Contains($expectedDiagnostic, [StringComparison]::Ordinal)) {
    throw 'Pester did not retain the expected recommendation diagnostic.'
  }
  if (Test-Path -LiteralPath (Join-Path $fixtureOutputFolders[0] 'maester-tests')) {
    throw 'The invocation did not remove its private test suite.'
  }
}

if ($mdiScenario) {
  $expectedQueries = @('')
  if ($Scenario -eq 'LegacyMdiLateDenied') { $expectedQueries += '?$skiptoken=fixture' }
  if (-not [Linq.Enumerable]::SequenceEqual[string]([string[]]$expectedQueries, $global:FixtureMdiPages)) {
    throw 'Unexpected MDI page requests.'
  }
  $junit = [IO.File]::ReadAllText((Join-Path $fixtureOutputFolders[0] 'pester-junit.xml'))
  $diagnostic = switch ($Scenario) {
    'LegacyMdiLateDenied' { 'custom.mdi.http403' }
    'LegacyMdiMalformed' { 'custom.mdi.invalidCollection' }
    'LegacyMdiDuplicateStatus' { 'custom.mdi.invalidJson' }
    'LegacyMdiTransport' { 'custom.mdi.transport' }
  }
  if (($diagnostic -and -not $junit.Contains($diagnostic, [StringComparison]::Ordinal)) -or
      $junit.Contains('private provider details', [StringComparison]::Ordinal)) {
    throw 'Unexpected MDI diagnostics in Pester result.'
  }
}

if ($staleEvidence -and ($assessmentAttempts.Count -ne 0 -or
    [IO.File]::ReadAllText($script:seededEvidencePath) -cne $staleEvidence.Content)) {
  throw 'Pre-existing evidence must remain unchanged and block the Maester invocation.'
}
$expectedPaths = @(
  if (-not $expectedFailure -or $Scenario -eq 'UploadFailure') { '/archive/*', '/latest/latest.html' }
  if ($Scenario -eq 'CandidateArchiveFailure') { '/archive/*' }
  if (-not $expectedFailure) { '/api/vfs/site/wwwroot/index.html' }
  "/validation/$validationId.json"
)
if ($transport.Count -ne $expectedPaths.Count) { throw "Unexpected publication calls: $($transport.Path -join ', ')." }
for ($index = 0; $index -lt $expectedPaths.Count; $index++) {
  if ($transport[$index].Path -cnotlike $expectedPaths[$index]) { throw "Unexpected publication path: $($transport[$index].Path)." }
}
if (-not $expectedFailure) {
  $hashes = @(0..2 | ForEach-Object { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($transport[$_].Content)) })
  $sourcePath = if ($version -eq '3.0.0') {
    if ($transport[1].Source -or $transport[2].Source) { throw 'Candidate uploads reopened the report path.' }
    Join-Path $fixtureOutputFolders[0] 'assessment.html'
  } else { $transport[1].Source }
  $sourceHash = (Get-FileHash -LiteralPath $sourcePath).Hash
  if ($sourceHash -cne $hashes[1] -or $hashes[0] -cne $hashes[1] -or $hashes[0] -cne $hashes[2] -or
      $transport[1].ContentType -cne 'text/html' -or $transport[2].ContentType -cne 'text/html') {
    throw 'Published archive, latest, and Web App reports differ.'
  }
}
if ($expectedFailure -and -not [Linq.Enumerable]::SequenceEqual[byte]($script:latest, $priorLatest)) {
  throw 'An unhealthy run replaced the last good report.'
}
$receipt = [Text.Encoding]::UTF8.GetString($transport[-1].Content) | ConvertFrom-Json
$expectedStatus = if ($expectedFailure) { 'Failed' } else { 'Succeeded' }
if ($receipt.status -cne $expectedStatus -or $receipt.validationId -cne $validationId -or $receipt.invocationId -cne $invocationId) {
  throw 'Unexpected validation receipt.'
}
if ($version -eq '3.0.0' -and -not $expectedFailure) {
  $core = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'scripts/FunctionValidation.Core.psm1'
  Import-Module $core -Force
  $expectedWorkloads = @(
    if (-not $CoreModulesOnly) { 'ExchangeOnline'; 'SecurityCompliance'; 'Teams' }
    if ($Scenario -ceq 'CandidateAzureCoverage') { 'Azure' }
  )
  $digest = Assert-MaesterCandidateReportReadback -Receipt $receipt -ValidationId $validationId `
    -StorageAccountName 'offlinefixture' -ExpectedWebAppName 'offlinefixture' -ExpectedWorkloads $expectedWorkloads -ReadBytes {
      param($destination, $uri)
      $path = ([uri]$uri).AbsolutePath
      $entry = $transport | Where-Object { $_.Path -ceq $path }
      return ,$entry.Content
    }
  if ($digest -cne $hashes[0].ToLowerInvariant() -or $receipt.report.core.'MT.1068' -cne 'Passed' -or
      $receipt.report.core.'MT.1069' -cne 'Passed' -or
      ($Scenario -ceq 'CandidateAzureCoverage' -and $receipt.report.workloads.Azure -ne 1)) {
    throw 'The candidate receipt did not bind the report and required coverage.'
  }
}
Write-Output "$Scenario passed on PowerShell $($PSVersionTable.PSVersion), .NET $([Environment]::Version), staged Maester $version."
