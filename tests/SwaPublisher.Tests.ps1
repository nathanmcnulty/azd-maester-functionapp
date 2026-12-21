Describe 'Separate SWA publisher' -Skip:(-not $IsLinux) {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $viewer = Join-Path $root 'viewer'
    $node = (Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $pwsh = Join-Path $PSHOME 'pwsh'
    $fixture = Join-Path $TestDrive 'swa-fixture'
    $bin = New-Item -ItemType Directory -Path (Join-Path $fixture 'bin') -Force
    $projection = Join-Path $fixture 'projection.json'
    $approval = Join-Path $fixture 'approval.json'
    $bundle = Join-Path $fixture 'bundle'
    $calls = Join-Path $fixture 'calls.txt'
    $tenant = '11111111-1111-4111-8111-111111111111'
    $siteId = '/subscriptions/33333333-3333-4333-8333-333333333333/resourceGroups/fixture/providers/Microsoft.Web/staticSites/fixture'
    $application = '44444444-4444-4444-8444-444444444444'
    $identity = '55555555-5555-4555-8555-555555555555'
    $fixtureSource = @'
const fs = require('node:fs');
const [source, projection, approval, tenantId, siteResourceId, applicationClientId, federatedIdentityClientId] = process.argv.slice(1);
const { sha256, jsonBytes, configFor, sourceHashes } = require(source);
const policy = {tenantId, appRole: 'Report.Reader', siteRole: 'report_reader'};
const report = jsonBytes({schemaVersion:'1.0', tenantId, environmentId:'fixture', runId:'fixture-1',
  generation:1, title:'Fixture', sections:[{heading:'Results', rows:['Pass']}]});
fs.writeFileSync(projection, report);
fs.writeFileSync(approval, jsonBytes({schemaVersion:'1.0', target:{tenantId, siteResourceId,
  environment:'production', solutionEnvironmentId:'fixture', applicationClientId, federatedIdentityClientId},
  sourceHashes:sourceHashes(), configSha256:sha256(jsonBytes(configFor(tenantId))), policySha256:sha256(jsonBytes(policy)),
  projection:{byteLength:report.length, sha256:sha256(report), runId:'fixture-1', generation:1},
  previous:{generation:0, artifactSha256:null}}));
'@
    & $node -e $fixtureSource (Join-Path $viewer 'vendor/Azd.SwaReportViewer/prepare.cjs') $projection $approval $tenant $siteId $application $identity
    if ($LASTEXITCODE -ne 0) { throw 'Could not construct the offline SWA fixture.' }
    $digest = (Get-FileHash -LiteralPath $approval).Hash.ToLowerInvariant()
    $prepared = & $node (Join-Path $viewer 'prepare-swa-report.cjs') prepare $projection $approval $digest $bundle
    if ($LASTEXITCODE -ne 0) { throw 'SWA fixture preparation failed.' }
    $manifest = ($prepared | ConvertFrom-Json).manifestSha256
    $subscriptionReply = '{"id":"/subscriptions/33333333-3333-4333-8333-333333333333","subscriptionId":"33333333-3333-4333-8333-333333333333","tenantId":"11111111-1111-4111-8111-111111111111","displayName":"Fixture","state":"Enabled"}'
    $siteReply = '{"id":"/subscriptions/33333333-3333-4333-8333-333333333333/resourceGroups/fixture/providers/Microsoft.Web/staticSites/fixture","sku":{"name":"Standard"},"identity":{"userAssignedIdentities":{"fixture":{"clientId":"55555555-5555-4555-8555-555555555555"}}}}'
    $settingsReply = '{"clientId":"44444444-4444-4444-8444-444444444444","ficClientId":"55555555-5555-4555-8555-555555555555"}'
    @'
#!/bin/sh
set -eu
printf '%s
' "$1 $2 $3" >> "$SWA_TEST_CALLS"
case "$1 $2 $3" in
  'rest --method get')
    if test "${SWA_TEST_PREPROVISION:-}" = 'true'; then exit 77; fi
    if test "$(grep -c '^rest --method get$' "$SWA_TEST_CALLS")" = 2 && test -n "$SWA_TEST_FRESH_SUBSCRIPTION"; then
      printf '%s
' "$SWA_TEST_FRESH_SUBSCRIPTION"
    else
      printf '%s
' "$SWA_TEST_SUBSCRIPTION"
    fi;;
  'staticwebapp show --name') printf '%s
