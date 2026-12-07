[CmdletBinding()]
param(
  [Parameter(Mandatory = $false)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
  [string]$EnvironmentName,

  [Parameter(Mandatory = $false)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $false)]
  [string]$TenantId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupObjectId,

  [Parameter(Mandatory = $false)]
  [string]$SecurityGroupDisplayName,

  [Parameter(Mandatory = $false)]
  [ValidateSet('Minimal', 'Extended')]
  [string]$PermissionProfile = 'Extended',

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeAzure,

  [Parameter(Mandatory = $false)]
  [string[]]$AzureScopes,

  [Parameter(Mandatory = $false)]
  [ValidateSet('FC1', 'B1', 'Y1')]
  [string]$Plan,

  [Parameter(Mandatory = $false)]
  [switch]$ApproveGraphGrantChanges,

  [Parameter(Mandatory = $false)]
  [switch]$ApproveMailSendGrant,

  [Parameter(Mandatory = $false)]
  [switch]$SkipGraphGrantChanges,

  [Parameter(Mandatory = $false)]
  [switch]$PackageOnly,

  [Parameter(Mandatory = $false)]
  [string]$MailSender,

  [Parameter(Mandatory = $false)]
  [string]$RetainPackagePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
Set-Location $projectRoot

Import-Module (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Maester-SetupHelpers.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FunctionConsentGate.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'FunctionValidation.Core.psm1') -Force


# ──────────────────────────────────────────────
# Resolve parameters from environment
# ──────────────────────────────────────────────

if (-not $SubscriptionId) {
  $SubscriptionId = $env:AZURE_SUBSCRIPTION_ID
}
if (-not $SubscriptionId) {
  throw 'SubscriptionId is required. Pass -SubscriptionId or set AZURE_SUBSCRIPTION_ID.'
}

if (-not $TenantId -and $env:AZURE_TENANT_ID) {
  $TenantId = $env:AZURE_TENANT_ID
}

$azAccount = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
if (-not $TenantId) { $TenantId = $azAccount.tenantId }
$armToken = az account get-access-token --subscription $SubscriptionId --resource https://management.azure.com/ --query accessToken -o tsv
$armHeaders = @{ Authorization = "Bearer $armToken" }
if (-not $EnvironmentName) {
  $EnvironmentName = if ($env:AZURE_ENV_NAME) { $env:AZURE_ENV_NAME } else { 'dev' }
}
if (-not $PSBoundParameters.ContainsKey('PermissionProfile') -and $env:PERMISSION_PROFILE) {
  $envPermissionProfile = $env:PERMISSION_PROFILE.Trim()
  if ($envPermissionProfile -notin @('Minimal', 'Extended')) {
    throw "PERMISSION_PROFILE must be 'Minimal' or 'Extended'. Current value: '$envPermissionProfile'."
  }
  $PermissionProfile = $envPermissionProfile
}
if (-not $SecurityGroupObjectId) {
  if ($env:SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:SECURITY_GROUP_OBJECT_ID
  }
  elseif ($env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    $SecurityGroupObjectId = $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID
  }
}
if (-not $SecurityGroupDisplayName -and $env:SECURITY_GROUP_DISPLAY_NAME) {
  $SecurityGroupDisplayName = $env:SECURITY_GROUP_DISPLAY_NAME
}

if (-not $PSBoundParameters.ContainsKey('Plan') -or [string]::IsNullOrWhiteSpace($Plan)) {
  $Plan = if ($env:FUNCTION_APP_PLAN) { $env:FUNCTION_APP_PLAN.Trim() } else { 'FC1' }
}

if (-not $PSBoundParameters.ContainsKey('IncludeExchange')) {
  $IncludeExchange = ConvertTo-BoolOrDefault -Value $env:INCLUDE_EXCHANGE -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeTeams')) {
  $IncludeTeams = ConvertTo-BoolOrDefault -Value $env:INCLUDE_TEAMS -Default $false
}
if (-not $PSBoundParameters.ContainsKey('IncludeAzure')) {
  $IncludeAzure = ConvertTo-BoolOrDefault -Value $env:INCLUDE_AZURE -Default $false
}
if (-not $PSBoundParameters.ContainsKey('ApproveGraphGrantChanges')) {
  $ApproveGraphGrantChanges = ConvertTo-BoolOrDefault -Value $env:APPROVE_GRAPH_GRANT_CHANGES -Default $false
}
if (-not $PSBoundParameters.ContainsKey('ApproveMailSendGrant')) {
  $ApproveMailSendGrant = ConvertTo-BoolOrDefault -Value $env:APPROVE_MAIL_SEND_GRANT -Default $false
}
if (-not $PSBoundParameters.ContainsKey('SkipGraphGrantChanges')) {
  $SkipGraphGrantChanges = ConvertTo-BoolOrDefault -Value $env:SKIP_GRAPH_GRANT_CHANGES -Default $false
}
if (-not $PSBoundParameters.ContainsKey('PackageOnly')) {
  $PackageOnly = ConvertTo-BoolOrDefault -Value $env:PACKAGE_ONLY -Default $false
}
$isPackageOnly = [bool]($PackageOnly -or $SkipGraphGrantChanges)
if (-not $MailSender -and $env:MAIL_SENDER) {
  $MailSender = $env:MAIL_SENDER
}
if (-not $RetainPackagePath) {
  $RetainPackagePath = Join-Path $projectRoot (Join-Path 'outputs' "$EnvironmentName-function-package.zip")
}

if (-not $PSBoundParameters.ContainsKey('AzureScopes')) {
  if ($env:AZURE_RBAC_SCOPES) {
    $rawScopes = $env:AZURE_RBAC_SCOPES.Trim()
    if ($rawScopes.StartsWith('[')) {
      try {
        $parsed = $rawScopes | ConvertFrom-Json
        if ($parsed -is [string]) {
          $AzureScopes = @($parsed)
        }
        elseif ($parsed) {
          $AzureScopes = @($parsed)
        }
      }
      catch {
        Write-Warning "AZURE_RBAC_SCOPES looked like JSON but could not be parsed. Falling back to ';' splitting. Value: $rawScopes"
        $AzureScopes = @($rawScopes -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
      }
    }
    else {
      $AzureScopes = @($rawScopes -split ';' | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
  }
}

if ($IncludeAzure -and (-not $AzureScopes -or $AzureScopes.Count -eq 0)) {
  $AzureScopes = @("/subscriptions/$SubscriptionId")
}

$securityGroupSource = 'parameter'
if (-not $PSBoundParameters.ContainsKey('SecurityGroupObjectId') -and -not $PSBoundParameters.ContainsKey('SecurityGroupDisplayName')) {
  if ($env:SECURITY_GROUP_OBJECT_ID -or $env:EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
    $securityGroupSource = 'environment'
  }
}

$resolvedResourceGroupName = if ($ResourceGroupName) { $ResourceGroupName } elseif ($env:AZURE_RESOURCE_GROUP) { $env:AZURE_RESOURCE_GROUP } else { "rg-$EnvironmentName" }

. (Join-Path $PSScriptRoot 'Resolve-DeploymentTargets.ps1')
$deploymentValues = Get-MaesterDeploymentValues -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName
$targets = Resolve-MaesterDeploymentTargets -EnvironmentValues $deploymentValues -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName -EnvironmentName $EnvironmentName -SolutionName 'function-app' -GetResource {
  param($path)
  Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
}
$storageAccount = $targets.StorageAccount
$webApp = $targets.WebApp
$functionApp = Resolve-MaesterMainDeploymentTarget -EnvironmentValues $deploymentValues `
  -NameOutput 'functionAppName' -PrincipalOutput 'functionAppPrincipalId' `
  -ProviderType 'Microsoft.Web/sites' -ApiVersion '2023-12-01' `
  -SubscriptionId $SubscriptionId -ResourceGroupName $resolvedResourceGroupName `
  -EnvironmentName $EnvironmentName -SolutionName 'function-app' -Kind FunctionApp -GetResource {
    param($path)
    Invoke-RestMethod -Method GET -Uri "https://management.azure.com$path" -Headers $armHeaders
  }
$functionAppName = [string]$functionApp.name
$principalId = [string]$functionApp.identity.principalId
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'STORAGE_ACCOUNT_NAME' -Value $storageAccount.name
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'FUNCTION_APP_NAME' -Value $functionAppName
Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'FUNCTION_APP_MI_PRINCIPAL_ID' -Value $principalId

# ──────────────────────────────────────────────
# Hosted mail-setting check + Graph consent gate (pre-write)
# ──────────────────────────────────────────────

$hostedAppSettingsPath = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Web/sites/$functionAppName/config/appsettings/list?api-version=2023-12-01"
$hostedAppSettingsResp = Invoke-RestMethod -Method POST -Uri "https://management.azure.com$hostedAppSettingsPath" -Headers $armHeaders -Body '{}' -ContentType 'application/json' -ErrorAction Stop
$hostedProps = if ($null -ne $hostedAppSettingsResp -and $hostedAppSettingsResp.PSObject.Properties['properties']) { $hostedAppSettingsResp.properties } else { $null }
$hostedMailRecipient = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['MAIL_RECIPIENT'] -and $hostedProps.MAIL_RECIPIENT) { ([string]$hostedProps.MAIL_RECIPIENT).Trim() } else { '' }
$hostedMailSender = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['MAIL_SENDER'] -and $hostedProps.MAIL_SENDER) { ([string]$hostedProps.MAIL_SENDER).Trim() } else { '' }
$hostedIncludeExchange = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['INCLUDE_EXCHANGE']) { ConvertTo-BoolOrDefault -Value ([string]$hostedProps.INCLUDE_EXCHANGE) -Default $false } else { $false }
$hostedIncludeTeams = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['INCLUDE_TEAMS']) { ConvertTo-BoolOrDefault -Value ([string]$hostedProps.INCLUDE_TEAMS) -Default $false } else { $false }
$hostedIncludeAzure = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['INCLUDE_AZURE']) { ConvertTo-BoolOrDefault -Value ([string]$hostedProps.INCLUDE_AZURE) -Default $false } else { $false }
$hostedSecurityGroupId = if ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['SECURITY_GROUP_OBJECT_ID'] -and $hostedProps.SECURITY_GROUP_OBJECT_ID) {
  ([string]$hostedProps.SECURITY_GROUP_OBJECT_ID).Trim()
}
elseif ($null -ne $hostedProps -and $hostedProps.PSObject.Properties['EASY_AUTH_SECURITY_GROUP_OBJECT_ID'] -and $hostedProps.EASY_AUTH_SECURITY_GROUP_OBJECT_ID) {
  ([string]$hostedProps.EASY_AUTH_SECURITY_GROUP_OBJECT_ID).Trim()
}
else { '' }

