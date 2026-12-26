BeforeAll {
  $repoRoot = Split-Path $PSScriptRoot -Parent
  $harnessPath = Join-Path $PSScriptRoot 'fixtures/TargetGuardHarness.ps1'
  $fixture = Join-Path $TestDrive 'target-guard-fixture'
  $scripts = Join-Path $fixture 'scripts'
  $bin = Join-Path $fixture 'bin'
  $null = New-Item -ItemType Directory -Path $scripts, $bin, (Join-Path $fixture 'src/MaesterTimerTrigger')
  foreach ($name in @('Deploy-FunctionCode.ps1', 'New-FunctionPackage.ps1', 'New-MaesterFunctionPackage.ps1', 'Write-FunctionPackageZip.ps1', 'Set-FunctionFlexArchivePermissions.ps1', 'Setup-PostDeploy.ps1', 'Run-AzdPreUp.ps1', 'Assert-FunctionViewerSelection.ps1', 'Invoke-FunctionValidation.ps1', 'Resolve-DeploymentTargets.ps1', 'FunctionValidation.Core.psm1')) {
    Copy-Item -LiteralPath (Join-Path $repoRoot "scripts/$name") -Destination $scripts
  }
  Copy-Item -LiteralPath (Join-Path $repoRoot 'scripts/vendor') -Destination $scripts -Recurse
  $setupFixture = Join-Path $TestDrive 'setup-guard-fixture'
  Copy-Item -LiteralPath $fixture -Destination $setupFixture -Recurse
  @'
param($TenantId, $PrincipalObjectId, $AppRoleValues)
if ($env:TARGET_GUARD_SCENARIO -notin 'fresh-consent','digest-consent','failed-grant-readback','wrong-client-readback','wrong-resource-readback','alternate-only-readback') { throw 'Unexpected Graph grant' }
if (@($AppRoleValues).Count -ne 1 -or $AppRoleValues[0] -cne 'Policy.Read.All') { throw 'Unexpected role vector' }
Write-TargetGuardEvent 'graph-permissions' $PSBoundParameters
$global:GraphGrantApplied = $env:TARGET_GUARD_SCENARIO -ne 'failed-grant-readback'
'@ | Set-Content (Join-Path $setupFixture 'scripts/vendor/Azd.MaesterHooks/Grant-MaesterGraphPermissions.ps1')
  @'
param($TenantId, $PrincipalId, $FunctionAppResourceId, [switch]$IncludeMailSend)
$granted = $global:GraphGrantApplied -or $env:TARGET_GUARD_SCENARIO -notin @(
  'missing-graph-role','fresh-consent','digest-consent','wrong-consent-digest','failed-grant-readback','wrong-client-readback','wrong-resource-readback','alternate-only-readback'
)
$role = [pscustomobject]@{ ApplicationRole='Policy.Read.All'; AppRoleId='99999999-9999-4999-8999-999999999999'; Granted=$granted }
[pscustomobject]@{
  TenantId=$TenantId; PrincipalId=$PrincipalId; FunctionAppResourceId=$FunctionAppResourceId
  ClientId=if ($global:GraphGrantApplied -and $env:TARGET_GUARD_SCENARIO -eq 'wrong-client-readback') {
    '11111111-1111-4111-8111-111111111111'
  } else { '88888888-8888-4888-8888-888888888888' }
  MicrosoftGraphResourcePrincipalId=if ($global:GraphGrantApplied -and $env:TARGET_GUARD_SCENARIO -eq 'wrong-resource-readback') {
    '00000000-0000-4000-8000-000000000001'
  } else { '00000000-0000-4000-8000-000000000002' }
  AssignedGraphAppRoleIds=@(if ($granted -and $env:TARGET_GUARD_SCENARIO -ne 'alternate-only-readback') { $role.AppRoleId })
  ApprovalSha256='a'*64
  ReviewedOperations=@($role)
  RequestedRoles=@(if (-not $granted) { $role })
}
'@ | Set-Content (Join-Path $setupFixture 'scripts/Get-FunctionGraphPermissionReview.ps1')
  @'
param($SubscriptionId, $TenantId, $ResourceGroupName, $FunctionAppName, $ExpectedPrincipalId, $Plan, [switch]$IncludeExchange, [switch]$IncludeTeams)
Write-TargetGuardEvent 'setup-deploy' $PSBoundParameters
'@ | Set-Content (Join-Path $setupFixture 'scripts/Deploy-FunctionCode.ps1')
  '{"version":"2.0","functionTimeout":"00:30:00","managedDependency":{"enabled":false}}' | Set-Content (Join-Path $fixture 'src/host.json')
  '@{}' | Set-Content (Join-Path $fixture 'src/requirements.psd1')
  '# Offline packaging fixture' | Set-Content (Join-Path $fixture 'src/profile.ps1')
  Copy-Item -LiteralPath (Join-Path $repoRoot 'src/Maester.AssessmentHealth.psm1') -Destination (Join-Path $fixture 'src')
  foreach ($trigger in 'MaesterTimerTrigger', 'MaesterValidationTrigger') {
    $triggerDir = Join-Path (Join-Path $fixture 'src') $trigger
    New-Item -ItemType Directory -Path $triggerDir -Force | Out-Null
    '{}' | Set-Content (Join-Path $triggerDir 'function.json')
    '# Offline packaging fixture' | Set-Content (Join-Path $triggerDir 'run.ps1')
  }
  '# Offline packaging fixture' | Set-Content (Join-Path (Join-Path $fixture 'src') 'MaesterTimerTrigger/Invoke-MaesterRun.ps1')
  '# Offline packaging fixture' | Set-Content (Join-Path (Join-Path $fixture 'src') 'MaesterTimerTrigger/Repair-Maester22MdiDiscovery.ps1')
  '# Offline packaging fixture' | Set-Content (Join-Path (Join-Path $fixture 'src') 'MaesterTimerTrigger/Repair-Maester22RecommendationDiscovery.ps1')
  '# Offline packaging fixture' | Set-Content (Join-Path (Join-Path $fixture 'src') 'MaesterTimerTrigger/Repair-Maester22WhatIfDiscovery.ps1')
  @'
param($LockPath, $DestinationRoot, $PackageNames)
Write-TargetGuardEvent 'package' $PackageNames
Set-Content (Join-Path $env:TARGET_GUARD_WORK_ROOT 'packaged') 'yes'
'@ | Set-Content (Join-Path $scripts 'Install-LockedModules.ps1')
  $azStub = Join-Path $bin 'az-stub.ps1'
  @'
param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)
$work = $env:TARGET_GUARD_WORK_ROOT
function Write-StubEvent($Kind) {
  @{ kind = $Kind; data = $Arguments } | ConvertTo-Json -Compress |
    Add-Content -LiteralPath (Join-Path $work 'events.jsonl')
}
$command = $Arguments[0..([Math]::Min(3, $Arguments.Length - 1))] -join ' '
$bindingPath = Join-Path $work 'binding.txt'
if ($command.StartsWith('functionapp show ')) {
  Write-StubEvent 'worker-site'
  $tenant = '22222222-2222-4222-8222-222222222222'
  if ($env:TARGET_GUARD_FIXTURE_CASE -eq 'wrong-worker-tenant') { $tenant = [guid]::NewGuid().ToString('D') }
  @{
    id = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-test/providers/Microsoft.Web/sites/func-test'
    kind = 'functionapp,linux'
    identity = @{ type = 'SystemAssigned, UserAssigned'; tenantId = $tenant; principalId = '33333333-3333-4333-8333-333333333333' }
  } | ConvertTo-Json -Compress
  exit 0
}
if ($command -eq 'functionapp config appsettings list') {
  Write-StubEvent 'worker-binding-read'
  if ((Test-Path $bindingPath) -and $env:TARGET_GUARD_FIXTURE_CASE -eq 'lost-worker-unreadable') {
    [Console]::WriteLine('synthetic-private-settings-payload')
    exit 0
  }
  if ($env:TARGET_GUARD_FIXTURE_CASE -eq 'ignorable-initial-worker-binding' -and -not (Test-Path $bindingPath)) {
    $lookalike = 'func-test:11111111-1111-4111-8111-111111111111:22222222-2222-4222-8222-222222222222:33333333-3333-4333-8333-333333333333' + [char]0x00ad
    ConvertTo-Json -InputObject @($lookalike) -Compress
    exit 0
  }
  if ($env:TARGET_GUARD_FIXTURE_CASE -eq 'ignorable-worker-readback' -and (Test-Path $bindingPath)) {
    $lookalike = (Get-Content -LiteralPath $bindingPath -Raw).Trim() + [char]0x00ad
    ConvertTo-Json -InputObject @($lookalike) -Compress
    exit 0
  }
  if ((Test-Path $bindingPath) -and $env:TARGET_GUARD_FIXTURE_CASE -eq 'timed-out-worker-readback') {
    Start-Sleep -Seconds 300
  }
  if ($env:TARGET_GUARD_FIXTURE_CASE -in 'already-staged-worker', 'changed-staged-worker') {
    $binding = 'func-test:11111111-1111-4111-8111-111111111111:22222222-2222-4222-8222-222222222222:33333333-3333-4333-8333-333333333333'
    if ($env:TARGET_GUARD_FIXTURE_CASE -eq 'changed-staged-worker' -and (Test-Path $bindingPath)) { $binding += '-changed' }
    $binding | Set-Content $bindingPath
    ConvertTo-Json -InputObject @($binding) -Compress
  } elseif ($env:TARGET_GUARD_FIXTURE_CASE -ne 'unconfirmed-worker-binding' -and (Test-Path $bindingPath)) {
    ConvertTo-Json -InputObject @((Get-Content $bindingPath -Raw).Trim()) -Compress
  } else { '[]' }
  exit 0
}
if ($command -eq 'functionapp config appsettings set') {
  Write-StubEvent 'worker-binding-stage'
  $setting = $Arguments[[Array]::IndexOf($Arguments, '--settings') + 1]
  if ($setting -cne 'MAESTER_WORKER_IDENTITY=func-test:11111111-1111-4111-8111-111111111111:22222222-2222-4222-8222-222222222222:33333333-3333-4333-8333-333333333333' -or
      $Arguments[[Array]::IndexOf($Arguments, '--output') + 1] -cne 'none') { exit 92 }
  if ($env:TARGET_GUARD_FIXTURE_CASE -like '*worker-*' -and $env:TARGET_GUARD_FIXTURE_CASE -notin 'unconfirmed-worker-binding') {
    $intent = Get-ChildItem -LiteralPath $work -Filter '*.worker-identity-intent.json' -File
    if ($intent) { Copy-Item -LiteralPath $intent.FullName -Destination (Join-Path $work 'observed-worker-intent.json') }
  }
  if ($env:TARGET_GUARD_FIXTURE_CASE -ne 'lost-worker-no-effect') {
    $setting.Substring('MAESTER_WORKER_IDENTITY='.Length) | Set-Content $bindingPath
  }
  if ($env:TARGET_GUARD_FIXTURE_CASE -eq 'timed-out-worker-ack') { Start-Sleep -Seconds 300 }
  if ($env:TARGET_GUARD_FIXTURE_CASE -like 'lost-worker-*') {
    [Console]::Error.WriteLine('synthetic-private-settings-payload')
    exit 19
  }
  exit 0
}
Write-StubEvent 'deployment'
if ($command -ne 'functionapp deployment source config-zip') { exit 91 }
[Console]::WriteLine('Offline deployment stub completed.')
exit 0
'@ | Set-Content $azStub
  if ($IsWindows) {
    "@echo off`r`n`"$PSHOME\pwsh.exe`" -NoLogo -NoProfile -NonInteractive -File `"$azStub`" %*`r`nexit /b %ERRORLEVEL%" |
      Set-Content (Join-Path $bin 'az.cmd') -Encoding ascii
  }
  else {
    $quotedPwsh = "'" + (Join-Path $PSHOME 'pwsh').Replace("'", "'\''") + "'"
    $quotedStub = "'" + $azStub.Replace("'", "'\''") + "'"
    ('#!/bin/sh' + "`nexec $quotedPwsh -NoLogo -NoProfile -NonInteractive -File $quotedStub " + '"$@"') |
      Set-Content (Join-Path $bin 'az')
    & chmod +x (Join-Path $bin 'az')
  }
  function Invoke-TargetGuardEntrypoint {
    param([string]$EntryPoint, [string]$Scenario)
    $work = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work
    $selectedFixture = if ($EntryPoint -eq 'Setup') { $setupFixture } else { $fixture }
    $oldPath = $env:PATH
    $oldFixtureCase = $env:TARGET_GUARD_FIXTURE_CASE
    try {
      $env:TARGET_GUARD_FIXTURE_CASE = $Scenario
      $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
      $output = & (Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })) -NoLogo -NoProfile -NonInteractive -File $harnessPath `
        -FixtureRoot $selectedFixture -WorkRoot $work -EntryPoint $EntryPoint -Scenario $Scenario 2>&1
      $code = $LASTEXITCODE
    }
    finally { $env:PATH = $oldPath; $env:TARGET_GUARD_FIXTURE_CASE = $oldFixtureCase }
    $eventsPath = Join-Path $work 'events.jsonl'
    $events = if (Test-Path $eventsPath) { @(Get-Content $eventsPath | ConvertFrom-Json) } else { @() }
    [pscustomobject]@{ ExitCode = $code; Output = $output -join "`n"; Events = @($events); WorkRoot = $work }
  }
  function Assert-NoCloudMutation {
    param($Result)
    @($Result.Events | Where-Object kind -in @('deployment', 'worker-binding-stage', 'setup-deploy', 'group-create', 'exchange-app-role', 'exchange-service-principal', 'exchange-rbac', 'graph-permissions', 'environment-write')).Count | Should -Be 0
    @($Result.Events | Where-Object kind -in @('module-download', 'download-or-http-write', 'unexpected-az')).Count | Should -Be 0
  }
}

