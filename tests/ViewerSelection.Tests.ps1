BeforeAll {
  $selector = Join-Path $PSScriptRoot '../scripts/Assert-FunctionViewerSelection.ps1'
  $infra = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../infra/main.json') -Raw | ConvertFrom-Json
}
Describe 'Opt-in Function report destinations' {
  It 'keeps all providers off for unset azd values' {
    { & $selector -AzdValues @{ INCLUDE_WEB_APP = ''; INCLUDE_CONTAINER_WEB_APP = ''; INCLUDE_STATIC_WEB_APP = '' } } |
      Should -Not -Throw
    foreach ($name in 'includeWebAppOption', 'includeContainerWebAppOption', 'includeStaticWebAppOption') {
      $infra.parameters.$name.defaultValue | Should -BeExactly 'false'
    }
  }
  It 'rejects conflicting opt-ins before resource selection' -ForEach @(
    @{ one = 'IncludeWebApp'; other = 'IncludeContainerWebApp' }
    @{ one = 'IncludeWebApp'; other = 'IncludeStaticWebApp' }
    @{ one = 'IncludeContainerWebApp'; other = 'IncludeStaticWebApp' }
  ) {
    $options = @{ $one = $true; $other = $true }
    { & $selector @options } | Should -Throw '*Choose only one*'
  }
  It 'rejects a saved Caddy and legacy App Service conflict' {
    { & $selector -AzdValues @{ INCLUDE_WEB_APP = 'true'; INCLUDE_CONTAINER_WEB_APP = 'true' } } |
      Should -Throw '*Choose only one*'
  }
  It 'rejects a malformed persisted opt-in' {
    { & $selector -AzdValues @{ INCLUDE_CONTAINER_WEB_APP = 'yes' } } | Should -Throw '*Invalid boolean*'
  }
}

Describe 'Caddy source guards' {
  It 'keeps the trusted SWA publisher separate from provisioning' {
    { & $selector -RejectStaticWebApp -AzdValues @{ INCLUDE_STATIC_WEB_APP = 'true' } } |
      Should -Throw '*separate trusted publisher*'
  }

  It 'rejects <shape> as a persisted Caddy selection' -ForEach @(
    @{ shape = 'a singleton array'; Value = @('true') }
    @{ shape = 'an empty array'; Value = @() }
    @{ shape = 'a boolean'; Value = $true }
  ) {
    { & $selector -AzdValues @{ INCLUDE_CONTAINER_WEB_APP = $Value } } |
      Should -Throw '*Invalid boolean*'
  }

  It 'rejects an unrelated worker tenant before loading the publisher modules' {
    $publisher = Join-Path $PSScriptRoot '../src/MaesterViewer/Publish-FunctionCaddyProjection.ps1'
    $arguments = @{
      ReportPath = 'unread.html'
      TemplatePath = 'unread-template.html'
      ProjectionAccount = 'projectionfixture'
      TenantId = '11111111-1111-4111-8111-111111111111'
      EnvironmentName = 'fixture'
      PrincipalId = '33333333-3333-4333-8333-333333333333'
      ClientId = '44444444-4444-4444-8444-444444444444'
      AzProfile = @{ Context = @{ Account = @{ Type = 'ManagedService' }; Tenant = @{ Id = '22222222-2222-4222-8222-222222222222' } } }
      RunId = [guid]::NewGuid()
      RunStartedAtUtc = [datetimeoffset]::UtcNow
    }
    { & $publisher @arguments } | Should -Throw '*did not match the running Function identity*'
  }
}
