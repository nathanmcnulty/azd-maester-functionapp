#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$environmentName = $env:AZURE_ENV_NAME
if ($environmentName -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z') {
  throw 'An explicit selected azd environment is required for Function predown.'
}

$projectRoot = Split-Path $PSScriptRoot -Parent
Push-Location -LiteralPath $projectRoot
try {
  $azdRoot = Join-Path $projectRoot '.azure'
  $environmentPath = Join-Path $azdRoot $environmentName
  foreach ($path in $azdRoot, $environmentPath) {
    try { $directory = Get-Item -LiteralPath $path -Force -ErrorAction Stop }
    catch [System.Management.Automation.ItemNotFoundException] { continue }
    if ($directory -isnot [IO.DirectoryInfo] -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
      throw 'Cannot verify the local azd ownership directory for legacy Function predown.'
    }
  }
  $ownershipArtifact = if ([IO.Directory]::Exists($environmentPath)) {
    Get-ChildItem -LiteralPath $environmentPath -Force -ErrorAction Stop | Where-Object {
      $_.Name -imatch '\Amaester-(?:infrastructure|setup)-ownership\.json(?:\.|\z)'
    } | Select-Object -First 1
  }

  $ownershipOutputs = 'MAESTER_INFRASTRUCTURE_OWNERSHIP_ID', 'MAESTER_OWNED_RESOURCE_IDS', 'MAESTER_OWNED_LOCK_IDS'
  $managedRefusal = 'Managed Maester ownership evidence is present. Legacy Function predown is blocked. Preserve the ownership records and use the reviewed ownership workflow for this environment.'
  if ($ownershipArtifact -or ($ownershipOutputs | Where-Object {
        $null -ne [Environment]::GetEnvironmentVariable($_)
      } | Select-Object -First 1)) {
    throw $managedRefusal
  }

  # Check the same effective selection the pinned legacy helper will read.
  . (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
  try { $values = Assert-MaesterAzdEnvironmentContext -EnvironmentName $environmentName }
  catch { throw 'Could not verify the selected azd environment before legacy Function predown.' }
  if ($values['AZURE_ENV_NAME'] -cne $environmentName) {
    throw 'Could not verify the selected azd environment before legacy Function predown.'
  }

  if ($ownershipOutputs | Where-Object { $values.Contains($_) } | Select-Object -First 1) {
    throw $managedRefusal
  }

  $cleanupModule = Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-PreDownCleanup.psm1') -Force -PassThru
  & $cleanupModule {
    param([hashtable]$environmentValues)

    # Scope the reader to this invocation so the pinned helper uses exactly
    # the values checked above. Its other commands and the vendor files are unchanged.
    function Get-AzdEnvironmentValues { $environmentValues }

    # Hooks 1.0.0 reports tracked role deletion failures as warnings and then
    # continues other cleanup. Leave those attempts intact and fail at the caller
    # boundary once the hook returns.
    Invoke-MaesterStandardPreDownCleanup -ManagedIdentityPrincipalEnvName 'FUNCTION_APP_MI_PRINCIPAL_ID' -WarningVariable cleanupWarnings

    $failedRoleDeletion = $cleanupWarnings | Where-Object {
      $_.Message -cmatch "^Failed to remove (Azure RBAC role assignment|Teams Reader role assignment|Exchange appRoleAssignment) id '"
    } | Select-Object -First 1
    if ($failedRoleDeletion) {
      throw 'Predown role assignment deletion was unconfirmed. Verify the listed assignment IDs in Azure or Entra and resolve any remaining assignments before continuing teardown. Follow docs/predown-recovery.md for the selected azd environment.'
    }
  } $values
}
finally { Pop-Location }
