# MaesterTimerTrigger/Invoke-MaesterRun.ps1
# Shared Maester assessment runner invoked by MaesterTimerTrigger and MaesterValidationTrigger.
# Reads configuration from Function App application settings (environment variables).

param($Timer, $TriggerMetadata, [string]$ValidationId)

$ErrorActionPreference = 'Continue'
$ConfirmPreference = 'None'

# Global stopwatch for timing diagnostics
$script:sw = [System.Diagnostics.Stopwatch]::StartNew()

function Write-Step {
  param([Parameter(Mandatory = $true)][string]$Message)
  $elapsed = $script:sw.Elapsed.ToString('mm\:ss')
  Write-Output "[$elapsed] $Message"
}

function ConvertTo-BoolOrDefault {
  param(
    [Parameter(Mandatory = $false)]
    [string]$Value,
    [Parameter(Mandatory = $true)]
    [bool]$Default
  )

  if ([string]::IsNullOrWhiteSpace($Value)) {
    return $Default
  }

  switch ($Value.Trim().ToLower()) {
    'true' { return $true }
    'false' { return $false }
    default { return $Default }
  }
}

function Ensure-AzManagedIdentityContext {
  $azCtx = Get-AzContext -ErrorAction SilentlyContinue
  if (-not $azCtx) {
    Write-Step 'No Az context found. Connecting with managed identity...'
    Connect-AzAccount -Identity -ErrorAction Stop | Out-Null
    $azCtx = Get-AzContext -ErrorAction SilentlyContinue
  }
  else {
    Write-Step "Az context already established (Account: $($azCtx.Account.Id))"
  }
  if (-not $azCtx) {
    throw 'Azure managed identity context could not be established.'
  }
  return $azCtx
}

function Get-PlainToken {
  param([Parameter(Mandatory = $true)][string]$ResourceUrl)

  Ensure-AzManagedIdentityContext | Out-Null
  $tokenResponse = Get-AzAccessToken -ResourceUrl $ResourceUrl -AsSecureString
  $ssPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokenResponse.Token)
  try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ssPtr) }
  finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ssPtr) }
}

function Set-BlobContent {
  [CmdletBinding(DefaultParameterSetName = 'File')]
  param(
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$Container,
    [Parameter(Mandatory = $true)][string]$BlobName,
    [Parameter(Mandatory = $true, ParameterSetName = 'File')][string]$SourcePath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$SourceBytes,
    [Parameter(Mandatory = $true)][string]$StorageToken,
    [Parameter(Mandatory = $true)][string]$ContentType,
    [string]$AccessTier = 'Cool',
    [string]$ContentEncoding
  )

  $uri = "https://$AccountName.blob.core.windows.net/$Container/$BlobName"
  $headers = @{
    'Authorization'    = "Bearer $StorageToken"
    'x-ms-version'     = '2021-12-02'
    'x-ms-date'        = [datetimeoffset]::UtcNow.ToString('R')
    'x-ms-blob-type'   = 'BlockBlob'
    'x-ms-access-tier' = $AccessTier
  }

  if (-not [string]::IsNullOrWhiteSpace($ContentEncoding)) {
    $headers['x-ms-blob-content-encoding'] = $ContentEncoding
  }

  $content = if ($PSCmdlet.ParameterSetName -eq 'Bytes') { @{ Body = $SourceBytes } } else { @{ InFile = $SourcePath } }
  Invoke-RestMethod -Method Put -Uri $uri -Headers $headers @content -ContentType $ContentType -ErrorAction Stop | Out-Null
}

