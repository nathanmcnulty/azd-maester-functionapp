#Requires -Version 7.6
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-PreDownCleanup.psm1') -Force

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
