#Requires -Version 7.6
[CmdletBinding(SupportsShouldProcess)]
param(
  [switch]$IncludeStaticWebApp,
  [Parameter(Mandatory)][string]$BundlePath,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$ManifestSha256,
  [Parameter(Mandatory)][string]$SiteResourceId,
  [Parameter(Mandatory)][guid]$TenantId,
  [string]$PreviousBundlePath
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

$projectRoot = Split-Path $PSScriptRoot -Parent
Import-Module (Join-Path $projectRoot 'scripts/vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
$null = Get-AzCliSubscriptionContext -SubscriptionId $subscription -TenantId $TenantId.ToString('D')
$siteJson = & az staticwebapp show --name $name --resource-group $group --subscription $subscription --output json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Could not read the selected SWA site.' }
$site = $siteJson | ConvertFrom-Json -AsHashtable
if ($site.id -ine $SiteResourceId -or $site.sku.name -cne 'Standard') { throw 'The selected site was not the approved Standard SWA.' }
$identities = @($site.identity.userAssignedIdentities.Values | Where-Object clientId -CEQ $target.federatedIdentityClientId)
if ($identities.Count -ne 1) { throw 'The selected SWA did not have the approved reader identity.' }

$settingsJson = & az staticwebapp appsettings list --name $name --resource-group $group --subscription $subscription `
  --query 'properties.{clientId:AZURE_CLIENT_ID,ficClientId:OVERRIDE_USE_MI_FIC_ASSERTION_CLIENTID}' --output json --only-show-errors
if ($LASTEXITCODE -ne 0) { throw 'Could not verify the selected SWA identity settings.' }
$settings = $settingsJson | ConvertFrom-Json -AsHashtable
if ($settings.clientId -cne $target.applicationClientId -or $settings.ficClientId -cne $target.federatedIdentityClientId) {
  throw 'The selected SWA identity settings did not match the approved bundle.'
}

$swa = Get-Command swa -CommandType Application -ErrorAction Stop | Select-Object -First 1
if (-not $PSCmdlet.ShouldProcess($SiteResourceId, 'Submit the approved production report and fixed authorization bundle')) { return }
$null = Read-VerifiedSwaBundle -Path $bundle.Path -Digest $ManifestSha256
$null = Get-AzCliSubscriptionContext -SubscriptionId $subscription -TenantId $TenantId.ToString('D')
$token = & az staticwebapp secrets list --name $name --resource-group $group --subscription $subscription `
  --query 'properties.apiKey' --output tsv --only-show-errors
if ($LASTEXITCODE -ne 0 -or $token -isnot [string] -or $token -cnotmatch '\A[^\s]{16,2048}\z') {
  throw 'Could not retrieve the approved site deployment credential.'
}

$start = [Diagnostics.ProcessStartInfo]::new($swa.Source)
$start.WorkingDirectory = $bundle.Path
$start.UseShellExecute = $false
$start.RedirectStandardOutput = $true
$start.RedirectStandardError = $true
foreach ($key in @($start.Environment.Keys)) {
  if ($key.StartsWith('SWA_CLI_', [StringComparison]::OrdinalIgnoreCase)) { [void]$start.Environment.Remove($key) }
}
$start.Environment['SWA_CLI_DEPLOYMENT_TOKEN'] = $token
foreach ($argument in 'deploy', '--env', 'production', '--app-location', './app', '--output-location', '.',
    '--api-location', './api', '--swa-config-location', './app', '--no-use-keychain', '--yes') {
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
  [Threading.Tasks.Task]::WhenAll($stdout, $stderr).GetAwaiter().GetResult()
  if ($process.ExitCode -ne 0) { throw 'SWA publication failed. Reconcile the production site before another submission.' }
}
finally {
  $token = $null
  [void]$start.Environment.Remove('SWA_CLI_DEPLOYMENT_TOKEN')
  $process.Dispose()
}

[pscustomobject]@{ State = 'Submitted'; SiteResourceId = $SiteResourceId; ManifestSha256 = $ManifestSha256 }