function Write-ValidationReceipt {
  param(
    [Parameter(Mandatory)][ValidateSet('Succeeded', 'Failed')][string]$Status,
    $AssessmentEvidence,
    $Publication,
    [string]$MaesterVersion
  )
  if (-not $ValidationId) { return }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName)) {
    throw 'Validation receipt cannot be written without STORAGE_ACCOUNT_NAME.'
  }
  $receiptPath = [IO.Path]::GetTempFileName()
  try {
    $payload = [ordered]@{
      schemaVersion = 1
      validationId  = $ValidationId
      invocationId  = $validationInvocationId
      status        = $Status
      completedAt   = (Get-Date).ToUniversalTime().ToString('o')
      runtime       = [ordered]@{
        powerShell = $PSVersionTable.PSVersion.ToString()
        dotnet     = [Environment]::Version.ToString()
        maester    = $MaesterVersion
      }
    }
    if ($null -ne $AssessmentEvidence) {
      $payload['assessment'] = [ordered]@{
        runId        = $AssessmentEvidence.RunId
        reportSha256 = $AssessmentEvidence.ReportSha256
        jsonSha256   = $AssessmentEvidence.JsonSha256
        counts       = $AssessmentEvidence.Counts
        coreCases    = $AssessmentEvidence.CoreCases
        workloads    = $AssessmentEvidence.Workloads
      }
    }
    if ($null -ne $Publication) {
      $payload['publication'] = $Publication
    }
    $payload | ConvertTo-Json -Depth 10 -Compress | Set-Content -LiteralPath $receiptPath -Encoding utf8
    $token = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
    Set-BlobContent -AccountName $StorageAccountName -Container 'validation' -BlobName "$ValidationId.json" `
      -SourcePath $receiptPath -StorageToken $token -ContentType 'application/json' -AccessTier 'Hot'
  }
  finally { Remove-Item -LiteralPath $receiptPath -Force -ErrorAction SilentlyContinue }
}

function Compress-GzipFile {
  [CmdletBinding(DefaultParameterSetName = 'File')]
  param(
    [Parameter(Mandatory = $true, ParameterSetName = 'File')][string]$InputPath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$SourceBytes,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )

  $inputStream = if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
    [System.IO.MemoryStream]::new($SourceBytes, $false)
  }
  else {
    [System.IO.File]::OpenRead($InputPath)
  }
  try {
    $outputStream = [System.IO.File]::Create($OutputPath)
    try {
      $gzipStream = [System.IO.Compression.GzipStream]::new($outputStream, [System.IO.Compression.CompressionMode]::Compress)
      try {
        $inputStream.CopyTo($gzipStream)
      }
      finally {
        $gzipStream.Dispose()
      }
    }
    finally {
      $outputStream.Dispose()
    }
  }
  finally {
    $inputStream.Dispose()
  }
}

function Publish-WebAppContent {
  [CmdletBinding(DefaultParameterSetName = 'File')]
  param(
    [Parameter(Mandatory = $true)][string]$AppName,
    [Parameter(Mandatory = $true)][string]$AppResourceGroupName,
    [Parameter(Mandatory = $true, ParameterSetName = 'File')][string]$SourcePath,
    [Parameter(Mandatory = $true, ParameterSetName = 'Bytes')][byte[]]$SourceBytes
  )

  $armToken = Get-PlainToken -ResourceUrl 'https://management.azure.com/'
  $kuduHeaders = @{
    'Authorization' = "Bearer $armToken"
    'If-Match'      = '*'
  }

  $kuduUri = "https://$AppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html"
  $content = if ($PSCmdlet.ParameterSetName -eq 'Bytes') { @{ Body = $SourceBytes } } else { @{ InFile = $SourcePath } }
  Invoke-RestMethod -Method Put -Uri $kuduUri -Headers $kuduHeaders @content -ContentType 'text/html' -ErrorAction Stop | Out-Null

  Write-Output "Published latest report to Web App '$AppName' as index.html"
}

function Import-LockedModule {
  param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Version)
  $moduleRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules'
  $manifest = Join-Path (Join-Path (Join-Path $moduleRoot $Name) $Version) "$Name.psd1"
  if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
    throw "Required locked module '$Name/$Version' is missing from the function package."
  }
  $loaded = Import-Module -Name $manifest -Force -PassThru -ErrorAction Stop |
    Where-Object { $_.Name -eq $Name -and $_.Version -eq [version]$Version } |
    Select-Object -First 1
  if (-not $loaded) { throw "Required locked module '$Name/$Version' did not import at its locked version." }
}

# ──────────────────────────────────────────────
# Read configuration from app settings
# ──────────────────────────────────────────────

Write-Step "Starting Maester function trigger"

$validationInvocationId = $null
if ($ValidationId) {
  $requestGuid = [guid]::Empty
  $invocationGuid = [guid]::Empty
  if (-not [guid]::TryParse($ValidationId, [ref]$requestGuid) -or $requestGuid -eq [guid]::Empty -or
      -not $TriggerMetadata -or $TriggerMetadata.sys.MethodName -ne 'MaesterValidationTrigger' -or
      -not [guid]::TryParse([string]$TriggerMetadata.sys.RandGuid, [ref]$invocationGuid) -or $invocationGuid -eq [guid]::Empty) {
    throw 'Validation invocation metadata is missing or invalid.'
  }
  $ValidationId = $requestGuid.ToString('D')
  $validationInvocationId = $invocationGuid.ToString('D')
}

if ($Timer.IsPastDue) {
  Write-Step 'Timer trigger is past due. Running immediately.'
}

$maesterVersion = 'unknown'
$assessmentEvidence = $null
$publication = [ordered]@{
  archive     = 'Disabled'
  archiveBlob = $null
  latest      = 'Disabled'
  webApp      = 'Disabled'
  mail        = 'Disabled'
}

try {

$StorageAccountName = $env:STORAGE_ACCOUNT_NAME
$includeExchange = ConvertTo-BoolOrDefault -Value $env:INCLUDE_EXCHANGE -Default $false
$includeTeams = ConvertTo-BoolOrDefault -Value $env:INCLUDE_TEAMS -Default $false
$includeAzure = ConvertTo-BoolOrDefault -Value $env:INCLUDE_AZURE -Default $false
$MailRecipient = $env:MAIL_RECIPIENT
$WebAppName = $env:WEB_APP_NAME
$WebAppResourceGroupName = $env:WEB_APP_RESOURCE_GROUP_NAME
$ExportContainer = 'archive'
$DashboardContainer = 'latest'

Write-Step "Config: Exchange=$includeExchange, Teams=$includeTeams, Azure=$includeAzure, Storage=$StorageAccountName"

# Validate destination configuration up front before running assessment.
if ([string]::IsNullOrWhiteSpace($StorageAccountName)) {
  throw 'STORAGE_ACCOUNT_NAME is required for report publication.'
}
$hasWebAppName = -not [string]::IsNullOrWhiteSpace($WebAppName)
$hasWebAppRg = -not [string]::IsNullOrWhiteSpace($WebAppResourceGroupName)
if ($hasWebAppName -xor $hasWebAppRg) {
  throw 'Incomplete Web App destination configuration: both WEB_APP_NAME and WEB_APP_RESOURCE_GROUP_NAME must be set together.'
}
if ($hasWebAppName) { $publication.webApp = 'Pending' }
if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) { $publication.mail = 'Pending' }
$publication.archive = 'Pending'
$publication.latest = 'Pending'

# ──────────────────────────────────────────────
# Authenticate and connect
# ──────────────────────────────────────────────

Write-Step 'Importing core modules'
Import-LockedModule -Name 'Az.Accounts' -Version '5.5.3'
Import-LockedModule -Name 'Microsoft.Graph.Authentication' -Version '2.41.0'
$maester300Adapter = Join-Path $PSScriptRoot 'Maester300Assessment.ps1'
$useMaester300 = Test-Path -LiteralPath $maester300Adapter -PathType Leaf
if ($useMaester300) {
  $maesterVersion = '3.0.0'
  Import-LockedModule -Name 'Maester' -Version '3.0.0'
}
else {
  $maesterVersion = '2.2.0'
  Import-LockedModule -Name 'Maester' -Version '2.2.0'
}
Import-LockedModule -Name 'Pester' -Version '6.2.0'
Import-LockedModule -Name 'DnsClient-PS' -Version '1.2.1'
if ($includeExchange) {
  Import-LockedModule -Name 'PackageManagement' -Version '1.4.8.1'
  Import-LockedModule -Name 'PowerShellGet' -Version '2.2.5'
  Import-LockedModule -Name 'ExchangeOnlineManagement' -Version '3.10.1'
}
if ($includeTeams) { Import-LockedModule -Name 'MicrosoftTeams' -Version '8.0.0' }
Write-Step 'Core modules imported'

# Ensure context autosave is disabled so process state stays isolated.
Disable-AzContextAutosave -Scope Process -ErrorAction SilentlyContinue | Out-Null

# Control Az context explicitly based on INCLUDE_AZURE so Azure controls only run when enabled.
if ($includeAzure) {
  Write-Step 'IncludeAzure enabled. Establishing Azure managed identity context.'
  Ensure-AzManagedIdentityContext | Out-Null
}
else {
  $existingAz = Get-AzContext -ErrorAction SilentlyContinue
  if ($existingAz -and (Get-Command -Name 'Clear-AzContext' -ErrorAction SilentlyContinue)) {
    Clear-AzContext -Scope Process -Force -ErrorAction SilentlyContinue | Out-Null
  }
}

Write-Step 'Connecting to Microsoft Graph with managed identity'
Connect-MgGraph -Identity -NoWelcome -ErrorAction Stop | Out-Null
Write-Step 'Microsoft Graph connection established'

$tenantId = $null
try {
  $ctx = Get-MgContext
  if ($ctx -and $ctx.TenantId) {
    $tenantId = $ctx.TenantId
  }
}
catch {
}

$moera = $null
if ($includeExchange) {
  Write-Step 'IncludeExchange enabled. Attempting Exchange Online connection using managed identity.'
  try {
    $domains = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/domains'
    if ($domains -and $domains.value) {
      $initial = @($domains.value | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
      if ($initial -and $initial.id) {
        $moera = $initial.id
        Write-Step "Resolved MOERA domain: $moera"
      }
    }
  }
  catch {
    Write-Warning ("Could not resolve tenant initial domain for Exchange. Error: {0}" -f $_.Exception.Message)
  }

  $exoConnected = $false
  $exoLastError = $null
  $exoMaxAttempts = 3
  $exoRetryDelay = 10
  for ($exoAttempt = 1; $exoAttempt -le $exoMaxAttempts; $exoAttempt++) {
    try {
      Write-Step "Exchange connection attempt $exoAttempt/$exoMaxAttempts"
      try {
        Connect-ExchangeOnline -ManagedIdentity -ShowBanner:$false -ErrorAction Stop | Out-Null
      }
      catch {
        if ($moera) {
          Write-Step "Retrying Exchange connection with Organization parameter"
          Connect-ExchangeOnline -ManagedIdentity -Organization $moera -ShowBanner:$false -ErrorAction Stop | Out-Null
        }
        else {
          throw
        }
      }
      $exoConnected = $true
      Write-Step 'Exchange Online connection established.'
      break
    }
    catch {
      $exoLastError = $_.Exception.Message
      if ($exoAttempt -lt $exoMaxAttempts) {
        Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s..." -f $exoAttempt, $exoMaxAttempts, $exoLastError, $exoRetryDelay)
        Start-Sleep -Seconds $exoRetryDelay
        $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 30)
      }
    }
  }
  if (-not $exoConnected) {
    throw "Exchange Online connection failed after $exoMaxAttempts attempts while INCLUDE_EXCHANGE is enabled. Last error: $exoLastError"
  }

  # Connect to Security & Compliance PowerShell (IPPS) using managed identity
  try {
    Write-Step 'Connecting to Security & Compliance (IPPS)'
    $ippsConnectionUri = 'https://ps.compliance.protection.outlook.com/powershell-liveid/'
    $ippsConnectArgs = @{
      ManagedIdentity = $true
      ConnectionUri   = $ippsConnectionUri
      ShowBanner      = $false
      ErrorAction     = 'Stop'
    }
    if ($moera) {
      $ippsConnectArgs['Organization'] = $moera
    }
    Connect-ExchangeOnline @ippsConnectArgs | Out-Null
    Write-Step 'Security & Compliance (IPPS) connection established.'
  }
  catch {
    Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

if ($includeTeams) {
  Write-Step 'IncludeTeams enabled. Attempting Microsoft Teams connection using managed identity.'
  $teamsConnected = $false
  $teamsLastError = $null
  $teamsMaxAttempts = 3
  $teamsRetryDelay = 10
  for ($teamsAttempt = 1; $teamsAttempt -le $teamsMaxAttempts; $teamsAttempt++) {
    try {
      Write-Step "Teams connection attempt $teamsAttempt/$teamsMaxAttempts"
      try {
        Connect-MicrosoftTeams -Identity -ErrorAction Stop | Out-Null
      }
      catch {
        if ($tenantId) {
          Write-Step "Retrying Teams connection with TenantId parameter"
          Connect-MicrosoftTeams -Identity -TenantId $tenantId -ErrorAction Stop | Out-Null
        }
        else {
          throw
        }
      }
      $teamsConnected = $true
      Write-Step 'Microsoft Teams connection established.'
      break
    }
    catch {
      $teamsLastError = $_.Exception.Message
      if ($teamsAttempt -lt $teamsMaxAttempts) {
        Write-Warning ("Microsoft Teams connection attempt {0}/{1} failed: {2}. Retrying in {3}s..." -f $teamsAttempt, $teamsMaxAttempts, $teamsLastError, $teamsRetryDelay)
        Start-Sleep -Seconds $teamsRetryDelay
        $teamsRetryDelay = [Math]::Min($teamsRetryDelay * 2, 30)
      }
    }
  }
  if (-not $teamsConnected) {
    throw "Microsoft Teams connection failed after $teamsMaxAttempts attempts while INCLUDE_TEAMS is enabled. Last error: $teamsLastError"
  }
}

# ──────────────────────────────────────────────
# Run Maester tests
# ──────────────────────────────────────────────

$tempBase = [System.IO.Path]::GetTempPath()
$tempRoot = Join-Path -Path $tempBase -ChildPath ("maester-{0}-{1}" -f (Get-Date -Format 'yyyyMMddHHmmss'), [guid]::NewGuid().ToString('N'))
New-Item -Path $tempRoot -ItemType Directory -Force | Out-Null
Write-Step "Temp output folder: $tempRoot"

$maester300Result = $null
$verifiedReportBytes = $null
$outputHtmlPath = $null

if ($useMaester300) {
  . $maester300Adapter
  $enabledWorkloads = @()
  if ($includeExchange) { $enabledWorkloads += 'ExchangeOnline' }
  if ($includeTeams) { $enabledWorkloads += 'Teams' }
  if ($includeAzure) { $enabledWorkloads += 'Azure' }
  $expectedTenantIds = if (-not [string]::IsNullOrWhiteSpace($tenantId)) { @($tenantId) } else { @() }
  $assessment = Invoke-Maester300Assessment -OutputDirectory $tempRoot `
    -ExpectedTenantIds $expectedTenantIds -EnabledWorkloads $enabledWorkloads
  $outputHtmlPath = $assessment.ReportPath
  $verifiedReportBytes = $assessment.VerifiedReportBytes
  $assessmentEvidence = $assessment.Evidence
  $maester300Result = $assessment.Result
}
else {
  $maesterModule = Get-Module -Name Maester -ListAvailable |
    Where-Object { $_.Version -eq [version]'2.2.0' } |
    Select-Object -First 1
  if (-not $maesterModule) {
    throw 'Maester module version 2.2.0 was not found after import.'
  }
  Write-Step "Maester module version: $($maesterModule.Version) at $($maesterModule.ModuleBase)"

  $moduleRoot = Split-Path -Path $maesterModule.Path -Parent
  $testsCandidates = @(
    (Join-Path -Path $moduleRoot -ChildPath 'maester-tests')
    (Join-Path -Path $moduleRoot -ChildPath 'tests')
  )

  $testsPath = $null
  foreach ($candidate in $testsCandidates) {
    if (-not (Test-Path -Path $candidate -PathType Container)) {
      continue
    }

    $testFile = Get-ChildItem -Path $candidate -Recurse -Filter '*.Tests.ps1' -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($testFile) {
      $testsPath = $candidate
      break
    }
  }

  if (-not $testsPath) {
    throw "Could not locate Maester test files under module path '$moduleRoot'."
  }

  Write-Step "Using Maester test path: $testsPath"

  $testFileCount = (Get-ChildItem -Path $testsPath -Recurse -Filter '*.Tests.ps1' -ErrorAction SilentlyContinue).Count
  Write-Step "Found $testFileCount test file(s)"

  $pesterConfig = [PesterConfiguration]@{
    TestRegistry = @{
      Enabled = $false
    }
  }

  $maesterInvokeParameters = @{
    Path                = $testsPath
    OutputFolder        = $tempRoot
    NonInteractive      = $true
    PesterConfiguration = $pesterConfig
  }

  if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
    $maesterInvokeParameters['MailRecipient'] = $MailRecipient
    $maesterInvokeParameters['MailUserId'] = $MailRecipient
    Write-Output "Email notifications enabled for recipient: $MailRecipient"
  }

  Write-Step "Running Invoke-Maester from test path '$testsPath'"
  try {
    Invoke-Maester @maesterInvokeParameters
  }
  catch {
    throw "Invoke-Maester failed: $($_.Exception.Message)"
  }
  Write-Step 'Invoke-Maester execution completed'

  # ──────────────────────────────────────────────
  # Locate generated report
  # ──────────────────────────────────────────────

  $generatedHtml = Get-ChildItem -Path $tempRoot -Recurse -Filter '*.html' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($generatedHtml -and $generatedHtml.Length -gt 0) {
    $outputHtmlPath = $generatedHtml.FullName
    Write-Step "Using generated HTML report: $outputHtmlPath (size: $([math]::Round($generatedHtml.Length/1KB, 1)) KB)"
  }
  else {
    throw 'Invoke-Maester did not generate a nonempty HTML report.'
  }
}