# In package-only mode, verify/adopt actual hosted workload flags before building the ZIP so a fresh
# operator shell cannot drop ExchangeOnlineManagement or MicrosoftTeams when the host enables them.
if ($isPackageOnly) {
  if ($PSBoundParameters.ContainsKey('IncludeExchange') -and -not $IncludeExchange -and $hostedIncludeExchange) {
    throw 'packageOnly.hostedWorkloadMismatch: Hosted Function App has INCLUDE_EXCHANGE=true, but -IncludeExchange:$false was passed. Refusing to deploy a package without ExchangeOnlineManagement.'
  }
  if ($PSBoundParameters.ContainsKey('IncludeTeams') -and -not $IncludeTeams -and $hostedIncludeTeams) {
    throw 'packageOnly.hostedWorkloadMismatch: Hosted Function App has INCLUDE_TEAMS=true, but -IncludeTeams:$false was passed. Refusing to deploy a package without MicrosoftTeams.'
  }
  if ($hostedIncludeExchange -and -not $IncludeExchange) {
    Write-Host 'Package-only mode: detected INCLUDE_EXCHANGE=true on hosted Function App; enabling Exchange module packaging.'
    $IncludeExchange = $true
  }
  if ($hostedIncludeTeams -and -not $IncludeTeams) {
    Write-Host 'Package-only mode: detected INCLUDE_TEAMS=true on hosted Function App; enabling Teams module packaging.'
    $IncludeTeams = $true
  }
  if ($hostedIncludeAzure -and -not $IncludeAzure) {
    $IncludeAzure = $true
  }
}

