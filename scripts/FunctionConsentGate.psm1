Set-StrictMode -Version Latest

function Get-MaesterExpectedGraphRoleNames {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [bool]$IncludeMailSend = $false
  )

  $minimal = @(
    'Directory.Read.All',
    'DirectoryRecommendations.Read.All',
    'IdentityRiskEvent.Read.All',
    'Policy.Read.All',
    'Policy.Read.ConditionalAccess',
    'RoleManagement.Read.All',
    'Reports.Read.All',
    'UserAuthenticationMethod.Read.All'
  )

  $extendedExtra = @(
    'DeviceManagementConfiguration.Read.All',
    'DeviceManagementServiceConfig.Read.All',
    'DeviceManagementManagedDevices.Read.All',
    'DeviceManagementRBAC.Read.All',
    'PrivilegedAccess.Read.AzureAD',
    'ReportSettings.Read.All',
    'RoleEligibilitySchedule.Read.Directory',
    'SecurityIdentitiesHealth.Read.All',
    'SecurityIdentitiesSensors.Read.All',
    'SharePointTenantSettings.Read.All',
    'ThreatHunting.Read.All'
  )

  $roles = if ($PermissionProfile -ceq 'Minimal') { @($minimal) } else { @($minimal + $extendedExtra) }
  if ($IncludeMailSend) {
    $roles += 'Mail.Send'
  }
  return @($roles | Select-Object -Unique)
}

function Resolve-MaesterGraphGrantPlan {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [Parameter(Mandatory)]$GraphServicePrincipal,
    [AllowEmptyCollection()][object[]]$CurrentAssignments = @(),
    [Parameter(Mandatory)][ValidateSet('Minimal', 'Extended')][string]$PermissionProfile,
    [bool]$IncludeMailSend = $false
  )

  $graphResourceId = [string]$GraphServicePrincipal.id
  if ([string]::IsNullOrWhiteSpace($graphResourceId) -or [string]$GraphServicePrincipal.appId -cne '00000003-0000-0000-c000-000000000000') {
    throw 'consent.invalidGraphServicePrincipal: Expected Microsoft Graph service principal.'
  }

  $requiredNames = Get-MaesterExpectedGraphRoleNames -PermissionProfile $PermissionProfile -IncludeMailSend $IncludeMailSend
  $rolesByValue = @{}
  foreach ($role in @($GraphServicePrincipal.appRoles)) {
    if ($role -and $role.isEnabled -eq $true -and @($role.allowedMemberTypes) -contains 'Application' -and $role.value) {
      $rolesByValue[[string]$role.value] = [string]$role.id
    }
  }

  $assignedIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $currentAssignmentIds = [Collections.Generic.List[string]]::new()
  foreach ($assignment in @($CurrentAssignments)) {
    if ($null -eq $assignment) { continue }
    if ($assignment.PSObject.Properties['id'] -and -not [string]::IsNullOrWhiteSpace([string]$assignment.id)) {
      $currentAssignmentIds.Add([string]$assignment.id)
    }
    if ([string]$assignment.principalId -eq $PrincipalObjectId -and [string]$assignment.resourceId -eq $graphResourceId) {
      $null = $assignedIds.Add([string]$assignment.appRoleId)
    }
  }

  $missingRoles = [Collections.Generic.List[string]]::new()
  $satisfiedRoles = [Collections.Generic.List[string]]::new()
  $requiredRoleIds = @{}
  foreach ($name in $requiredNames) {
    if (-not $rolesByValue.ContainsKey($name)) {
      throw "consent.missingGraphRoleDefinition: Enabled application role '$name' was not found on Microsoft Graph."
    }
    $requiredRoleIds[$name] = $rolesByValue[$name]
    if ($assignedIds.Contains($rolesByValue[$name])) {
      $satisfiedRoles.Add($name)
    }
    else {
      $missingRoles.Add($name)
    }
  }

  $mailSendRoleId = if ($rolesByValue.ContainsKey('Mail.Send')) { $rolesByValue['Mail.Send'] } else { $null }
  $hasExistingMailSend = (-not [string]::IsNullOrWhiteSpace($mailSendRoleId) -and $assignedIds.Contains($mailSendRoleId))

  return [pscustomobject]@{
    PrincipalObjectId    = $PrincipalObjectId
    GraphResourceId      = $graphResourceId
    PermissionProfile    = $PermissionProfile
    IncludeMailSend      = $IncludeMailSend
    HasExistingMailSend  = $hasExistingMailSend
    RequiredRoles        = @($requiredNames)
    RequiredRoleIds      = $requiredRoleIds
    SatisfiedRoles       = @($satisfiedRoles)
    MissingRoles         = @($missingRoles)
    RequiresGrantChanges = ($missingRoles.Count -gt 0)
    CurrentAssignmentIds = @($currentAssignmentIds | Sort-Object -Unique)
  }
}

