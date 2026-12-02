param(
  [Parameter(Mandatory)][string]$App,
  [Parameter(Mandatory)][string]$Workspace,
  [Parameter(Mandatory)]
  [ValidateSet('Finding', 'RuntimeError', 'MismatchedJson', 'UploadFailure', 'Rollback',
    'JsonBooleanResult', 'JsonArrayFormat', 'TypedBooleanResult', 'TypedArrayFormat',
    'JsonArrayReasonCode', 'JsonArraySchemaVersion', 'JsonArrayCatalogVersion',
    'JsonArraySelection', 'JsonArrayExecutedAt', 'JsonScalarTests')]
  [string]$Scenario
)

$ErrorActionPreference = 'Stop'
$env:PSModulePath = "$App/Modules" + [IO.Path]::PathSeparator + "$PSHOME/Modules"
$env:MAESTER_DISABLE_TELEMETRY = '1'
$env:MAESTER_CONFIG = $null
$env:MAESTER_PACK_LOCK = $null
$env:MAESTER_PACK_POLICY = $null
$env:MAESTER_PACK_HOME = "$Workspace/packs"
$env:STORAGE_ACCOUNT_NAME = 'offlinefixture'
$env:WEB_APP_NAME = 'offlinefixture'
$env:WEB_APP_RESOURCE_GROUP_NAME = 'offline'
$env:INCLUDE_EXCHANGE = 'true'
$env:INCLUDE_TEAMS = 'true'
$env:INCLUDE_AZURE = 'false'
$env:MAIL_RECIPIENT = ''
$transport = [Collections.Generic.List[object]]::new()
$blockedTransport = [Collections.Generic.List[string]]::new()
$version = if ($Scenario -eq 'Rollback') { '2.2.0' } else { '3.0.0' }
$validationId = [guid]::NewGuid().ToString('D')
$invocationId = [guid]::NewGuid().ToString('D')