Write-Step 'Maester run completed. Report generated successfully.'

# ──────────────────────────────────────────────
# Upload results to storage (all configured destinations required)
# ──────────────────────────────────────────────

Write-Step 'Acquiring storage token'
$storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
$timestamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd-HHmmss')
$archiveSuffix = if ($null -ne $assessmentEvidence -and -not [string]::IsNullOrWhiteSpace($assessmentEvidence.RunId)) {
  $assessmentEvidence.RunId
}
else {
  [guid]::NewGuid().ToString('N').Substring(0, 8)
}

$datedArchiveBlob = "maester-report-$timestamp-$archiveSuffix.html.gz"
$compressedArchivePath = Join-Path -Path $tempRoot -ChildPath $datedArchiveBlob
try {
  Write-Step "Uploading archive blob: $datedArchiveBlob"
  if ($useMaester300) {
    Compress-GzipFile -SourceBytes $verifiedReportBytes -OutputPath $compressedArchivePath
  }
  else {
    Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
  }
  Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $datedArchiveBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip'
  $publication.archive = 'Published'
  $publication.archiveBlob = $datedArchiveBlob
  Write-Step "Uploaded archived report (gzip): $datedArchiveBlob"
}
catch {
  $publication.archive = 'Failed'
  throw "Archive upload failed: $($_.Exception.Message)"
}