$mailSenderForGraph = if ($MailSender) { $MailSender.Trim() } else { '' }
$mailRecipientForGraph = if ($env:MAIL_RECIPIENT) { $env:MAIL_RECIPIENT.Trim() } else { '' }
if (-not [string]::IsNullOrWhiteSpace($mailSenderForGraph) -or
    -not [string]::IsNullOrWhiteSpace($mailRecipientForGraph) -or
    -not [string]::IsNullOrWhiteSpace($hostedMailSender) -or
    -not [string]::IsNullOrWhiteSpace($hostedMailRecipient)) {
  throw ('mail.v3.unsupportedBeforeScopeVerification: Mail-enabled Maester 3.0.0 promotion is blocked because effective ' +
    'Exchange mailbox scoping and hosted MAIL_SENDER wiring are not verified on this candidate. ' +
    'Clear MAIL_RECIPIENT and MAIL_SENDER in both operator environment and hosted Function App settings to continue without mail, ' +
    'or remain on the retained Maester 2.2.0 baseline for mail-enabled deployments.')
}
$includeMailSend = $false

$graphSpLookup = Invoke-GraphRestRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id,appId,appRoles" -TenantId $TenantId
$graphSpMatches = @($graphSpLookup.value)
if ($graphSpMatches.Count -ne 1) {
  throw 'Expected exactly one Microsoft Graph service principal while evaluating Graph permission consent plan.'
}
$preGrantAssignments = @(Get-MaesterGraphAppRoleAssignments -PrincipalObjectId $principalId -TenantId $TenantId)
$grantPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId $principalId -GraphServicePrincipal $graphSpMatches[0] `
  -CurrentAssignments $preGrantAssignments -PermissionProfile $PermissionProfile -IncludeMailSend $includeMailSend

Write-Host ("Pre-grant Graph appRoleAssignment IDs for '$functionAppName': " + $(if ($grantPlan.CurrentAssignmentIds.Count) { $grantPlan.CurrentAssignmentIds -join ', ' } else { 'none' }))
# The #43 tenant-owned setup client and Exchange mailbox scope verifier are not present on this branch.
# Any grant-changing or Mail.Send path fails closed before any RBAC, Graph, Easy Auth, or code deployment writes.
$hasTenantSetupClient = $false
$consentDecision = Assert-MaesterConsentGate -GrantPlan $grantPlan `
  -ApproveGraphGrantChanges ([bool]$ApproveGraphGrantChanges) `
  -ApproveMailSendGrant ([bool]$ApproveMailSendGrant) `
  -SkipGraphGrantChanges $isPackageOnly `
  -HasTenantSetupClient $hasTenantSetupClient `
  -HasVerifiedMailboxScope $false `
  -MailSender $mailSenderForGraph `
  -MailRecipient $mailRecipientForGraph
Write-Host "Graph consent gate: $($consentDecision.Action) — $($consentDecision.Reason)"

$approvedAddedRoles = @()
if ($grantPlan.RequiresGrantChanges) {
  $approvedAddedRoles = @($grantPlan.MissingRoles)
  & (Join-Path $PSScriptRoot 'vendor\Azd.MaesterHooks\Grant-MaesterGraphPermissions.ps1') `
    -TenantId $TenantId `
    -PrincipalObjectId $principalId `
    -PermissionProfile $PermissionProfile `
    -IncludeMailSend $includeMailSend
}

# In ordinary (non-package-only) mode, optional workload grant paths (Exchange.ManageAsApp, Teams Reader,
# Azure RBAC Reader) also require the #43 tenant-owned setup client; fail closed before any writes.
if (-not $isPackageOnly -and -not $hasTenantSetupClient -and ($IncludeExchange -or $IncludeTeams -or $IncludeAzure)) {
  throw ('consent.setupClientPrerequisiteRequired: Provisioning optional Exchange, Teams, or Azure workload grants requires the #43 ' +
    'tenant-owned setup client. For an already-configured managed identity, run ./scripts/Promote-FunctionPackageOnly.ps1 instead. ' +
    'No grants or code deployment were applied.')
}

