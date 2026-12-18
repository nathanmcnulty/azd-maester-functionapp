param($BaselineApp, $CustomApp, $SyntheticTests, $Tenant, $Subscription)

# Use the packaged wrappers, runner, and approval checks with synthetic
# assessment output and intercepted transport.
foreach ($app in $BaselineApp, $CustomApp) {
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
  $tests = Join-Path $app 'Modules/Maester/2.2.0/maester-tests'
  Copy-Item -LiteralPath $SyntheticTests -Destination $tests -Recurse
}

@'
function Invoke-MaesterFunctionCustomAssessment($Package, $BuiltInTestsPath, $InvokeParameters) {
  if ($InvokeParameters.ContainsKey('MailRecipient') -or $InvokeParameters.ContainsKey('MailUserId')) {
    throw 'Unexpected custom mail settings.'
  }
  $path = Join-Path $InvokeParameters.OutputFolder 'custom.html'
  [IO.File]::WriteAllText($path, '<html>synthetic custom report</html>')
  [pscustomobject]@{ ReportPath = $path; Evidence = @{ Synthetic = $true } }
}
'@ | Add-Content -LiteralPath "$CustomApp/Maester.CustomTests.psm1"

function Get-FixtureAzContext { @{ Tenant = @{ Id = $Tenant }; Subscription = @{ Id = $Subscription } } }
function Get-FixtureMgContext { @{ TenantId = $Tenant } }
function Connect-FixtureGraph {}
function Disable-FixtureAzAutosave {}
function Get-FixtureToken {
  param($ResourceUrl, [switch]$AsSecureString)
  $requests.Tokens.Add($ResourceUrl)
  @{ Token = ConvertTo-SecureString 'fixture-token' -AsPlainText -Force }
}
function Invoke-FixtureMaester {
  param($Path, $OutputFolder, $PesterConfiguration, [switch]$NonInteractive)
  $requests.OutputFolders.Add($OutputFolder)
  [IO.File]::WriteAllText((Join-Path $OutputFolder 'ordinary.html'), '<html>synthetic ordinary report</html>')
}
function Invoke-FixturePut {
  [CmdletBinding()]
  param($Method, $Uri, $Headers, $InFile, $ContentType)
  $target = [uri]$Uri
  if ($Method -cne 'Put' -or $Headers.Authorization -cne 'Bearer fixture-token' -or
      $target.Host -cnotin 'fixture.blob.core.windows.net', 'fixture.scm.azurewebsites.net') {
    throw "Unexpected synthetic request to '$Uri'."
  }
  $requests.Puts.Add(@{ Path = $target.AbsolutePath; Headers = $Headers; Type = $ContentType; Bytes = [IO.File]::ReadAllBytes($InFile) })
  if ($failArchive -and $target.AbsolutePath.StartsWith('/archive/')) { throw 'Synthetic archive upload failure' }
}

Set-Alias Get-AzContext Get-FixtureAzContext
Set-Alias Get-MgContext Get-FixtureMgContext
Set-Alias Connect-MgGraph Connect-FixtureGraph
Set-Alias Disable-AzContextAutosave Disable-FixtureAzAutosave
Set-Alias Get-AzAccessToken Get-FixtureToken
Set-Alias Invoke-Maester Invoke-FixtureMaester
Set-Alias Invoke-RestMethod Invoke-FixturePut

$settings = @{
  STORAGE_ACCOUNT_NAME = 'fixture'; WEB_APP_NAME = 'fixture'; WEB_APP_RESOURCE_GROUP_NAME = 'fixture'
  INCLUDE_EXCHANGE = 'false'; INCLUDE_TEAMS = 'false'; INCLUDE_AZURE = 'false'
  MAIL_RECIPIENT = ''; MAESTER_FOLDER_DRIFT = ''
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
}
try {
  foreach ($case in 'OrdinaryTimer', 'OrdinaryValidation', 'CustomTimer', 'CustomValidation', 'ArchiveFailure') {
    $requests.Puts.Clear()
    $requests.Tokens.Clear()
    $app = if ($case.StartsWith('Ordinary')) { $BaselineApp } else { $CustomApp }
    $request = [guid]::NewGuid().ToString('D')
    $invocation = [guid]::NewGuid().ToString('D')
    $failArchive = $case -ceq 'ArchiveFailure'
    $isolated = $case -cin 'CustomValidation', 'ArchiveFailure'
    $failure = $null
    if ($case.EndsWith('Timer')) {
      $output = @(& "$app/MaesterTimerTrigger/run.ps1" -Timer @{ IsPastDue = $false })
    }
    else {
      $metadata = @{ sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = $invocation } }
      $output = @(& {
        try { & "$app/MaesterValidationTrigger/run.ps1" -ValidationRequest $request -TriggerMetadata $metadata }
        catch { $requests.Failure = $_.Exception.Message }
      })
      $failure = $requests.Failure
      $requests.Remove('Failure')
    }
    if ($failArchive) {
      if ($failure -cne 'Synthetic archive upload failure' -or $output -match 'Function trigger completed successfully') {
        throw 'Archive failure did not prevent successful completion.'
      }
    }
    elseif ($failure) { throw "$case failed: $failure" }

    $expectedPaths = @(
      if ($isolated) { "/archive/validation/$request.html.gz" }
      else { '/archive/maester-report-*.html.gz'; '/latest/latest.html'; '/api/vfs/site/wwwroot/index.html' }
      if (-not $case.EndsWith('Timer')) { "/validation/$request.json" }
    )
    if ($requests.Puts.Count -ne $expectedPaths.Count) { throw "$case wrote unexpected objects: $($requests.Puts.Path -join ', ')" }
    for ($i = 0; $i -lt $expectedPaths.Count; $i++) {
      if ($requests.Puts[$i].Path -cnotlike $expectedPaths[$i]) { throw "$case wrote unexpected object: $($requests.Puts[$i].Path)" }
    }
    $archive = $requests.Puts[0]
    if ($archive.Type -cne 'application/gzip' -or $archive.Headers['x-ms-blob-content-encoding'] -cne 'gzip' -or
        $archive.Bytes.Length -eq 0) { throw "$case lost the encoded archive report." }
    if ($isolated) {
      if ($archive.Headers['If-None-Match'] -cne '*' -or $requests.Tokens -ccontains 'https://management.azure.com/') {
        throw "$case lost the create-only condition or tried to publish to the Web App."
      }
    }
    elseif ($archive.Headers.ContainsKey('If-None-Match') -or $requests.Puts[1].Bytes.Length -eq 0) {
      throw "$case changed ordinary report publication."
    }
    if (-not $case.EndsWith('Timer')) {
      $receipt = [Text.Encoding]::UTF8.GetString($requests.Puts[-1].Bytes) | ConvertFrom-Json
      $status = if ($failArchive) { 'Failed' } else { 'Succeeded' }
      if ($receipt.schemaVersion -ne 1 -or $receipt.validationId -cne $request -or
          $receipt.invocationId -cne $invocation -or $receipt.status -cne $status) { throw "$case wrote an invalid receipt." }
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
