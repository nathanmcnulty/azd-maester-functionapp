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
    @'
#!/bin/sh
set -eu
printf '%s\n' "$1 $2 $3" >> "$SWA_TEST_CALLS"
case "$1 $2 $3" in
  'rest --method get')
    printf '%s\n' '{"id":"/subscriptions/33333333-3333-4333-8333-333333333333","subscriptionId":"33333333-3333-4333-8333-333333333333","tenantId":"11111111-1111-4111-8111-111111111111","displayName":"Fixture","state":"Enabled"}';;
  'staticwebapp show --name')
    printf '%s\n' '{"id":"/subscriptions/33333333-3333-4333-8333-333333333333/resourceGroups/fixture/providers/Microsoft.Web/staticSites/fixture","sku":{"name":"Standard"},"identity":{"userAssignedIdentities":{"fixture":{"clientId":"55555555-5555-4555-8555-555555555555"}}}}';;
  'staticwebapp appsettings list')
    printf '%s\n' '{"clientId":"44444444-4444-4444-8444-444444444444","ficClientId":"55555555-5555-4555-8555-555555555555"}';;
  'staticwebapp secrets list')
    printf '%s\n' 'synthetic-deployment-token';;
  *) exit 3;;
esac
'@ | Set-Content -LiteralPath (Join-Path $bin 'az')
    @'
#!/bin/sh
set -eu
test "$SWA_CLI_DEPLOYMENT_TOKEN" = 'synthetic-deployment-token'
test "$#" = 13
test "$*" = 'deploy --env production --app-location ./app --output-location . --api-location ./api --swa-config-location ./app --no-use-keychain --yes'
test -f ./app/staticwebapp.config.json
test -f ./api/GetRoles/index.cjs
printf '%s\n' 'swa submission' >> "$SWA_TEST_CALLS"
printf '%s\n' "$SWA_CLI_DEPLOYMENT_TOKEN"
'@ | Set-Content -LiteralPath (Join-Path $bin 'swa')
    & chmod 700 (Join-Path $bin 'az') (Join-Path $bin 'swa')

    function Invoke-TestSwaPublisher {
      param([switch]$Enabled, [switch]$Simulate, [switch]$LegacyViewer, [string]$TargetId = $siteId)
      $previousPath = $env:PATH
      $previousLog = $env:SWA_TEST_CALLS
      $previousWebApp = $env:INCLUDE_WEB_APP
      $previousContainerWebApp = $env:INCLUDE_CONTAINER_WEB_APP
      try {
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
    @($result.Calls.Where({ $_ -ceq 'swa submission' })).Count | Should -Be 1
  }
}
