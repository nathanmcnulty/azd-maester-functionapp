#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ModulesPath,
  [Parameter(Mandatory)][string]$OutputRoot
)

$ErrorActionPreference = 'Stop'
$modules = (Resolve-Path -LiteralPath $ModulesPath).Path
$env:PSModulePath = $modules + [IO.Path]::PathSeparator + (Join-Path $PSHOME 'Modules')
Import-Module Pester -RequiredVersion 6.2.0
Import-Module Microsoft.Graph.Authentication -RequiredVersion 2.41.0
Import-Module Maester -RequiredVersion 2.2.0
Import-Module (Join-Path $PSScriptRoot '../src/Maester.AssessmentHealth.psm1') -Force
$lockedModule = Get-Module Maester
if ((Get-FileHash -LiteralPath (Join-Path $lockedModule.ModuleBase 'Maester.psm1')).Hash -cne
    '53E80F21006FCEFFFA79F4D2F84D470BBADA9207114AAAB5EA85EDC8CC8BDA1E') {
  throw 'Entitlement controls require the original Maester 2.2.0 module.'
}
$root = Join-Path $OutputRoot 'entitlement-fixture'
$entra = Join-Path $root 'tests/Maester/Entra'
$null = New-Item -ItemType Directory -Path $entra
foreach ($name in 'ValidResourceRoles', 'DeletedGroups', 'InactivePolicies', 'OrphanedResources') {
  Copy-Item -LiteralPath (Join-Path $lockedModule.ModuleBase "maester-tests/Maester/Entra/Test-MtEntitlementManagement$name.Tests.ps1") -Destination $entra
}
function Write-Step { param($Message) }
$runner = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../src/MaesterTimerTrigger/Invoke-MaesterRun.ps1') -Raw
$start = $runner.IndexOf('Write-Step "Running Invoke-Maester')
$end = $runner.IndexOf("Write-Step 'Invoke-Maester execution completed'", $start)
if ($start -lt 0 -or $end -lt $start) { throw 'Could not find the locked Function invocation block.' }
$invocationBlock = [scriptblock]::Create($runner.Substring($start, $end - $start))

function global:Get-MgContext {
  @{ Environment = 'Global'; AuthType = 'ManagedIdentity'; TenantId = '11111111-1111-4111-8111-111111111111' }
}
function global:Get-MgEnvironment { param($Name) @{ GraphEndpoint = 'https://graph.microsoft.com' } }
function global:Invoke-MgGraphRequest {
  [CmdletBinding()]
  param([string]$Method, [uri]$Uri, $Headers, $OutputType, $Body)
  if ($Uri.Authority -cne 'graph.microsoft.com' -or $Method -cne 'GET') { throw 'Unexpected fixture transport.' }

  $path = $Uri.AbsolutePath
  $case = $global:EntitlementReadCase
  $global:EntitlementReadRequests.Add(($path + $Uri.Query))
  $status = switch ($case) {
    'service-forbidden' { if ($path -ceq '/beta/servicePrincipals/fixture-sp') { 403 } }
    'group-unauthorized' { if ($path -ceq '/beta/groups/fixture-group') { 401 } }
    'objects-not-found' { if ($path -cin '/beta/servicePrincipals/fixture-sp', '/beta/groups/fixture-group') { 404 } }
    'policies-second-page' { if ($path.EndsWith('/accessPackageAssignmentPolicies') -and $Uri.Query -ceq '?page=2') { 403 } }
    'resources-second-page' { if ($path.EndsWith('/accessPackageResourceRoleScopes') -and $Uri.Query -ceq '?page=2') { 404 } }
  }
  if ($status) {
    $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
    throw [Microsoft.Graph.PowerShell.Authentication.Helpers.HttpResponseException]::new('Synthetic Graph status', $response)
  }

  $base = '/beta/identityGovernance/entitlementManagement'
  switch -CaseSensitive ($path) {
    '/v1.0/organization' { return [pscustomobject]@{ value = @(@{ displayName = 'Synthetic organization' }) } }
    '/v1.0/organization/11111111-1111-4111-8111-111111111111/branding/localizations/default/bannerLogo' { return }
    '/v1.0/subscribedSkus' {
      if ($case -ceq 'no-license') { return [pscustomobject]@{ value = @() } }
      return [pscustomobject]@{ value = @(@{ capabilityStatus = 'Enabled'; servicePlans = @(@{ servicePlanId = 'eec0eb4f-6444-4f95-aba0-50c24d67f998' }) }) }
    }
    "$base/accessPackageCatalogs" { return [pscustomobject]@{ value = @(@{ id = 'fixture-catalog'; displayName = 'Synthetic catalog' }) } }
    "$base/accessPackages" { return [pscustomobject]@{ value = @(@{ id = 'fixture-package'; displayName = 'Synthetic package'; catalogId = 'fixture-catalog' }) } }
    "$base/accessPackageCatalogs/fixture-catalog/accessPackageResources" {
      return [pscustomobject]@{ value = @(@{ id = 'fixture-resource'; originId = 'fixture-sp'; displayName = 'Synthetic resource'; resourceType = 'Application' }) }
    }
    "$base/accessPackages/fixture-package/assignmentPolicies" {
      return [pscustomobject]@{ value = @(@{ requestApprovalSettings = @{
        approvalStages = @(@{ primaryApprovers = @(@{ '@odata.type' = '#microsoft.graph.groupMembers'; groupId = 'fixture-group' }) })
      } }) }
    }
    "$base/accessPackageAssignmentPolicies" {
      $page = @{ value = @(@{ id = 'fixture-policy'; displayName = 'Synthetic policy'; requestorSettings = @{ acceptRequests = $false } }) }
      if ($case -ceq 'policies-second-page') { $page['@odata.nextLink'] = "https://graph.microsoft.com${path}?page=2" }
      return [pscustomobject]$page
    }
    "$base/accessPackages/fixture-package/accessPackageResourceRoleScopes" {
      $page = @{ value = @(@{ accessPackageResourceScope = @{ originId = 'other-sp' } }) }
      if ($case -ceq 'resources-second-page') { $page['@odata.nextLink'] = "https://graph.microsoft.com${path}?page=2" }
      return [pscustomobject]$page
    }
    '/beta/servicePrincipals/fixture-sp' { return [pscustomobject]@{ id = 'fixture-sp'; appRoles = @() } }
    '/beta/groups/fixture-group' { return [pscustomobject]@{ id = 'fixture-group' } }
    default { throw 'Unexpected synthetic Graph route.' }
  }
}

