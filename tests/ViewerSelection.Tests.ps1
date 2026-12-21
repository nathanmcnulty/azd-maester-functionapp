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
