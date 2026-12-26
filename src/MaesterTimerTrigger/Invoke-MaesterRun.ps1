#Requires -Version 7.6
# Shared Maester assessment for the scheduled and validation triggers.
# Timer-triggered Azure Function that runs Maester assessments.
# Reads configuration from Function App application settings (environment variables).

param($Timer, $TriggerMetadata, [string]$ValidationId, [switch]$ApprovedDrift)

$ErrorActionPreference = 'Continue'
$ConfirmPreference = 'None'

# The offline Function package builder binds an approved digest here.
$approvedCustomManifestSha256 = $null
$customAssessment = $null
$tempRoot = $null
$workerAzProfile = $null
$workerIdentityVerified = $false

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

function Get-PlainToken {
  param(
    [Parameter(Mandatory)][string]$ResourceUrl,
    $Profile = $workerAzProfile
  )

  if (-not $Profile) { throw 'identity.armProfileUnavailable' }
  $tokenResponse = Get-AzAccessToken -ResourceUrl $ResourceUrl -DefaultProfile $Profile -AsSecureString -ErrorAction Stop
  $ssPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($tokenResponse.Token)
  try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ssPtr) }
  finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ssPtr) }
}

function Get-MaesterWorkerIdentity {
  $binding = $env:MAESTER_WORKER_IDENTITY -split ':'
  if ($binding.Count -ne 4 -or $binding[0] -notmatch '^[a-zA-Z0-9-]+$' -or $binding[0] -ine $env:WEBSITE_SITE_NAME) {
    throw 'identity.invalidDeploymentBinding'
  }
  $identity = @{ subscriptionId = $binding[1]; tenantId = $binding[2]; principalId = $binding[3] }
  foreach ($field in 'subscriptionId', 'tenantId', 'principalId') {
    $id = [guid]::Empty
    if ($identity[$field] -isnot [string] -or -not [guid]::TryParseExact($identity[$field], 'D', [ref]$id) -or $id -eq [guid]::Empty) {
      throw 'identity.invalidDeploymentBinding'
    }
    $identity[$field] = $id.ToString('D')
  }
  return $identity
}

function Get-MaesterArmClientId {
  param($Profile, [Collections.IDictionary]$Identity)

  $context = $Profile.Context
  if (-not $context -or $context -is [array] -or
      $context.Account.Type -cne 'ManagedService' -or $context.Tenant.Id -isnot [string] -or
      $context.Tenant.Id -ine $Identity['tenantId'] -or ($context.Subscription -and
        ($context.Subscription.Id -isnot [string] -or $context.Subscription.Id -ine $Identity['subscriptionId']))) {
    throw 'identity.armContextMismatch'
  }

  # Check claims from the SDK-acquired ARM token, which is kept in memory.
  try {
    $segments = (Get-PlainToken -ResourceUrl 'https://management.azure.com/' -Profile $Profile).Split('.')
    if ($segments.Count -ne 3 -or $segments[1] -cnotmatch '^[A-Za-z0-9_-]+$') { throw 'invalidToken' }
    $payload = $segments[1].Replace('-', '+').Replace('_', '/')
    $payload += '=' * ((4 - $payload.Length % 4) % 4)
    $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) |
      ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  }
  catch { throw 'identity.armTokenUnavailable' }

  $client = [guid]::Empty
  if ($claims -isnot [Collections.IDictionary] -or $claims['aud'] -isnot [string] -or
      $claims['aud'].TrimEnd('/') -cne 'https://management.azure.com' -or $claims.Contains('scp') -or
      $claims['tid'] -isnot [string] -or $claims['tid'] -ine $Identity['tenantId'] -or
      $claims['oid'] -isnot [string] -or $claims['oid'] -ine $Identity['principalId'] -or
      $claims['appid'] -isnot [string] -or -not [guid]::TryParseExact($claims['appid'], 'D', [ref]$client) -or $client -eq [guid]::Empty) {
    throw 'identity.armTokenMismatch'
  }
  return $client.ToString('D')
}

