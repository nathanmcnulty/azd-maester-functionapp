Describe 'Separate SWA publisher' -Skip:(-not $IsLinux) {
  BeforeAll {
    $root = Split-Path $PSScriptRoot -Parent
    $viewer = Join-Path $root 'viewer'
    $node = (Get-Command node -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
    $pwsh = Join-Path $PSHOME 'pwsh'
    $fixture = Join-Path $TestDrive 'swa-fixture'
    $stateDirectory = Join-Path $fixture 'publication-state'
    $authorityPath = Join-Path $fixture 'authority.json'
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
const [source, projection, approval, tenantId, siteResourceId, applicationClientId, federatedIdentityClientId,
  previousDigest, suffix, previousGeneration, title] = process.argv.slice(1);
const { sha256, jsonBytes, configFor, sourceHashes } = require(source);
const policy = {tenantId, appRole: 'Report.Reader', siteRole: 'report_reader'};
const generation = previousDigest ? Number(previousGeneration || 1) + 1 : 1;
const runId = 'fixture-' + generation + (suffix || '');
const report = jsonBytes({schemaVersion:'1.0', tenantId, environmentId:'fixture', runId,
  generation, title:title || 'Fixture', sections:[{heading:'Results', rows:['Pass']}]});
fs.writeFileSync(projection, report);
fs.writeFileSync(approval, jsonBytes({schemaVersion:'1.0', target:{tenantId, siteResourceId,
  environment:'production', solutionEnvironmentId:'fixture', applicationClientId, federatedIdentityClientId},
  sourceHashes:sourceHashes(), configSha256:sha256(jsonBytes(configFor(tenantId))), policySha256:sha256(jsonBytes(policy)),
  projection:{byteLength:report.length, sha256:sha256(report), runId, generation},
  previous:{generation:generation-1, artifactSha256:previousDigest || null}}));
'@
    & $node -e $fixtureSource (Join-Path $viewer 'vendor/Azd.SwaReportViewer/prepare.cjs') $projection $approval $tenant $siteId $application $identity
    if ($LASTEXITCODE -ne 0) { throw 'Could not construct the offline SWA fixture.' }
    $digest = (Get-FileHash -LiteralPath $approval).Hash.ToLowerInvariant()
    $prepared = & $node (Join-Path $viewer 'prepare-swa-report.cjs') prepare $projection $approval $digest $bundle
    if ($LASTEXITCODE -ne 0) { throw 'SWA fixture preparation failed.' }
    $manifest = ($prepared | ConvertFrom-Json).manifestSha256
    $nextProjection = Join-Path $fixture 'next-projection.json'
    $nextApproval = Join-Path $fixture 'next-approval.json'
    $nextBundle = Join-Path $fixture 'next-bundle'
    $canonical = Join-Path $viewer 'vendor/Azd.SwaReportViewer/prepare.cjs'
    & $node -e $fixtureSource $canonical $nextProjection $nextApproval $tenant $siteId $application $identity $manifest '' '1' 'New report'
    if ($LASTEXITCODE -ne 0) { throw 'Could not construct the successor SWA fixture.' }
    $nextApprovalDigest = (Get-FileHash -LiteralPath $nextApproval).Hash.ToLowerInvariant()
    $nextPrepared = & $node (Join-Path $viewer 'prepare-swa-report.cjs') prepare $nextProjection $nextApproval $nextApprovalDigest $nextBundle
    if ($LASTEXITCODE -ne 0) { throw 'Successor SWA fixture preparation failed.' }
    $nextManifest = ($nextPrepared | ConvertFrom-Json).manifestSha256
    $alternateBundle = Join-Path $fixture 'alternate-bundle'
    $alternateProjection = Join-Path $fixture 'alternate-projection.json'
    $alternateApproval = Join-Path $fixture 'alternate-approval.json'
    & $node -e $fixtureSource $canonical $alternateProjection $alternateApproval $tenant $siteId $application $identity '' '-alternate'
    if ($LASTEXITCODE -ne 0) { throw 'Could not construct the alternate SWA fixture.' }
    $alternateApprovalDigest = (Get-FileHash -LiteralPath $alternateApproval).Hash.ToLowerInvariant()
    $alternatePrepared = & $node (Join-Path $viewer 'prepare-swa-report.cjs') prepare $alternateProjection $alternateApproval $alternateApprovalDigest $alternateBundle
    if ($LASTEXITCODE -ne 0) { throw 'Alternate SWA fixture preparation failed.' }
    $alternateManifest = ($alternatePrepared | ConvertFrom-Json).manifestSha256
    $restoreBundle = Join-Path $fixture 'restore-bundle'
    $restoreProjection = Join-Path $fixture 'restore-projection.json'
    $restoreApproval = Join-Path $fixture 'restore-approval.json'
    & $node -e $fixtureSource $canonical $restoreProjection $restoreApproval $tenant $siteId $application $identity $nextManifest '-restored' '2'
    if ($LASTEXITCODE -ne 0) { throw 'Could not construct the restored SWA fixture.' }
    $restoreDigest = (Get-FileHash -LiteralPath $restoreApproval).Hash.ToLowerInvariant()
    $restorePrepared = & $node (Join-Path $viewer 'prepare-swa-report.cjs') prepare $restoreProjection $restoreApproval $restoreDigest $restoreBundle
    if ($LASTEXITCODE -ne 0) { throw 'Restored SWA fixture preparation failed.' }
    $restoreManifest = ($restorePrepared | ConvertFrom-Json).manifestSha256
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
if test "$*" = 'env get-values --output json'; then
  echo 'azd env get-values' >> "$SWA_TEST_CALLS"
  echo "$SWA_TEST_VALUES"
  exit 0
fi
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
if test -n "${SWA_TEST_HOLD:-}"; then
  attempts=0
  until test -f "$SWA_TEST_HOLD"; do
    attempts=$((attempts + 1))
    test "$attempts" -lt 400 || exit 43
    sleep 0.05
  done
fi
if test "${SWA_TEST_UNCERTAIN:-}" = 'true'; then exit 42; fi
printf '%s\n' "$SWA_CLI_DEPLOYMENT_TOKEN"
'@ | Set-Content -LiteralPath (Join-Path $bin 'swa')
    & chmod 700 (Join-Path $bin 'az') (Join-Path $bin 'azd') (Join-Path $bin 'swa')

    function Invoke-TestSwaPublisher {
      param([switch]$Enabled, [switch]$Simulate, [switch]$LegacyViewer, [switch]$Uncertain, [switch]$NoState,
        [switch]$NextGeneration, [switch]$Alternate, [switch]$Restore, [switch]$NoInitialize,
        [string]$RestoreProjectionPath = $projection, [string]$JournalPath = $stateDirectory,
        [string]$Hold, [string]$TargetId = $siteId,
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
        SWA_TEST_UNCERTAIN = $Uncertain.IsPresent.ToString().ToLowerInvariant()
        SWA_TEST_HOLD = $Hold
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
        $selectedBundle = $bundle
        $selectedManifest = $manifest
        if ($NextGeneration) {
          $selectedBundle = $nextBundle
          $selectedManifest = $nextManifest
        }
        elseif ($Alternate) {
          $selectedBundle = $alternateBundle
          $selectedManifest = $alternateManifest
        }
        elseif ($Restore) {
          $selectedBundle = $restoreBundle
          $selectedManifest = $restoreManifest
        }
        $args = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $viewer 'Publish-SwaReportBundle.ps1'),
          '-BundlePath', $selectedBundle, '-ManifestSha256', $selectedManifest, '-SiteResourceId', $TargetId, '-TenantId', $tenant)
        if ($NextGeneration) { $args += @('-PreviousBundlePath', $bundle) }
        if ($Restore) {
          $args += @('-PreviousBundlePath', $nextBundle, '-RetainedBundlePath', $bundle, '-RetainedProjectionPath', $RestoreProjectionPath)
        }
        if (-not $NoState) {
          $authorityDigest = (Get-FileHash -LiteralPath $authorityPath).Hash.ToLowerInvariant()
          $args += @('-StateDirectory', $JournalPath, '-AuthorityPath', $authorityPath, '-AuthoritySha256', $authorityDigest)
          if (-not $NoInitialize -and $Enabled -and -not $Simulate -and -not (Test-Path -LiteralPath (Join-Path $stateDirectory 'publication.lock'))) {
            & (Join-Path $viewer 'Resolve-SwaPublication.ps1') -InitializeState -StateDirectory $stateDirectory `
              -AuthorityPath $authorityPath -AuthoritySha256 $authorityDigest | Out-Null
          }
        }
        if ($Enabled) { $args += '-IncludeStaticWebApp' }
        if ($Simulate) { $args += '-WhatIf' }
        if ($Hold) {
          $start = [Diagnostics.ProcessStartInfo]::new($pwsh)
          $start.UseShellExecute = $false
          $start.RedirectStandardOutput = $true
          $start.RedirectStandardError = $true
          foreach ($argument in $args) { $start.ArgumentList.Add($argument) }
          return [Diagnostics.Process]::Start($start)
        }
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

    function Get-TestJournal {
      Get-Content -LiteralPath (Join-Path $stateDirectory 'publication.json') -Raw | ConvertFrom-Json -AsHashtable
    }

    function New-TestReconciliation {
      param([string]$Outcome, $Active, [bool]$Settled = $true)
      $state = Get-TestJournal
      [ordered]@{
        schemaVersion = '1.0'; target = $state.target; attemptId = $state.attempt.id
        manifestSha256 = $state.attempt.manifestSha256; generation = $state.attempt.generation
        retainedManifestSha256 = $state.attempt.retainedManifestSha256
        outcome = $Outcome; observationReference = 'offline-observation'; settled = $Settled; active = $Active
      }
    }

    function Invoke-TestReconciliation {
      param($Evidence, [string]$Digest)
      $path = Join-Path $fixture 'reconciliation.json'
      ConvertTo-Json -InputObject $Evidence -Depth 8 | Set-Content -LiteralPath $path
      if (-not $Digest) { $Digest = (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() }
      $authorityDigest = (Get-FileHash -LiteralPath $authorityPath).Hash.ToLowerInvariant()
      $result = & $pwsh -NoProfile -NonInteractive -File (Join-Path $viewer 'Resolve-SwaPublication.ps1') `
        -StateDirectory $stateDirectory -AuthorityPath $authorityPath -AuthoritySha256 $authorityDigest `
        -EvidencePath $path -EvidenceSha256 $Digest 2>&1
      @{ ExitCode = $LASTEXITCODE; Output = ($result -join "`n") }
    }
  }
  BeforeEach {
    Remove-Item -LiteralPath $calls -Force -ErrorAction Ignore
    if (Test-Path -LiteralPath $stateDirectory) { Remove-Item -LiteralPath $stateDirectory -Recurse -Force }
    [IO.Directory]::CreateDirectory($stateDirectory, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute') | Out-Null
    [ordered]@{
      schemaVersion = '1.0'; stateDirectory = $stateDirectory; empty = $true; settled = $true
      observationReference = 'offline-empty-site'
      target = [ordered]@{
        siteResourceId = $siteId; tenantId = $tenant; environment = 'production'; solutionEnvironmentId = 'fixture'
        applicationClientId = $application; federatedIdentityClientId = $identity
      }
    } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $authorityPath
  }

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
    $result = Invoke-TestSwaPublisher -Enabled -Simulate -NoState
    $result.ExitCode | Should -Be 0 -Because $result.Output
    $result.Calls | Should -Not -Contain 'staticwebapp secrets list'
    $result.Calls | Should -Not -Contain 'swa submission'
    @(Get-ChildItem -LiteralPath $stateDirectory -Force).Count | Should -Be 0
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

  It 'requires durable state before any provider call' {
    $result = Invoke-TestSwaPublisher -Enabled -NoState
    $result.ExitCode | Should -Not -Be 0
    $result.Output | Should -Match 'requires the authoritative private'
    $result.Calls.Count | Should -Be 0
  }

  It 'initializes only out of band from exact empty-site authority evidence' {
    $result = Invoke-TestSwaPublisher -Enabled -NoInitialize
    $result.ExitCode | Should -Not -Be 0
    $result.Calls.Count | Should -Be 0
    $authority = Get-Content -LiteralPath $authorityPath -Raw | ConvertFrom-Json -AsHashtable
    $authority.settled = $false
    $authority | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $authorityPath
    $digest = (Get-FileHash -LiteralPath $authorityPath).Hash.ToLowerInvariant()
    { & (Join-Path $viewer 'Resolve-SwaPublication.ps1') -InitializeState -StateDirectory $stateDirectory `
        -AuthorityPath $authorityPath -AuthoritySha256 $digest } | Should -Throw '*independently observed empty, settled site*'
    @(Get-ChildItem -LiteralPath $stateDirectory -Force).Count | Should -Be 0
  }

  It 'blocks a fresh process after a failed submission until exact not-applied reconciliation' {
    $first = Invoke-TestSwaPublisher -Enabled -Uncertain
    $first.ExitCode | Should -Not -Be 0
    $first.Output | Should -Match 'SWA publication failed'
    $state = Get-TestJournal
    $state.attempt.status | Should -BeExactly 'pending'
    $state.attempt.manifestSha256 | Should -BeExactly $manifest
    $state.attempt.generation | Should -Be 1

    $second = Invoke-TestSwaPublisher -Enabled
    $second.ExitCode | Should -Not -Be 0
    $second.Output | Should -Match 'pending attempt'
    $second.Calls | Should -Be $first.Calls
    $wrongDirectory = Join-Path $fixture 'second-store'
    [IO.Directory]::CreateDirectory($wrongDirectory, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute') | Out-Null
    $misconfigured = Invoke-TestSwaPublisher -Enabled -JournalPath $wrongDirectory
    $misconfigured.ExitCode | Should -Not -Be 0
    $misconfigured.Output | Should -Match 'exact canonical state directory'
    $misconfigured.Calls | Should -Be $first.Calls
    $authorityDigest = (Get-FileHash -LiteralPath $authorityPath).Hash.ToLowerInvariant()
    { & (Join-Path $viewer 'Resolve-SwaPublication.ps1') -InitializeState -StateDirectory $stateDirectory `
        -AuthorityPath $authorityPath -AuthoritySha256 $authorityDigest } | Should -Throw '*cannot replace it*'

    $wrong = New-TestReconciliation notApplied $null -Settled $false
    (Invoke-TestReconciliation $wrong).ExitCode | Should -Not -Be 0
    (Get-TestJournal).attempt.status | Should -BeExactly 'pending'
    $evidence = New-TestReconciliation notApplied $null
    (Invoke-TestReconciliation $evidence -Digest ('0' * 64)).ExitCode | Should -Not -Be 0
    $resolved = Invoke-TestReconciliation $evidence
    $resolved.ExitCode | Should -Be 0 -Because $resolved.Output
    (Get-TestJournal).attempt.status | Should -BeExactly 'retry'

    $different = Invoke-TestSwaPublisher -Enabled -Alternate
    $different.ExitCode | Should -Not -Be 0
    $different.Output | Should -Match 'only the exact pending bundle'
    $different.Calls | Should -Be $first.Calls

    $retry = Invoke-TestSwaPublisher -Enabled
    $retry.ExitCode | Should -Be 0 -Because $retry.Output
    @($retry.Calls.Where({ $_ -ceq 'staticwebapp secrets list' })).Count | Should -Be 2
    @($retry.Calls.Where({ $_ -ceq 'swa submission' })).Count | Should -Be 2
    (Get-TestJournal).attempt.id | Should -Not -Be $state.attempt.id
    (Invoke-TestReconciliation $evidence).ExitCode | Should -Not -Be 0
  }

  It 'requires exact applied evidence before it allows a new generation' {
    $first = Invoke-TestSwaPublisher -Enabled
    $first.ExitCode | Should -Be 0 -Because $first.Output
    $before = (Get-TestJournal).attempt
    $early = Invoke-TestSwaPublisher -Enabled -NextGeneration
    $early.ExitCode | Should -Not -Be 0
    $early.Calls | Should -Be $first.Calls

    $active = [ordered]@{ generation = 1; manifestSha256 = $manifest; deploymentId = 'default' }
    (Invoke-TestReconciliation (New-TestReconciliation applied $active)).ExitCode | Should -Not -Be 0
    $active.deploymentId = 'offline-deployment-1'
    $resolved = Invoke-TestReconciliation (New-TestReconciliation applied $active)
    $resolved.ExitCode | Should -Be 0 -Because $resolved.Output
    (Get-TestJournal).active.manifestSha256 | Should -BeExactly $manifest

    $stale = Invoke-TestSwaPublisher -Enabled
    $stale.ExitCode | Should -Not -Be 0
    $stale.Output | Should -Match 'not the next generation'
    $stale.Calls | Should -Be $first.Calls

    $next = Invoke-TestSwaPublisher -Enabled -NextGeneration
    $next.ExitCode | Should -Be 0 -Because $next.Output
    $state = Get-TestJournal
    $state.attempt.id | Should -Not -Be $before.id
    $state.attempt.manifestSha256 | Should -BeExactly $nextManifest
    $state.attempt.generation | Should -Be 2
    $state.active.deploymentId | Should -BeExactly 'offline-deployment-1'
    @($next.Calls.Where({ $_ -ceq 'swa submission' })).Count | Should -Be 2
    $nextActive = [ordered]@{ generation = 2; manifestSha256 = $nextManifest; deploymentId = 'offline-deployment-1' }
    (Invoke-TestReconciliation (New-TestReconciliation applied $nextActive)).ExitCode | Should -Not -Be 0
  }

  It 'restores the verified retained report as an approved successor on the same journal' {
    (Invoke-TestSwaPublisher -Enabled).ExitCode | Should -Be 0
    $active = [ordered]@{ generation = 1; manifestSha256 = $manifest; deploymentId = 'offline-deployment-1' }
    (Invoke-TestReconciliation (New-TestReconciliation applied $active)).ExitCode | Should -Be 0
    $second = Invoke-TestSwaPublisher -Enabled -NextGeneration
    $second.ExitCode | Should -Be 0
    $nextActive = [ordered]@{ generation = 2; manifestSha256 = $nextManifest; deploymentId = 'offline-deployment-2' }
    (Invoke-TestReconciliation (New-TestReconciliation applied $nextActive)).ExitCode | Should -Be 0

    $direct = Invoke-TestSwaPublisher -Enabled
    $direct.ExitCode | Should -Not -Be 0
    $direct.Calls | Should -Be $second.Calls
    $changed = Invoke-TestSwaPublisher -Enabled -Restore -RestoreProjectionPath $alternateProjection
    $changed.ExitCode | Should -Not -Be 0
    $changed.Calls | Should -Be $second.Calls

    $restored = Invoke-TestSwaPublisher -Enabled -Restore
    $restored.ExitCode | Should -Be 0 -Because $restored.Output
    $state = Get-TestJournal
    $state.attempt.generation | Should -Be 3
    $state.attempt.manifestSha256 | Should -BeExactly $restoreManifest
    $state.attempt.retainedManifestSha256 | Should -BeExactly $manifest
    $duplicate = Invoke-TestSwaPublisher -Enabled -Restore
    $duplicate.ExitCode | Should -Not -Be 0
    $duplicate.Calls | Should -Be $restored.Calls

    $restoredActive = [ordered]@{ generation = 3; manifestSha256 = $restoreManifest; deploymentId = 'offline-deployment-3' }
    $evidence = New-TestReconciliation applied $restoredActive
    $evidence.retainedManifestSha256 = $nextManifest
    (Invoke-TestReconciliation $evidence).ExitCode | Should -Not -Be 0
    $evidence.retainedManifestSha256 = $manifest
    (Invoke-TestReconciliation $evidence).ExitCode | Should -Be 0
    (Get-TestJournal).active.manifestSha256 | Should -BeExactly $restoreManifest
  }

  It 'serializes publishers and reconcilers and fences replay after process termination' {
    $release = Join-Path $fixture 'release-publisher'
    $process = Invoke-TestSwaPublisher -Enabled -Hold $release
    try {
      $deadline = [DateTime]::UtcNow.AddSeconds(10)
      while (-not ((Get-Content -LiteralPath $calls -ErrorAction Ignore) -contains 'swa submission')) {
        if ($process.HasExited -or [DateTime]::UtcNow -gt $deadline) { throw 'The first synthetic publisher did not reach submission.' }
        Start-Sleep -Milliseconds 50
      }
      $state = Get-TestJournal
      $state.attempt.status | Should -BeExactly 'pending'
      $blocked = Invoke-TestSwaPublisher -Enabled
      $blocked.ExitCode | Should -Not -Be 0
      $blocked.Output | Should -Match 'state is locked'
      $reconciler = Invoke-TestReconciliation (New-TestReconciliation notApplied $null)
      $reconciler.ExitCode | Should -Not -Be 0
      $reconciler.Output | Should -Match 'state is locked'
      @($blocked.Calls.Where({ $_ -ceq 'staticwebapp secrets list' })).Count | Should -Be 1
      @($blocked.Calls.Where({ $_ -ceq 'swa submission' })).Count | Should -Be 1
    }
    finally {
      if (-not $process.HasExited) { $process.Kill($true) }
      $process.WaitForExit()
      $process.Dispose()
    }
    $after = Invoke-TestSwaPublisher -Enabled
    $after.ExitCode | Should -Not -Be 0
    $after.Output | Should -Match 'pending attempt'
    $after.Calls | Should -Be $blocked.Calls
  }

  It 'fails before provider calls for <Damage> in initialized state' -ForEach @(
    @{ Damage = 'truncated JSON'; Record = '{' }
    @{ Damage = 'duplicate JSON fields'; Record = '{"schemaVersion":"1.0","schemaVersion":"1.0"}' }
    @{ Damage = 'an unknown schema'; Record = '{"schemaVersion":"2.0"}' }
    @{ Damage = 'a missing journal'; Record = $null }
  ) {
    $initial = Invoke-TestSwaPublisher -Enabled -Uncertain
    $initial.ExitCode | Should -Not -Be 0
    $path = Join-Path $stateDirectory 'publication.json'
    if ($null -eq $Record) { Remove-Item -LiteralPath $path }
    else { Set-Content -LiteralPath $path -Value $Record }
    $reopened = Invoke-TestSwaPublisher -Enabled
    $reopened.ExitCode | Should -Not -Be 0
    $reopened.Calls | Should -Be $initial.Calls
    Test-Path -LiteralPath $path | Should -Be ($null -ne $Record)
  }

  It 'rejects a journal with a non-scalar target field before provider reads' {
    $first = Invoke-TestSwaPublisher -Enabled -Uncertain
    $first.ExitCode | Should -Not -Be 0
    $state = Get-TestJournal
    $state.target.environment = @('production')
    ConvertTo-Json -InputObject $state -Depth 8 | Set-Content -LiteralPath (Join-Path $stateDirectory 'publication.json')
    $result = Invoke-TestSwaPublisher -Enabled
    $result.ExitCode | Should -Not -Be 0
    $result.Output | Should -Match 'Invalid SWA publication record value'
    $result.Calls | Should -Be $first.Calls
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
      AZURE_ENV_NAME = 'fixture'
      SWA_TEST_VALUES = '{"AZURE_ENV_NAME":"fixture"}'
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
        ($result -join "`n") | Should -Match 'pauses the weekly timer for new and existing deployments'
        ($trace -join ', ') | Should -Be 'azd env get-values, azd version, rest --method get'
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
