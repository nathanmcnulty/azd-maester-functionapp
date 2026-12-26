Describe 'Locked Function module packaging' {
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_PLAN') {
      [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
  }
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $deployPath = Join-Path $repoRoot 'scripts/Deploy-FunctionCode.ps1'
    $installerPath = Join-Path $repoRoot 'scripts/Install-LockedModules.ps1'
    $harness = @'
$env:TEMP = $env:RUNNER_TEST_TEMP_ROOT
function Invoke-WebRequest {
  param($Uri, $OutFile)
  Set-Content -LiteralPath (Join-Path $env:TEMP 'download-attempted') -Value 'yes'
  Set-Content -LiteralPath $OutFile -Value 'untrusted bytes'
}

function az {
  $global:LASTEXITCODE = 0
  if ($args[0] -eq 'rest' -and $args -contains '--subscription') {
    return '{"id":"/subscriptions/11111111-1111-4111-8111-111111111111","subscriptionId":"11111111-1111-4111-8111-111111111111","tenantId":"22222222-2222-4222-8222-222222222222","displayName":"Offline test","state":"Enabled"}'
  }
  Set-Content -LiteralPath (Join-Path $env:TEMP 'az-called') -Value 'yes'
  throw "Unexpected Azure CLI invocation: $args"
}
& '__DEPLOY_SCRIPT__' -SubscriptionId '11111111-1111-4111-8111-111111111111' `
  -TenantId '22222222-2222-4222-8222-222222222222' `
  -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' -Plan $env:RUNNER_TEST_PLAN
'@.Replace('__DEPLOY_SCRIPT__', $deployPath.Replace("'", "''"))
    $harnessPath = Join-Path $TestDrive 'package-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness
  }

  It 'rejects tampered package bytes before zip deployment on <Plan>' -ForEach @(
    @{ Plan = 'FC1' }, @{ Plan = 'B1' }
  ) {
      $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive "tamper-$Plan"
      $env:RUNNER_TEST_PLAN = $Plan
      New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT | Out-Null
      $output = & pwsh -NoProfile -File $harnessPath 2>&1
      $LASTEXITCODE | Should -Be 1
      @($output) -join "`n" | Should -Match 'failed SHA-256 verification'
      (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'download-attempted')) | Should -BeTrue
      (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'az-called')) | Should -BeFalse
      @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip').Count | Should -Be 0
  }

  It 'rejects a partial approved drift build before downloading or deploying' {
    function Invoke-WebRequest { throw 'Unexpected module download.' }
    function az { throw 'Unexpected Azure CLI call.' }
    {
      & $deployPath -SubscriptionId '11111111-1111-4111-8111-111111111111' `
        -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' -ApprovedDriftOutputPath (Join-Path $TestDrive 'approved.zip')
    } | Should -Throw '*requires all approval, input and offline output arguments*'
    Test-Path -LiteralPath (Join-Path $TestDrive 'approved.zip') | Should -BeFalse
  }

  It 'rejects a hash-valid package without the locked module manifest' {
    $packageDir = Join-Path $TestDrive 'empty-package'
    $destination = Join-Path $TestDrive 'empty-modules'
    New-Item -ItemType Directory -Path $packageDir | Out-Null
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $source = Join-Path $TestDrive 'zip-source'
    New-Item -ItemType Directory -Path $source | Out-Null
    Set-Content -LiteralPath (Join-Path $source 'other.txt') -Value 'no manifest'
    $packagePath = Join-Path $packageDir 'Fake.1.0.0.nupkg'
    [IO.Compression.ZipFile]::CreateFromDirectory($source, $packagePath)
    $hash = (Get-FileHash -LiteralPath $packagePath -Algorithm SHA256).Hash
    $lockPath = Join-Path $TestDrive 'empty.lock.json'
    @{ schemaVersion = 1; packages = @(@{ name = 'Fake'; version = '1.0.0'; sha256 = $hash }) } |
      ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $lockPath
    { & $installerPath -LockPath $lockPath -PackageDirectory $packageDir -DestinationRoot $destination } |
      Should -Throw '*has no expected module manifest*'
  }
}

Describe 'Unconfirmed Function deployment' {
  BeforeEach {
    $env:RUNNER_TEST_RESOURCE_GROUP = $null
    $env:RUNNER_TEST_TIMEOUT = $null
    $env:RUNNER_TEST_NO_TEMP = $null
    $env:RUNNER_TEST_EXISTING_INTENT = $null
  }
  BeforeAll {
    $fixture = Join-Path $TestDrive 'deployment-fixture'
    $scripts = Join-Path $fixture 'scripts'
    $src = Join-Path $fixture 'src'
    $bin = Join-Path $fixture 'bin'
    $null = New-Item -ItemType Directory -Path $scripts, (Join-Path $src 'MaesterTimerTrigger'), $bin
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Deploy-FunctionCode.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/New-FunctionPackage.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Set-FunctionFlexArchivePermissions.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Write-FunctionPackageZip.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/New-MaesterFunctionPackage.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Set-FunctionFlexArchivePermissions.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/New-FunctionPackage.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/vendor') -Destination $scripts -Recurse
    '{"version":"2.0","functionTimeout":"00:30:00","managedDependency":{"enabled":false}}' | Set-Content (Join-Path $src 'host.json')
    '@{}' | Set-Content (Join-Path $src 'requirements.psd1')
    '# Test-only packaging fixture' | Set-Content (Join-Path $src 'profile.ps1')
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../src/Maester.AssessmentHealth.psm1') -Destination $src
    foreach ($trigger in 'MaesterTimerTrigger', 'MaesterValidationTrigger') {
      $triggerDir = Join-Path $src $trigger
      New-Item -ItemType Directory -Path $triggerDir -Force | Out-Null
      '{}' | Set-Content (Join-Path $triggerDir 'function.json')
      '# Offline packaging fixture' | Set-Content (Join-Path $triggerDir 'run.ps1')
    }
    '# Offline packaging fixture' | Set-Content (Join-Path $src 'MaesterTimerTrigger/Invoke-MaesterRun.ps1')
    '# Offline packaging fixture' | Set-Content (Join-Path $src 'MaesterTimerTrigger/Repair-Maester22MdiDiscovery.ps1')
    '# Offline packaging fixture' | Set-Content (Join-Path $src 'MaesterTimerTrigger/Repair-Maester22RecommendationDiscovery.ps1')
    '# Offline packaging fixture' | Set-Content (Join-Path $src 'MaesterTimerTrigger/Repair-Maester22WhatIfDiscovery.ps1')
    # This fixture starts after successful module verification, covered above.
    @'
param($LockPath, $DestinationRoot, $PackageNames)
if (Get-Command Save-TestStagingBeforeZip -CommandType Function -ErrorAction SilentlyContinue) {
  Save-TestStagingBeforeZip (Split-Path -Parent $DestinationRoot)
}
'@ | Set-Content (Join-Path $scripts 'Install-LockedModules.ps1')
    $stubScriptPath = Join-Path $bin 'az-stub.ps1'
    $stubScript = @(
      'param([Parameter(ValueFromRemainingArguments = $true)][string[]]$Arguments)',
      'if ($Arguments[0] -eq ''rest'' -and $Arguments -contains ''--subscription'') {',
      '  [Console]::WriteLine(''{"id":"/subscriptions/11111111-1111-4111-8111-111111111111","subscriptionId":"11111111-1111-4111-8111-111111111111","tenantId":"22222222-2222-4222-8222-222222222222","displayName":"Offline test","state":"Enabled"}'')',
      '  exit 0',
      '}',
      'if ($Arguments[0] -eq ''functionapp'' -and $Arguments[1] -eq ''show'') {',
      '  $resourceGroup = $Arguments[[Array]::IndexOf($Arguments, ''--resource-group'') + 1]',
      '  $name = $Arguments[[Array]::IndexOf($Arguments, ''--name'') + 1]',
      '  @{ id = "/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/$resourceGroup/providers/Microsoft.Web/sites/$name"; kind = ''functionapp''; identity = @{ type = ''SystemAssigned''; tenantId = ''22222222-2222-4222-8222-222222222222''; principalId = ''33333333-3333-4333-8333-333333333333'' } } | ConvertTo-Json -Compress',
      '  exit 0',
      '}',
      'if (($Arguments[0..3] -join '' '') -eq ''functionapp config appsettings list'') {',
      '  if ($env:RUNNER_TEST_EXISTING_INTENT -eq ''1'') {',
      '    $zip = Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -File -Filter ''*.zip'' | Select-Object -First 1',
      '    Set-Content -LiteralPath ($zip.FullName + ''.submission-intent.json'') -Value ''existing local evidence''',
      '  }',
      '  ''["func-test:11111111-1111-4111-8111-111111111111:22222222-2222-4222-8222-222222222222:33333333-3333-4333-8333-333333333333"]''',
      '  exit 0',
      '}',
      '$srcIndex = [Array]::IndexOf($Arguments, ''--src'')',
      'if ($srcIndex -lt 0) { exit 9 }',
      '$receipt = $Arguments[$srcIndex + 1] + ''.submission-intent.json''',
      'if (Test-Path -LiteralPath $receipt) { Copy-Item -LiteralPath $receipt -Destination (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''observed-intent.json'') }',
      'Add-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''submissions.txt'') -Value ''submitted''',
      '(Get-FileHash -LiteralPath $Arguments[$srcIndex + 1] -Algorithm SHA256).Hash | Set-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''submitted.sha256'')',
      '$Arguments | ConvertTo-Json | Set-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''arguments.json'')',
      'Set-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''stub.pid'') -Value $PID',
      '$pwshName = if ($IsWindows) { ''pwsh.exe'' } else { ''pwsh'' }',
      'if ($env:RUNNER_TEST_DEPLOY_MODE -eq ''hang'') {',
      '  $childArguments = @{ FilePath = (Join-Path $PSHOME $pwshName); ArgumentList = @(''-NoLogo'', ''-NoProfile'', ''-NonInteractive'', ''-Command'', ''Start-Sleep -Seconds 600''); PassThru = $true }',
      '  if ($IsWindows) { $childArguments.WindowStyle = ''Hidden'' }',
      '  $child = Start-Process @childArguments',
      '  Set-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT ''child.pid'') -Value $child.Id',
      '  while ($true) { Start-Sleep -Seconds 1 }',
      '}',
      'if ($env:RUNNER_TEST_DEPLOY_MODE -eq ''large-output'') {',
      '  1..50000 | ForEach-Object { [Console]::WriteLine((''output-line-{0}'' -f $_)) }',
      '  [Console]::Error.WriteLine(''large-output-stderr'')',
      '  exit 0',
      '}',
      'if ($env:RUNNER_TEST_DEPLOY_MODE -eq ''failure'') {',
      '  [Console]::Error.WriteLine($env:RUNNER_TEST_DEPLOY_MESSAGE)',
      '  exit 1',
      '}',
      '[Console]::WriteLine($env:RUNNER_TEST_DEPLOY_MESSAGE)',
      'exit ([int]$env:RUNNER_TEST_DEPLOY_EXIT_CODE)'
    ) -join [Environment]::NewLine
    Set-Content -LiteralPath $stubScriptPath -Value $stubScript
    if ($IsWindows) {
      $stubPath = Join-Path $bin 'az.cmd'
      $launcher = @"
@echo off
"$PSHOME\pwsh.exe" -NoLogo -NoProfile -NonInteractive -File "$stubScriptPath" %*
exit /b %ERRORLEVEL%
"@
      Set-Content -LiteralPath $stubPath -Value $launcher -Encoding ascii
    }
    else {
      $stubPath = Join-Path $bin 'az'
      $quotedPwsh = "'" + (Join-Path $PSHOME 'pwsh').Replace("'", "'\''") + "'"
      $quotedStub = "'" + $stubScriptPath.Replace("'", "'\''") + "'"
      $launcher = '#!/bin/sh' + [Environment]::NewLine + 'exec ' + $quotedPwsh + ' -NoLogo -NoProfile -NonInteractive -File ' + $quotedStub + ' "$@"'
      Set-Content -LiteralPath $stubPath -Value $launcher
      & chmod +x $stubPath
    }
    $dispatchHarness = @'
if ($env:RUNNER_TEST_NO_TEMP -eq '1') {
  $env:TEMP = $null
  $env:TMP = $env:RUNNER_TEST_TEMP_ROOT
  $env:TMPDIR = $env:RUNNER_TEST_TEMP_ROOT
}
else {
  $env:TEMP = $env:RUNNER_TEST_TEMP_ROOT
}
$resourceGroup = if ($env:RUNNER_TEST_RESOURCE_GROUP) { $env:RUNNER_TEST_RESOURCE_GROUP } else { 'rg-test' }
$invoke = @{ SubscriptionId = '11111111-1111-4111-8111-111111111111'; TenantId = '22222222-2222-4222-8222-222222222222'; ResourceGroupName = $resourceGroup; FunctionAppName = 'func-test'; Plan = 'B1' }
if ($env:RUNNER_TEST_TIMEOUT) { $invoke.DeploymentTimeoutSeconds = [int]$env:RUNNER_TEST_TIMEOUT }
try { & '__SCRIPT__' @invoke }
catch { [Console]::Error.WriteLine($_.Exception.Message); exit 1 }
'@.Replace('__SCRIPT__', (Join-Path $scripts 'Deploy-FunctionCode.ps1').Replace("'", "''"))
    $dispatchHarnessPath = Join-Path $TestDrive 'deployment-dispatch.ps1'
    Set-Content -LiteralPath $dispatchHarnessPath -Value $dispatchHarness
  }
  AfterAll {
    foreach ($name in 'RUNNER_TEST_TEMP_ROOT', 'RUNNER_TEST_DEPLOY_MESSAGE', 'RUNNER_TEST_DEPLOY_EXIT_CODE', 'RUNNER_TEST_DEPLOY_MODE', 'RUNNER_TEST_TIMEOUT', 'RUNNER_TEST_RESOURCE_GROUP', 'RUNNER_TEST_NO_TEMP', 'RUNNER_TEST_EXISTING_INTENT') {
      [Environment]::SetEnvironmentVariable($name, $null, 'Process')
    }
  }
  It 'builds a <Plan> ZIP with preserved staging data and platform mount permissions' -ForEach @(
    @{ Plan = 'FC1'; ReadableMode = 0x1a4; ExecutableMode = 0x1ed }
    @{ Plan = 'B1'; ReadableMode = 0x1a4; ExecutableMode = 0x1ed }
  ) {
    $unixModes = $IsLinux -or $IsMacOS
    $hostPath = Join-Path $src 'host.json'
    $profilePath = Join-Path $src 'profile.ps1'
    $empty = (New-Item -ItemType Directory -Path (Join-Path $src 'private-empty')).FullName
    $zip = Join-Path $TestDrive "mount-$Plan.zip"
    $stagingBeforeZip = @{}
    $stagingAfterZip = @{}

    function Save-TestStagingSnapshot {
      param([string]$Directory, [hashtable]$Snapshot)
      foreach ($name in 'host.json', 'profile.ps1') {
        $stagedFile = Join-Path $Directory $name
        $Snapshot[$name] = @{
          Hash = (Get-FileHash -LiteralPath $stagedFile).Hash
          Mode = if ($unixModes) { [IO.File]::GetUnixFileMode($stagedFile) }
        }
      }
      if ($unixModes) {
        $Snapshot['private-empty'] = [IO.File]::GetUnixFileMode((Join-Path $Directory 'private-empty'))
      }
    }

    function Save-TestStagingBeforeZip {
      param([string]$Directory)
      Save-TestStagingSnapshot $Directory $stagingBeforeZip
    }

    function Remove-Item {
      [CmdletBinding()]
      param([string]$LiteralPath, [switch]$Recurse, [switch]$Force)
      if ((Split-Path -Leaf $LiteralPath) -like 'func-staging-*' -and [IO.Directory]::Exists($LiteralPath)) {
        Save-TestStagingSnapshot $LiteralPath $stagingAfterZip
      }
      Microsoft.PowerShell.Management\Remove-Item @PSBoundParameters
    }

    if ($unixModes) {
      $originalHostMode = [IO.File]::GetUnixFileMode($hostPath)
      $originalProfileMode = [IO.File]::GetUnixFileMode($profilePath)
      $hostMode = [IO.UnixFileMode]'UserRead,UserWrite'
      $profileMode = $hostMode -bor [IO.UnixFileMode]::UserExecute
    }
    try {
      if ($unixModes) {
        [IO.File]::SetUnixFileMode($hostPath, $hostMode)
        [IO.File]::SetUnixFileMode($profilePath, $profileMode)
        [IO.File]::SetUnixFileMode($empty, $profileMode)
      }
      & (Join-Path $scripts 'New-FunctionPackage.ps1') -ZipPath $zip -Plan $Plan
      $archive = [IO.Compression.ZipFile]::OpenRead($zip)
      try {
        foreach ($name in 'host.json', 'profile.ps1') {
          $stagingAfterZip[$name].Hash | Should -BeExactly $stagingBeforeZip[$name].Hash
          $stream = $archive.GetEntry($name).Open()
          try {
            [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) |
              Should -BeExactly $stagingBeforeZip[$name].Hash
          }
          finally { $stream.Dispose() }
        }
        if ($unixModes) {
          (($archive.GetEntry('host.json').ExternalAttributes -shr 16) -band 0x1ff) | Should -Be $ReadableMode
          (($archive.GetEntry('profile.ps1').ExternalAttributes -shr 16) -band 0x1ff) | Should -Be $ExecutableMode
          (($archive.GetEntry('private-empty/').ExternalAttributes -shr 16) -band 0x1ff) | Should -Be 0x1ed
        }
      }
      finally { $archive.Dispose() }
      if ($unixModes) {
        $stagingAfterZip['host.json'].Mode | Should -Be $stagingBeforeZip['host.json'].Mode
        $stagingAfterZip['profile.ps1'].Mode | Should -Be $stagingBeforeZip['profile.ps1'].Mode
        $stagingAfterZip['private-empty'] | Should -Be $stagingBeforeZip['private-empty']
        [IO.File]::GetUnixFileMode($hostPath) | Should -Be $hostMode
        [IO.File]::GetUnixFileMode($profilePath) | Should -Be $profileMode
      }
    }
    finally {
      if ($unixModes) {
        [IO.File]::SetUnixFileMode($hostPath, $originalHostMode)
        [IO.File]::SetUnixFileMode($profilePath, $originalProfileMode)
      }
      Remove-Item -LiteralPath $empty
    }
  }

  It 'preserves the exact submitted ZIP and does not resubmit after <case>' -ForEach @(
    @{case='an active server timeout'; message='ERROR: Timeout reached by the command, however, the deployment operation is still on-going.'},
    @{case='an unspecified CLI failure'; message='ERROR: Unable to retrieve deployment status.'}
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_DEPLOY_MESSAGE = $message
    $env:RUNNER_TEST_DEPLOY_MODE = 'failure'
    $env:RUNNER_TEST_DEPLOY_EXIT_CODE = '1'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $output = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath }
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match 'did not confirm completion'
    @(Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submissions.txt')).Count | Should -Be 1
    $preserved = @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip')
    $preserved.Count | Should -Be 1
    (Get-FileHash $preserved[0].FullName -Algorithm SHA256).Hash |
      Should -BeExactly (Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submitted.sha256'))
    $intentPath = $preserved[0].FullName + '.submission-intent.json'
    $raw = Get-Content -LiteralPath $intentPath -Raw
    $raw | Should -BeExactly (Get-Content -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'observed-intent.json') -Raw)
    $intent = $raw | ConvertFrom-Json -AsHashtable -DateKind String
    ($intent.Keys -join ',') | Should -BeExactly 'schemaVersion,operation,preparedAtUtc,tenantId,resourceId,principalId,plan,sha256'
    $intent.schemaVersion | Should -Be 1
    $intent.operation | Should -BeExactly 'FunctionZipSubmissionIntent'
    ([DateTimeOffset]::ParseExact($intent.preparedAtUtc, 'o', [Globalization.CultureInfo]::InvariantCulture)).Offset | Should -Be ([TimeSpan]::Zero)
    $intent.tenantId | Should -BeExactly '22222222-2222-4222-8222-222222222222'
    $intent.resourceId | Should -BeExactly '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-test/providers/Microsoft.Web/sites/func-test'
    $intent.principalId | Should -BeExactly '33333333-3333-4333-8333-333333333333'
    $intent.plan | Should -BeExactly 'B1'
    $intent.sha256 | Should -BeExactly (Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submitted.sha256')).ToLowerInvariant()
    $raw | Should -Not -Match ([regex]::Escape($message))
    if ($IsWindows) {
      $acl = Get-Acl -LiteralPath $intentPath
      $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl.AreAccessRulesProtected | Should -BeTrue
      $acl.GetOwner([Security.Principal.SecurityIdentifier]).Value | Should -BeExactly $sid.Value
      $rules = @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
      $rules.Count | Should -Be 1
      $rules[0].IdentityReference.Value | Should -BeExactly $sid.Value
      $rules[0].FileSystemRights | Should -Be ([Security.AccessControl.FileSystemRights]::FullControl)
      $rules[0].AccessControlType | Should -Be ([Security.AccessControl.AccessControlType]::Allow)
    }
    else {
      [IO.File]::GetUnixFileMode($intentPath) | Should -Be ([IO.UnixFileMode]'UserRead,UserWrite')
    }
  }
  It 'preserves existing intent and stops before ZIP dispatch if a record cannot be created' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_EXISTING_INTENT = '1'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $null = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath }
    $LASTEXITCODE | Should -Be 1
    Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submissions.txt') | Should -BeFalse
    $existing = @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -File -Filter '*.submission-intent.json')
    $existing.Count | Should -Be 1
    Get-Content -LiteralPath $existing[0].FullName | Should -BeExactly 'existing local evidence'
  }
  It 'removes the transport ZIP only after confirmed deployment success <tempCase>' -ForEach @(
    @{ tempCase = 'with explicit TEMP'; noTemp = '0' },
    @{ tempCase = 'without TEMP'; noTemp = '1' }
  ) {
    $env:RUNNER_TEST_NO_TEMP = $noTemp
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_DEPLOY_MESSAGE = 'Deployment completed.'
    $env:RUNNER_TEST_DEPLOY_MODE = 'success'
    $env:RUNNER_TEST_DEPLOY_EXIT_CODE = '0'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $null = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath }
    $LASTEXITCODE | Should -Be 0
    @(Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submissions.txt')).Count | Should -Be 1
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip').Count | Should -Be 0
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.submission-intent.json').Count | Should -Be 0
  }
  It 'drains large subprocess output and preserves literal deployment arguments' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_DEPLOY_MESSAGE = 'Deployment completed.'
    $env:RUNNER_TEST_DEPLOY_MODE = 'large-output'
    $env:RUNNER_TEST_DEPLOY_EXIT_CODE = '0'
    $env:RUNNER_TEST_RESOURCE_GROUP = "rg'quoted"
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $output = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath }
    $LASTEXITCODE | Should -Be 0
    (Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'arguments.json') -Raw | ConvertFrom-Json) | Should -Contain "rg'quoted"
    $output.Count | Should -BeGreaterThan 1000
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip').Count | Should -Be 0
  }
  It 'kills a hanging subprocess tree at the local deadline and preserves the package' {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_DEPLOY_MESSAGE = 'deployment still running'
    $env:RUNNER_TEST_DEPLOY_MODE = 'hang'
    $env:RUNNER_TEST_DEPLOY_EXIT_CODE = '0'
    $env:RUNNER_TEST_TIMEOUT = '5'
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    $elapsed = [Diagnostics.Stopwatch]::StartNew()
    try { $output = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath; $elapsed.Stop() }
    $LASTEXITCODE | Should -Be 1
    # Allow startup and bounded shutdown grace, but catch an ignored five-second deadline.
    $elapsed.Elapsed.TotalSeconds | Should -BeLessThan 30
    ($output -join "`n") | Should -Match 'local deadline'
    @(Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submissions.txt')).Count | Should -Be 1
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip').Count | Should -Be 1
    $processIds = @(
      [int](Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'stub.pid'))
      [int](Get-Content (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'child.pid'))
    )
    foreach ($processId in $processIds) {
      $gone = $false
      for ($i = 0; $i -lt 50; $i++) {
        if (-not (Get-Process -Id $processId -ErrorAction SilentlyContinue)) { $gone = $true; break }
        Start-Sleep -Milliseconds 100
      }
      $gone | Should -BeTrue
    }
  }
  It 'rejects <unsafe> before a Windows batch launcher runs' -Skip:(-not $IsWindows) -ForEach @(
    @{ unsafe = 'shell expansion'; resourceGroup = 'rg&Set-Content sentinel.txt pwned' },
    @{ unsafe = 'parentheses'; resourceGroup = 'rg(test)' }
  ) {
    $env:RUNNER_TEST_TEMP_ROOT = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $env:RUNNER_TEST_DEPLOY_MESSAGE = 'Deployment completed.'
    $env:RUNNER_TEST_DEPLOY_MODE = 'success'
    $env:RUNNER_TEST_DEPLOY_EXIT_CODE = '0'
    $env:RUNNER_TEST_RESOURCE_GROUP = $resourceGroup
    $null = New-Item -ItemType Directory -Path $env:RUNNER_TEST_TEMP_ROOT
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    try { $output = & pwsh -NoProfile -File $dispatchHarnessPath 2>&1 } finally { $env:PATH = $oldPath }
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match 'unsupported shell-expansion'
    (Test-Path -LiteralPath (Join-Path $env:RUNNER_TEST_TEMP_ROOT 'submissions.txt')) | Should -BeFalse
    @(Get-ChildItem -LiteralPath $env:RUNNER_TEST_TEMP_ROOT -Recurse -File -Filter '*.zip').Count | Should -Be 1
  }
}