foreach ($case in 'ordinary', 'no-license', 'objects-not-found', 'service-forbidden', 'group-unauthorized', 'policies-second-page', 'resources-second-page') {
  $global:EntitlementReadCase = $case
  $global:EntitlementReadRequests = [Collections.Generic.List[string]]::new()
  $out = Join-Path $root $case
  $null = New-Item -ItemType Directory -Path $out
  $configuration = New-PesterConfiguration
  $configuration.TestResult.Enabled = $true
  $configuration.TestResult.OutputFormat = 'JUnitXml'
  $configuration.TestResult.OutputPath = Join-Path $out 'pester-junit.xml'
  $testsPath = Join-Path $root 'tests'
  $maesterInvokeParameters = @{
    Path = $testsPath
    OutputFolder = $out
    OutputFolderFileName = 'assessment'
    SkipGraphConnect = $true
    SkipVersionCheck = $true
    DisableTelemetry = $true
    NonInteractive = $true
    PassThru = $true
    PesterConfiguration = $configuration
  }
  $driftRequest = $null
  $customPackage = $null
  $invocationOutput = @()
  $disposition = 'accepted'
  try { . $invocationBlock }
  catch { $disposition = $_.Exception.Message }
  $results = @($invocationOutput | Where-Object { $_.PSObject.Properties['Tests'] })
  if ($results.Count -ne 1 -or $results[0].Tests.Count -ne 4) { throw "$case did not exercise all four locked tests." }
  $xml = ([xml](Get-Content -LiteralPath $configuration.TestResult.OutputPath.Value -Raw)).testsuites
  $rows = @($results[0].Tests | ForEach-Object { "$($_.Id)=$($_.Result)" } | Sort-Object)
  [pscustomobject]@{
    Case = $case; Decision = $disposition; XmlErrors = $xml.errors; Rows = $rows
    Continuation = [bool]($global:EntitlementReadRequests -match '\?page=2$')
  } | ConvertTo-Json -Compress
  $expected = if ($case -cin 'ordinary', 'no-license', 'objects-not-found') { 'accepted' } else { 'Invoke-Maester failed: assessment.entitlementReadIncomplete' }
  if ($disposition -cne $expected -or $xml.errors -ne '0') { throw "$case returned an unexpected result." }
  if ($case -ceq 'objects-not-found' -and ('MT.1106=Failed' -cnotin $rows -or 'MT.1107=Failed' -cnotin $rows)) {
    throw 'The two verified not-found cases must remain ordinary findings.'
  }
  if ($case.EndsWith('-second-page') -and -not ($global:EntitlementReadRequests -match '\?page=2$')) {
    throw "$case did not reach the continuation."
  }
  if ($case -ceq 'no-license' -and ($global:EntitlementReadRequests -match '/entitlementManagement/')) {
    throw 'The no-license case made an entitlement read.'
  }
}
