param($BaselineApp, $CustomApp, $SyntheticTests, $Tenant, $Subscription)

# Use the packaged wrappers, runner, and approval checks with synthetic
# assessment output and intercepted transport.
foreach ($app in $BaselineApp, $CustomApp) {
  $tests = Join-Path $app 'Modules/Maester/2.2.0/maester-tests'
  $lockedAdapters = @{}
  foreach ($relative in 'Maester/Defender/Test-MtMdiHealthIssues.Tests.ps1', 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1', 'Maester/Entra/Test-EntraRecommendations.Tests.ps1') {
    $lockedAdapters[$relative] = [IO.File]::ReadAllBytes((Join-Path $tests $relative))
  }
  $modules = @{
    'Az.Accounts' = '5.5.3'; 'Microsoft.Graph.Authentication' = '2.41.0'
    Maester = '2.2.0'; Pester = '6.2.0'; 'DnsClient-PS' = '1.2.1'
  }
  foreach ($name in $modules.Keys) {
    $version = $modules[$name]
    $modulePath = Join-Path $app "Modules/$name/$version"
    Remove-Item -LiteralPath $modulePath -Recurse -Force
    $null = New-Item -ItemType Directory -Path $modulePath
    New-ModuleManifest -Path "$modulePath/$name.psd1" -ModuleVersion $version
  }
  Copy-Item -LiteralPath $SyntheticTests -Destination $tests -Recurse
  foreach ($relative in $lockedAdapters.Keys) {
    $file = Join-Path $tests $relative
    $null = [IO.Directory]::CreateDirectory((Split-Path $file -Parent))
    [IO.File]::WriteAllBytes($file, $lockedAdapters[$relative])
  }
}