Describe 'Actual direct ZIP entrypoint target guards' {
  It 'rejects <Scenario> before module preparation, downloads or deployment' -ForEach @(
    @{ Scenario = 'wrong-tenant'; Error = 'belongs to tenant' },
    @{ Scenario = 'wrong-subscription'; Error = 'identity/tenant metadata' },
    @{ Scenario = 'stale-enabled'; Error = 'currently be Enabled' },
    @{ Scenario = 'missing-state'; Error = 'currently be Enabled' },
    @{ Scenario = 'query-failure'; Error = 'current ARM metadata' },
    @{ Scenario = 'missing-tenant'; Error = 'TenantId is required' },
    @{ Scenario = 'blank-tenant'; Error = 'TenantId is required' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario $Scenario
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match $Error
    Assert-NoCloudMutation $result
    @($result.Events | Where-Object kind -eq 'package').Count | Should -Be 0
    @($result.Events | Where-Object kind -eq 'cached-account').Count | Should -Be 0
  }
  It 'uses the explicit valid target while the global default differs (<Scenario>)' -ForEach @(
    @{ Scenario = 'valid' }, @{ Scenario = 'environment-tenant' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario $Scenario
    $result.ExitCode | Should -Be 0 -Because $result.Output
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata,worker-site,worker-binding-read,worker-binding-stage,worker-site,worker-binding-read,deployment'
    $deployment = @($result.Events | Where-Object kind -eq 'deployment')[0].data
    $deployment[[Array]::IndexOf($deployment, '--subscription') + 1] | Should -Be '11111111-1111-4111-8111-111111111111'
  }
  It 'rejects <Scenario> before staging or sending a ZIP' -ForEach @(
    @{ Scenario = 'wrong-worker-tenant' }, @{ Scenario = 'replaced-worker' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario $Scenario
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'system-assigned identity does not match'
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata,worker-site'
    Assert-NoCloudMutation $result
  }
  It 'refuses ZIP deployment when the setting write does not read back' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario 'unconfirmed-worker-binding'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'identity binding was not confirmed'
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata,worker-site,worker-binding-read,worker-binding-stage,worker-site,worker-binding-read'
  }
  It 'reconciles a single worker settings attempt in <Scenario>' -ForEach @(
    @{ Scenario = 'lost-worker-ack'; Upload = $true }
    @{ Scenario = 'lost-worker-no-effect'; Upload = $false }
    @{ Scenario = 'lost-worker-unreadable'; Upload = $false }
    @{ Scenario = 'timed-out-worker-ack'; Upload = $true }
    @{ Scenario = 'timed-out-worker-readback'; Upload = $false }
    @{ Scenario = 'ignorable-worker-readback'; Upload = $false }
    @{ Scenario = 'ignorable-initial-worker-binding'; Upload = $true }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario $Scenario
    $result.ExitCode | Should -Be $(if ($Upload) { 0 } else { 1 }) -Because $result.Output
    @($result.Events | Where-Object kind -eq 'worker-binding-stage').Count | Should -Be 1
    @($result.Events | Where-Object kind -eq 'worker-binding-read').Count | Should -Be 2
    @($result.Events | Where-Object kind -eq 'deployment').Count | Should -Be ([int]$Upload)
    $result.Output | Should -Not -Match 'synthetic-private-settings-payload'
    $raw = Get-Content -LiteralPath (Join-Path $result.WorkRoot 'observed-worker-intent.json') -Raw
    $intent = $raw | ConvertFrom-Json -AsHashtable
    $intent.operation | Should -BeExactly 'FunctionWorkerIdentitySettingIntent'
    $expected = 'func-test:11111111-1111-4111-8111-111111111111:22222222-2222-4222-8222-222222222222:33333333-3333-4333-8333-333333333333'
    $intent.valueSha256 | Should -BeExactly ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($expected))).ToLowerInvariant())
    $raw | Should -Not -Match ([regex]::Escape($expected))
    $raw | Should -Not -Match 'synthetic-private-settings-payload'
    $settingsIntents = @(Get-ChildItem -LiteralPath $result.WorkRoot -Filter '*.worker-identity-intent.json' -File)
    $settingsIntents.Count | Should -Be ([int](-not $Upload))
    if (-not $Upload) {
      $result.Output | Should -Match 'identity binding was not confirmed'
      @(Get-ChildItem -LiteralPath $result.WorkRoot -Filter '*.submission-intent.json' -File).Count | Should -Be 0
    }
  }
  It 'does not update an already matching worker binding' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario 'already-staged-worker'
    $result.ExitCode | Should -Be 0 -Because $result.Output
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata,worker-site,worker-binding-read,worker-site,worker-binding-read,deployment'
  }
  It 'does not send a ZIP after a previously matching setting changes' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario 'changed-staged-worker'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'identity binding was not confirmed'
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata,worker-site,worker-binding-read,worker-site,worker-binding-read'
    Assert-NoCloudMutation $result
  }
  It 'rechecks current state after packaging and stops before config-zip when the target becomes Disabled' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Deploy -Scenario 'change-during-packaging'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'currently be Enabled'
    ($result.Events.kind -join ',') | Should -Be 'metadata,package,metadata'
    Assert-NoCloudMutation $result
  }
}