function Get-FixtureContext { @{ Account = @{ Id = 'offline' } } }
function Get-FixtureToken {
  $token = [Security.SecureString]::new()
  foreach ($character in 'offline'.ToCharArray()) { $token.AppendChar($character) }
  @{ Token = $token }
}
function Invoke-FixtureConnection {}
function Invoke-UnexpectedTransport {
  $blockedTransport.Add($MyInvocation.InvocationName)
  throw 'Unplanned transport attempted.'
}
function Invoke-FixturePut {
  [CmdletBinding()]
  param($Method, $Uri, $Headers, $InFile, $ContentType)
  if ($Method -ne 'Put' -or $Headers.Authorization -cne 'Bearer offline') { throw 'Unexpected report request.' }
  $target = [uri]$Uri
  if ($target.Host -cnotin 'offlinefixture.blob.core.windows.net', 'offlinefixture.scm.azurewebsites.net') {
    throw "Unexpected fixture destination '$Uri'."
  }
  $content = [IO.File]::ReadAllBytes($InFile)
  if ($target.AbsolutePath -like '/archive/*') {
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
  if ($Scenario -eq 'UploadFailure' -and $target.AbsolutePath -eq '/latest/latest.html') { throw 'Synthetic latest upload failure.' }
}

Set-Alias -Name Get-AzContext -Value Get-FixtureContext
Set-Alias -Name Get-AzAccessToken -Value Get-FixtureToken
foreach ($command in 'Connect-MgGraph', 'Disable-AzContextAutosave', 'Connect-ExchangeOnline', 'Connect-MicrosoftTeams', 'Invoke-MgGraphRequest') {
  Set-Alias -Name $command -Value Invoke-FixtureConnection
}
Set-Alias -Name Connect-AzAccount -Value Invoke-UnexpectedTransport
Set-Alias -Name Invoke-WebRequest -Value Invoke-UnexpectedTransport
Set-Alias -Name Invoke-RestMethod -Value Invoke-FixturePut

function Invoke-FixtureAssessment {
  param($Path, $Config, $OutputFolder, $OutputFolderFileName, [switch]$SkipPack,
    [switch]$SkipGraphConnect, [switch]$SkipVersionCheck, [switch]$DisableTelemetry,
    [switch]$NonInteractive, [switch]$PassThru, $PesterConfiguration)

  $expectedModules = @{
    'Az.Accounts' = '5.5.3'; 'Microsoft.Graph.Authentication' = '2.41.0'; Maester = $version
    Pester = '6.2.0'; 'DnsClient-PS' = '1.2.1'; ExchangeOnlineManagement = '3.10.1'
    PackageManagement = '1.4.8.1'; PowerShellGet = '2.2.5'; MicrosoftTeams = '8.0.0'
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

  if ($Scenario -eq 'Rollback') {
    if ($Path -notlike "$App/Modules/Maester/2.2.0/*" -or -not (Get-ChildItem -LiteralPath $Path -Recurse -Filter '*.Tests.ps1' | Select-Object -First 1)) {
      throw 'The rollback runner did not discover the shipped legacy suite.'
    }
    $legacy = Maester\Invoke-Maester -Path $custom -OutputFolder $OutputFolder -NonInteractive -SkipGraphConnect `
      -SkipVersionCheck -DisableTelemetry -PesterConfiguration $PesterConfiguration -PassThru
    if ($legacy.TotalCount -ne 1 -or $legacy.FailedCount -ne 1) { throw 'Missing legacy policy finding.' }
    return
  }

  if (-not ($SkipPack -and $SkipGraphConnect -and $SkipVersionCheck -and $DisableTelemetry -and $NonInteractive -and $PassThru) -or
      $Config -isnot [hashtable] -or $Config.Count -ne 0 -or @(Get-ChildItem -LiteralPath $Path -Force).Count -ne 0 -or
      $OutputFolderFileName -cne 'assessment') {
    throw 'Candidate did not select the isolated native baseline.'
  }

  if ($Scenario -eq 'Finding') {
    $pack = @(Get-MtPack -Id 'maester.zero-trust-assessment')
    if ($pack.Count -ne 1 -or -not $pack[0].BuiltIn -or $pack[0].Status -cne 'Ready' -or $pack[0].Tests -le 0) {
      throw 'The packaged Zero Trust pack was not discovered.'
    }
    $builtIn = Maester\Invoke-Maester @PSBoundParameters -DryRun -TestId 'MT.1068', 'MT.1069'
    foreach ($id in 'MT.1068', 'MT.1069') {
      $row = @($builtIn.Tests | Where-Object Id -CEQ $id)
      if ($row.Count -ne 1 -or $row[0].Format -cne 'Native' -or $row[0].ReasonCode -cne 'ServiceNotConnected') {
        throw "Packaged native control '$id' was not discovered with the expected service gate."
      }
    }
    Remove-Item -LiteralPath "$OutputFolder/assessment.html", "$OutputFolder/assessment.json"
  }

  $null = New-MtTest -Id 'FIXTURE.1002' -Title 'Native fixture' -Path $custom
  $outcome = if ($Scenario -eq 'RuntimeError') { "throw [IO.IOException]::new('Synthetic native runtime error.')" } else { 'return $true' }
  @"
function Test-Fixture1002 {
    [MaesterTest(Id = 'FIXTURE.1002', Title = 'Native fixture', Service = 'None')]
    [CmdletBinding()]
    param()
    $outcome
}
"@ | Set-Content -LiteralPath "$custom/Test.FIXTURE.1002.ps1"
  $junitPath = Join-Path $Workspace 'junit.xml'
  $PSBoundParameters.Path = $custom
  $PSBoundParameters.PesterConfiguration = @{ TestResult = @{ Enabled = $true; OutputFormat = 'JUnitXml'; OutputPath = $junitPath } }
  $assessment = Maester\Invoke-Maester @PSBoundParameters -SkipBuiltIn
  $typed = if ($Scenario -eq 'RuntimeError') { 'Error' } else { 'Passed' }
  $errorCount = if ($Scenario -eq 'RuntimeError') { 1 } else { 0 }
  $json = Get-Content -LiteralPath "$OutputFolder/assessment.json" -Raw | ConvertFrom-Json
  foreach ($evidence in $assessment, $json) {
    $policy = @($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1001')
    $native = @($evidence.Tests | Where-Object Id -CEQ 'FIXTURE.1002')
    if ($evidence.SchemaVersion -cne '2.1' -or $evidence.TotalCount -ne 2 -or $evidence.ErrorCount -ne $errorCount -or
        $policy.Count -ne 1 -or $policy[0].Format -cne 'Pester' -or $policy[0].Result -cne 'Failed' -or
        $native.Count -ne 1 -or $native[0].Format -cne 'Native' -or $native[0].Result -cne $typed) {
      throw "Unexpected typed outputs: $($evidence.Tests | Select-Object Id, Format, Result, ReasonCode, ReasonDetail, Diagnostics | ConvertTo-Json -Compress)."
    }
  }
  if ($Scenario -eq 'RuntimeError') {
    $junit = [xml](Get-Content -LiteralPath $junitPath -Raw)
    if (-not $junit.SelectSingleNode("//testcase[contains(@name,'FIXTURE.1002:')]/skipped")) {
      throw 'The native runtime error did not reproduce the JUnit skip.'
    }
  }
  if ((Get-Item -LiteralPath "$OutputFolder/assessment.md").Length -le 0) {
    throw 'The assessment Markdown report is empty.'
  }
  switch ($Scenario) {
    'MismatchedJson' { $json.Tests[0].Result = 'Skipped' }
    'JsonBooleanResult' { $native[0].Result = $true }
    'JsonArrayFormat' { $native[0].Format = @('Native') }
    'TypedBooleanResult' { ($assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1002').Result = $true }
    'TypedArrayFormat' { ($assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1002').Format = @('Native') }
    'JsonArrayReasonCode' { $native[0].ReasonCode = @($native[0].ReasonCode) }
    'JsonArraySchemaVersion' { $json.SchemaVersion = @('2.1') }
    'JsonArrayCatalogVersion' { $json.CatalogVersion = @('3.0.0') }
    'JsonArraySelection' { $json.Selection = @($json.Selection) }
    'JsonArrayExecutedAt' { $json.ExecutedAt = @($json.ExecutedAt) }
    'JsonScalarTests' {
      $json.Tests = $native[0]
      $json.TotalCount = 1
      $assessment.Tests = @($assessment.Tests | Where-Object Id -CEQ 'FIXTURE.1002')
      $assessment.TotalCount = 1
    }
  }
  if ($Scenario -eq 'MismatchedJson' -or $Scenario -like 'Json*') {
    $json | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath "$OutputFolder/assessment.json"
  }
  $assessment
}
Set-Alias Invoke-Maester Invoke-FixtureAssessment

$expectedFailure = switch -Wildcard ($Scenario) {
  { $_ -in 'RuntimeError', 'JsonArraySchemaVersion', 'JsonArrayCatalogVersion', 'JsonArraySelection', 'JsonScalarTests' } {
    'invalid or failed assessment evidence'
  }
  'MismatchedJson' { 'JSON disagrees with pass-through' }
  'Typed*' { 'invalid, duplicate, or failed typed result row' }
  'JsonArrayExecutedAt' { 'run metadata disagree' }
  { $_ -in 'JsonBooleanResult', 'JsonArrayFormat', 'JsonArrayReasonCode' } {
    'JSON contains an invalid result row'
  }
  'UploadFailure' { 'Synthetic latest upload failure' }
}
try {
  & "$App/MaesterValidationTrigger/run.ps1" -ValidationRequest $validationId -TriggerMetadata @{
    sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = $invocationId }
  }
  if ($expectedFailure) { throw 'Expected the Function invocation to fail.' }
}
catch {
  if (-not $expectedFailure -or $_.Exception.Message -notlike "*$expectedFailure*") { throw }
}

if ($blockedTransport.Count) { throw "Unexpected transport: $($blockedTransport -join ', ')." }
$expectedPaths = @(
  if (-not $expectedFailure -or $Scenario -eq 'UploadFailure') { '/archive/*', '/latest/latest.html' }
  if (-not $expectedFailure) { '/api/vfs/site/wwwroot/index.html' }
  "/validation/$validationId.json"
)
if ($transport.Count -ne $expectedPaths.Count) { throw "Unexpected publication calls: $($transport.Path -join ', ')." }
for ($index = 0; $index -lt $expectedPaths.Count; $index++) {
  if ($transport[$index].Path -cnotlike $expectedPaths[$index]) { throw "Unexpected publication path: $($transport[$index].Path)." }
}
if (-not $expectedFailure) {
  $hashes = @(0..2 | ForEach-Object { [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($transport[$_].Content)) })
  $sourceHash = (Get-FileHash -LiteralPath $transport[1].Source).Hash
  if ($sourceHash -cne $hashes[1] -or $hashes[0] -cne $hashes[1] -or $hashes[0] -cne $hashes[2] -or
      $transport[1].ContentType -cne 'text/html' -or $transport[2].ContentType -cne 'text/html') {
    throw 'Published archive, latest, and Web App reports differ.'
  }
}
$receipt = [Text.Encoding]::UTF8.GetString($transport[-1].Content) | ConvertFrom-Json
$expectedStatus = if ($expectedFailure) { 'Failed' } else { 'Succeeded' }
if ($receipt.status -cne $expectedStatus -or $receipt.validationId -cne $validationId -or $receipt.invocationId -cne $invocationId) {
  throw 'Unexpected validation receipt.'
}
Write-Output "$Scenario passed on PowerShell $($PSVersionTable.PSVersion), .NET $([Environment]::Version), staged Maester $version."