function Set-BlobContent {
  param(
    [Parameter(Mandatory = $true)][string]$AccountName,
    [Parameter(Mandatory = $true)][string]$Container,
    [Parameter(Mandatory = $true)][string]$BlobName,
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$SourcePath,
    [Parameter(Mandatory, ParameterSetName = 'Bytes')][byte[]]$SourceBytes,
    [Parameter(Mandatory = $true)][string]$StorageToken,
    [Parameter(Mandatory = $true)][string]$ContentType,
    [string]$AccessTier = 'Cool',
    [string]$ContentEncoding,
    [switch]$CreateOnly
  )

  $uri = "https://$AccountName.blob.core.windows.net/$Container/$BlobName"
  $headers = @{
    'Authorization'    = "Bearer $StorageToken"
    'x-ms-version'     = '2021-12-02'
    'x-ms-date'        = [datetime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
    'x-ms-blob-type'   = 'BlockBlob'
    'x-ms-access-tier' = $AccessTier
  }

  if (-not [string]::IsNullOrWhiteSpace($ContentEncoding)) {
    $headers['x-ms-blob-content-encoding'] = $ContentEncoding
  }
  if ($CreateOnly) {
    $headers['If-None-Match'] = '*'
  }

  $content = if ($PSCmdlet.ParameterSetName -eq 'Bytes') { @{ Body = $SourceBytes } } else { @{ InFile = $SourcePath } }
  Invoke-RestMethod -Method Put -Uri $uri -Headers $headers @content -ContentType $ContentType -ErrorAction Stop | Out-Null
}

function Reserve-ApprovedDriftRun {
  $claimPath = [IO.Path]::GetTempFileName()
  try {
    @{ validationId = $ValidationId; invocationId = $validationInvocationId } |
      ConvertTo-Json -Compress | Set-Content -LiteralPath $claimPath -Encoding utf8 -ErrorAction Stop
    $token = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
    Set-BlobContent -AccountName $StorageAccountName -Container 'validation' -BlobName "approved-drift-$ValidationId.claim.json" `
      -SourcePath $claimPath -StorageToken $token -ContentType 'application/json' -AccessTier 'Hot' -CreateOnly
  }
  finally { Remove-Item -LiteralPath $claimPath -Force -ErrorAction SilentlyContinue }
}

function Write-ValidationRecord {
  param([Parameter(Mandatory)][ValidateSet('Claimed', 'Succeeded', 'Failed')][string]$Status)
  if (-not $ValidationId) { return }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName)) {
    throw 'Validation record cannot be written without STORAGE_ACCOUNT_NAME.'
  }
  $blobName = "$ValidationId.json"
  $timestampField = 'completedAt'
  if ($Status -eq 'Claimed') {
    $blobName = "claims/$ValidationId.json"
    $timestampField = 'claimedAt'
  }
  $recordPath = [IO.Path]::GetTempFileName()
  try {
    $receipt = [ordered]@{
      schemaVersion = 1
      validationId = $ValidationId
      invocationId = $validationInvocationId
      status = $Status
      $timestampField = (Get-Date).ToUniversalTime().ToString('o')
    }
    if ($driftRequest) { $receipt.assessmentMode = 'ApprovedDrift' }
    if ($Status -ceq 'Succeeded' -and $isMaester300Candidate) {
      $receipt.assessmentMode = 'Maester300Candidate'
      $receipt.report = [ordered]@{
        sha256 = $candidateReport.ReportSha256
        storageAccountName = $StorageAccountName
        archiveBlob = $datedArchiveBlob
        webAppName = if (-not [string]::IsNullOrWhiteSpace($WebAppName)) { $WebAppName }
        core = $candidateReport.Coverage.Core
        workloads = $candidateReport.Coverage.Workloads
      }
    }
    $receipt | ConvertTo-Json -Compress | Set-Content -LiteralPath $recordPath -Encoding utf8 -ErrorAction Stop
    $token = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
    Set-BlobContent -AccountName $StorageAccountName -Container 'validation' -BlobName $blobName `
      -SourcePath $recordPath -StorageToken $token -ContentType 'application/json' -AccessTier 'Hot' -CreateOnly:($isCustomValidation -or [bool]$driftRequest)
  }
  finally { Remove-Item -LiteralPath $recordPath -Force -ErrorAction SilentlyContinue }
}

function Compress-GzipFile {
  param(
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$InputPath,
    [Parameter(Mandatory, ParameterSetName = 'Bytes')][byte[]]$InputBytes,
    [Parameter(Mandatory = $true)][string]$OutputPath
  )

  $inputStream = if ($PSCmdlet.ParameterSetName -eq 'Bytes') {
    [IO.MemoryStream]::new($InputBytes, $false)
  } else { [IO.File]::OpenRead($InputPath) }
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
  param(
    [Parameter(Mandatory = $true)][string]$AppName,
    [Parameter(Mandatory = $true)][string]$AppResourceGroupName,
    [Parameter(Mandatory, ParameterSetName = 'File')][string]$SourcePath,
    [Parameter(Mandatory, ParameterSetName = 'Bytes')][byte[]]$SourceBytes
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
  param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][string]$Version, [switch]$PassThru)
  $moduleRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'Modules'
  $manifest = Join-Path (Join-Path (Join-Path $moduleRoot $Name) $Version) "$Name.psd1"
  if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
    throw "Required locked module '$Name/$Version' is missing from the function package."
  }
  $loaded = Import-Module -Name $manifest -Force -PassThru -ErrorAction Stop |
    Where-Object { $_.Name -eq $Name -and $_.Version -eq [version]$Version } |
    Select-Object -First 1
  if (-not $loaded) { throw "Required locked module '$Name/$Version' did not import at its locked version." }
  if ($PassThru) { $loaded }
}