Describe 'Actual optional Exchange setup caller' {
  It 'forwards the validated tenant through the real Exchange token splat and ZIP caller splat' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'valid'
    $result.ExitCode | Should -Be 0 -Because $result.Output
    $exchangeTokens = @($result.Events | Where-Object { $_.kind -eq 'token' -and $_.data -contains 'https://outlook.office365.com' })
    $exchangeTokens.Count | Should -Be 1
    $tokenArgs = $exchangeTokens[0].data
    $tokenArgs[[Array]::IndexOf($tokenArgs, '--tenant') + 1] | Should -Be '22222222-2222-4222-8222-222222222222'
    $tokenArgs | Should -Not -Contain '--subscription'
    $connect = @($result.Events | Where-Object kind -eq 'exchange-connect')
    $connect.Count | Should -Be 1
    $connect[0].data.AccessToken | Should -Be 'offline-exchange-token'
    $connect[0].data.Organization | Should -Be 'guard-test.onmicrosoft.com'
    $deploy = @($result.Events | Where-Object kind -eq 'setup-deploy')
    $deploy[0].data.ExpectedPrincipalId | Should -Be '44444444-4444-4444-8444-444444444444'
    $deploy.Count | Should -Be 1
    $deploy[0].data.TenantId | Should -Be '22222222-2222-4222-8222-222222222222'
    $deploy[0].data.SubscriptionId | Should -Be '11111111-1111-4111-8111-111111111111'
    $deploy[0].data.IncludeExchange.IsPresent | Should -BeTrue
    foreach ($kind in @('exchange-app-role', 'exchange-service-principal', 'exchange-rbac')) {
      @($result.Events | Where-Object kind -eq $kind).Count | Should -Be 1
      [Array]::IndexOf($result.Events.kind, 'exchange-connect') | Should -BeLessThan ([Array]::IndexOf($result.Events.kind, $kind))
    }
  }
  It 'returns a read-only review before optional setup and deployment' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'review-only'
    $result.ExitCode | Should -Be 0 -Because $result.Output
    $result.Output | Should -Match 'ReviewedOperations'
    Assert-NoCloudMutation $result
  }

  It 'stops missing Graph assignments before environment or provider writes' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'missing-graph-role'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'Policy.Read.All'
    $result.Output | Should -Match 'it remains paused'
    Assert-NoCloudMutation $result
  }

  It 'grants only the reviewed missing role and resumes for <Scenario>' -ForEach @(
    @{ Scenario='fresh-consent' }, @{ Scenario='digest-consent' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario $Scenario
    $result.ExitCode | Should -Be 0 -Because $result.Output
    @($result.Events | Where-Object kind -eq 'graph-permissions').Count | Should -Be 1
    @($result.Events | Where-Object kind -eq 'setup-deploy').Count | Should -Be 1
  }

  It 'leaves provider state untouched when the review digest is wrong' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'wrong-consent-digest'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'approval digest does not match'
    Assert-NoCloudMutation $result
  }

  It 'stops before deployment on <Scenario>' -ForEach @(
    @{ Scenario='failed-grant-readback'; Message='assignments could not be verified' }
    @{ Scenario='alternate-only-readback'; Message='assignments could not be verified' }
    @{ Scenario='wrong-client-readback'; Message='identity changed during consent' }
    @{ Scenario='wrong-resource-readback'; Message='identity changed during consent' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario $Scenario
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match $Message
    @($result.Events | Where-Object kind -eq 'graph-permissions').Count | Should -Be 1
    @($result.Events | Where-Object kind -eq 'setup-deploy').Count | Should -Be 0
  }

  It 'stops failed <Scenario> target validation before any role or deployment change' -ForEach @(
    @{ Scenario = 'wrong-tenant' }, @{ Scenario = 'wrong-subscription' }, @{ Scenario = 'stale-enabled' },
    @{ Scenario = 'missing-state' }, @{ Scenario = 'query-failure' }, @{ Scenario = 'missing-tenant' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario $Scenario
    $result.ExitCode | Should -Be 1
    Assert-NoCloudMutation $result
    @($result.Events | Where-Object kind -in @('token', 'http', 'graph-connect', 'exchange-connect')).Count | Should -Be 0
  }
  It 'rejects a changed target before entering optional Exchange setup' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'change-before-exchange'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'currently be Enabled'
    @($result.Events | Where-Object kind -eq 'metadata').Count | Should -Be 2
    @($result.Events | Where-Object kind -in @('graph-connect', 'exchange-connect', 'exchange-app-role', 'exchange-service-principal', 'exchange-rbac', 'setup-deploy')).Count | Should -Be 0
  }
  It 'keeps Exchange role mutations blocked when token validation fails and the optional step is skipped' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'wrong-exchange-token-skip'
    $result.ExitCode | Should -Be 0 -Because $result.Output
    @($result.Events | Where-Object kind -in @('exchange-connect', 'exchange-app-role', 'exchange-service-principal', 'exchange-rbac')).Count | Should -Be 0
    $failures = @($result.Events | Where-Object kind -eq 'step-failure')
    $failures.Count | Should -Be 1
    $failures[0].data.message | Should -Match 'Exchange Online token acquisition failed'
    @($result.Events | Where-Object { $_.kind -eq 'token' -and $_.data -contains 'https://outlook.office365.com' }).Count | Should -Be 1
    @($result.Events | Where-Object kind -eq 'setup-deploy').Count | Should -Be 1
  }
  It 'rejects a token from the wrong tenant before Exchange app-role, service-principal or RBAC changes' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Setup -Scenario 'wrong-exchange-token'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'Exchange Online token acquisition failed'
    @($result.Events | Where-Object kind -in @('exchange-connect', 'exchange-app-role', 'exchange-service-principal', 'exchange-rbac', 'setup-deploy')).Count | Should -Be 0
    @($result.Events | Where-Object { $_.kind -eq 'token' -and $_.data -contains 'https://outlook.office365.com' }).Count | Should -Be 1
  }
}