@'
function Invoke-MaesterFunctionCustomAssessment($Package, $BuiltInTestsPath, $InvokeParameters, [switch]$UseLockedTestCompatibility) {
  if (-not [Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) { throw 'Custom assessment lost its identity lock.' }
  if (-not $UseLockedTestCompatibility) {
    throw 'Approved custom assessment did not enable locked test compatibility.'
  }
  if ($InvokeParameters.ContainsKey('MailRecipient') -or $InvokeParameters.ContainsKey('MailUserId')) {
    throw 'Unexpected custom mail settings.'
  }
  if ($env:FUNCTION_CUSTOM_FIXTURE_INVALID -ceq 'true') {
    $result = [pscustomobject]@{ Tests = @(); CurrentVersion = 'private fixture value' }
    Assert-FunctionCustomAssessment @($result) '' $InvokeParameters.OutputFolder
  }
  $path = Join-Path $InvokeParameters.OutputFolder 'custom.html'
  [IO.File]::WriteAllText($path, '<html>synthetic custom report</html>')
  [pscustomobject]@{ ReportPath = $path; Evidence = @{ Synthetic = $true } }
}
'@ | Add-Content -LiteralPath "$CustomApp/Maester.CustomTests.psm1"

. (Join-Path $PSScriptRoot 'WorkerIdentityFixture.ps1')
$fixtureIdentity = New-FixtureWorkerIdentity -FunctionAppName 'fixture' -TenantId $Tenant -SubscriptionId $Subscription
function Connect-FixtureAzAccount { $fixtureProfile }
function Get-FixtureMgContext { New-FixtureWorkerGraphContext $fixtureIdentity }
function Connect-FixtureGraph {}
function Disable-FixtureAzAutosave {}
function Get-FixtureToken {
  param($ResourceUrl, $DefaultProfile, [switch]$AsSecureString, $ErrorAction)
  if (-not [object]::ReferenceEquals($DefaultProfile, $fixtureProfile) -or -not $AsSecureString -or $ErrorAction -ne 'Stop') {
    throw 'Fixture token lookup did not use the bound worker profile.'
  }
  $requests.Tokens.Add($ResourceUrl)
  if ($ResourceUrl -ceq 'https://management.azure.com/') { return New-FixtureWorkerArmToken $fixtureIdentity }
  @{ Token = ConvertTo-SecureString 'fixture-token' -AsPlainText -Force }
}
function Invoke-FixtureMaester {
  [CmdletBinding()]
  param($Path, $OutputFolder, $PesterConfiguration, $OutputFolderFileName, [switch]$NonInteractive, [switch]$PassThru,
    [switch]$DisableTelemetry, [switch]$SkipVersionCheck, [switch]$UseLockedTestCompatibility)
  if (-not [Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) { throw 'Ordinary assessment lost its identity lock.' }
  if ($PSBoundParameters.ContainsKey('UseLockedTestCompatibility')) {
    throw 'Ordinary assessment received the custom compatibility switch.'
  }
  $requests.OutputFolders.Add($OutputFolder)
  $report = Join-Path $OutputFolder "$OutputFolderFileName.html"
  [IO.File]::WriteAllText($report, '<html>synthetic ordinary report</html>')
  [IO.File]::WriteAllText($PesterConfiguration.TestResult.OutputPath.Value, '<testsuites tests="2" failures="0" disabled="0" errors="0" />')
  [pscustomobject]@{
    CurrentVersion = '2.2.0'; EndOfJson = 'EndOfJson'; TotalCount = 2; PassedCount = 2; FailedCount = 0
    ErrorCount = 0; SkippedCount = 0; NotRunCount = 0; InvestigateCount = 0
    OutputFiles = @{ OutputHtmlFile = $report }
    Tests = @(
      [pscustomobject]@{ Id = 'MT.1068'; Result = 'Passed'; ErrorRecord = @(); ScriptBlockFile = Join-Path $Path 'Maester/Entra/Test-MtTenantCreationRestricted.Tests.ps1' }
      [pscustomobject]@{ Id = 'MT.1069'; Result = 'Passed'; ErrorRecord = @(); ScriptBlockFile = Join-Path $Path 'Maester/Entra/Test-MtSecurityGroupCreationRestricted.Tests.ps1' }
    )
  }
}
function Invoke-FixturePut {
  [CmdletBinding()]
  param($Method, $Uri, $Headers, $InFile, $ContentType)
  $target = [uri]$Uri
  $expectedToken = switch -CaseSensitive ($target.Host) {
    'fixture.blob.core.windows.net' { 'fixture-token' }
    'fixture.scm.azurewebsites.net' { (New-FixtureWorkerArmToken $fixtureIdentity).Token | ConvertFrom-SecureString -AsPlainText }
  }
  if ($Method -cne 'Put' -or -not $expectedToken -or $Headers.Authorization -cne "Bearer $expectedToken") {
    throw "Unexpected synthetic request to '$Uri'."
  }
  $path = $target.AbsolutePath
  $put = @{ Path = $path; Headers = $Headers; Type = $ContentType; Bytes = [IO.File]::ReadAllBytes($InFile) }
  $requests.Puts.Add($put)
  if ($Headers['If-None-Match'] -ceq '*' -and $requests.Stored.ContainsKey($path)) {
    throw 'Synthetic precondition failure'
  }
  if ($failArchive -and $path -ceq $archivePath) { throw 'Synthetic archive upload failure' }
  if ($case -ceq 'ReceiptUploadFailure' -and $path -ceq $receiptPath) { throw 'Synthetic receipt upload failure' }
  $requests.Stored[$path] = $put
  if (($case -ceq 'ClaimResponseLost' -and $path -ceq $claimPath) -or
      ($case -ceq 'ReceiptResponseLost' -and $path -ceq $receiptPath)) {
    throw 'Synthetic response lost after commit'
  }
}

function Invoke-FixtureValidation {
  param($Invocation)
  $metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = $Invocation }
  if ($case -ceq 'AssessmentInvalid') {
    $metadata.sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = [guid]::NewGuid().ToString('D') }
  }
  try { & "$app/MaesterValidationTrigger/run.ps1" -ValidationRequest $request -TriggerMetadata $metadata }
  catch { $requests.Failure = $_.Exception.Message }
}

function Assert-FixtureRecord {
  param($Put, $Status, [switch]$CreateOnly)
  $record = [Text.Encoding]::UTF8.GetString($Put.Bytes) | ConvertFrom-Json
  $timestamp = if ($Status -ceq 'Claimed') { $record.claimedAt } else { $record.completedAt }
  if ($Put.Type -cne 'application/json' -or ($Put.Headers['If-None-Match'] -ceq '*') -ne [bool]$CreateOnly -or
      $record.schemaVersion -ne 1 -or $record.validationId -cne $request -or
      $record.invocationId -cne $invocation -or $record.status -cne $Status -or -not $timestamp) {
    throw "$case wrote an invalid $Status record."
  }
}

Set-Alias Connect-AzAccount Connect-FixtureAzAccount
Set-Alias Get-MgContext Get-FixtureMgContext
Set-Alias Connect-MgGraph Connect-FixtureGraph
Set-Alias Disable-AzContextAutosave Disable-FixtureAzAutosave
Set-Alias Get-AzAccessToken Get-FixtureToken
Set-Alias Invoke-Maester Invoke-FixtureMaester
Set-Alias Invoke-RestMethod Invoke-FixturePut

