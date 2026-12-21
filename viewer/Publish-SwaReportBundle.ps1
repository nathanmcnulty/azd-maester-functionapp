#Requires -Version 7.6
[CmdletBinding(SupportsShouldProcess)]
param(
  [switch]$IncludeStaticWebApp,
  [Parameter(Mandatory)][string]$BundlePath,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$ManifestSha256,
  [Parameter(Mandatory)][string]$SiteResourceId,
  [Parameter(Mandatory)][guid]$TenantId,
  [string]$PreviousBundlePath,
  [string]$StateDirectory,
  [string]$AuthorityPath,
  [string]$AuthoritySha256,
  [string]$RetainedBundlePath,
  [string]$RetainedProjectionPath
)

$ErrorActionPreference = 'Stop'
if (-not $IncludeStaticWebApp) { throw 'SWA publication requires explicit -IncludeStaticWebApp.' }
foreach ($name in 'INCLUDE_WEB_APP', 'INCLUDE_CONTAINER_WEB_APP') {
  $value = [Environment]::GetEnvironmentVariable($name)
  if ($value -and $value -ine 'false') { throw 'SWA publication requires the other viewer destinations to be disabled.' }
}

if (-not $IsLinux) { throw 'Run the SWA publication command on the isolated Linux publisher.' }

function Read-VerifiedSwaBundle {
  param([string]$Path, [string]$Digest)
  $resolved = (Resolve-Path -LiteralPath $Path).ProviderPath
  & node (Join-Path $PSScriptRoot 'prepare-swa-report.cjs') verify $resolved $Digest | Out-Null
  if ($LASTEXITCODE -ne 0) { throw 'SWA deployment bundle failed verification.' }
  $manifestPath = Join-Path $resolved 'artifact.json'
  $bytes = [IO.File]::ReadAllBytes($manifestPath)
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $Digest) {
    throw 'SWA bundle changed after verification.'
  }
  [pscustomobject]@{ Path = $resolved; Manifest = (ConvertFrom-Json -InputObject ([Text.Encoding]::UTF8.GetString($bytes))) }
}

$bundle = Read-VerifiedSwaBundle -Path $BundlePath -Digest $ManifestSha256
$target = $bundle.Manifest.target
$sitePattern = '\A/subscriptions/(?<subscription>[0-9a-f-]{36})/resourceGroups/(?<group>[A-Za-z0-9._()-]{1,90})/providers/Microsoft\.Web/staticSites/(?<name>[a-zA-Z0-9-]{1,60})\z'
if ($SiteResourceId -cnotmatch $sitePattern -or $target.siteResourceId -cne $SiteResourceId -or
    $TenantId -eq [guid]::Empty -or $target.tenantId -cne $TenantId.ToString('D') -or $target.environment -cne 'production') {
  throw 'The approved production bundle did not match the selected SWA site and tenant.'
}
$subscription = $Matches['subscription']
$group = $Matches['group']
$name = $Matches['name']

if ($bundle.Manifest.previous.generation -gt 0) {
  if (-not $PreviousBundlePath) { throw 'The previous approved bundle is required for rollback.' }
  $previous = Read-VerifiedSwaBundle -Path $PreviousBundlePath -Digest $bundle.Manifest.previous.artifactSha256
  foreach ($property in 'siteResourceId', 'tenantId', 'environment', 'solutionEnvironmentId', 'applicationClientId', 'federatedIdentityClientId') {
    if ($previous.Manifest.target.$property -cne $target.$property) { throw 'The retained SWA rollback target did not match.' }
  }
  if ($previous.Manifest.projection.generation -ne $bundle.Manifest.previous.generation) { throw 'The retained SWA rollback generation did not match.' }
}