Describe 'Actual preup and validation entrypoints' {
  It 'preup rejects a mismatched tenant with a missing group before any group-create call' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint PreUp -Scenario 'wrong-tenant'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'belongs to tenant'
    Assert-NoCloudMutation $result
    @($result.Events | Where-Object kind -eq 'group-exists').Count | Should -Be 0
  }
  It 'preup uses a matching selected target rather than the different global default' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint PreUp -Scenario 'valid'
    $result.ExitCode | Should -Be 0 -Because $result.Output
    ($result.Events.kind -join ',') | Should -Be 'metadata,group-exists,group-create'
    $groupArgs = @($result.Events | Where-Object kind -eq 'group-create')[0].data
    $groupArgs[[Array]::IndexOf($groupArgs, '--subscription') + 1] | Should -Be '11111111-1111-4111-8111-111111111111'
  }
  It 'direct validation fails closed on <Scenario> before keys, tokens or trigger HTTP' -ForEach @(
    @{ Scenario = 'wrong-tenant' }, @{ Scenario = 'wrong-subscription' }, @{ Scenario = 'stale-enabled' },
    @{ Scenario = 'missing-state' }, @{ Scenario = 'query-failure' }, @{ Scenario = 'missing-tenant' }
  ) {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Validation -Scenario $Scenario
    $result.ExitCode | Should -Be 1
    Assert-NoCloudMutation $result
    @($result.Events | Where-Object kind -in @('http', 'token', 'download-or-http-write')).Count | Should -Be 0
  }
}

Describe 'Actual validation trigger recheck' {
  It 'fails terminally if the target is disabled after preparation and before the trigger POST' {
    $result = Invoke-TargetGuardEntrypoint -EntryPoint Validation -Scenario 'change-before-trigger'
    $result.ExitCode | Should -Be 1
    $result.Output | Should -Match 'currently be Enabled'
    @($result.Events | Where-Object kind -eq 'metadata').Count | Should -Be 2
    @($result.Events | Where-Object kind -eq 'receipt-check').Count | Should -Be 1
    $result.Events[-1].kind | Should -Be 'metadata'
    @($result.Events | Where-Object kind -eq 'download-or-http-write').Count | Should -Be 0
    Assert-NoCloudMutation $result
  }
}