$postGrantAssignments = @(Get-MaesterGraphAppRoleAssignments -PrincipalObjectId $principalId -TenantId $TenantId)
$deltaCheck = Assert-MaesterGraphGrantDelta -GrantPlan $grantPlan `
  -PreGrantAssignments $preGrantAssignments `
  -PostGrantAssignments $postGrantAssignments `
  -ApprovedAddedRoles $approvedAddedRoles
$postGrantAssignmentIds = @($postGrantAssignments | Where-Object { $_ -and $_.PSObject.Properties['id'] -and $_.id } | ForEach-Object { [string]$_.id } | Sort-Object -Unique)
Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'GRAPH_APPROLE_ASSIGNMENT_IDS' -Values $postGrantAssignmentIds
Write-Host ("Verified Graph appRoleAssignment IDs for '$functionAppName' (pre=$($deltaCheck.PreCount), post=$($deltaCheck.PostCount), added=$($deltaCheck.AddedIdentities.Count)): " + $(if ($postGrantAssignmentIds.Count) { $postGrantAssignmentIds -join ', ' } else { 'none' }))
Write-Host "Function App '$functionAppName' managed identity is configured for Maester Graph permissions."

if (-not $isPackageOnly) {
# ──────────────────────────────────────────────
# Storage Blob Data Reader for signed-in user
# ──────────────────────────────────────────────

$storageBlobDataReaderRoleId = "/subscriptions/$SubscriptionId/providers/Microsoft.Authorization/roleDefinitions/2a2b9908-6ea1-4ae2-8e65-a410df84e7d1"

$signedInUser = $null
try {
  $signedInUser = Invoke-GraphRestRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/me?$select=id,userPrincipalName,displayName' -TenantId $TenantId
}
catch {
  Write-Warning ("Could not resolve signed-in user from Azure CLI for Storage Blob Data Reader assignment. Error: {0}" -f $_.Exception.Message)
}

if ($signedInUser -and $signedInUser.id) {
  $existingReaderAssignmentsPath = "$($storageAccount.id)/providers/Microsoft.Authorization/roleAssignments?`$filter=atScope()&api-version=2022-04-01"
  $existingReaderAssignments = (Invoke-RestMethod -Method GET -Uri "https://management.azure.com$existingReaderAssignmentsPath" -Headers $armHeaders).value
  $existingReaderAssignment = @($existingReaderAssignments | Where-Object {
      $_.properties.principalId -eq $signedInUser.id -and $_.properties.roleDefinitionId -eq $storageBlobDataReaderRoleId
    }) | Select-Object -First 1

  $userLabel = if ($signedInUser.userPrincipalName) { $signedInUser.userPrincipalName } else { $signedInUser.id }
  if (-not $existingReaderAssignment) {
    $readerAssignmentName = [guid]::NewGuid().ToString()
    $readerAssignmentPath = "$($storageAccount.id)/providers/Microsoft.Authorization/roleAssignments/${readerAssignmentName}?api-version=2022-04-01"
    $readerAssignmentBody = @{
      properties = @{
        roleDefinitionId = $storageBlobDataReaderRoleId
        principalId = $signedInUser.id
        principalType = 'User'
      }
    } | ConvertTo-Json -Depth 10 -Compress

    Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$readerAssignmentPath" -Headers $armHeaders -Body $readerAssignmentBody -ContentType 'application/json' | Out-Null
    Write-Host "Granted Storage Blob Data Reader on '$($storageAccount.name)' to signed-in user '$userLabel'."
  }
  else {
    Write-Host "Storage Blob Data Reader on '$($storageAccount.name)' is already assigned to '$userLabel'."
  }
}
else {
  Write-Warning 'Signed-in user object id was not available. Storage Blob Data Reader assignment for user was skipped.'
}
}
else {
  Write-Host 'Package-only mode active: skipping Storage Blob Data Reader, Exchange, Teams, Azure RBAC, and Easy Auth write paths.'
}

# ──────────────────────────────────────────────
# Advanced workload setup (Exchange, Teams, Azure)
# ──────────────────────────────────────────────

$exchangeSetupStatus = if ($isPackageOnly) { if ($IncludeExchange) { 'preserved-package-only' } else { 'disabled' } } elseif ($IncludeExchange) { 'pending' } else { 'disabled' }
$teamsSetupStatus = if ($isPackageOnly) { if ($IncludeTeams) { 'preserved-package-only' } else { 'disabled' } } elseif ($IncludeTeams) { 'pending' } else { 'disabled' }
$azureSetupStatus = if ($isPackageOnly) { if ($IncludeAzure) { 'preserved-package-only' } else { 'disabled' } } elseif ($IncludeAzure) { 'pending' } else { 'disabled' }

$exoAppRoleAssignmentIds = @()
$teamsRoleAssignmentIds = @()
$azureRoleAssignmentIds = @()
$exoServicePrincipalDisplayName = $null

if (-not $isPackageOnly -and ($IncludeExchange -or $IncludeTeams)) {
  try {
    $scopes = @(
      'Application.Read.All',
      'AppRoleAssignment.ReadWrite.All',
      'Directory.Read.All',
      'Directory.AccessAsUser.All',
      'RoleManagement.ReadWrite.Directory'
    )
    Connect-MgGraphSilent -TenantId $TenantId -Scopes $scopes
  }
  catch {
    $action = Resolve-StepFailureAction -StepName 'Microsoft Graph connection for advanced setup' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
    $exchangeSetupStatus = if ($IncludeExchange) { 'skipped' } else { $exchangeSetupStatus }
    $teamsSetupStatus = if ($IncludeTeams) { 'skipped' } else { $teamsSetupStatus }
  }
}