$retainedManifestSha256 = $null
if ($RetainedBundlePath -or $RetainedProjectionPath) {
  if (-not ($RetainedBundlePath -and $RetainedProjectionPath -and $bundle.Manifest.previous.generation -gt 0)) {
    throw 'SWA restoration requires the current bundle, its retained predecessor and the retained projection.'
  }
  $restoration = & node (Join-Path $PSScriptRoot 'prepare-swa-report.cjs') verify-restoration $bundle.Path $ManifestSha256 `
    $previous.Path $RetainedBundlePath $RetainedProjectionPath
  if ($LASTEXITCODE -ne 0) { throw 'The SWA restoration successor did not match its reviewed retained report.' }
  $retainedManifestSha256 = ($restoration | ConvertFrom-Json).retainedManifestSha256
}

function Assert-SwaSubscriptionScope {
  $url = "https://management.azure.com/subscriptions/${subscription}?api-version=2022-12-01"
  $json = & az rest --method get --url $url --subscription $subscription --output json --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw 'Could not read the selected SWA subscription.' }
  $scope = $json | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  if ($scope -isnot [System.Collections.IDictionary] -or
      $scope.id -isnot [string] -or $scope.id -ine "/subscriptions/$subscription" -or
      $scope.subscriptionId -isnot [string] -or $scope.subscriptionId -ine $subscription -or
      $scope.tenantId -isnot [string] -or $scope.tenantId -ine $TenantId.ToString('D') -or
      $scope.state -isnot [string] -or $scope.state -cne 'Enabled') {
    throw 'The selected SWA subscription did not match the exact enabled tenant and subscription.'
  }
}

$store = $null
try {
  if (-not $WhatIfPreference) {
    if (-not ($StateDirectory -and $AuthorityPath -and $AuthoritySha256)) {
      throw 'SWA publication requires the authoritative private -StateDirectory and reviewed authority evidence.'
    }
    Import-Module (Join-Path $PSScriptRoot 'SwaPublicationState.psm1') -Force -DisableNameChecking
    $journalTarget = [ordered]@{}
    foreach ($field in 'siteResourceId', 'tenantId', 'environment', 'solutionEnvironmentId', 'applicationClientId', 'federatedIdentityClientId') {
      $journalTarget[$field] = $target.$field
    }
    $store = Open-SwaPublicationStore -StateDirectory $StateDirectory -AuthorityPath $AuthorityPath -AuthoritySha256 $AuthoritySha256
    $state = Read-SwaPublicationState $store
    Assert-SwaNextSubmission $state $journalTarget $bundle.Manifest $ManifestSha256 $retainedManifestSha256
  }

  Assert-SwaSubscriptionScope
  $siteJson = & az staticwebapp show --name $name --resource-group $group --subscription $subscription --output json --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw 'Could not read the selected SWA site.' }
  $site = $siteJson | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  if ($site -isnot [System.Collections.IDictionary] -or $site.id -isnot [string] -or $site.id -ine $SiteResourceId -or
      $site.sku -isnot [System.Collections.IDictionary] -or $site.sku.name -isnot [string] -or $site.sku.name -cne 'Standard') {
    throw 'The selected site was not the approved Standard SWA.'
  }
  if ($site.identity -isnot [System.Collections.IDictionary] -or
      $site.identity.userAssignedIdentities -isnot [System.Collections.IDictionary]) {
    throw 'The selected SWA identity inventory was invalid.'
  }
  $identities = @($site.identity.userAssignedIdentities.Values | Where-Object {
    $_ -is [System.Collections.IDictionary] -and $_.clientId -is [string] -and $_.clientId -ceq $target.federatedIdentityClientId
  })
  if ($identities.Count -ne 1) { throw 'The selected SWA did not have the approved reader identity.' }

  $settingsJson = & az staticwebapp appsettings list --name $name --resource-group $group --subscription $subscription `
    --query 'properties.{clientId:AZURE_CLIENT_ID,ficClientId:OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID}' --output json --only-show-errors
  if ($LASTEXITCODE -ne 0) { throw 'Could not verify the selected SWA identity settings.' }
  $settings = $settingsJson | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  if ($settings -isnot [System.Collections.IDictionary] -or
      $settings.clientId -isnot [string] -or $settings.clientId -cne $target.applicationClientId -or
      $settings.ficClientId -isnot [string] -or $settings.ficClientId -cne $target.federatedIdentityClientId) {
    throw 'The selected SWA identity settings did not match the approved bundle.'
  }

  $swa = Get-Command swa -CommandType Application -ErrorAction Stop | Select-Object -First 1
  if (-not $PSCmdlet.ShouldProcess($SiteResourceId, 'Submit the approved production report and fixed authorization bundle')) { return }
  $null = Read-VerifiedSwaBundle -Path $bundle.Path -Digest $ManifestSha256
  Assert-SwaSubscriptionScope
  $submission = [IO.Directory]::CreateTempSubdirectory('maester-swa-submission-')
  try {
    $privateMode = [IO.UnixFileMode]'UserRead,UserWrite,UserExecute'
    if ([IO.File]::GetUnixFileMode($submission.FullName) -ne $privateMode) {
      throw 'The SWA submission directory is not private.'
    }
    $paths = 'app', 'api', 'artifact.json' | ForEach-Object { Join-Path $bundle.Path $_ }
    Copy-Item -LiteralPath $paths -Destination $submission.FullName -Recurse -ErrorAction Stop
    $null = Read-VerifiedSwaBundle -Path $submission.FullName -Digest $ManifestSha256

    # The submission root stays private locally. Managed Functions needs
    # portable archive entries when the provider extracts the fixed app and API.
    $fileMode = [IO.UnixFileMode]'UserRead,UserWrite,GroupRead,OtherRead'
    $directoryMode = $privateMode -bor [IO.UnixFileMode]'GroupRead,GroupExecute,OtherRead,OtherExecute'
    foreach ($entry in Get-ChildItem -LiteralPath $submission.FullName -Recurse -Force) {
      if ($entry.Name -ceq 'artifact.json') { continue }
      $mode = if ($entry.PSIsContainer) { $directoryMode } else { $fileMode }
      [IO.File]::SetUnixFileMode($entry.FullName, $mode)
    }

    $attemptId = [guid]::NewGuid().ToString('N')
    $state.attempt = [ordered]@{
      status = 'pending'
      id = $attemptId
      manifestSha256 = $ManifestSha256
      generation = $bundle.Manifest.projection.generation
      runId = $bundle.Manifest.projection.runId
      retainedManifestSha256 = $retainedManifestSha256
    }
    Write-SwaPublicationState $store $state

    $token = & az staticwebapp secrets list --name $name --resource-group $group --subscription $subscription `
      --query 'properties.apiKey' --output tsv --only-show-errors
    if ($LASTEXITCODE -ne 0 -or $token -isnot [string] -or $token -cnotmatch '\A[^\s]{16,2048}\z') {
      throw 'Could not retrieve the approved site deployment credential. Reconcile the pending attempt before another submission.'
    }

    $start = [Diagnostics.ProcessStartInfo]::new($swa.Source)
    $start.WorkingDirectory = $submission.FullName
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    foreach ($key in @($start.Environment.Keys)) {
      if ($key.StartsWith('SWA_CLI_', [StringComparison]::OrdinalIgnoreCase)) { [void]$start.Environment.Remove($key) }
    }
    $start.Environment['SWA_CLI_DEPLOYMENT_TOKEN'] = $token
    foreach ($argument in 'deploy', '--env', 'production', '--app-location', './app', '--output-location', '.',
        '--api-location', './api', '--api-language', 'node', '--api-version', '22', '--swa-config-location', './app', '--no-use-keychain') {
      $start.ArgumentList.Add($argument)
    }

    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
      if (-not $process.Start()) { throw 'SWA publication did not start.' }
      $stdout = $process.StandardOutput.BaseStream.CopyToAsync([IO.Stream]::Null)
      $stderr = $process.StandardError.BaseStream.CopyToAsync([IO.Stream]::Null)
      if (-not $process.WaitForExit(300000)) {
        if (-not $process.HasExited) { $process.Kill($true) }
        throw 'SWA publication timed out. Reconcile the production site before another submission.'
      }
      [void][Threading.Tasks.Task]::WhenAll($stdout, $stderr).GetAwaiter().GetResult()
      if ($process.ExitCode -ne 0) { throw 'SWA publication failed. Reconcile the production site before another submission.' }
    }
    finally {
      $token = $null
      [void]$start.Environment.Remove('SWA_CLI_DEPLOYMENT_TOKEN')
      $process.Dispose()
    }
  }
  finally { [IO.Directory]::Delete($submission.FullName, $true) }

  [pscustomobject]@{ State = 'Submitted'; SiteResourceId = $SiteResourceId; ManifestSha256 = $ManifestSha256; AttemptId = $attemptId }
}
finally {
  if ($null -ne $store) { $store.Lock.Dispose() }
}