try {
  Write-Step 'Uploading latest.html'
  if ($useMaester300) {
    Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourceBytes $verifiedReportBytes -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
  }
  else {
    Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' -SourcePath $outputHtmlPath -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
  }
  $publication.latest = 'Published'
  Write-Step 'Uploaded latest report pointer: latest.html'
}
catch {
  $publication.latest = 'Failed'
  throw "Latest report upload failed: $($_.Exception.Message)"
}

# ──────────────────────────────────────────────
# Publish to web app (optional)
# ──────────────────────────────────────────────

if ($hasWebAppName) {
  Write-Step "Publishing report to Web App '$WebAppName'"
  try {
    if ($useMaester300) {
      Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName -SourceBytes $verifiedReportBytes
    }
    else {
      Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName -SourcePath $outputHtmlPath
    }
    $publication.webApp = 'Published'
  }
  catch {
    $publication.webApp = 'Failed'
    throw
  }
}

# ──────────────────────────────────────────────
# Send email notification (only after all destinations succeed)
# ──────────────────────────────────────────────

if ($useMaester300 -and -not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  Write-Step "Sending email notification to $MailRecipient"
  try {
    Send-Maester300Mail -MaesterResults $maester300Result -Recipient $MailRecipient -ErrorAction Stop
    $publication.mail = 'Sent'
    Write-Step 'Email notification sent'
  }
  catch {
    $publication.mail = 'Failed'
    throw "Email notification failed: $($_.Exception.Message)"
  }
}
elseif (-not $useMaester300 -and -not [string]::IsNullOrWhiteSpace($MailRecipient)) {
  $publication.mail = 'UpstreamUnverified'
}

Write-Step "Function trigger completed successfully"
Write-ValidationReceipt -Status 'Succeeded' -AssessmentEvidence $assessmentEvidence -Publication $publication -MaesterVersion $maesterVersion

}
catch {
  $runError = $_
  if ($ValidationId) {
    try { Write-ValidationReceipt -Status 'Failed' -AssessmentEvidence $assessmentEvidence -Publication $publication -MaesterVersion $maesterVersion }
    catch { Write-Warning "Could not write failed validation receipt: $($_.Exception.Message)" }
  }
  Write-Step "FATAL ERROR: $($runError.Exception.Message)"
  Write-Step "Error details: $($runError.ScriptStackTrace)"
  throw $runError
}