# ──────────────────────────────────────────────
# Read configuration from app settings
# ──────────────────────────────────────────────

Write-Step "Starting Maester function trigger"

$validationInvocationId = $null
if ($ApprovedDrift -and -not $ValidationId) { throw 'drift.explicitValidationRequired' }
if ($ValidationId) {
  $requestGuid = [guid]::Empty
  $invocationGuid = [guid]::Empty
  # The PowerShell worker adds these fields from its invocation request and
  # loaded function, including for an admin-triggered execution.
  if (-not [guid]::TryParse($ValidationId, [ref]$requestGuid) -or $requestGuid -eq [guid]::Empty -or
      $TriggerMetadata -isnot [Collections.IDictionary] -or
      $TriggerMetadata.FunctionName -isnot [string] -or $TriggerMetadata.FunctionName -cne 'MaesterValidationTrigger' -or
      $TriggerMetadata.InvocationId -isnot [string] -or
      -not [guid]::TryParse($TriggerMetadata.InvocationId, [ref]$invocationGuid) -or $invocationGuid -eq [guid]::Empty) {
    throw 'Validation invocation metadata is missing or invalid.'
  }
  $ValidationId = $requestGuid.ToString('D')
  $validationInvocationId = $invocationGuid.ToString('D')
}

if ($Timer.IsPastDue) {
  Write-Step 'Timer trigger is past due. Running immediately.'
}

$driftRequest = $null
$approvedDriftRun = $null
$ownsApprovedDriftRun = $false
$functionPackageRoot = Split-Path $PSScriptRoot -Parent
$candidateAdapter = Join-Path $PSScriptRoot 'Maester300Assessment.ps1'
$isMaester300Candidate = Test-Path -LiteralPath $candidateAdapter -PathType Leaf
$hasApprovedDriftPackage = Test-Path -LiteralPath (Join-Path $functionPackageRoot 'ApprovedDrift')
if ($isMaester300Candidate -and ($ApprovedDrift -or $hasApprovedDriftPackage)) {
  throw 'drift.requiresMaester220'
}
if (($ApprovedDrift -or $hasApprovedDriftPackage) -and $approvedCustomManifestSha256) {
  throw 'validation.incompatiblePackageModes'
}
if ($isMaester300Candidate -and $approvedCustomManifestSha256) {
  throw 'custom.qualificationBuildNotSupported'
}

