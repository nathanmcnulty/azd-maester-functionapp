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

Describe 'Active viewer choices before shared wizard writes' {
  BeforeEach {
    $previous = @{}
    foreach ($key in 'AZURE_ENV_NAME','INCLUDE_WEB_APP','INCLUDE_CONTAINER_WEB_APP','INCLUDE_STATIC_WEB_APP','CI','AZD_NON_INTERACTIVE') {
      $previous[$key] = [Environment]::GetEnvironmentVariable($key)
      Remove-Item -LiteralPath "Env:$key" -ErrorAction Ignore
    }
    $env:AZURE_ENV_NAME = 'fixture'
    $calls = [Collections.Generic.List[string]]::new()
    $values = @{ AZURE_ENV_NAME = 'fixture'; INCLUDE_CONTAINER_WEB_APP = 'true' }
    function azd {
      $calls.Add(($args -join ' '))
      if (($args -join ' ') -cne 'env get-values --output json') { throw 'Unexpected wizard operation.' }
      $global:LASTEXITCODE = 0
      $values | ConvertTo-Json -Compress
    }
  }
  AfterEach {
    foreach ($key in $previous.Keys) { Set-Item -LiteralPath "Env:$key" -Value $previous[$key] }
  }

  It 'rejects a saved conflict before <_> can write' -ForEach @('PreUp','PreProvision') {
    $hook = $_
    $values.INCLUDE_WEB_APP = 'true'
    $env:AZD_NON_INTERACTIVE = 'true'
    { & "$PSScriptRoot/../scripts/Run-Azd$hook.ps1" } | Should -Throw '*Choose only one*'
    ($calls -join ',') | Should -BeExactly 'env get-values --output json'
  }

  It 'rejects a process opt-in masked by a saved false before preprovision' {
    $values.INCLUDE_WEB_APP = 'false'
    $env:INCLUDE_WEB_APP = 'true'
    { & "$PSScriptRoot/../scripts/Run-AzdPreProvision.ps1" } | Should -Throw '*Choose only one*'
    ($calls -join ',') | Should -BeExactly 'env get-values --output json'
  }

  It 'refuses a different active wizard environment before preprovision' {
    $values.AZURE_ENV_NAME = 'Fixture'
    { & "$PSScriptRoot/../scripts/Run-AzdPreProvision.ps1" } | Should -Throw '*Cannot verify viewer choices*'
    ($calls -join ',') | Should -BeExactly 'env get-values --output json'
  }

  It 'refuses a malformed saved value before preprovision' {
    $values.INCLUDE_CONTAINER_WEB_APP = @('true')
    { & "$PSScriptRoot/../scripts/Run-AzdPreProvision.ps1" } | Should -Throw '*Cannot verify viewer choices*'
    ($calls -join ',') | Should -BeExactly 'env get-values --output json'
  }

  It 'rejects an array instead of an azd environment object' {
    function azd { $global:LASTEXITCODE = 0; '[{"AZURE_ENV_NAME":"fixture"}]' }
    { & $selector -CheckWizard } | Should -Throw '*Cannot verify viewer choices*'
  }

  It 'refuses a failed read even when azd produced a valid object' {
    function azd { $global:LASTEXITCODE = 1; '{"AZURE_ENV_NAME":"fixture"}' }
    { & $selector -CheckWizard } | Should -Throw '*Cannot verify viewer choices*'
  }

  It 'allows Caddy alone with noninteractive saved choices' {
    $env:AZD_NON_INTERACTIVE = 'true'
    $values.INCLUDE_WEB_APP = 'false'
    { & $selector -CheckWizard -RejectStaticWebApp } | Should -Not -Throw
  }
}

Describe 'Caddy selection inside the pinned Function wizard' {
  BeforeAll {
    $fixture = Join-Path $TestDrive 'wizard'
    $hooks = Join-Path $fixture 'vendor/Azd.MaesterHooks'
    $null = New-Item -ItemType Directory -Path $hooks -Force
    foreach ($file in 'Run-AzdPreProvision.ps1','Assert-FunctionViewerSelection.ps1') {
      Copy-Item "$PSScriptRoot/../scripts/$file" $fixture
    }
    foreach ($file in 'Maester-UpWizard.psm1','Maester-SetupHelpers.psm1','Maester-Helpers.psm1') {
      Copy-Item "$PSScriptRoot/../scripts/vendor/Azd.MaesterHooks/$file" $hooks
    }
    # Replace the provider checks with a caller of the unchanged wizard.
    @'
$wizard = Import-Module "$PSScriptRoot/Maester-UpWizard.psm1" -Force -PassThru
function Invoke-MaesterPreProvision {
  param($SolutionName, $SubscriptionId, $TenantId, $Location)
  & $wizard {
    function Test-InteractiveWizard { return $env:TEST_APP_ANSWER -ne 'noninteractive' }
    function Read-Host {
      if ($args[0].StartsWith('Include Web App?')) { return $env:TEST_APP_ANSWER }
      if ($args[0].StartsWith('Include Exchange?')) { return 'yes' }
      if ($args[0].StartsWith('Mail recipient')) { return '' }
      return 'no'
    }
    function azd {
      $global:LASTEXITCODE = 0
      if ($args[1] -eq 'get-values') { return $env:TEST_VIEWER_JSON }
      if ($args[1] -ne 'set') { throw 'Unexpected wizard command.' }
      Add-Content $env:TEST_VIEWER_WRITES "$($args[2])=$($args[3])"
    }
    Invoke-MaesterUpWizard -SolutionName function-app -SubscriptionId fixture
  }
}
Export-ModuleMember -Function Invoke-MaesterPreProvision
'@ | Set-Content "$hooks/Maester-PreProvision.psm1"
  }

  It 'checks the real wizard (<_>) before persisting choices' -ForEach @('yes','no','noninteractive') {
    $answer = $_
    $saved = @{}
    try {
      foreach ($key in 'AZURE_ENV_NAME','INCLUDE_WEB_APP','INCLUDE_CONTAINER_WEB_APP','INCLUDE_STATIC_WEB_APP',
          'TEST_APP_ANSWER','TEST_VIEWER_JSON','TEST_VIEWER_WRITES') {
        $saved[$key] = [Environment]::GetEnvironmentVariable($key)
        Remove-Item -LiteralPath "Env:$key" -ErrorAction Ignore
      }
      $env:TEST_APP_ANSWER = $answer
      $env:TEST_VIEWER_JSON = '{"AZURE_ENV_NAME":"fixture","INCLUDE_CONTAINER_WEB_APP":"true"}'
      $env:TEST_VIEWER_WRITES = Join-Path $fixture "writes-$answer"
      function azd { $global:LASTEXITCODE = 0; $env:TEST_VIEWER_JSON }
      if ($answer -eq 'yes') {
        { & "$fixture/Run-AzdPreProvision.ps1" } | Should -Throw '*Disable Caddy*'
        Test-Path $env:TEST_VIEWER_WRITES | Should -BeFalse
      }
      else {
        & "$fixture/Run-AzdPreProvision.ps1"
        $writes = Get-Content $env:TEST_VIEWER_WRITES
        $writes | Should -Contain 'INCLUDE_WEB_APP=false'
        if ($answer -eq 'no') { $writes | Should -Contain 'INCLUDE_EXCHANGE=true' }
        else { $writes | Should -Contain 'INCLUDE_EXCHANGE=false' }
      }
    }
    finally {
      foreach ($key in $saved.Keys) { Set-Item -LiteralPath "Env:$key" -Value $saved[$key] }
    }
  }
}