' "$SWA_TEST_SITE";;
  'staticwebapp appsettings list') printf '%s
' "$SWA_TEST_SETTINGS";;
  'staticwebapp secrets list') printf '%s
' 'synthetic-deployment-token';;
  *) exit 3;;
esac
'@ | Set-Content -LiteralPath (Join-Path $bin 'az')
    @'
#!/bin/sh
set -eu
test "$*" = 'version'
printf '%s\n' 'azd version' >> "$SWA_TEST_CALLS"
printf '%s\n' 'azd version 1.23.5'
'@ | Set-Content -LiteralPath (Join-Path $bin 'azd')
    @'
#!/bin/sh
set -eu
test "$SWA_CLI_DEPLOYMENT_TOKEN" = 'synthetic-deployment-token'
test "$#" = 16
test "$*" = 'deploy --env production --app-location ./app --output-location . --api-location ./api --api-language node --api-version 22 --swa-config-location ./app --no-use-keychain'
test -f ./app/staticwebapp.config.json
test -f ./api/GetRoles/index.cjs
test "$(stat -c '%a' .)" = 700
test "$(stat -c '%a' ./api/GetRoles)" = 755
test "$(stat -c '%a' ./api/host.json)" = 644
test "$(stat -c '%a' ./api/GetRoles/index.cjs)" = 644
printf '%s\n' 'swa submission' >> "$SWA_TEST_CALLS"
printf '%s\n' "$SWA_CLI_DEPLOYMENT_TOKEN"
'@ | Set-Content -LiteralPath (Join-Path $bin 'swa')
    & chmod 700 (Join-Path $bin 'az') (Join-Path $bin 'azd') (Join-Path $bin 'swa')

    function Invoke-TestSwaPublisher {
      param([switch]$Enabled, [switch]$Simulate, [switch]$LegacyViewer, [string]$TargetId = $siteId,
        [string]$ScopeResponse = $subscriptionReply, [string]$SiteResponse = $siteReply,
        [string]$SettingsResponse = $settingsReply, [string]$FreshScopeResponse = '')
      $previousPath = $env:PATH
      $previousLog = $env:SWA_TEST_CALLS
      $previousWebApp = $env:INCLUDE_WEB_APP
      $previousContainerWebApp = $env:INCLUDE_CONTAINER_WEB_APP
      $responses = @{
        SWA_TEST_SUBSCRIPTION = $ScopeResponse
        SWA_TEST_SITE = $SiteResponse
        SWA_TEST_SETTINGS = $SettingsResponse
        SWA_TEST_FRESH_SUBSCRIPTION = $FreshScopeResponse
      }
      $previousResponses = @{}
      try {
        foreach ($key in $responses.Keys) {
          $previousResponses[$key] = [Environment]::GetEnvironmentVariable($key)
          [Environment]::SetEnvironmentVariable($key, $responses[$key])
        }
        $env:PATH = "$($bin.FullName):$previousPath"
        $env:SWA_TEST_CALLS = $calls
        $env:INCLUDE_WEB_APP = if ($LegacyViewer) { 'true' } else { 'false' }
        $env:INCLUDE_CONTAINER_WEB_APP = 'false'
        $args = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $viewer 'Publish-SwaReportBundle.ps1'),
          '-BundlePath', $bundle, '-ManifestSha256', $manifest, '-SiteResourceId', $TargetId, '-TenantId', $tenant)
        if ($Enabled) { $args += '-IncludeStaticWebApp' }
        if ($Simulate) { $args += '-WhatIf' }
        $result = & $pwsh @args 2>&1
        @{ ExitCode = $LASTEXITCODE; Output = ($result -join "`n"); Calls = @(Get-Content -LiteralPath $calls -ErrorAction Ignore) }
      }
      finally {
        foreach ($key in $previousResponses.Keys) {
          [Environment]::SetEnvironmentVariable($key, $previousResponses[$key])
        }
        $env:PATH = $previousPath
        $env:SWA_TEST_CALLS = $previousLog
        $env:INCLUDE_WEB_APP = $previousWebApp
        $env:INCLUDE_CONTAINER_WEB_APP = $previousContainerWebApp
      }
    }
  }
  BeforeEach { Remove-Item -LiteralPath $calls -Force -ErrorAction Ignore }

  It 'requires explicit publication opt-in before Azure reads' {
    $result = Invoke-TestSwaPublisher
    $result.ExitCode | Should -Not -Be 0
    $result.Output | Should -Match 'requires explicit'
    $result.Calls.Count | Should -Be 0
  }
  It 'refuses conflicting viewer selection before Azure reads' {
    $result = Invoke-TestSwaPublisher -Enabled -LegacyViewer
    $result.ExitCode | Should -Not -Be 0
    $result.Output | Should -Match 'other viewer destinations'
    $result.Calls.Count | Should -Be 0
  }
  It 'rejects a different installed site before any Azure read' {
    $result = Invoke-TestSwaPublisher -Enabled -TargetId ($siteId.Replace('staticSites/fixture', 'staticSites/foreign'))
    $result.ExitCode | Should -Not -Be 0
    $result.Output | Should -Match 'did not match'
    $result.Calls.Count | Should -Be 0
  }
  It 'keeps WhatIf read-only through target verification' {
    $result = Invoke-TestSwaPublisher -Enabled -Simulate
    $result.ExitCode | Should -Be 0 -Because $result.Output
    $result.Calls | Should -Not -Contain 'staticwebapp secrets list'
    $result.Calls | Should -Not -Contain 'swa submission'
  }
  It 'submits the fixed approved bundle once and suppresses child output' {
    $result = Invoke-TestSwaPublisher -Enabled
    $result.ExitCode | Should -Be 0 -Because $result.Output
    $result.Output | Should -Match 'Submitted'
    $result.Output | Should -Not -Match 'synthetic-deployment-token'
    $result.Output | Should -Not -Match 'VoidTaskResult'
    @($result.Calls.Where({ $_ -ceq 'swa submission' })).Count | Should -Be 1
    [IO.File]::GetUnixFileMode((Join-Path $bundle 'api/host.json')) |
      Should -Be ([IO.UnixFileMode]'UserRead,UserWrite')
  }

  It 'keeps <Selection> guarded at the real Function preprovision entry point' -ForEach @(
    @{ Selection = 'SWA selected alone'; Swa = 'true'; Legacy = 'false'; ErrorText = 'separate trusted publisher'; ReachesArm = $false }
    @{ Selection = 'both SWA and App Service selected'; Swa = 'true'; Legacy = 'true'; ErrorText = 'Select only one Maester report viewer'; ReachesArm = $false }
    @{ Selection = 'both SWA and Container selected'; Swa = 'true'; Container = 'true'; ErrorText = 'Select only one Maester report viewer'; ReachesArm = $false }
    @{ Selection = 'an empty SWA value'; Swa = ''; Legacy = 'true'; ErrorText = 'INCLUDE_STATIC_WEB_APP must be true or false'; ReachesArm = $false }
    @{ Selection = 'a malformed SWA value'; Swa = 'yes'; Legacy = 'true'; ErrorText = 'INCLUDE_STATIC_WEB_APP must be true or false'; ReachesArm = $false }
    @{ Selection = 'App Service selected and SWA disabled'; Swa = 'false'; Legacy = 'true'; ErrorText = 'Unable to read current ARM metadata'; ReachesArm = $true }
    @{ Selection = 'App Service selected and SWA unset'; Swa = $null; Legacy = 'true'; ErrorText = 'Unable to read current ARM metadata'; ReachesArm = $true }
  ) {
    $isolated = @{
      PATH = "$($bin.FullName):$env:PATH"
      SWA_TEST_CALLS = $calls
      SWA_TEST_PREPROVISION = 'true'
      INCLUDE_STATIC_WEB_APP = $Swa
      INCLUDE_WEB_APP = $Legacy
      INCLUDE_CONTAINER_WEB_APP = $Container
    }
    $original = @{}
    try {
      foreach ($key in $isolated.Keys) {
        $original[$key] = [Environment]::GetEnvironmentVariable($key)
        Set-Item -LiteralPath "Env:$key" -Value $isolated[$key]
      }
      $preprovision = Join-Path $root 'scripts/Run-AzdPreProvision.ps1'
      $result = & $pwsh -NoProfile -NonInteractive -File $preprovision -SubscriptionId '33333333-3333-4333-8333-333333333333' -TenantId $tenant 2>&1
      $LASTEXITCODE | Should -Not -Be 0
      ($result -join "`n") | Should -Match $ErrorText
      $trace = @(Get-Content -LiteralPath $calls -ErrorAction Ignore)
      if ($ReachesArm) {
        ($trace -join ', ') | Should -Be 'azd version, rest --method get'
      }
      else {
        $trace.Count | Should -Be 0
      }
    }
    finally {
      foreach ($key in $isolated.Keys) { Set-Item -LiteralPath "Env:$key" -Value $original[$key] }
    }
  }
  It 'rejects <Shape> for <Field> before requesting the site credential or invoking SWA' -ForEach @(
    foreach ($field in 'subscriptionId','tenantId','state','siteId','skuName','identityClientId','clientId','ficClientId') {
      foreach ($shape in 'empty array','matching singleton','mixed array','null','boolean') {
        @{ Field = $field; Shape = $shape }
      }
    }
  ) {
    $sub = $subscriptionReply | ConvertFrom-Json -AsHashtable
    $site = $siteReply | ConvertFrom-Json -AsHashtable
    $settings = $settingsReply | ConvertFrom-Json -AsHashtable
    $container, $key = switch ($Field) {
      'siteId' { $site; 'id' }
      'skuName' { $site.sku; 'name' }
      'identityClientId' { $site.identity.userAssignedIdentities.fixture; 'clientId' }
      { $_ -in @('clientId','ficClientId') } { $settings; $Field }
      default { $sub; $Field }
    }
    $original = $container[$key]
    switch ($Shape) {
      'empty array' { $container[$key] = @() }
      'matching singleton' { $container[$key] = @($original) }
      'mixed array' { $container[$key] = @($original, 'foreign') }
      'null' { $container[$key] = $null }
      'boolean' { $container[$key] = $true }
    }
    $result = Invoke-TestSwaPublisher -Enabled -ScopeResponse ($sub | ConvertTo-Json -Compress) `
      -SiteResponse ($site | ConvertTo-Json -Depth 8 -Compress) -SettingsResponse ($settings | ConvertTo-Json -Compress)
    $result.ExitCode | Should -Not -Be 0
    $result.Calls | Should -Not -Contain 'staticwebapp secrets list'
    $result.Calls | Should -Not -Contain 'swa submission'
    (& $node (Join-Path $viewer 'prepare-swa-report.cjs') verify $bundle $manifest | ConvertFrom-Json).manifestSha256 | Should -BeExactly $manifest
  }

  It 'revalidates the type and state of the subscription before fetching the credential' {
    $sub = $subscriptionReply | ConvertFrom-Json -AsHashtable
    $sub.state = @('Enabled','Disabled')
    $result = Invoke-TestSwaPublisher -Enabled -FreshScopeResponse ($sub | ConvertTo-Json -Compress)
    $result.ExitCode | Should -Not -Be 0
    @($result.Calls | Where-Object { $_ -ceq 'rest --method get' }).Count | Should -Be 2
    $result.Calls | Should -Not -Contain 'staticwebapp secrets list'
    $result.Calls | Should -Not -Contain 'swa submission'
  }

}