$isCustomValidation = [bool]($approvedCustomManifestSha256 -and $ValidationId)
$ownsValidationClaim = $false
$successReceiptAttempted = $false
$privateTestsPath = $null
$assessmentLock = [string]::Intern('azd-maester-functionapp.worker-assessment')
# Azure and Graph SDK context and the locked drift selector are shared by worker
# runspaces. Keep them bound through assessment, publication, and optional mail.
[Threading.Monitor]::Enter($assessmentLock)
try {
if ($ApprovedDrift) {
  Import-Module (Join-Path $functionPackageRoot 'MaesterDrift/Maester.FunctionDrift.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $functionPackageRoot 'MaesterDrift/Maester.DriftInputs.psm1') -Force -ErrorAction Stop
  Import-Module (Join-Path $functionPackageRoot 'MaesterDrift/Maester.DriftRun.psm1') -Force -ErrorAction Stop
  $driftRequest = Get-FunctionDriftRequest -PackageRoot $functionPackageRoot -ValidationId $ValidationId `
    -FunctionAppName $env:WEBSITE_SITE_NAME -EnvironmentName $env:MAESTER_ENVIRONMENT_NAME
  if (-not $driftRequest) { throw 'drift.approvedPackageMissing' }
}
elseif ($ValidationId -and $hasApprovedDriftPackage) {
  throw 'drift.explicitValidationRequired'
}

Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'Maester.AssessmentHealth.psm1') -ErrorAction Stop

$StorageAccountName = $env:STORAGE_ACCOUNT_NAME
$includeExchange = ConvertTo-BoolOrDefault -Value $env:INCLUDE_EXCHANGE -Default $false
$includeTeams = ConvertTo-BoolOrDefault -Value $env:INCLUDE_TEAMS -Default $false
$includeAzure = ConvertTo-BoolOrDefault -Value $env:INCLUDE_AZURE -Default $false
$MailRecipient = $env:MAIL_RECIPIENT
$WebAppName = $env:WEB_APP_NAME
$WebAppResourceGroupName = $env:WEB_APP_RESOURCE_GROUP_NAME
$ExportContainer = 'archive'
$DashboardContainer = 'latest'

if ($isMaester300Candidate) {
  if ($MailRecipient) { throw 'Mail must be disabled for the Maester 3.0 qualification build.' }
  if ([string]::IsNullOrWhiteSpace($StorageAccountName)) { throw 'assessment.candidateStorageMissing' }
  if ([string]::IsNullOrWhiteSpace($WebAppName) -xor [string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
    throw 'assessment.candidateWebAppIncomplete'
  }
}

$customPackage = $null
if ($approvedCustomManifestSha256) {
  if ($env:MAESTER_FOLDER_DRIFT) { throw 'custom.ambientDriftNotAllowed' }
  if ($MailRecipient) { throw 'Custom assessment requires mail to be disabled before result verification.' }
  $appRoot = Split-Path $PSScriptRoot -Parent
  Import-Module (Join-Path $appRoot 'Maester.CustomTests.psm1') -Force -ErrorAction Stop
  $customPackage = Read-MaesterCustomPackage (Join-Path $appRoot '_maester-custom') $approvedCustomManifestSha256
  if ($customPackage.Manifest.PermissionGaps.Count) { throw 'custom.unresolvedPermissions' }
}

Write-Step "Config: Exchange=$includeExchange, Teams=$includeTeams, Azure=$includeAzure, Storage=$StorageAccountName"

# ──────────────────────────────────────────────
# Authenticate and connect
# ──────────────────────────────────────────────

Write-Step 'Importing core modules'
Import-LockedModule -Name 'Az.Accounts' -Version '5.5.3'
Import-LockedModule -Name 'Microsoft.Graph.Authentication' -Version '2.41.0'
Import-LockedModule -Name 'Pester' -Version '6.2.0'
if ($isMaester300Candidate) {
  Import-LockedModule -Name 'Maester' -Version '3.0.0'
}
else {
  $maesterModule = Import-LockedModule -Name 'Maester' -Version '2.2.0' -PassThru
}
Import-LockedModule -Name 'DnsClient-PS' -Version '1.2.1'
if ($includeExchange) {
  Import-LockedModule -Name 'PackageManagement' -Version '1.4.8.1'
  Import-LockedModule -Name 'PowerShellGet' -Version '2.2.5'
  Import-LockedModule -Name 'ExchangeOnlineManagement' -Version '3.10.1'
}
if ($includeTeams) { Import-LockedModule -Name 'MicrosoftTeams' -Version '8.0.0' }
Write-Step 'Core modules imported'

# Ensure context autosave is disabled (profile.ps1 should do this, but guard against
# edge cases where the profile check did not fire).
Disable-AzContextAutosave -Scope Process -ErrorAction SilentlyContinue | Out-Null

# A tenant-only ARM context is valid for a worker with only data-plane access.
# Fresh managed-identity sign-in avoids accepting an ambient Azure context.
$workerIdentity = Get-MaesterWorkerIdentity
$candidateAzProfile = Connect-AzAccount -Identity -Tenant $workerIdentity['tenantId'] -Scope Process -SkipContextPopulation -ErrorAction Stop
$armClientId = Get-MaesterArmClientId -Profile $candidateAzProfile -Identity $workerIdentity
$workerAzProfile = $candidateAzProfile

Connect-MgGraph -Identity -Environment Global -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null
$graphContext = Get-MgContext -ErrorAction Stop
# Graph Authentication populates TenantId and ClientId from the token used at sign-in.
if (-not $graphContext -or $graphContext -is [array] -or
    $graphContext.TokenCredentialType -cne 'ManagedIdentity' -or $graphContext.AuthType -cne 'ManagedIdentity' -or
    $graphContext.ContextScope -cne 'Process' -or $graphContext.Environment -cne 'Global' -or
    $graphContext.TenantId -isnot [string] -or $graphContext.TenantId -ine $workerIdentity['tenantId'] -or
    $graphContext.ClientId -isnot [string] -or $graphContext.ClientId -ine $armClientId) {
  throw 'identity.graphContextMismatch'
}
$workerIdentityVerified = $true
Write-Step 'ARM and Microsoft Graph identities match the deployed Function identity'

if ($driftRequest) {
  Assert-MaesterDriftTenantContext -ExpectedTenantId $driftRequest.TenantId `
    -ArmTenantId $workerAzProfile.Context.Tenant.Id -GraphTenantId $graphContext.TenantId
  if (-not $StorageAccountName) { throw 'drift.archiveStorageMissing' }
  try { Reserve-ApprovedDriftRun }
  catch { throw 'drift.runClaimUnavailable' }
  $ownsApprovedDriftRun = $true
}

$tenantId = $workerIdentity['tenantId']

if ($customPackage) {
  # ARM verification already rejected a conflicting nonempty context subscription.
  # A worker with only Blob data access can still use its staged deployment target.
  Assert-MaesterCustomTarget $customPackage $tenantId $workerAzProfile.Context.Tenant.Id $workerIdentity['subscriptionId']
  if ($isCustomValidation) {
    # Only a confirmed conditional create admits this invocation. Keep the claim
    # even when the assessment, archive, or terminal receipt cannot complete.
    Write-ValidationRecord -Status 'Claimed'
    $ownsValidationClaim = $true
  }
}

$moera = $null
if ($includeExchange) {
  Write-Step 'IncludeExchange enabled. Attempting Exchange Online connection using managed identity.'
  try {

    # Resolve tenant initial domain (MOERA) for Organization parameter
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

    # Retry Exchange connection with backoff to handle permission replication delays.
    # After initial provisioning, Exchange.ManageAsApp and View-Only Configuration
    # role assignments can take 10-30+ minutes to propagate.
    $exoConnected = $false
    $exoMaxAttempts = 3
    $exoRetryDelay = 10
    for ($exoAttempt = 1; $exoAttempt -le $exoMaxAttempts; $exoAttempt++) {
      try {
        Write-Step "Exchange connection attempt $exoAttempt/$exoMaxAttempts"
        try {
          Connect-ExchangeOnline -ManagedIdentity -ShowBanner:$false | Out-Null
        }
        catch {
          if ($moera) {
            Write-Step "Retrying Exchange connection with Organization parameter"
            Connect-ExchangeOnline -ManagedIdentity -Organization $moera -ShowBanner:$false | Out-Null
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
        if ($exoAttempt -lt $exoMaxAttempts) {
          Write-Warning ("Exchange Online connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $exoAttempt, $exoMaxAttempts, $_.Exception.Message, $exoRetryDelay)
          Start-Sleep -Seconds $exoRetryDelay
          $exoRetryDelay = [Math]::Min($exoRetryDelay * 2, 30)
        }
        else {
          Write-Warning ("Exchange Online connection failed after {0} attempts. Exchange-related tests will be skipped. Last error: {1}" -f $exoMaxAttempts, $_.Exception.Message)
        }
      }
    }

    if ($isMaester300Candidate -and -not $exoConnected) { throw 'assessment.candidateExchangeUnavailable' }

    # Connect to Security & Compliance PowerShell (IPPS) using managed identity
    if ($exoConnected) {
      try {
        Write-Step 'Connecting to Security & Compliance (IPPS)'
        $ippsConnectionUri = 'https://ps.compliance.protection.outlook.com/powershell-liveid/'
        $ippsConnectArgs = @{
          ManagedIdentity = $true
          ConnectionUri   = $ippsConnectionUri
          ShowBanner      = $false
        }
        if ($moera) {
          $ippsConnectArgs['Organization'] = $moera
        }
        Connect-ExchangeOnline @ippsConnectArgs | Out-Null
        Write-Step 'Security & Compliance (IPPS) connection established.'
      }
      catch {
        if ($isMaester300Candidate) { throw 'assessment.candidateComplianceUnavailable' }
        Write-Warning ("Security & Compliance (IPPS) connection failed. Compliance-related tests may be skipped. Error: {0}" -f $_.Exception.Message)
      }
    }
  }
  catch {
    if ($isMaester300Candidate) { throw }
    Write-Warning ("Exchange Online setup failed. Exchange-related tests will be skipped. Error: {0}" -f $_.Exception.Message)
  }
}

if ($includeTeams) {
  Write-Step 'IncludeTeams enabled. Attempting Microsoft Teams connection using managed identity.'

  # Retry Teams connection with backoff to handle Entra directory role replication delays.
  $teamsConnected = $false
  $teamsMaxAttempts = 3
  $teamsRetryDelay = 10
  for ($teamsAttempt = 1; $teamsAttempt -le $teamsMaxAttempts; $teamsAttempt++) {
    try {
      Write-Step "Teams connection attempt $teamsAttempt/$teamsMaxAttempts"
      try {
        Connect-MicrosoftTeams -Identity | Out-Null
      }
      catch {
        if ($tenantId) {
          Write-Step "Retrying Teams connection with TenantId parameter"
          Connect-MicrosoftTeams -Identity -TenantId $tenantId | Out-Null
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
      if ($teamsAttempt -lt $teamsMaxAttempts) {
        Write-Warning ("Microsoft Teams connection attempt {0}/{1} failed: {2}. Retrying in {3}s (permissions may still be replicating)..." -f $teamsAttempt, $teamsMaxAttempts, $_.Exception.Message, $teamsRetryDelay)
        Start-Sleep -Seconds $teamsRetryDelay
        $teamsRetryDelay = [Math]::Min($teamsRetryDelay * 2, 30)
      }
      else {
        Write-Warning ("Microsoft Teams connection failed after {0} attempts. Teams-related tests will be skipped. Last error: {1}" -f $teamsMaxAttempts, $_.Exception.Message)
      }
    }
  }
  if ($isMaester300Candidate -and -not $teamsConnected) { throw 'assessment.candidateTeamsUnavailable' }
}

if ($includeAzure) {
  Write-Step 'IncludeAzure enabled. Azure connection is already established via Connect-AzAccount -Identity.'
}

# ──────────────────────────────────────────────
# Run Maester tests
# ──────────────────────────────────────────────

if ($isMaester300Candidate) {
  $tempRoot = [IO.Directory]::CreateTempSubdirectory('maester-').FullName
  Write-Step "Temp output folder: $tempRoot"
  . $candidateAdapter
  $enabledWorkloads = @(
    if ($includeExchange) { 'ExchangeOnline'; 'SecurityCompliance' }
    if ($includeTeams) { 'Teams' }
    if ($includeAzure) { 'Azure' }
  )
  $candidateReport = Invoke-Maester300Assessment -OutputDirectory $tempRoot -EnabledWorkloads $enabledWorkloads -ExpectedTenantId $workerIdentity['tenantId']
}
else {
if (-not $maesterModule) {
  throw 'Maester module version 2.2.0 was not found after import.'
}
Write-Step "Maester module version: $($maesterModule.Version) at $($maesterModule.ModuleBase)"

$moduleRoot = $maesterModule.ModuleBase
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

  if ($driftRequest) {
    $approvedDriftRun = New-MaesterDriftRunRoot
    Import-Module (Join-Path $functionPackageRoot 'Maester.CustomTests.psm1') -Force -ErrorAction Stop
    $privateTestsPath = Join-Path $approvedDriftRun.Root 'tests'
    try { Copy-MaesterFunctionBuiltInTests $testsPath $privateTestsPath -UseLockedTestCompatibility }
    catch { throw 'drift.builtInCompatibility' }
    $testsPath = $privateTestsPath
    $driftParameters = $driftRequest.Parameters
    $approvedDriftReceipt = Initialize-MaesterDriftInput @driftParameters `
      -InputRoot $driftRequest.InputRoot -StagingParent $approvedDriftRun.StagingParent
    $tempRoot = $approvedDriftRun.OutputParent
  }
  else {
    $tempRoot = [IO.Directory]::CreateTempSubdirectory('maester-').FullName
  }
  Write-Step "Temp output folder: $tempRoot"

if (-not $customPackage -and -not $driftRequest) {
  # Keep the locked module and its tests read-only for concurrent invocations.
  . (Join-Path $PSScriptRoot 'Repair-Maester22MdiDiscovery.ps1')
  . (Join-Path $PSScriptRoot 'Repair-Maester22RecommendationDiscovery.ps1')
  . (Join-Path $PSScriptRoot 'Repair-Maester22WhatIfDiscovery.ps1')
  $privateTestsPath = Join-Path $tempRoot 'maester-tests'
  Copy-Item -LiteralPath $testsPath -Destination $privateTestsPath -Recurse -ErrorAction Stop
  Repair-Maester22MdiDiscovery -TestsPath $privateTestsPath
  Repair-Maester22RecommendationDiscovery -TestsPath $privateTestsPath
  Repair-Maester22WhatIfDiscovery -TestsPath $privateTestsPath
  $testsPath = $privateTestsPath
}

Write-Step "Using Maester test path: $testsPath"

$testFileCount = (Get-ChildItem -Path $testsPath -Recurse -Filter '*.Tests.ps1' -ErrorAction SilentlyContinue).Count
Write-Step "Found $testFileCount test file(s)"

$junitPath = Join-Path $tempRoot 'pester-junit.xml'
$pesterConfig = [PesterConfiguration]@{
  Run = @{
    # Only the approved drift runner can admit the locked drift suite.
    ExcludePath = @((Join-Path $testsPath 'Maester/Drift/MT1060Drift.tests.ps1'))
  }
  TestResult = @{ Enabled = $true; OutputFormat = 'JUnitXml'; OutputPath = $junitPath; OutputEncoding = 'UTF8' }
  TestRegistry = @{
    Enabled = $false
  }
}

$maesterInvokeParameters = @{
  Path                = $testsPath
  OutputFolder        = $tempRoot
  NonInteractive      = $true
  PassThru            = $true
  OutputFolderFileName = 'assessment'
  DisableTelemetry    = $true
  SkipVersionCheck    = $true
  PesterConfiguration = $pesterConfig
}

  if ($driftRequest) {
    # The worker established and checked the exact tenant before staging.
    $maesterInvokeParameters['SkipGraphConnect'] = $true
    $maesterInvokeParameters['DisableTelemetry'] = $true
    $maesterInvokeParameters['SkipVersionCheck'] = $true
  }
  Write-Step "Running Invoke-Maester from test path '$testsPath'"
  $previousDriftRootCaptured = $false
  $previousErrorActionPreference = $ErrorActionPreference
  try {
    $previousDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    $previousDriftRootCaptured = $true
    if ($driftRequest) {
      if ($approvedDriftReceipt.ExpiresAt -lt [datetimeoffset]::UtcNow) { throw 'drift.inputFreshness' }
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $approvedDriftReceipt.StageRoot, 'Process')
      $ErrorActionPreference = 'Stop'
      $driftResult = Invoke-MaesterApprovedDrift -Receipt $approvedDriftReceipt -RunRoot $approvedDriftRun.Root `
        -OutputParent $approvedDriftRun.OutputParent -TestsPath $testsPath `
        -SuitePath (Join-Path $testsPath 'Maester/Drift/MT1060Drift.tests.ps1') -MaesterInvokeParameters $maesterInvokeParameters
      Write-Step 'Approved drift comparison accounted for and input staging removed.'
    }
    else {
      [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', [Management.Automation.Language.NullString]::Value, 'Process')
      if ($customPackage) {
        $customAssessment = Invoke-MaesterFunctionCustomAssessment $customPackage $testsPath $maesterInvokeParameters `
          -UseLockedTestCompatibility
        Write-Step ('Custom test execution evidence: ' + ($customAssessment.Evidence | ConvertTo-Json -Depth 6 -Compress))
      }
      else {
        $assessmentInvocationErrors = @()
        $invocationOutput = @(Invoke-Maester @maesterInvokeParameters -ErrorVariable assessmentInvocationErrors 2>&1)
        Assert-Maester22EntitlementReads -TestsPath $testsPath -InvocationErrors $assessmentInvocationErrors
      }
    }
  }
  catch {
    if ($driftRequest) {
      if ($_.Exception.Message -ceq 'drift.inputFreshness') { throw }
      throw 'drift.runFailed'
    }
    throw "Invoke-Maester failed: $($_.Exception.Message)"
  }
  finally {
    try {
      if ($previousDriftRootCaptured) {
        $restoreDriftRoot = if ($null -eq $previousDriftRoot) { [Management.Automation.Language.NullString]::Value } else { $previousDriftRoot }
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $restoreDriftRoot, 'Process')
      }
    }
    finally {
      $ErrorActionPreference = $previousErrorActionPreference
    }
  }
if (@($invocationOutput | Where-Object { $_ -is [Management.Automation.ErrorRecord] }).Count -gt 0) {
  throw 'assessment.invocationErrors'
}
Write-Step 'Invoke-Maester execution completed'

if ($driftRequest) {
  $outputHtmlPath = $driftResult.OutputHtmlPath
  $null = Get-MaesterAssessmentEvidence -Output @($driftResult.Result) -JunitPath $driftResult.JunitPath `
    -TestsPath $testsPath -ReportPath $outputHtmlPath
}
elseif ($customAssessment) {
  $outputHtmlPath = $customAssessment.ReportPath
}
else {
  $outputHtmlPath = Join-Path $tempRoot 'assessment.html'
  $assessment = Get-MaesterAssessmentEvidence -Output $invocationOutput -JunitPath $junitPath -TestsPath $testsPath -ReportPath $outputHtmlPath
  Write-Step ("Assessment counts: {0}" -f ($assessment.Counts | ConvertTo-Json -Compress))
  if (-not [string]::IsNullOrWhiteSpace($MailRecipient)) {
    # Invoke-Maester sends before returning. Preserve its sender and recipient
    # after the Function has verified the assessment and its request evidence.
    $maesterResult = $invocationOutput | Where-Object { $null -ne $_ -and $_.PSObject.Properties['Tests'] }
    $null = Send-MtMail -MaesterResults $maesterResult -Recipient $MailRecipient -UserId $MailRecipient -ErrorAction Stop
  }
}

}

Write-Step 'Maester run completed. Report generated successfully.'

# ──────────────────────────────────────────────
# Upload results to storage
# ──────────────────────────────────────────────

if ($isCustomValidation) {
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
  $validationReportBlob = "validation/$ValidationId.html.gz"
  $compressedArchivePath = Join-Path $tempRoot 'validation-report.html.gz'
  Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
  Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $validationReportBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip' -CreateOnly
  Write-Step "Uploaded custom validation report: $ExportContainer/$validationReportBlob"
  # A failed response may mean the success receipt was committed. Attempt
  # publication once and leave its outcome to the validation reader.
  $successReceiptAttempted = $true
  Write-ValidationRecord -Status 'Succeeded'
  Write-Step 'Function trigger completed successfully'
  return
}

$reportSource = if ($isMaester300Candidate) { @{ SourceBytes = $candidateReport.ReportBytes } } else { @{ SourcePath = $outputHtmlPath } }
if (-not [string]::IsNullOrWhiteSpace($StorageAccountName)) {
  Write-Step 'Acquiring storage token'
  $storageToken = Get-PlainToken -ResourceUrl 'https://storage.azure.com/'
  $timestamp = Get-Date -Format 'yyyy-MM-dd-HHmmss'

  $datedArchiveBlob = if ($driftRequest) { "maester-approved-drift-$ValidationId.html.gz" }
                      elseif ($isMaester300Candidate) {
                        $archiveId = if ($ValidationId) { ([guid]$ValidationId).ToString('N') } else { [guid]::NewGuid().ToString('N') }
                        "maester-report-$timestamp-$archiveId.html.gz"
                      }
                      else { "maester-report-$timestamp.html.gz" }
  $compressedArchivePath = Join-Path -Path $tempRoot -ChildPath $datedArchiveBlob
  try {
    Write-Step "Uploading archive blob: $datedArchiveBlob"
    if ($isMaester300Candidate) {
      Compress-GzipFile -InputBytes $candidateReport.ReportBytes -OutputPath $compressedArchivePath
    } else {
      Compress-GzipFile -InputPath $outputHtmlPath -OutputPath $compressedArchivePath
    }
    Set-BlobContent -AccountName $StorageAccountName -Container $ExportContainer -BlobName $datedArchiveBlob -SourcePath $compressedArchivePath -StorageToken $storageToken -ContentType 'application/gzip' -AccessTier 'Cool' -ContentEncoding 'gzip' -CreateOnly:($isMaester300Candidate -or [bool]$driftRequest)
    Write-Step "Uploaded archived report (gzip): $datedArchiveBlob"
  }
  catch {
    if ($driftRequest) { throw 'drift.archivePublicationFailed' }
    throw "Archive upload failed: $($_.Exception.Message)"
  }

  if (-not $driftRequest) {
    try {
      Write-Step 'Uploading latest.html'
      Set-BlobContent -AccountName $StorageAccountName -Container $DashboardContainer -BlobName 'latest.html' @reportSource -StorageToken $storageToken -ContentType 'text/html' -AccessTier 'Cool'
      Write-Step 'Uploaded latest report pointer: latest.html'
    }
    catch {
      throw "Latest report upload failed: $($_.Exception.Message)"
    }
  }
}
elseif ($driftRequest) {
  throw 'drift.archiveStorageMissing'
}

# ──────────────────────────────────────────────
# Publish to web app (optional)
# ──────────────────────────────────────────────

if (-not $driftRequest -and -not [string]::IsNullOrWhiteSpace($WebAppName) -and -not [string]::IsNullOrWhiteSpace($WebAppResourceGroupName)) {
  Write-Step "Publishing report to Web App '$WebAppName'"
  Publish-WebAppContent -AppName $WebAppName -AppResourceGroupName $WebAppResourceGroupName @reportSource
}
elseif (-not $driftRequest -and -not [string]::IsNullOrWhiteSpace($WebAppName)) {
  Write-Warning "WEB_APP_NAME is set to '$WebAppName' but WEB_APP_RESOURCE_GROUP_NAME is missing. Skipping Web App content publish."
}

if ($approvedDriftRun) {
  Remove-DriftOwnedDirectory -Path $approvedDriftRun.Root -Parent $approvedDriftRun.Parent `
    -LeafPattern ('^' + [regex]::Escape($approvedDriftRun.Leaf) + '\z')
  $approvedDriftRun = $null
}
Write-Step "Function trigger completed successfully"
$successReceiptAttempted = $true
Write-ValidationRecord -Status 'Succeeded'

}
catch {
  $runError = $_
  $canWriteFailure = if ($ApprovedDrift) { $ownsApprovedDriftRun } elseif ($isCustomValidation) {
    $ownsValidationClaim
  } else { -not $hasApprovedDriftPackage }
  if ($ValidationId -and $workerIdentityVerified -and $canWriteFailure -and -not $successReceiptAttempted) {
    try { Write-ValidationRecord -Status 'Failed' }
    catch { Write-Warning "Could not write failed validation receipt: $($_.Exception.Message)" }
  }
  Write-Step "FATAL ERROR: $($runError.Exception.Message)"
  Write-Step "Error details: $($runError.ScriptStackTrace)"
  throw $runError
}
finally {
  try {
    if ($approvedDriftRun) {
      Remove-DriftOwnedDirectory -Path $approvedDriftRun.Root -Parent $approvedDriftRun.Parent `
        -LeafPattern ('^' + [regex]::Escape($approvedDriftRun.Leaf) + '\z')
    }
    if ($approvedCustomManifestSha256 -and $tempRoot) {
      Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    elseif ($privateTestsPath) {
      Remove-Item -LiteralPath $privateTestsPath -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
  finally {
    [Threading.Monitor]::Exit($assessmentLock)
  }
}
