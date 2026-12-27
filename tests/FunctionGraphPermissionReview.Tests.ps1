Describe 'Admin-guided Function Graph review' {
  BeforeAll {
    $review = Join-Path $PSScriptRoot '../scripts/Get-FunctionGraphPermissionReview.ps1'
    Import-Module (Join-Path $PSScriptRoot '../scripts/vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -ErrorAction Stop
    $principal = '11111111-1111-4111-8111-111111111111'
    $tenant = '22222222-2222-4222-8222-222222222222'
    $fixtureGraphResourceId = '33333333-3333-4333-8333-333333333333'
    $roleNames = 'Policy.Read.All','Policy.Read.DeviceConfiguration','DirectoryRecommendations.Read.All','SecurityIdentitiesHealth.Read.All','Mail.Send','Organization.Read.All','Directory.Read.All','LicenseAssignment.Read.All'
    $catalog = @(
      foreach ($name in $roleNames) {
        [pscustomobject]@{ value=$name; id=[guid]::NewGuid().ToString('D'); isEnabled=$true; allowedMemberTypes=@('Application') }
      }
    )
    $binding = @{ TenantId=$tenant; PrincipalId=$principal; FunctionAppResourceId='/subscriptions/offline/resourceGroups/fixture/providers/Microsoft.Web/sites/fixture' }
  }

  BeforeEach {
    $env:FUNCTION_REVIEW_FOREIGN_FIXTURE = $null
    $env:FUNCTION_REVIEW_EMPTY_FIXTURE = $null
    Mock Test-MaesterGraphSession { $true }
    Mock Invoke-GraphRestRequest {
      $parsed = [uri]$Uri
      if ($Method -cne 'GET' -or $TenantId -ne $tenant -or $parsed.Authority -cne 'graph.microsoft.com') { throw 'Unsafe Graph call' }
      if ($parsed.AbsolutePath -like '*appRoleAssignments') {
        $roles = if ($parsed.Query) { @($catalog[3]) } else { @($catalog[0], $catalog[1], $catalog[6]) }
        if ($env:FUNCTION_REVIEW_EMPTY_FIXTURE) { $roles = @() }
        $rows = @(foreach ($role in $roles) {
          [pscustomobject]@{ principalId=$principal; resourceId=$fixtureGraphResourceId; appRoleId=$role.id }
        })
        if ($parsed.Query) { return [pscustomobject]@{ value=$rows } }
        $hostName = if ($env:FUNCTION_REVIEW_FOREIGN_FIXTURE) { 'fixture.invalid' } else { 'graph.microsoft.com' }
        $continuation = "https://$hostName/v1.0/servicePrincipals/$principal/appRoleAssignments?" + '$skiptoken=next'
        return [pscustomobject]@{ value=$rows; '@odata.nextLink'=$continuation }
      }
      if ($parsed.AbsolutePath -like '*appId*') {
        return [pscustomobject]@{ id=$fixtureGraphResourceId; appId='00000003-0000-0000-c000-000000000000'; appRoles=$catalog }
      }
      [pscustomobject]@{ id=$principal; appId='44444444-4444-4444-8444-444444444444'; servicePrincipalType='ManagedIdentity' }
    }
  }

  AfterEach {
    $env:FUNCTION_REVIEW_FOREIGN_FIXTURE = $null
    $env:FUNCTION_REVIEW_EMPTY_FIXTURE = $null
  }

  It 'uses one organization role for both missing operations on a fresh identity' {
    $env:FUNCTION_REVIEW_EMPTY_FIXTURE = '1'
    $result = & $review @binding
    $result.RequestedRoles.Count | Should -Be 5
    $result.RequestedRoles.ApplicationRole | Should -Contain 'Organization.Read.All'
    $result.RequestedRoles.ApplicationRole | Should -Not -Contain 'LicenseAssignment.Read.All'
    $result.ApprovalSha256 | Should -Match '^[0-9a-f]{64}$'
  }


  It 'checks both pages and reports the precise missing role without requesting mail' {
    $result = & $review @binding
    $result.ReviewedOperations.Count | Should -Be 6
    @($result.ReviewedOperations | Where-Object { -not $_.Granted }).ApplicationRole | Should -Be 'DirectoryRecommendations.Read.All'
    $sharedRead = @($result.ReviewedOperations | Where-Object ApplicationRole -CEQ 'Directory.Read.All')
    $sharedRead.Count | Should -Be 2
    $sharedRead[0].Alternatives[0].ApplicationRole | Should -Be 'Organization.Read.All'
    $sharedRead[1].Alternatives[0].ApplicationRole | Should -Be 'LicenseAssignment.Read.All'
    Should -Invoke Invoke-GraphRestRequest -Exactly 4
  }

  It 'rejects a foreign continuation before sending a bearer to it' {
    $env:FUNCTION_REVIEW_FOREIGN_FIXTURE = '1'
    { & $review @binding } | Should -Throw '*does not match the exact Function identity*'
    Should -Invoke Invoke-GraphRestRequest -Exactly 3
  }

  It 'includes mail only when the setup explicitly requests it' {
    $result = & $review @binding -IncludeMailSend
    @($result.ReviewedOperations | Where-Object ApplicationRole -CEQ 'Mail.Send').Granted | Should -BeFalse
  }
}