function Assert-MaesterConsentGate {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$GrantPlan,
    [bool]$ApproveGraphGrantChanges = $false,
    [bool]$ApproveMailSendGrant = $false,
    [bool]$SkipGraphGrantChanges = $false,
    [bool]$HasTenantSetupClient = $false,
    [string]$MailSender = '',
    [string]$MailRecipient = ''
  )

  $hasExistingMailSend = ($GrantPlan.PSObject.Properties['HasExistingMailSend'] -and [bool]$GrantPlan.HasExistingMailSend)
  $requestsMailSend = (@($GrantPlan.MissingRoles) -contains 'Mail.Send' -or [bool]$GrantPlan.IncludeMailSend)
  if ($hasExistingMailSend -or $requestsMailSend) {
    if (-not $ApproveMailSendGrant) {
      throw ("consent.mailSendScopeApprovalRequired: Principal '$($GrantPlan.PrincipalObjectId)' has or requests broad Graph 'Mail.Send' application permission. " +
        "Explicit mailbox-scope review (Exchange RBAC for Applications / ApplicationAccessPolicy) and -ApproveMailSendGrant / APPROVE_MAIL_SEND_GRANT=true are required. " +
        "No grants or code deployment were applied.")
    }
    if ([bool]$GrantPlan.IncludeMailSend) {
      $trimmedSender = if ($MailSender) { $MailSender.Trim() } else { '' }
      $trimmedRecipient = if ($MailRecipient) { $MailRecipient.Trim() } else { '' }
      if ([string]::IsNullOrWhiteSpace($trimmedSender) -or [string]::IsNullOrWhiteSpace($trimmedRecipient) -or
          [StringComparer]::OrdinalIgnoreCase.Equals($trimmedSender, $trimmedRecipient)) {
        throw ("consent.mailSenderSeparationRequired: Enabling Mail.Send requires a dedicated authorized MAIL_SENDER separate from MAIL_RECIPIENT. " +
          "No grants or code deployment were applied.")
      }
    }
  }

  if (-not $GrantPlan.RequiresGrantChanges) {
    return [pscustomobject]@{
      Action = 'NoGrantChangesRequired'
      Reason = 'All required Graph application roles are already assigned to this managed identity.'
    }
  }

  $missingList = ($GrantPlan.MissingRoles -join ', ')
  if ($SkipGraphGrantChanges) {
    throw "consent.grantChangesRequiredWhileSkipped: Package-only mode (-PackageOnly / -SkipGraphGrantChanges) cannot proceed because required Graph roles are missing ($missingList). No writes or code deployment were applied."
  }

  if (-not $HasTenantSetupClient) {
    throw ("consent.setupClientPrerequisiteRequired: Applying missing Graph roles ($missingList) to principal '$($GrantPlan.PrincipalObjectId)' " +
      "requires the #43 tenant-owned setup client and interactive consent plan; -ApproveGraphGrantChanges cannot bypass #43 on the Azure CLI token path. " +
      "Use -PackageOnly against an already-approved managed identity, or land #43 first. No grants or code deployment were applied.")
  }

  if (-not $ApproveGraphGrantChanges) {
    throw ("consent.explicitApprovalRequired: Applying missing Graph roles ($missingList) to principal '$($GrantPlan.PrincipalObjectId)' " +
      "requires explicit consent approval (-ApproveGraphGrantChanges / APPROVE_GRAPH_GRANT_CHANGES=true) after reviewing the consent plan. No grants or code deployment were applied.")
  }

  return [pscustomobject]@{
    Action = 'ApplyApprovedGrantChanges'
    Reason = "Explicit #43 consent approval supplied for missing Graph roles: $missingList"
  }
}