if ($IncludeExchange -and $exchangeSetupStatus -eq 'pending') {
  $exchangeAppRoleOk = $false
  $exchangeRbacOk = $false

  try {
    $exchangeResourceAppId = '00000002-0000-0ff1-ce00-000000000000'
    $exchangeManageAsAppRoleId = [Guid]'dc50a0fb-09a3-484d-be87-e023b12c6440'

    $newAssignmentId = Grant-ServicePrincipalAppRoleAssignment -PrincipalObjectId $principalId -ResourceAppId $exchangeResourceAppId -AppRoleId $exchangeManageAsAppRoleId
    if ($newAssignmentId) {
      $exoAppRoleAssignmentIds += $newAssignmentId
      Write-Host 'Assigned Exchange.ManageAsApp to the Function App managed identity.'
    }
    else {
      Write-Host 'Exchange.ManageAsApp is already assigned to the Function App managed identity.'
    }
    $exchangeAppRoleOk = $true
  }
  catch {
    $action = Resolve-StepFailureAction -StepName 'Exchange app role assignment (Exchange.ManageAsApp)' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
  }

  try {
    $miSp = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals/${principalId}?`$select=id,appId,displayName"
    if (-not $miSp -or -not $miSp.appId -or [string]$miSp.id -cne $principalId) {
      throw 'Could not resolve exact managed identity service principal id/appId for Exchange setup.'
    }

    $exoServicePrincipalDisplayName = $miSp.displayName

    $installMsg = "Exchange Online PowerShell is required to grant the managed identity the Exchange RBAC role 'View-Only Configuration'."
    if (-not (Test-ModuleAvailable -ModuleName 'ExchangeOnlineManagement' -InstallMessage $installMsg)) {
      throw 'ExchangeOnlineManagement module is not available. Install it and rerun setup with -IncludeExchange.'
    }

    $exoOrganization = $null
    try {
      $orgResponse = Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/organization?$select=verifiedDomains'
      if ($orgResponse.value -and $orgResponse.value.Count -gt 0) {
        $initialDomain = @($orgResponse.value[0].verifiedDomains | Where-Object { $_.isInitial -eq $true }) | Select-Object -First 1
        if ($initialDomain) {
          $exoOrganization = $initialDomain.name
        }
      }
    }
    catch {
      Write-Verbose "Could not resolve tenant initial domain: $($_.Exception.Message)"
    }

    Connect-ExchangeOnlineSilent -Organization $exoOrganization

    try {
      New-ServicePrincipal -AppId $miSp.appId -ObjectId $principalId -DisplayName $miSp.displayName | Out-Null
      Write-Host "Created/linked Exchange service principal for '$($miSp.displayName)'."
    }
    catch {
      Write-Verbose ("New-ServicePrincipal returned an error (often safe to ignore if it already exists): {0}" -f $_.Exception.Message)
    }

    try {
      $roleAssignment = New-ManagementRoleAssignment -Role 'View-Only Configuration' -App $principalId -ErrorAction Stop
      if ($roleAssignment -and $roleAssignment.Identity) {
        Write-Host "Assigned Exchange RBAC role 'View-Only Configuration' to managed identity '$principalId' ($($miSp.displayName))."
      }
      else {
        Write-Host "Ensured Exchange RBAC role 'View-Only Configuration' is assigned to managed identity '$principalId' ($($miSp.displayName))."
      }
      $exchangeRbacOk = $true
    }
    catch {
      $message = $_.Exception.Message
      if ($message -match 'already exists') {
        Write-Host "Exchange RBAC role 'View-Only Configuration' is already assigned to managed identity '$principalId' ($($miSp.displayName))."
        $exchangeRbacOk = $true
      }
      else {
        throw
      }
    }
  }
  catch {
    $action = Resolve-StepFailureAction -StepName 'Exchange RBAC assignment (View-Only Configuration)' -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
  }

  if ($exchangeAppRoleOk -and $exchangeRbacOk) {
    $exchangeSetupStatus = 'configured'
  }
  else {
    $exchangeSetupStatus = 'skipped'
  }
}

if ($IncludeTeams -and $teamsSetupStatus -eq 'pending') {
  try {
    $newTeamsRoleAssignmentId = Test-DirectoryRoleAssignment -PrincipalObjectId $principalId -RoleDisplayName 'Teams Reader'
    if ($newTeamsRoleAssignmentId) {
      $teamsRoleAssignmentIds += $newTeamsRoleAssignmentId
      Write-Host "Assigned Entra directory role 'Teams Reader' to the Function App managed identity."
    }
    else {
      Write-Host "Entra directory role 'Teams Reader' is already assigned to the Function App managed identity."
    }

    $teamsSetupStatus = 'configured'
  }
  catch {
    $action = Resolve-StepFailureAction -StepName "Teams Reader role assignment" -Message $_.Exception.Message
    if ($action -eq 'Stop') {
      throw
    }
    $teamsSetupStatus = 'skipped'
  }
}

if ($IncludeAzure -and $azureSetupStatus -eq 'pending') {
  $succeededScopes = 0
  foreach ($scope in @($AzureScopes)) {
    if ([string]::IsNullOrWhiteSpace($scope)) {
      continue
    }

    try {
      $newAzureAssignmentId = Test-AzureReaderRoleAssignment -Scope $scope -PrincipalObjectId $principalId -SubscriptionId $SubscriptionId
      if ($newAzureAssignmentId) {
        $azureRoleAssignmentIds += $newAzureAssignmentId
        Write-Host "Granted Azure RBAC Reader to Function App managed identity at scope: $scope"
      }
      else {
        Write-Host "Azure RBAC Reader already exists or was already satisfied at scope: $scope"
      }
      $succeededScopes++
    }
    catch {
      $action = Resolve-StepFailureAction -StepName "Azure RBAC Reader assignment at scope $scope" -Message $_.Exception.Message
      if ($action -eq 'Stop') {
        throw
      }
      continue
    }
  }

  $azureSetupStatus = if ($succeededScopes -gt 0) { 'configured' } else { 'skipped' }
}

function Merge-VerifiedOwnershipIds {
  param(
    [hashtable]$ExistingValues,
    [string]$EnvName,
    [string[]]$NewIds
  )
  $merged = [Collections.Generic.List[string]]::new()
  if ($null -ne $ExistingValues -and $ExistingValues.ContainsKey($EnvName) -and -not [string]::IsNullOrWhiteSpace([string]$ExistingValues[$EnvName])) {
    try {
      $parsed = [string]$ExistingValues[$EnvName] | ConvertFrom-Json
      foreach ($item in @($parsed)) {
        if (-not [string]::IsNullOrWhiteSpace([string]$item)) { $merged.Add(([string]$item).Trim()) }
      }
    }
    catch {
      # Preserve raw single value if non-JSON
      $merged.Add(([string]$ExistingValues[$EnvName]).Trim())
    }
  }
  foreach ($id in @($NewIds)) {
    if (-not [string]::IsNullOrWhiteSpace([string]$id)) { $merged.Add(([string]$id).Trim()) }
  }
  return @($merged | Sort-Object -Unique)
}

if (-not $isPackageOnly) {
  # Preserve existing optional ownership grant IDs when a workload is disabled; reconcile only verified ownership.
  if ($IncludeExchange) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_EXCHANGE_STATUS' -Value $exchangeSetupStatus
    if ($exchangeSetupStatus -eq 'configured' -and @($exoAppRoleAssignmentIds).Count -gt 0) {
      $mergedExo = Merge-VerifiedOwnershipIds -ExistingValues $deploymentValues -EnvName 'EXO_APPROLE_ASSIGNMENT_IDS' -NewIds $exoAppRoleAssignmentIds
      Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'EXO_APPROLE_ASSIGNMENT_IDS' -Values $mergedExo
    }
    if ($exoServicePrincipalDisplayName) {
      Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME' -Value $exoServicePrincipalDisplayName
    }
  }
  if ($IncludeTeams) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_TEAMS_STATUS' -Value $teamsSetupStatus
    if ($teamsSetupStatus -eq 'configured' -and @($teamsRoleAssignmentIds).Count -gt 0) {
      $mergedTeams = Merge-VerifiedOwnershipIds -ExistingValues $deploymentValues -EnvName 'TEAMS_READER_ROLE_ASSIGNMENT_IDS' -NewIds $teamsRoleAssignmentIds
      Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'TEAMS_READER_ROLE_ASSIGNMENT_IDS' -Values $mergedTeams
    }
  }
  if ($IncludeAzure) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'SETUP_AZURE_STATUS' -Value $azureSetupStatus
    if ($azureSetupStatus -eq 'configured' -and @($azureRoleAssignmentIds).Count -gt 0) {
      $mergedAzure = Merge-VerifiedOwnershipIds -ExistingValues $deploymentValues -EnvName 'AZURE_ROLE_ASSIGNMENT_IDS' -NewIds $azureRoleAssignmentIds
      Set-MaesterAzdEnvJsonArray -EnvironmentName $EnvironmentName -Name 'AZURE_ROLE_ASSIGNMENT_IDS' -Values $mergedAzure
    }
  }
}
else {
  Write-Host 'Package-only mode active: preserving existing Exchange, Teams, and Azure cleanup ownership records in azd environment.'
}

# ──────────────────────────────────────────────
# Easy Auth on optional Web App (configured/verified BEFORE deploying candidate code)
# ──────────────────────────────────────────────

if ($webApp) {
  $webAppName = $webApp.name
  $authPath = "/subscriptions/$SubscriptionId/resourceGroups/$resolvedResourceGroupName/providers/Microsoft.Web/sites/$webAppName/config/authsettingsV2?api-version=2023-12-01"

  # Independently configured expected security group GUID is required with no optional fallback,
  # and the hosted Function App must actually have it configured so the worker enforces the same group.
  $expectedGroupGuid = [guid]::Empty
  if ([string]::IsNullOrWhiteSpace($SecurityGroupObjectId) -or
      -not [guid]::TryParse($SecurityGroupObjectId.Trim(), [ref]$expectedGroupGuid) -or
      $expectedGroupGuid -eq [guid]::Empty) {
    throw "webapp.securityGroupRequired: Web App '$webAppName' requires an independently configured security group GUID (-SecurityGroupObjectId / SECURITY_GROUP_OBJECT_ID / EASY_AUTH_SECURITY_GROUP_OBJECT_ID)."
  }
  $SecurityGroupObjectId = $expectedGroupGuid.ToString('D')
  if ([string]::IsNullOrWhiteSpace($hostedSecurityGroupId) -or
      -not [StringComparer]::OrdinalIgnoreCase.Equals($hostedSecurityGroupId, $SecurityGroupObjectId)) {
    throw "webapp.hostedSecurityGroupMissing: Hosted Function App '$functionAppName' is missing SECURITY_GROUP_OBJECT_ID='$SecurityGroupObjectId' (or EASY_AUTH_SECURITY_GROUP_OBJECT_ID). Configure the expected security group ID on the Function App host before deploying candidate code."
  }

  if ($isPackageOnly -or -not $hasTenantSetupClient) {
    try {
      $existingAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$authPath" -Headers $armHeaders -ErrorAction Stop
      Assert-WebAppPrivateAuth -AuthSettings $existingAuth -WebAppName $webAppName -ExpectedSecurityGroupId $SecurityGroupObjectId | Out-Null
    }
    catch {
      if (-not $isPackageOnly -and -not $hasTenantSetupClient) {
        throw ("consent.easyAuthConsentRequiresSetupClient: Configuring Easy Auth Entra app and AllPrincipals oauth2PermissionGrants for Web App '$webAppName' " +
          "requires the #43 tenant-owned setup client and explicit consent plan; managed identity appRoleAssignment snapshots do not cover delegated viewer-app consent. " +
          "Underlying verification detail: $($_.Exception.Message)")
      }
      throw
    }
    Write-Host "Verified existing private Easy Auth with exact Entra ID security group '$SecurityGroupObjectId' on Web App '$webAppName' (no delegated viewer-app consent mutations)."
  }
  else {
  if (-not $SecurityGroupObjectId -and -not [string]::IsNullOrWhiteSpace($SecurityGroupDisplayName)) {
    Connect-MgGraphSilent -TenantId $TenantId -Scopes 'Group.Read.All','Directory.Read.All'

    $escapedDisplayName = [System.Uri]::EscapeDataString("'$SecurityGroupDisplayName'")
    $groupsResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/groups?`$filter=displayName eq $escapedDisplayName&`$select=id,displayName,description&`$top=25"
    $groupMatches = @($groupsResponse.value)

    if ($groupMatches.Count -eq 0) {
      throw "No Entra security groups found with display name '$SecurityGroupDisplayName'."
    }

    if ($groupMatches.Count -eq 1) {
      $SecurityGroupObjectId = $groupMatches[0].id
      Write-Host "Resolved security group '$SecurityGroupDisplayName' to object ID '$SecurityGroupObjectId'."
    }
    else {
      $canPrompt = $false
      try {
        $null = $Host.UI.RawUI
        $canPrompt = $true
      }
      catch {
        $canPrompt = $false
      }

      if (-not $canPrompt) {
        throw "Multiple Entra security groups matched '$SecurityGroupDisplayName'. Provide SecurityGroupObjectId to avoid ambiguity."
      }

      Write-Host "Multiple groups matched '$SecurityGroupDisplayName'. Select one:"
      for ($index = 0; $index -lt $groupMatches.Count; $index++) {
        $item = $groupMatches[$index]
        $description = if ($item.description) { $item.description } else { 'n/a' }
        Write-Host ("[{0}] {1} ({2})" -f ($index + 1), $item.displayName, $description)
      }

      $selection = Read-Host 'Enter selection number'
      $selectionValue = 0
      if (-not [int]::TryParse($selection, [ref]$selectionValue)) {
        throw 'Selection was not a valid number.'
      }

      $selectionIndex = $selectionValue - 1
      if ($selectionIndex -lt 0 -or $selectionIndex -ge $groupMatches.Count) {
        throw 'Selection is out of range.'
      }

      $SecurityGroupObjectId = $groupMatches[$selectionIndex].id
      Write-Host "Selected security group object ID: $SecurityGroupObjectId"
    }
  }

  if (-not $SecurityGroupObjectId) {
    $canPrompt = $false
    try {
      $null = $Host.UI.RawUI
      $canPrompt = $true
    }
    catch {
      $canPrompt = $false
    }

    if ($canPrompt) {
      $SecurityGroupObjectId = Read-Host "Optional Web App detected. Enter Entra security group object ID to allow access via Easy Auth"
      $securityGroupSource = 'interactive-prompt'
    }
  }

  if (-not $SecurityGroupObjectId) {
    throw 'SecurityGroupObjectId is required to configure Easy Auth when includeWebApp=true. Provide -SecurityGroupObjectId, set SECURITY_GROUP_OBJECT_ID, or set EASY_AUTH_SECURITY_GROUP_OBJECT_ID.'
  }

  Connect-MgGraphSilent -TenantId $TenantId -Scopes 'Application.ReadWrite.All','Directory.Read.All','DelegatedPermissionGrant.ReadWrite.All'

  $webAppName = $webApp.name
  $webAppHostName = $webApp.properties.defaultHostName
  $redirectUri = "https://$webAppHostName/.auth/login/aad/callback"
  $easyAuthDisplayName = "maester-easyauth-$webAppName"

  $encodedDisplayName = [System.Uri]::EscapeDataString("'$easyAuthDisplayName'")
  $existingAppResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications?`$filter=displayName eq $encodedDisplayName"
  $desiredRedirectUris = @($redirectUri)
  $aadApp = if ($existingAppResponse.value -and $existingAppResponse.value.Count -gt 0) {
    $existingApp = $existingAppResponse.value[0]

    $existingRedirectUris = @()
    if ($existingApp.web -and $existingApp.web.redirectUris) {
      $existingRedirectUris = @($existingApp.web.redirectUris)
    }

    $mergedRedirectUris = @($existingRedirectUris + $desiredRedirectUris | Sort-Object -Unique)
    $updateAppBody = @{
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $mergedRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10

    Invoke-MgGraphRequest -Method PATCH -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)" -Body $updateAppBody -ContentType 'application/json' | Out-Null
    Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/applications/$($existingApp.id)?`$select=id,appId,displayName,groupMembershipClaims,web"
  }
  else {
    $createAppBody = @{
      displayName = $easyAuthDisplayName
      signInAudience = 'AzureADMyOrg'
      groupMembershipClaims = 'SecurityGroup'
      web = @{
        redirectUris = $desiredRedirectUris
        implicitGrantSettings = @{
          enableIdTokenIssuance = $true
          enableAccessTokenIssuance = $false
        }
      }
    } | ConvertTo-Json -Depth 10
    Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/applications' -Body $createAppBody -ContentType 'application/json'
  }

  Write-Host "Persisting Easy Auth Entra app identifiers to azd environment variables..."
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_OBJECT_ID' -Value $aadApp.id
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_CLIENT_ID' -Value $aadApp.appId
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'EASY_AUTH_ENTRA_APP_DISPLAY_NAME' -Value $aadApp.displayName

  $servicePrincipalResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '$($aadApp.appId)'"
  $easyAuthServicePrincipal = $null
  if (-not $servicePrincipalResponse.value -or $servicePrincipalResponse.value.Count -eq 0) {
    $spBody = @{ appId = $aadApp.appId } | ConvertTo-Json
    $easyAuthServicePrincipal = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/servicePrincipals' -Body $spBody -ContentType 'application/json'
  }
  else {
    $easyAuthServicePrincipal = $servicePrincipalResponse.value[0]
  }

  $graphSpResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/servicePrincipals?`$filter=appId eq '00000003-0000-0000-c000-000000000000'&`$select=id"
  if (-not $graphSpResponse.value -or $graphSpResponse.value.Count -eq 0) {
    throw 'Microsoft Graph service principal was not found while configuring Easy Auth admin consent.'
  }

  $graphSpId = $graphSpResponse.value[0].id
  $consentScope = 'openid profile email User.Read'
  $existingGrantResponse = Invoke-MgGraphRequest -Method GET -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants?`$filter=clientId eq '$($easyAuthServicePrincipal.id)' and resourceId eq '$graphSpId' and consentType eq 'AllPrincipals'"
  if ($existingGrantResponse.value -and $existingGrantResponse.value.Count -gt 0) {
    $existingGrant = $existingGrantResponse.value[0]
    $currentScopes = @()
    if ($existingGrant.scope) {
      $currentScopes = @($existingGrant.scope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }

    $requiredScopes = @($consentScope -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $mergedScopes = @($currentScopes + $requiredScopes | Sort-Object -Unique)
    $mergedScopeString = $mergedScopes -join ' '

    if ($mergedScopeString -ne $existingGrant.scope) {
      $patchGrantBody = @{ scope = $mergedScopeString } | ConvertTo-Json
      Invoke-MgGraphRequest -Method PATCH -Uri "https://graph.microsoft.com/v1.0/oauth2PermissionGrants/$($existingGrant.id)" -Body $patchGrantBody -ContentType 'application/json' | Out-Null
    }
  }
  else {
    $grantBody = @{
      clientId = $easyAuthServicePrincipal.id
      consentType = 'AllPrincipals'
      resourceId = $graphSpId
      scope = $consentScope
    } | ConvertTo-Json

    Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/oauth2PermissionGrants' -Body $grantBody -ContentType 'application/json' | Out-Null
  }

  $authPayload = @{
    properties = @{
      platform = @{
        enabled = $true
      }
      globalValidation = @{
        requireAuthentication = $true
        unauthenticatedClientAction = 'RedirectToLoginPage'
      }
      httpSettings = @{
        requireHttps = $true
      }
      identityProviders = @{
        azureActiveDirectory = @{
          enabled = $true
          registration = @{
            clientId = $aadApp.appId
            openIdIssuer = "https://login.microsoftonline.com/$TenantId/v2.0"
          }
          validation = @{
            allowedAudiences = @("https://$webAppHostName")
            defaultAuthorizationPolicy = @{
              allowedPrincipals = @{
                groups = @($SecurityGroupObjectId)
              }
            }
          }
        }
      }
      login = @{
        routes = @{}
      }
    }
  } | ConvertTo-Json -Depth 15 -Compress

  Invoke-RestMethod -Method PUT -Uri "https://management.azure.com$authPath" -Headers $armHeaders -Body $authPayload -ContentType 'application/json' | Out-Null
  $verifiedAuth = Invoke-RestMethod -Method GET -Uri "https://management.azure.com$authPath" -Headers $armHeaders -ErrorAction Stop
  Assert-WebAppPrivateAuth -AuthSettings $verifiedAuth -WebAppName $webAppName -ExpectedSecurityGroupId $SecurityGroupObjectId | Out-Null

  Write-Host "Configured and verified private Easy Auth for Web App '$webAppName'."
  Write-Host "Easy Auth Entra app display name: $easyAuthDisplayName"
  Write-Host "Easy Auth Entra app objectId: $($aadApp.id)"
  Write-Host "Easy Auth Entra app clientId: $($aadApp.appId)"
  Write-Host "Easy Auth issuer: https://login.microsoftonline.com/$TenantId/v2.0"
  Write-Host "Easy Auth groupMembershipClaims: $($aadApp.groupMembershipClaims)"
  if ($aadApp.web -and $aadApp.web.implicitGrantSettings) {
    Write-Host "Easy Auth implicit id_token enabled: $($aadApp.web.implicitGrantSettings.enableIdTokenIssuance)"
  }
  Write-Host "Easy Auth admin consent scopes: $consentScope"
  Write-Host "Easy Auth security group: $SecurityGroupObjectId (source: $securityGroupSource)"
  }
}

# ──────────────────────────────────────────────
# Deploy Function App code via zip deploy (after consent gate and private Web App auth)
# ──────────────────────────────────────────────

$deployArgs = @{
  SubscriptionId    = $SubscriptionId
  ResourceGroupName = $resolvedResourceGroupName
  FunctionAppName   = $functionAppName
  Plan              = $Plan
  RetainPackagePath = $RetainPackagePath
  PassThru          = $true
}
if ($IncludeExchange) {
  $deployArgs['IncludeExchange'] = $true
}
if ($IncludeTeams) {
  $deployArgs['IncludeTeams'] = $true
}

$deployResult = & "$PSScriptRoot\Deploy-FunctionCode.ps1" @deployArgs
if ($deployResult -and $deployResult.PackageSha256) {
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'DEPLOYED_FUNCTION_PACKAGE_SHA256' -Value $deployResult.PackageSha256
  if ($deployResult.PackagePath) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'DEPLOYED_FUNCTION_PACKAGE_PATH' -Value $deployResult.PackagePath
  }
  if ($deployResult.PSObject.Properties['PreviousPackageSha256'] -and $deployResult.PreviousPackageSha256) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'PREVIOUS_FUNCTION_PACKAGE_SHA256' -Value $deployResult.PreviousPackageSha256
  }
  if ($deployResult.PSObject.Properties['PreviousPackagePath'] -and $deployResult.PreviousPackagePath) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'PREVIOUS_FUNCTION_PACKAGE_PATH' -Value $deployResult.PreviousPackagePath
  }
  if ($deployResult.PSObject.Properties['BaselinePackageSha256'] -and $deployResult.BaselinePackageSha256) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'BASELINE_FUNCTION_PACKAGE_SHA256' -Value $deployResult.BaselinePackageSha256
  }
  if ($deployResult.PSObject.Properties['BaselinePackagePath'] -and $deployResult.BaselinePackagePath) {
    Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name 'BASELINE_FUNCTION_PACKAGE_PATH' -Value $deployResult.BaselinePackagePath
  }
}