$settings = @{
  STORAGE_ACCOUNT_NAME = 'fixture'; WEB_APP_NAME = 'fixture'; WEB_APP_RESOURCE_GROUP_NAME = 'fixture'
  INCLUDE_EXCHANGE = 'false'; INCLUDE_TEAMS = 'false'; INCLUDE_AZURE = 'false'
  MAIL_RECIPIENT = ''; MAESTER_FOLDER_DRIFT = ''; FUNCTION_CUSTOM_FIXTURE_INVALID = ''
  WEBSITE_SITE_NAME = 'fixture'; MAESTER_WORKER_IDENTITY = (ConvertTo-FixtureWorkerBinding $fixtureIdentity)
}
$saved = @{}
foreach ($name in $settings.Keys) {
  $saved[$name] = [Environment]::GetEnvironmentVariable($name)
  [Environment]::SetEnvironmentVariable($name, $settings[$name])
}
$requests = @{
  Puts = [Collections.Generic.List[hashtable]]::new()
  Tokens = [Collections.Generic.List[string]]::new()
  OutputFolders = [Collections.Generic.List[string]]::new()
  Stored = @{}
}
try {
  foreach ($case in 'OrdinaryTimer', 'OrdinaryValidation', 'CustomTimer', 'CustomValidation', 'CustomTenantOnlyValidation', 'ArchiveFailure',
      'ReceiptUploadFailure', 'ReceiptResponseLost', 'ClaimResponseLost', 'AssessmentInvalid') {
    $requests.Puts.Clear()
    $requests.Tokens.Clear()
    $requests.Stored.Clear()
    $fixtureProfile = New-FixtureWorkerArmProfile $fixtureIdentity -TenantOnly:($case -ceq 'CustomTenantOnlyValidation')
    $ordinary = $case.StartsWith('Ordinary')
    $app = if ($ordinary) { $BaselineApp } else { $CustomApp }
    $request = [guid]::NewGuid().ToString('D')
    $invocation = [guid]::NewGuid().ToString('D')
    $claimPath = "/validation/claims/$request.json"
    $archivePath = "/archive/validation/$request.html.gz"
    $receiptPath = "/validation/$request.json"
    $failArchive = $case -ceq 'ArchiveFailure'
    $hasArchive = $case -cnotin 'ClaimResponseLost', 'AssessmentInvalid'
    $env:FUNCTION_CUSTOM_FIXTURE_INVALID = if ($case -ceq 'AssessmentInvalid') { 'true' } else { '' }
    $isolated = $case -cnotin 'OrdinaryTimer', 'OrdinaryValidation', 'CustomTimer'
    $expectedFailure = switch -CaseSensitive ($case) {
      ArchiveFailure { 'Synthetic archive upload failure' }
      ReceiptUploadFailure { 'Synthetic receipt upload failure' }
      ReceiptResponseLost { 'Synthetic response lost after commit' }
      ClaimResponseLost { 'Synthetic response lost after commit' }
      AssessmentInvalid { 'Invoke-Maester failed: custom.assessmentInvalid.currentVersion' }
    }
    $requests.Failure = $null
    $ordinaryRunsBefore = $requests.OutputFolders.Count
    if ([Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) { throw "$case started with the identity lock already held." }
    if ($case.EndsWith('Timer')) {
      $output = @(& "$app/MaesterTimerTrigger/run.ps1" -Timer @{ IsPastDue = $false })
    }
    else {
      $output = @(Invoke-FixtureValidation $invocation)
    }
    if ([Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) { throw "$case retained its identity lock after returning ($($requests.Failure))." }
    if ($requests.Failure -cne $expectedFailure -or ($expectedFailure -and $output -match 'Function trigger completed successfully')) {
      throw "$case had unexpected completion: $($requests.Failure)"
    }
    if (($requests.OutputFolders.Count - $ordinaryRunsBefore) -ne [int]$ordinary -or
        ($case -cin 'CustomTimer', 'CustomValidation', 'CustomTenantOnlyValidation' -and -not ($output -match 'Custom test execution evidence:'))) {
      throw "$case did not use the expected assessment path."
    }
    if ($case -ceq 'ClaimResponseLost' -and $output -match 'Running Invoke-Maester') {
      throw 'An ambiguous claim admitted the invocation to assessment.'
    }
    if ($case -ceq 'AssessmentInvalid' -and
        (-not ($output -cmatch 'FATAL ERROR: Invoke-Maester failed: custom\.assessmentInvalid\.currentVersion$') -or
        $output -match 'private fixture value')) {
      throw 'The fatal diagnostic did not preserve only the fixed identifier.'
    }

    $expectedPaths = @(
      if ($isolated) {
        $claimPath
        if ($hasArchive) { $archivePath }
        if ($case -cne 'ClaimResponseLost') { $receiptPath }
      }
      else {
        '/archive/maester-report-*.html.gz'; '/latest/latest.html'; '/api/vfs/site/wwwroot/index.html'
        if ($case -ceq 'OrdinaryValidation') { $receiptPath }
      }
    )
    if ($requests.Puts.Count -ne $expectedPaths.Count) { throw "$case wrote unexpected objects: $($requests.Puts.Path -join ', ')" }
    for ($i = 0; $i -lt $expectedPaths.Count; $i++) {
      if ($requests.Puts[$i].Path -cnotlike $expectedPaths[$i]) { throw "$case wrote unexpected object: $($requests.Puts[$i].Path)" }
    }
    if ($hasArchive) {
      $archiveIndex = [int]$isolated
      $archive = $requests.Puts[$archiveIndex]
      if ($archive.Type -cne 'application/gzip' -or $archive.Headers['x-ms-blob-content-encoding'] -cne 'gzip' -or
          $archive.Bytes.Length -eq 0 -or ($archive.Headers['If-None-Match'] -ceq '*') -ne $isolated) {
        throw "$case lost the encoded archive report or changed its write condition."
      }
    }
    if ($isolated) {
      Assert-FixtureRecord $requests.Puts[0] 'Claimed' -CreateOnly
      if ($requests.Tokens[0] -cne 'https://management.azure.com/' -or
          ($requests.Tokens | Select-Object -Skip 1 | Where-Object { $_ -cne 'https://storage.azure.com/' })) {
        throw "$case requested a token outside the ARM identity check and private storage."
      }
      $expectedObjects = @($claimPath)
      if ($hasArchive -and -not $failArchive) { $expectedObjects += $archivePath }
      if ($case -cnotin 'ReceiptUploadFailure', 'ClaimResponseLost') { $expectedObjects += $receiptPath }
      if ((($requests.Stored.Keys | Sort-Object) -join ',') -cne (($expectedObjects | Sort-Object) -join ',')) {
        throw "$case stored unexpected objects: $($requests.Stored.Keys -join ', ')"
      }
    }
    elseif ($requests.Puts[1].Bytes.Length -eq 0) {
      throw "$case changed ordinary report publication."
    }
    if (-not $case.EndsWith('Timer') -and $case -cne 'ClaimResponseLost') {
      $status = if ($failArchive -or $case -ceq 'AssessmentInvalid') { 'Failed' } else { 'Succeeded' }
      Assert-FixtureRecord $requests.Puts[-1] $status -CreateOnly:$isolated
      if ($case -ceq 'AssessmentInvalid') {
        $receipt = [Text.Encoding]::UTF8.GetString($requests.Puts[-1].Bytes) | ConvertFrom-Json -AsHashtable
        if (($receipt.Keys | Sort-Object) -join ',' -cne 'completedAt,invocationId,schemaVersion,status,validationId') {
          throw 'The failed receipt contains unexpected fields.'
        }
      }
    }
    if ($isolated) {
      $storedBeforeReplay = @{} + $requests.Stored
      $requests.Puts.Clear()
      $requests.Tokens.Clear()
      $requests.Failure = $null
      $replayOutput = @(Invoke-FixtureValidation ([guid]::NewGuid().ToString('D')))
      if ([Threading.Monitor]::IsEntered([string]::Intern('azd-maester-functionapp.worker-assessment'))) { throw "$case replay retained the identity lock." }
      if ($requests.Failure -cne 'Synthetic precondition failure' -or
          $replayOutput -match 'Running Invoke-Maester|Function trigger completed successfully' -or
          $requests.Puts.Count -ne 1 -or $requests.Puts[0].Path -cne $claimPath -or
          $requests.Puts[0].Headers['If-None-Match'] -cne '*' -or $requests.Stored.Count -ne $storedBeforeReplay.Count) {
        throw "$case replay did more than attempt the conditional claim."
      }
      foreach ($path in $storedBeforeReplay.Keys) {
        if (-not [object]::ReferenceEquals($requests.Stored[$path], $storedBeforeReplay[$path])) {
          throw "$case replay changed stored object '$path'."
        }
      }
    }
    $case
  }
}
finally {
  foreach ($folder in $requests.OutputFolders) {
    if (Test-Path -LiteralPath $folder) { Remove-Item -LiteralPath $folder -Recurse -Force }
  }
  foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}