function Assert-MaesterGraphGrantDelta {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$GrantPlan,
    [AllowEmptyCollection()][object[]]$PreGrantAssignments = @(),
    [AllowEmptyCollection()][object[]]$PostGrantAssignments = @(),
    [string[]]$ApprovedAddedRoles = @()
  )

  $principalId = [string]$GrantPlan.PrincipalObjectId
  $graphResourceId = [string]$GrantPlan.GraphResourceId

  $preRoleIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($assignment in @($PreGrantAssignments)) {
    if ($null -ne $assignment -and [string]$assignment.principalId -eq $principalId -and [string]$assignment.resourceId -eq $graphResourceId) {
      $null = $preRoleIds.Add([string]$assignment.appRoleId)
    }
  }

  $postRoleIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($assignment in @($PostGrantAssignments)) {
    if ($null -ne $assignment -and [string]$assignment.principalId -eq $principalId -and [string]$assignment.resourceId -eq $graphResourceId) {
      $null = $postRoleIds.Add([string]$assignment.appRoleId)
    }
  }

  $removedRoleIds = @($preRoleIds | Where-Object { -not $postRoleIds.Contains($_) } | Sort-Object)
  if ($removedRoleIds.Count -gt 0) {
    throw "consent.unexpectedGrantRemoval: Post-grant Graph assignments removed existing role(s): $($removedRoleIds -join ', ')."
  }

  $approvedAddedRoleIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($roleName in @($ApprovedAddedRoles | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })) {
    if ($GrantPlan.RequiredRoleIds -and $GrantPlan.RequiredRoleIds.ContainsKey($roleName)) {
      $null = $approvedAddedRoleIds.Add([string]$GrantPlan.RequiredRoleIds[$roleName])
    }
  }

  $addedRoleIds = @($postRoleIds | Where-Object { -not $preRoleIds.Contains($_) } | Sort-Object)
  $unexpectedAdded = @($addedRoleIds | Where-Object { -not $approvedAddedRoleIds.Contains($_) })
  if ($unexpectedAdded.Count -gt 0) {
    throw "consent.unexpectedGrantDelta: Post-grant Graph assignments added unapproved role(s): $($unexpectedAdded -join ', ')."
  }

  $stillMissing = [Collections.Generic.List[string]]::new()
  foreach ($roleName in @($GrantPlan.RequiredRoles)) {
    $expectedRoleId = if ($GrantPlan.RequiredRoleIds -and $GrantPlan.RequiredRoleIds.ContainsKey($roleName)) { [string]$GrantPlan.RequiredRoleIds[$roleName] } else { $null }
    if ([string]::IsNullOrWhiteSpace($expectedRoleId) -or -not $postRoleIds.Contains($expectedRoleId)) {
      $stillMissing.Add($roleName)
    }
  }
  if ($stillMissing.Count -gt 0) {
    throw "consent.incompleteGrantDelta: Post-grant Graph assignments are still missing required role(s): $($stillMissing -join ', ')."
  }

  return [pscustomobject]@{
    Verified       = $true
    PreCount       = $preRoleIds.Count
    PostCount      = $postRoleIds.Count
    AddedRoleIds   = $addedRoleIds
    RemovedRoleIds = $removedRoleIds
  }
}

function Get-MaesterGraphAppRoleAssignments {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$PrincipalObjectId,
    [Parameter(Mandatory)][string]$TenantId
  )

  $items = [Collections.Generic.List[object]]::new()
  $visited = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  $expectedPath = "/v1.0/servicePrincipals/$PrincipalObjectId/appRoleAssignments"
  $uri = "https://graph.microsoft.com$expectedPath"
  for ($page = 0; $page -lt 100 -and $uri; $page++) {
    if (-not $visited.Add($uri)) {
      throw 'consent.graphPagingLoop: Graph appRoleAssignments paging repeated a page.'
    }
    $parsed = $null
    if (-not [uri]::TryCreate($uri, [UriKind]::Absolute, [ref]$parsed) -or
        $parsed.Scheme -cne 'https' -or $parsed.Host -cne 'graph.microsoft.com' -or
        -not $parsed.IsDefaultPort -or $parsed.UserInfo -or $parsed.AbsolutePath -cne $expectedPath) {
      throw "consent.unsafeNextLink: Graph continuation URI '$uri' is outside the expected secure collection."
    }
    $response = Invoke-GraphRestRequest -Method GET -Uri $uri -TenantId $TenantId
    if ($null -eq $response -or -not $response.PSObject.Properties['value']) {
      throw 'consent.malformedGraphPage: Graph appRoleAssignments response is missing its value collection.'
    }
    foreach ($entry in @($response.value)) {
      $items.Add($entry)
    }
    $nextProp = $response.PSObject.Properties['@odata.nextLink']
    $uri = if ($nextProp -and $nextProp.Value) { [string]$nextProp.Value } else { $null }
  }
  if ($uri) {
    throw 'consent.graphPagingLimit: Graph appRoleAssignments paging exceeded its limit.'
  }
  return @($items.ToArray())
}

Export-ModuleMember -Function Get-MaesterExpectedGraphRoleNames, Get-MaesterGraphAppRoleAssignments, Resolve-MaesterGraphGrantPlan, Assert-MaesterConsentGate, Assert-MaesterGraphGrantDelta
