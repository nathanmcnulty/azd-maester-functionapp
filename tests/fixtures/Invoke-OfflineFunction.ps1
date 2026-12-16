param(
  [Parameter(Mandatory)][string]$App,
  [Parameter(Mandatory)][string]$Workspace,
  [Parameter(Mandatory)][string]$Scenario
)

$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$App/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_CONFIG = $null
$env:MAESTER_PACK_LOCK = $null
$env:MAESTER_PACK_POLICY = $null
$env:MAESTER_PACK_HOME = "$Workspace/packs"
$env:STORAGE_ACCOUNT_NAME = if ($Scenario -eq 'MissingStorageAccount') { '' } else { 'offlinefixture' }
$env:AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
$env:SECURITY_GROUP_OBJECT_ID = if ($Scenario -eq 'WebAppMissingSecurityGroup') { '' } else { '44444444-4444-4444-8444-444444444444' }
$env:WEB_APP_NAME = 'offlinefixture'
$env:WEB_APP_RESOURCE_GROUP_NAME = if ($Scenario -eq 'IncompleteWebAppConfig') { '' } else { 'offline' }
$env:INCLUDE_EXCHANGE = if ($Scenario -in 'ExchangeConnectFailure', 'OptionalWorkloadsScoped') { 'true' } else { 'false' }
$env:INCLUDE_TEAMS = if ($Scenario -in 'TeamsConnectFailure', 'OptionalWorkloadsScoped') { 'true' } else { 'false' }
$env:INCLUDE_AZURE = if ($Scenario -eq 'OptionalWorkloadsScoped') { 'true' } else { 'false' }
$mailScenario = $Scenario -in 'MailNotification', 'MailSendFailure', 'MailSuppressedOnError', 'MailSuppressedOnArchiveFailure', 'MailSuppressedOnLatestFailure', 'MailSuppressedOnWebAppFailure', 'WebAppUnauthenticated'
$env:MAIL_SENDER = if ($Scenario -eq 'MailSameSenderAndRecipient') { 'secops@contoso.example' } elseif ($mailScenario) { 'maester-sender@contoso.example' } else { '' }
$env:MAIL_RECIPIENT = if ($mailScenario -or $Scenario -in 'MailMissingSender', 'MailSameSenderAndRecipient') { 'secops@contoso.example' } else { '' }

$transport = [Collections.Generic.List[object]]::new()
$blockedTransport = [Collections.Generic.List[string]]::new()
$mailCalls = [Collections.Generic.List[object]]::new()
$version = if ($Scenario -eq 'Rollback') { '2.2.0' } else { '3.0.0' }
$validationId = [guid]::NewGuid().ToString('D')
$invocationId = [guid]::NewGuid().ToString('D')
$tenantGuid = '22222222-3333-4444-8555-666666666666'

