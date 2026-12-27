#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][guid]$TenantId,
  [Parameter(Mandatory)][guid]$PrincipalId,
  [Parameter(Mandatory)][string]$FunctionAppResourceId,
  [switch]$IncludeMailSend
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -ErrorAction Stop
$tenant = $TenantId.ToString('D')
if (-not (Test-MaesterGraphSession -TenantId $tenant)) {
  Assert-GraphAccess -TenantId $tenant -Scopes 'Application.Read.All','Directory.Read.All'
}
$graph = 'https://graph.microsoft.com'
$graphAppId = '00000003-0000-0000-c000-000000000000'
$principal = $PrincipalId.ToString('D')

function Read-ReviewGraph([uri]$Uri) {
  Invoke-GraphRestRequest -Method GET -Uri $Uri.AbsoluteUri -TenantId $tenant
}

$worker = Read-ReviewGraph ($graph + '/v1.0/servicePrincipals/' + $principal + '?$select=id,appId,servicePrincipalType')
$workerClientId = [guid]::Empty
if ($worker.id -isnot [string] -or $worker.id -ine $principal -or $worker.servicePrincipalType -cne 'ManagedIdentity' -or
    $worker.appId -isnot [string] -or -not [guid]::TryParse($worker.appId, [ref]$workerClientId) -or $workerClientId -eq [guid]::Empty) {
  throw 'Graph did not return the exact Function managed identity.'
}

$resource = Read-ReviewGraph ($graph + "/v1.0/servicePrincipals(appId='$graphAppId')" + '?$select=id,appId,appRoles')
$resourceId = [guid]::Empty
if ($resource.appId -isnot [string] -or $resource.appId -ine $graphAppId -or
    $resource.id -isnot [string] -or -not [guid]::TryParse($resource.id, [ref]$resourceId) -or
    $resourceId -eq [guid]::Empty -or $resource.appRoles -isnot [array]) {
  throw 'Graph did not return the exact Microsoft Graph application role catalog.'
}

# This is a floor for documented operations in the locked suite. Other
# selected tests and provider entitlement still require separate review.
$operationRoles = [ordered]@{
  'GET /v1.0/organization (report metadata)' = @('Organization.Read.All','Directory.Read.All')
  'GET /v1.0/subscribedSkus (license discovery)' = @('LicenseAssignment.Read.All','Organization.Read.All','Directory.Read.All')
  'GET /beta/policies/authorizationPolicy (MT.1068, MT.1069)' = 'Policy.Read.All'
  'GET /beta/directory/recommendations (MT.1024)' = 'DirectoryRecommendations.Read.All'
  'GET /beta/policies/deviceRegistrationPolicy (MT.1070, MT.1090, MT.1091)' = 'Policy.Read.DeviceConfiguration'
  'GET /beta/security/identities/healthIssues (MT.1059)' = 'SecurityIdentitiesHealth.Read.All'
}
if ($IncludeMailSend) { $operationRoles['Configured Graph mail delivery'] = 'Mail.Send' }

$path = "/v1.0/servicePrincipals/$principal/appRoleAssignments"
$uri = [uri]"$graph$path"
$visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$assigned = [Collections.Generic.HashSet[guid]]::new()
do {
  if ($visited.Count -ge 100 -or -not $visited.Add($uri.AbsoluteUri)) {
    throw 'Graph assignment listing was incomplete or repeated a continuation.'
  }
  $page = Read-ReviewGraph $uri
  if ($null -eq $page -or $page.value -isnot [array]) { throw 'Graph assignment response is missing its collection.' }
  foreach ($row in $page.value) {
    $roleId = [guid]::Empty
    $rowResource = [guid]::Empty
    if ($row.principalId -isnot [string] -or $row.principalId -ine $principal -or
        $row.resourceId -isnot [string] -or -not [guid]::TryParse($row.resourceId, [ref]$rowResource) -or
        $row.appRoleId -isnot [string] -or -not [guid]::TryParse($row.appRoleId, [ref]$roleId)) {
      throw 'Graph assignment response contains an invalid principal, resource or role.'
    }
    if ($rowResource -eq $resourceId) { $null = $assigned.Add($roleId) }
  }
  $next = $page.PSObject.Properties['@odata.nextLink']
  $uri = $null
  if ($null -ne $next -and ($next.Value -isnot [string] -or
      -not [uri]::TryCreate($next.Value, [UriKind]::Absolute, [ref]$uri) -or
      $uri.Scheme -cne 'https' -or $uri.Authority -ine 'graph.microsoft.com' -or
      $uri.UserInfo -or $uri.Fragment -or $uri.AbsolutePath -cne $path)) {
    throw 'Graph assignment continuation does not match the exact Function identity.'
  }
} while ($uri)

$roles = foreach ($entry in $operationRoles.GetEnumerator()) {
  $choices = foreach ($name in @($entry.Value)) {
    $matches = @($resource.appRoles | Where-Object {
      $_.value -ceq $name -and $_.isEnabled -is [bool] -and $_.isEnabled -and
      $_.allowedMemberTypes -is [array] -and 'Application' -cin $_.allowedMemberTypes
    })
    $roleId = [guid]::Empty
    if ($matches.Count -ne 1 -or $matches[0].id -isnot [string] -or
        -not [guid]::TryParse($matches[0].id, [ref]$roleId) -or $roleId -eq [guid]::Empty) {
      throw "Microsoft Graph does not define one enabled application role '$name'."
    }
    [pscustomobject]@{ ApplicationRole = $name; AppRoleId = $roleId; Granted = $assigned.Contains($roleId) }
  }
  # Prefer existing access, so a narrower alternative never requests an
  # unnecessary additional grant. Otherwise show the narrowest listed role.
  $selected = $choices | Where-Object Granted | Select-Object -First 1
  if ($null -eq $selected) { $selected = @($choices)[0] }
  [pscustomobject]@{
    Operation = $entry.Key
    ApplicationRole = $selected.ApplicationRole
    AppRoleId = $selected.AppRoleId
    Granted = $selected.Granted
    Alternatives = @($choices)
  }
}

$missing = @($roles | Where-Object { -not $_.Granted })
if (($missing | Where-Object Operation -EQ 'GET /v1.0/organization (report metadata)') -and
    ($license = $missing | Where-Object Operation -EQ 'GET /v1.0/subscribedSkus (license discovery)')) {
  # One Organization.Read.All approval covers both operations.
  $shared = $license.Alternatives | Where-Object ApplicationRole -CEQ 'Organization.Read.All'
  $license.ApplicationRole = $shared.ApplicationRole
  $license.AppRoleId = $shared.AppRoleId
}
$requested = @($missing | Select-Object ApplicationRole, AppRoleId -Unique | Sort-Object ApplicationRole)
$approval = [ordered]@{
  TenantId = $TenantId
  FunctionAppResourceId = $FunctionAppResourceId
  PrincipalId = $PrincipalId
  ClientId = $workerClientId
  MicrosoftGraphResourcePrincipalId = $resourceId
  RequestedRoles = $requested
}
$approvalBytes = [Text.Encoding]::UTF8.GetBytes(($approval | ConvertTo-Json -Compress -Depth 4))
[pscustomobject]@{
  ApprovalSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($approvalBytes)).ToLowerInvariant()
  RequestedRoles = $requested
  AssignedGraphAppRoleIds = @($assigned)
  TenantId = $TenantId
  FunctionAppResourceId = $FunctionAppResourceId
  PrincipalId = $PrincipalId
  ClientId = $workerClientId
  MicrosoftGraphResourcePrincipalId = $resourceId
  ReviewedOperations = @($roles)
}