function Get-FixtureContext { @{ Account = @{ Id = 'offline' }; Subscription = @{ Id = '11111111-1111-4111-8111-111111111111' } } }
function Clear-FixtureAzContext {}
function Get-FixtureToken {
  $token = [Security.SecureString]::new()
  foreach ($character in 'offline'.ToCharArray()) { $token.AppendChar($character) }
  @{ Token = $token }
}
function Invoke-FixtureConnection {}
function Invoke-FixtureSleep { param($Seconds) }
function Get-FixtureMgContext {
  [pscustomobject]@{
    TenantId    = $tenantGuid
    Account     = 'offline-fixture@example.invalid'
    Environment = 'Global'
    AuthType    = 'AppOnly'
    Scopes      = @('Directory.Read.All', 'Policy.Read.All', 'Mail.Send')
  }
}
function Invoke-FixtureExoConnect {
  if ($Scenario -eq 'ExchangeConnectFailure') { throw 'Synthetic Exchange Online connection failure.' }
}
function Invoke-FixtureTeamsConnect {
  if ($Scenario -eq 'TeamsConnectFailure') { throw 'Synthetic Microsoft Teams connection failure.' }
}
function Invoke-FixtureGraphRequest {
  [CmdletBinding()]
  param($Method, $Uri, $Body, $ContentType, $OutputType)
  if ($Method -eq 'POST' -and $Uri -eq 'https://graph.microsoft.com/v1.0/users/maester-sender%40contoso.example/sendMail') {
    if (-not $mailScenario) {
      $blockedTransport.Add("Invoke-MgGraphRequest:$Uri")
      throw 'Unplanned mail transport attempted.'
    }
    $mailCalls.Add([pscustomobject]@{
      Uri         = $Uri
      Subject     = $Body.message.subject
      ContentType = $Body.message.body.contentType
      HtmlLength  = ([string]$Body.message.body.content).Length
      Recipient   = @($Body.message.toRecipients | ForEach-Object { $_.emailAddress.address })
    })
    if ($Scenario -eq 'MailSendFailure') {
      throw 'Synthetic HTTP 403 Forbidden from Graph sendMail.'
    }
    return [pscustomobject]@{ StatusCode = 202; IsSuccessStatusCode = $true }
  }
  if ($Method -eq 'GET' -and $Uri -eq 'https://graph.microsoft.com/v1.0/domains') {
    return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'contoso.onmicrosoft.com'; isInitial = $true }) }
  }
  if ($Uri -cin "/v1.0/organization/$tenantGuid/branding/localizations/default/bannerLogo",
      "https://graph.microsoft.com/v1.0/organization/$tenantGuid/branding/localizations/default/bannerLogo") {
    return [pscustomobject]@{ IsSuccessStatusCode = $false }
  }
  $blockedTransport.Add("Invoke-MgGraphRequest:$Method $Uri")
  throw "Unexpected Graph request: $Method $Uri"
}
function Invoke-UnexpectedTransport {
  $blockedTransport.Add($MyInvocation.InvocationName)
  throw 'Unplanned transport attempted.'
}
function Invoke-FixturePut {
  [CmdletBinding()]
  param($Method, $Uri, $Headers, $InFile, $Body, $ContentType)
  $target = [uri]$Uri
  if ($Method -eq 'Get' -and $target.Host -ceq 'management.azure.com' -and $target.AbsolutePath -like '*/providers/Microsoft.Web/sites/offlinefixture/config/authsettingsV2') {
    if ($Headers.Authorization -cne 'Bearer offline') { throw 'Unexpected ARM authsettingsV2 request.' }
    $isPrivate = ($Scenario -ne 'WebAppUnauthenticated')
    $excluded = if ($Scenario -eq 'WebAppExcludedPath') { @('/index.html') } else { @() }
    $groups = if (-not $isPrivate) { @() } elseif ($Scenario -eq 'WebAppWrongGroup') { @('99999999-9999-4999-8999-999999999999') } else { @('44444444-4444-4444-8444-444444444444') }
    $auth = [pscustomobject]@{
      properties = [pscustomobject]@{
        platform          = [pscustomobject]@{ enabled = $isPrivate }
        globalValidation  = [pscustomobject]@{
          requireAuthentication       = $isPrivate
          unauthenticatedClientAction = if ($isPrivate) { 'RedirectToLoginPage' } else { 'AllowAnonymous' }
          excludedPaths               = $excluded
        }
        httpSettings      = [pscustomobject]@{ requireHttps = $true }
        identityProviders = [pscustomobject]@{
          azureActiveDirectory = [pscustomobject]@{
            enabled    = $isPrivate
            validation = [pscustomobject]@{
              defaultAuthorizationPolicy = [pscustomobject]@{
                allowedPrincipals = [pscustomobject]@{
                  groups = $groups
                }
              }
            }
          }
        }
      }
    }
    if ($Scenario -eq 'WebAppOtherProvider') {
      $auth.properties.identityProviders | Add-Member -NotePropertyName google -NotePropertyValue ([pscustomobject]@{ enabled = $true })
    }
    if ($Scenario -eq 'WebAppRegisteredProvider') {
      $google = [pscustomobject]@{ registration = [pscustomobject]@{ clientId = 'synthetic-id'; clientSecretSettingName = 'GOOGLE_SECRET' } }
      $auth.properties.identityProviders | Add-Member -NotePropertyName google -NotePropertyValue $google
    }
    return $auth
  }
  if ($Method -ne 'Put' -or $Headers.Authorization -cne 'Bearer offline') { throw 'Unexpected report request.' }
  if ($target.Host -cnotin 'offlinefixture.blob.core.windows.net', 'offlinefixture.scm.azurewebsites.net') {
    throw "Unexpected fixture destination '$Uri'."
  }
  if ($target.Host -ceq 'offlinefixture.blob.core.windows.net') {
    if ($Headers['x-ms-version'] -cne '2021-12-02' -or
        [string]$Headers['x-ms-date'] -cnotmatch '^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT\z') {
      throw "Blob PUT to '$Uri' omitted valid x-ms-version or RFC1123 GMT x-ms-date header."
    }
  }
  [byte[]]$content = if ($null -ne $Body) {
    if ($Body -is [byte[]]) { $Body } else { [Text.Encoding]::UTF8.GetBytes([string]$Body) }
  }
  else {
    [IO.File]::ReadAllBytes($InFile)
  }
  if ($target.AbsolutePath -like '/archive/*') {
    if ($ContentType -cne 'application/gzip' -or $Headers['x-ms-blob-content-encoding'] -cne 'gzip') {
      throw 'Archive request lost its GZip metadata.'
    }
    $stream = [IO.MemoryStream]::new($content, $false)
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
  $transport.Add(@{ Path = $target.AbsolutePath; ContentType = $ContentType; Content = $content; UsedBytes = ($null -ne $Body) })
  if ($Scenario -eq 'MailSuppressedOnArchiveFailure' -and $target.AbsolutePath -like '/archive/*') { throw 'Synthetic archive upload failure.' }
  if ($Scenario -in 'UploadFailure', 'MailSuppressedOnLatestFailure' -and $target.AbsolutePath -eq '/latest/latest.html') { throw 'Synthetic latest upload failure.' }
  if ($Scenario -eq 'MailSuppressedOnWebAppFailure' -and $target.AbsolutePath -eq '/api/vfs/site/wwwroot/index.html') { throw 'Synthetic Web App upload failure.' }
}

Set-Alias -Name Get-AzContext -Value Get-FixtureContext
Set-Alias -Name Clear-AzContext -Value Clear-FixtureAzContext
Set-Alias -Name Get-AzAccessToken -Value Get-FixtureToken
Set-Alias -Name Get-MgContext -Value Get-FixtureMgContext
Set-Alias -Name Connect-ExchangeOnline -Value Invoke-FixtureExoConnect
Set-Alias -Name Connect-MicrosoftTeams -Value Invoke-FixtureTeamsConnect
Set-Alias -Name Invoke-MgGraphRequest -Value Invoke-FixtureGraphRequest
Set-Alias -Name Start-Sleep -Value Invoke-FixtureSleep
foreach ($command in 'Connect-MgGraph', 'Disable-AzContextAutosave', 'Connect-AzAccount') {
  Set-Alias -Name $command -Value Invoke-FixtureConnection
}
Set-Alias -Name Invoke-WebRequest -Value Invoke-UnexpectedTransport
Set-Alias -Name Invoke-RestMethod -Value Invoke-FixturePut

function Invoke-FixtureAssessment {
  param($Path, $Config, $OutputFolder, $OutputFolderFileName, $ExcludeTestId, [switch]$SkipPack,
    [switch]$SkipGraphConnect, [switch]$SkipVersionCheck, [switch]$DisableTelemetry,
    [switch]$NonInteractive, [switch]$PassThru, $PesterConfiguration)

  $expectedModules = @{
    'Az.Accounts' = '5.5.3'; 'Microsoft.Graph.Authentication' = '2.41.0'; Maester = $version
    Pester = '6.2.0'; 'DnsClient-PS' = '1.2.1'
  }
  foreach ($name in $expectedModules.Keys) {
    $loaded = @(Get-Module -Name $name)
    if ($loaded.Count -ne 1 -or $loaded[0].Version.ToString() -cne $expectedModules[$name] -or
        -not $loaded[0].Path.StartsWith("$App/Modules/$name/$($expectedModules[$name])/", [StringComparison]::Ordinal)) {
      throw "Unexpected loaded module '$name': $($loaded.Path)."
    }
  }

  # Protect Maester's internal transport and stub Graph so real shipped MT.1068, MT.1069, and optional workload controls execute offline.
  $enableAllWorkloads = ($Scenario -eq 'OptionalWorkloadsScoped')
  & (Get-Module Maester) {
    param($Attempts, $TenantId, $AllWorkloads)
    $script:OfflineAttempts = $Attempts
    $script:AllWorkloads = $AllWorkloads
    foreach ($command in 'Invoke-WebRequest', 'Invoke-RestMethod', 'Connect-MgGraph', 'Install-MtPack', 'Restore-MtPack') {
      Set-Item "function:script:$command" -Value {
        $script:OfflineAttempts.Add($MyInvocation.MyCommand.Name)
        throw 'Maester transport is forbidden in the offline fixture.'
      }
    }
    Set-Item -Path 'function:script:Invoke-MgGraphRequest' -Value {
      param([string]$Uri, [string]$OutputType)
      if ($Uri -ceq "/v1.0/organization/$TenantId/branding/localizations/default/bannerLogo") {
        return [pscustomobject]@{ IsSuccessStatusCode = $false }
      }
      $script:OfflineAttempts.Add("Invoke-MgGraphRequest:$Uri")
      throw "Maester Graph transport is forbidden in offline fixture: $Uri"
    }
    Set-Item -Path 'function:script:Test-MtConnection' -Value {
      param([string]$Service = 'Graph', [switch]$Details)
      if ($Details) {
        if ($script:AllWorkloads) {
          return [pscustomobject]@{ Graph = $true; ExchangeOnline = $true; Teams = $true; Azure = $true }
        }
        return [pscustomobject]@{ Graph = $true }
      }
      if ($script:AllWorkloads) { return ($Service -in @('Graph', 'ExchangeOnline', 'Teams', 'Azure')) }
      return ($Service -ceq 'Graph')
    }
    Set-Item -Path 'function:script:Get-MgContext' -Value {
      [pscustomobject]@{ TenantId = $TenantId; Account = 'offline-fixture@example.invalid'; Environment = 'Global'; AuthType = 'AppOnly' }
    }
    Set-Item -Path 'function:script:Read-MtTenantContext' -Value {
      $services = if ($script:AllWorkloads) {
        [ordered]@{ Graph = $true; ExchangeOnline = $true; Teams = $true; Azure = $true }
      }
      else {
        [ordered]@{ Graph = $true }
      }
      [pscustomobject]@{
        TenantId         = $TenantId
        TenantName       = 'Offline Fixture Tenant'
        PrimaryDomain    = 'offline.example.invalid'
        Account          = 'offline-fixture@example.invalid'
        AuthType         = 'AppOnly'
        TenantType       = 'Workforce'
        TenantTypeSource = 'Config'
        Cloud            = 'Commercial'
        CloudSource      = 'Assumed'
        Services         = $services
        Licenses         = [ordered]@{ State = 'Known'; ServicePlanNames = @(); ServicePlanIds = @(); SkuIds = @(); Source = 'Config' }
        Platform         = 'Linux'
      }
    }
    Set-Item -Path 'function:script:Get-MtExo' -Value {
      param([string]$Request)
      if ($script:AllWorkloads -and $Request -ceq 'SharingPolicy') {
        return @([pscustomobject]@{ Name = 'Default Sharing Policy'; Enabled = $true; Domains = @('contoso.example:CalendarSharingFreeBusySimple') })
      }
      $script:OfflineAttempts.Add("Get-MtExo:$Request")
      throw "Unexpected Get-MtExo request in offline fixture: $Request"
    }
    Set-Item -Path 'function:script:Get-CsTeamsClientConfiguration' -Value {
      param([string]$Identity)
      if ($script:AllWorkloads -and $Identity -ceq 'Global') {
        return [pscustomobject]@{ AllowDropbox = $false; AllowBox = $false; AllowGoogleDrive = $false; AllowShareFile = $false; AllowEgnyte = $false }
      }
      $script:OfflineAttempts.Add("Get-CsTeamsClientConfiguration:$Identity")
      throw "Unexpected Teams request in offline fixture: $Identity"
    }
    Set-Item -Path 'function:script:Get-MtFabricTenantSettings' -Value {
      if ($script:AllWorkloads) {
        return @([pscustomobject]@{ settingName = 'AllowGuestUserToAccessSharedContent'; enabled = $false })
      }
      $script:OfflineAttempts.Add('Get-MtFabricTenantSettings')
      throw 'Unexpected Fabric/Azure request in offline fixture.'
    }
    Set-Item -Path 'function:script:Invoke-MtGraphRequest' -Value {
      param([string]$RelativeUri, [string]$ApiVersion)
      if ($RelativeUri -ceq 'policies/authorizationPolicy?$select=defaultUserRolePermissions' -and $ApiVersion -ceq 'beta') {
        # MT.1068 passes (allowedToCreateTenants = false), MT.1069 fails (allowedToCreateSecurityGroups = true: real policy finding)
        return [pscustomobject]@{
          defaultUserRolePermissions = [pscustomobject]@{
            allowedToCreateTenants        = $false
            allowedToCreateSecurityGroups = $true
          }
        }
      }
      if ($RelativeUri -ceq 'organization') {
        return [pscustomobject]@{ id = $TenantId; displayName = 'Offline Fixture Tenant' }
      }
      if ($RelativeUri -ceq 'subscribedSkus') { return @() }
      $script:OfflineAttempts.Add("Invoke-MtGraphRequest:$RelativeUri")
      throw "Offline fixture Graph stub only permits core authorizationPolicy query; got '$RelativeUri'."
    }
  } $blockedTransport $tenantGuid $enableAllWorkloads

  if ($Scenario -eq 'Rollback') {
    $custom = Join-Path $Workspace 'Custom'
    $null = New-Item -ItemType Directory -Path $custom
    @'
Describe 'Offline legacy controls' {
  It 'LEGACY.1001: policy finding' { 42 | Should -Be 7 }
}
'@ | Set-Content -LiteralPath "$custom/Legacy.Tests.ps1"
    if ($Path -notlike "$App/Modules/Maester/2.2.0/*" -or -not (Get-ChildItem -LiteralPath $Path -Recurse -Filter '*.Tests.ps1' | Select-Object -First 1)) {
      throw 'The rollback runner did not discover the shipped legacy suite.'
    }
    $legacy = Maester\Invoke-Maester -Path $custom -OutputFolder $OutputFolder -NonInteractive -SkipGraphConnect `
      -SkipVersionCheck -DisableTelemetry -PesterConfiguration $PesterConfiguration -PassThru
    if ($legacy.TotalCount -ne 1 -or $legacy.FailedCount -ne 1) { throw 'Missing legacy policy finding.' }
    return
  }

  if (-not ($SkipPack -and $SkipGraphConnect -and $SkipVersionCheck -and $DisableTelemetry -and $NonInteractive -and $PassThru) -or
      $Config -isnot [hashtable] -or -not $Config.ContainsKey('Metadata') -or
      @(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0 -or
      $OutputFolderFileName -cne 'assessment') {
    throw 'Candidate did not select the isolated native baseline.'
  }

  if ($Scenario -eq 'Finding') {
    $pack = @(Get-MtPack -Id 'maester.zero-trust-assessment')
    if ($pack.Count -ne 1 -or -not $pack[0].BuiltIn -or $pack[0].Status -cne 'Ready' -or $pack[0].Tests -le 0) {
      throw 'The packaged Zero Trust pack was not discovered.'
    }
  }

  $hasNativeError = $Scenario -in 'RuntimeError', 'MailSuppressedOnError', 'ForgedErrorCount'
  $invokeArgs = @{
    Path                 = $Path
    Config               = $Config
    OutputFolder         = $OutputFolder
    OutputFolderFileName = $OutputFolderFileName
    SkipPack             = $true
    SkipGraphConnect     = $true
    SkipVersionCheck     = $true
    DisableTelemetry     = $true
    NonInteractive       = $true
    PassThru             = $true
    TestId               = if ($Scenario -eq 'OptionalWorkloadsScoped') {
      @('MT.1068', 'MT.1069', 'CIS.M365.1.3.3', 'CIS.M365.8.1.1', 'CIS.M365.9.1.1')
    }
    else {
      @('MT.1068', 'MT.1069')
    }
  }
  if ($hasNativeError) {
    $customErr = Join-Path $Workspace 'CustomErr'
    $null = New-Item -ItemType Directory -Path $customErr
    $null = New-MtTest -Id 'FIXTURE.1002' -Title 'Native runtime error' -Path $customErr
    @'
function Test-Fixture1002 {
  [MaesterTest(Id = 'FIXTURE.1002', Title = 'Native runtime error', Service = 'None')]
  [CmdletBinding()]
  param()
  throw [IO.IOException]::new('Synthetic native runtime error.')
}
'@ | Set-Content -LiteralPath "$customErr/Test.FIXTURE.1002.ps1"
    $junitPath = Join-Path $Workspace 'junit.xml'
    $invokeArgs.Path = $customErr
    $invokeArgs.TestId = @('MT.1068', 'MT.1069', 'FIXTURE.1002')
    $invokeArgs.PesterConfiguration = @{ TestResult = @{ Enabled = $true; OutputFormat = 'JUnitXml'; OutputPath = $junitPath } }
  }

  $assessment = Maester\Invoke-Maester @invokeArgs
  if ($Scenario -eq 'EmptyHtml') {
    [IO.File]::WriteAllText("$OutputFolder/assessment.html", '')
  }
  elseif ($Scenario -eq 'StaleHtmlOnDisk') {
    [IO.File]::WriteAllText("$OutputFolder/assessment.html", '<html><body>stale tampered report</body></html>')
  }
  elseif ($Scenario -eq 'TamperedJsonOnDisk') {
    [IO.File]::WriteAllText("$OutputFolder/assessment.json", '{"tampered":true}')
  }
  elseif ($Scenario -eq 'ForgedErrorCount') {
    $assessment.ErrorCount = 0
  }
  elseif ($Scenario -eq 'MalformedDuplicateId') {
    $assessment.Tests = [object[]]@($assessment.Tests[0], $assessment.Tests[0])
    $assessment.PassedCount = 2; $assessment.FailedCount = 0
  }
  elseif ($Scenario -eq 'MalformedWrongPassedCount') {
    $assessment.PassedCount = 99
  }
  elseif ($Scenario -eq 'MalformedRankTwoTests') {
    $assessment.Tests = [object[,]]::new(1, 1)
  }
  elseif ($Scenario -eq 'MalformedMissingCoreControl') {
    $assessment.Tests = [object[]]@($assessment.Tests | Where-Object { $_.Id -cne 'MT.1069' })
    $assessment.FailedCount = 0; $assessment.TotalCount = $assessment.Tests.Count
  }

  return ,$assessment
}
Set-Alias Invoke-Maester Invoke-FixtureAssessment

$expectedFailure = switch ($Scenario) {
  'RuntimeError'                   { 'Maester 3.0 pass-through returned execution errors.' }
  'MailSuppressedOnError'          { 'Maester 3.0 pass-through returned execution errors.' }
  'ForgedErrorCount'               { 'ErrorCount must be an integer matching the decoded rows' }
  'EmptyHtml'                      { 'generated no nonempty regular HTML report file' }
  'StaleHtmlOnDisk'                { 'assessment.html bytes disagreed with the verified run rendering' }
  'TamperedJsonOnDisk'             { 'assessment.json bytes disagreed with the typed pass-through result' }
  'MailSuppressedOnArchiveFailure' { 'Synthetic archive upload failure' }
  'UploadFailure'                  { 'Synthetic latest upload failure' }
  'MailSuppressedOnLatestFailure'  { 'Synthetic latest upload failure' }
  'MailSuppressedOnWebAppFailure'  { 'Synthetic Web App upload failure' }
  'WebAppUnauthenticated'          { 'private Easy Auth with Entra ID security group protection is not active' }
  'WebAppExcludedPath'             { 'Easy Auth excludedPaths (/index.html) can expose report routes' }
  'WebAppWrongGroup'               { 'did not match expected security group' }
  'WebAppOtherProvider'            { 'non-Entra identity provider' }
  'WebAppRegisteredProvider'       { 'registered without an explicit disable setting' }
  'WebAppMissingSecurityGroup'     { 'SECURITY_GROUP_OBJECT_ID (or EASY_AUTH_SECURITY_GROUP_OBJECT_ID) GUID is required' }
  'MailSendFailure'                { 'Synthetic HTTP 403 Forbidden from Graph sendMail' }
  'MailMissingSender'              { 'both MAIL_SENDER and MAIL_RECIPIENT must be configured separately' }
  'MailSameSenderAndRecipient'     { 'MAIL_SENDER must be a dedicated authorized sender mailbox separate from MAIL_RECIPIENT' }
  'IncompleteWebAppConfig'         { 'Incomplete Web App destination configuration' }
  'MissingStorageAccount'          { 'STORAGE_ACCOUNT_NAME is required for report publication' }
  'ExchangeConnectFailure'         { 'Exchange Online connection failed' }
  'TeamsConnectFailure'            { 'Microsoft Teams connection failed' }
  'MalformedDuplicateId'           { 'invalid, duplicate, or failed result row' }
  'MalformedWrongPassedCount'      { 'PassedCount must be an integer matching the decoded rows' }
  'MalformedRankTwoTests'          { 'Tests must be a rank-one array' }
  'MalformedMissingCoreControl'    { "missing required shipped core control 'MT.1069'" }
  default                          { $null }
}

try {
  if ($Scenario -eq 'TimerTrigger') {
    & "$App/MaesterTimerTrigger/run.ps1" -Timer @{ IsPastDue = $false } -TriggerMetadata @{}
  }
  else {
    & "$App/MaesterValidationTrigger/run.ps1" -ValidationRequest $validationId -TriggerMetadata @{
      sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = $invocationId }
    }
  }
  if ($expectedFailure) { throw "Expected scenario '$Scenario' to fail with '$expectedFailure'." }
}
catch {
  if (-not $expectedFailure -or -not $_.Exception.Message.Contains($expectedFailure, [StringComparison]::Ordinal)) { throw }
}

if ($blockedTransport.Count) { throw "Unexpected transport: $($blockedTransport -join ', ')." }

$expectedMailCount = if ($Scenario -in 'MailNotification', 'MailSendFailure') { 1 } else { 0 }
if ($mailCalls.Count -ne $expectedMailCount) {
  throw "Unexpected Graph sendMail call count for '$Scenario': expected $expectedMailCount, got $($mailCalls.Count)."
}
if ($Scenario -eq 'MailNotification') {
  $mail = $mailCalls[0]
  if (@($mail.Recipient).Count -ne 1 -or $mail.Recipient[0] -cne 'secops@contoso.example' -or
      $mail.Subject -cne 'Maester Test Results' -or $mail.ContentType -cne 'HTML' -or $mail.HtmlLength -le 100) {
    throw 'Unexpected Graph sendMail payload from Maester 3.0.0 Send-MtMail -CreateBodyOnly.'
  }
}

$expectedPaths = @(
  if (-not $expectedFailure) { '/archive/*', '/latest/latest.html', '/api/vfs/site/wwwroot/index.html' }
  elseif ($Scenario -eq 'MailSuppressedOnArchiveFailure') { '/archive/*' }
  elseif ($Scenario -in 'UploadFailure', 'MailSuppressedOnLatestFailure') { '/archive/*', '/latest/latest.html' }
  elseif ($Scenario -in 'MailSuppressedOnWebAppFailure', 'MailSendFailure') { '/archive/*', '/latest/latest.html', '/api/vfs/site/wwwroot/index.html' }
  if ($Scenario -ne 'TimerTrigger' -and $Scenario -ne 'MissingStorageAccount') { "/validation/$validationId.json" }
)
if ($transport.Count -ne $expectedPaths.Count) {
  throw "Unexpected publication calls for '$Scenario': expected $($expectedPaths.Count) ($($expectedPaths -join ', ')), got $($transport.Count) ($($transport.Path -join ', '))."
}
for ($index = 0; $index -lt $expectedPaths.Count; $index++) {
  if ($transport[$index].Path -cnotlike $expectedPaths[$index]) {
    throw "Unexpected publication path at index $index for '$Scenario': $($transport[$index].Path)."
  }
}

if (-not $expectedFailure) {
  $hashes = @(0..2 | ForEach-Object { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($transport[$_].Content)).ToLowerInvariant() })
  if ($hashes[0] -cne $hashes[1] -or $hashes[0] -cne $hashes[2] -or
      $transport[1].ContentType -cne 'text/html' -or $transport[2].ContentType -cne 'text/html') {
    throw 'Published archive, latest, and Web App reports differ.'
  }
  if ($version -ceq '3.0.0' -and (-not $transport[1].UsedBytes -or -not $transport[2].UsedBytes)) {
    throw 'Maester 3.0.0 publication must upload verified in-memory bytes rather than reopening HTML from disk.'
  }
}

if ($Scenario -ne 'TimerTrigger' -and $Scenario -ne 'MissingStorageAccount') {
  $receipt = [Text.Encoding]::UTF8.GetString($transport[-1].Content) | ConvertFrom-Json
  $expectedStatus = if ($expectedFailure) { 'Failed' } else { 'Succeeded' }
  if ($receipt.status -cne $expectedStatus -or $receipt.validationId -cne $validationId -or $receipt.invocationId -cne $invocationId) {
    throw 'Unexpected validation receipt identity or status.'
  }
  if (-not $expectedFailure -and $version -ceq '3.0.0') {
    if ($receipt.runtime.maester -cne '3.0.0' -or
        $receipt.assessment.coreCases.'MT.1068' -cne 'Passed' -or
        $receipt.assessment.coreCases.'MT.1069' -cne 'Failed' -or
        $receipt.assessment.reportSha256 -cne $hashes[0] -or
        $receipt.publication.archive -cne 'Published' -or
        $receipt.publication.latest -cne 'Published' -or
        $receipt.publication.webApp -cne 'Published' -or
        ("/archive/$($receipt.publication.archiveBlob)" -cne $transport[0].Path)) {
      throw 'Maester 3.0.0 validation receipt is missing expected digest, core control, or archive parity evidence.'
    }
    if ($Scenario -eq 'MailNotification') {
      if ($receipt.publication.mail -cne 'GraphAccepted' -or
          $receipt.publication.mailHttpStatus -ne 202 -or
          $receipt.publication.mailSender -cne 'maester-sender@contoso.example' -or
          $receipt.publication.mailRecipient -cne 'secops@contoso.example') {
        throw 'Maester 3.0.0 mail receipt must record GraphAccepted (HTTP 202) with separate sender and recipient.'
      }
    }
    if ($Scenario -eq 'OptionalWorkloadsScoped') {
      foreach ($wl in 'ExchangeOnline', 'Teams', 'Azure') {
        $wlProp = $receipt.assessment.workloads.PSObject.Properties[$wl]
        if (-not $wlProp -or $wlProp.Value.ExecutedCount -lt 1) {
          throw "OptionalWorkloadsScoped receipt is missing executed shipped control evidence for '$wl'."
        }
      }
    }
  }
}

Write-Output "$Scenario passed on PowerShell $($PSVersionTable.PSVersion), .NET $([Environment]::Version), staged Maester $version."
