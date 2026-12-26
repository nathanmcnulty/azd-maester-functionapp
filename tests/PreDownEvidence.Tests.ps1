BeforeAll {
  $projectRoot = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'project')).FullName
  Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../scripts') -Destination $projectRoot -Recurse
  $preDownPath = Join-Path $projectRoot 'scripts/Run-AzdPreDown.ps1'
  $bin = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'bin')).FullName
  $stub = Join-Path $bin 'az-stub.ps1'
  $harness = Join-Path $TestDrive 'predown-harness.ps1'
  Set-Content -LiteralPath $stub -Value @'
param([string]$Tool)
$sub = '11111111-1111-4111-8111-111111111111'
$prefix = "/subscriptions/$sub/providers/Microsoft.Authorization/roleAssignments/"
$failed = $prefix + '22222222-2222-4222-8222-222222222222'
$other = $prefix + '33333333-3333-4333-8333-333333333333'
$command = $args -join ' '
if ($Tool -eq 'azd' -and $command -ceq 'env get-values --output json') {
  if ($env:TEST_PREDOWN_MODE -eq 'skip') { exit 8 }
  if ($env:TEST_PREDOWN_MODE -eq 'Snapshot') {
    $attempts = $env:TEST_PREDOWN_TRACE + '.env-reads'
    $previous = Test-Path -LiteralPath $attempts
    Add-Content -LiteralPath $attempts -Value 'read'
    $snapshot = @{
      AZURE_ENV_NAME = 'selected'
      AZURE_SUBSCRIPTION_ID = $sub
      AZURE_RESOURCE_GROUP = 'rg-test'
      AZURE_ROLE_ASSIGNMENT_IDS = '[]'
    }
    if ($previous) {
      $snapshot.MAESTER_OWNED_RESOURCE_IDS = '[]'
      $snapshot.AZURE_ROLE_ASSIGNMENT_IDS = ConvertTo-Json -InputObject @($failed) -Compress
    }
    $snapshot | ConvertTo-Json -Compress
    exit 0
  }
  $values = @{
    AZURE_ENV_NAME = if ($env:TEST_PREDOWN_MODE -eq 'Mismatch') { 'other' } else { 'selected' }
    AZURE_SUBSCRIPTION_ID = $sub
    AZURE_RESOURCE_GROUP = 'rg-test'
  }
  if ($env:TEST_PREDOWN_MODE -eq 'recovery') {
    $values.TEAMS_READER_ROLE_ASSIGNMENT_IDS = Get-Content -LiteralPath $env:TEST_PREDOWN_LIST -Raw
  }
  elseif ($env:TEST_PREDOWN_MODE -eq 'graph') {
    $values.TEAMS_READER_ROLE_ASSIGNMENT_IDS = '["directory-test"]'
    $values.EXO_APPROLE_ASSIGNMENT_IDS = '["exchange-test"]'
    $values.FUNCTION_APP_MI_PRINCIPAL_ID = '44444444-4444-4444-8444-444444444444'
  }
  else {
    $values.AZURE_ROLE_ASSIGNMENT_IDS = ConvertTo-Json -InputObject @($failed, $other) -Compress
  }
  if ($env:TEST_PREDOWN_OUTPUT) { $values[$env:TEST_PREDOWN_OUTPUT] = '[]' }
  $values | ConvertTo-Json -Compress
  exit 0
}
Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value "$Tool $command"
if ($Tool -eq 'az' -and $env:TEST_PREDOWN_MODE -in 'partial', 'success', 'application-list', 'graph', 'recovery', 'Snapshot') {
  if ($command -ceq "role assignment delete --ids $failed --subscription $sub") {
    if ($env:TEST_PREDOWN_MODE -eq 'partial') { exit 1 }
    exit 0
  }
  if ($command -ceq "role assignment delete --ids $other --subscription $sub") { exit 0 }
  if ($command -ceq "resource list --resource-group rg-test --resource-type Microsoft.Web/sites --query [].name -o tsv --subscription $sub") {
    if ($env:TEST_PREDOWN_MODE -eq 'application-list') { exit 1 }
    exit 0
  }
  if ($command -ceq "account get-access-token --subscription $sub --resource https://graph.microsoft.com/ --query accessToken -o tsv") {
    'offline-graph-token'
    exit 0
  }
  if ($command -ceq "account get-access-token --subscription $sub --resource https://management.azure.com/ --query accessToken -o tsv") {
    'offline-token'
    exit 0
  }
}
exit 9
'@
  Set-Content -LiteralPath $harness -Value @'
param([string]$Hook)
if ($env:TEST_PREDOWN_MODE -ne 'MissingSelection') { $env:AZURE_ENV_NAME = 'selected' }
else { Remove-Item Env:AZURE_ENV_NAME -ErrorAction SilentlyContinue }
function global:Invoke-RestMethod {
  param($Method, $Uri, $Headers)
  Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value "$Method $Uri"
  if ($Method -ceq 'DELETE' -and $Headers.Authorization -ceq 'Bearer offline-graph-token') {
    if ($env:TEST_PREDOWN_MODE -eq 'recovery') {
      if ($Uri -ceq 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/first') {
        if (Test-Path -LiteralPath $env:TEST_PREDOWN_DELETED) {
          throw [Net.Http.HttpRequestException]::new('Offline stale ID', $null, [Net.HttpStatusCode]::NotFound)
        }
        New-Item -ItemType File -Path $env:TEST_PREDOWN_DELETED | Out-Null
        return
      }
      if ($Uri -ceq 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/remaining') {
        if ((Get-Content -LiteralPath $env:TEST_PREDOWN_LIST -Raw | ConvertFrom-Json -NoEnumerate).Count -eq 2) {
          throw [Net.Http.HttpRequestException]::new('Offline denial', $null, [Net.HttpStatusCode]::Forbidden)
        }
        return
      }
    }
    if ($Uri -ceq 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/directory-test') {
      throw [Net.Http.HttpRequestException]::new('Offline denial', $null, [Net.HttpStatusCode]::Forbidden)
    }
    if ($Uri -ceq 'https://graph.microsoft.com/v1.0/servicePrincipals/44444444-4444-4444-8444-444444444444/appRoleAssignments/exchange-test') {
      throw [Net.Http.HttpRequestException]::new('Offline missing response', $null, [Net.HttpStatusCode]::NotFound)
    }
  }
  if ($Method -cne 'GET' -or $Headers.Authorization -cne 'Bearer offline-token') { throw 'Unexpected mock REST request.' }
  @{ value = @() }
}
try {
  & $Hook 3>&1 | ForEach-Object {
    if ($_ -is [Management.Automation.WarningRecord]) { "WARNING: $($_.Message)" }
  }
}
catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
}
exit 0
'@
  foreach ($tool in 'azd', 'az') {
    if ($IsWindows) {
      $launcher = Join-Path $bin "$tool.cmd"
      Set-Content -LiteralPath $launcher -Encoding ascii -Value @"
@echo off
"$PSHOME\pwsh.exe" -NoLogo -NoProfile -NonInteractive -File "$stub" $tool %*
exit /b %ERRORLEVEL%
"@
    }
    else {
      $launcher = Join-Path $bin $tool
      $quotedPwsh = "'" + (Join-Path $PSHOME 'pwsh').Replace("'", "'\''") + "'"
      $quotedStub = "'" + $stub.Replace("'", "'\''") + "'"
      Set-Content -LiteralPath $launcher -Value ('#!/bin/sh' + "`n" + 'exec ' + $quotedPwsh + ' -NoLogo -NoProfile -NonInteractive -File ' + $quotedStub + ' ' + $tool + ' "$@"')
      & chmod +x $launcher
    }
  }
}

Describe 'Legacy predown evidence from the registered wrapper' {
  It 'returns the expected caller result for <Mode> with the same provider calls' -ForEach @(
    @{ Mode = 'skip'; ExitCode = 1; Warning = $null }
    @{ Mode = 'partial'; ExitCode = 1; Warning = 'Failed to remove Azure RBAC role assignment id' }
    @{ Mode = 'success'; ExitCode = 0; Warning = $null }
    @{ Mode = 'application-list'; ExitCode = 0; Warning = 'Unable to list Web Apps' }
    @{ Mode = 'graph'; ExitCode = 1; Warning = 'Failed to remove Teams Reader role assignment id' }
  ) {
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    $env:TEST_PREDOWN_MODE = $Mode
    $trace = Join-Path $TestDrive "$Mode.trace"
    $env:TEST_PREDOWN_TRACE = $trace
    try { $output = & pwsh -NoProfile -NonInteractive -File $harness -Hook $preDownPath 2>&1 }
    finally {
      $env:PATH = $oldPath
      $env:TEST_PREDOWN_MODE = $null
      $env:TEST_PREDOWN_TRACE = $null
    }
    $exit = $LASTEXITCODE
    $warnings = @($output | Where-Object { $_ -like 'WARNING:*' })
    if ($Warning) {
      $warnings.Count | Should -Be $(if ($Mode -eq 'graph') { 2 } else { 1 })
      $warnings[0] | Should -Match ([regex]::Escape($Warning))
    }
    else { $warnings.Count | Should -Be 0 }
    $exit | Should -Be $ExitCode
    if ($Mode -eq 'skip') {
      ($output -join "`n") | Should -Match 'Could not verify the selected azd environment'
      Test-Path -LiteralPath $trace | Should -BeFalse
      return
    }
    if ($ExitCode -ne 0) {
      ($output -join "`n") | Should -Match 'role assignment deletion was unconfirmed'
      ($output -join "`n") | Should -Match 'Verify the listed assignment IDs'
    }
    else {
      ($output -join "`n") | Should -Not -Match 'role assignment deletion was unconfirmed'
    }
    $sub = '11111111-1111-4111-8111-111111111111'
    if ($Mode -eq 'graph') {
      $warnings[1] | Should -BeExactly "WARNING: Failed to remove Exchange appRoleAssignment id 'exchange-test'."
      $expectedDeletes = @(
        "az account get-access-token --subscription $sub --resource https://graph.microsoft.com/ --query accessToken -o tsv"
        'DELETE https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/directory-test'
        "az account get-access-token --subscription $sub --resource https://graph.microsoft.com/ --query accessToken -o tsv"
        'DELETE https://graph.microsoft.com/v1.0/servicePrincipals/44444444-4444-4444-8444-444444444444/appRoleAssignments/exchange-test'
      )
    }
    else {
      $prefix = "/subscriptions/$sub/providers/Microsoft.Authorization/roleAssignments/"
      $failed = $prefix + '22222222-2222-4222-8222-222222222222'
      $other = $prefix + '33333333-3333-4333-8333-333333333333'
      if ($Mode -eq 'partial') {
        $warnings[0] | Should -BeExactly "WARNING: Failed to remove Azure RBAC role assignment id '$failed'."
      }
      $expectedDeletes = @(
        "az role assignment delete --ids $failed --subscription $sub"
        "az role assignment delete --ids $other --subscription $sub"
      )
    }
    $expectedCalls = $expectedDeletes + @(
      "az resource list --resource-group rg-test --resource-type Microsoft.Web/sites --query [].name -o tsv --subscription $sub"
      "az account get-access-token --subscription $sub --resource https://management.azure.com/ --query accessToken -o tsv"
      "GET https://management.azure.com/subscriptions/$sub/resourceGroups/rg-test/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
    )
    (Get-Content -LiteralPath $trace) -join "`n" | Should -BeExactly ($expectedCalls -join "`n")
  }

  It 'retries only remaining tracked IDs after manual reconciliation' {
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    $env:TEST_PREDOWN_MODE = 'recovery'
    $env:TEST_PREDOWN_LIST = Join-Path $TestDrive 'selected-roles.json'
    $env:TEST_PREDOWN_DELETED = Join-Path $TestDrive 'first-removed'
    $initial = '["first","remaining"]'
    Set-Content -LiteralPath $env:TEST_PREDOWN_LIST -Value $initial
    try {
      foreach ($attempt in 'partial', 'stale', 'reconciled') {
        $trace = Join-Path $TestDrive "recovery-$attempt.trace"
        $env:TEST_PREDOWN_TRACE = $trace
        if ($attempt -eq 'reconciled') {
          # Simulate an operator updating only the local list after an authoritative absence check.
          Set-Content -LiteralPath $env:TEST_PREDOWN_LIST -Value '["remaining"]'
        }
        $output = & pwsh -NoProfile -NonInteractive -File $harness -Hook $preDownPath 2>&1
        $exit = $LASTEXITCODE
        $deletes = @(Get-Content -LiteralPath $trace | Where-Object { $_ -like 'DELETE *' })
        $prefix = 'DELETE https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignments/'
        if ($attempt -eq 'reconciled') {
          $exit | Should -Be 0
          ($deletes -join ',') | Should -BeExactly "${prefix}remaining"
          Get-Content -LiteralPath $env:TEST_PREDOWN_LIST | Should -BeExactly '["remaining"]'
        }
        else {
          $exit | Should -Be 1
          ($deletes -join ',') | Should -BeExactly "${prefix}first,${prefix}remaining"
          Get-Content -LiteralPath $env:TEST_PREDOWN_LIST | Should -BeExactly $initial
          ($output -join "`n") | Should -Match 'docs/predown-recovery.md'
          if ($attempt -eq 'stale') {
            ($output -join "`n") | Should -Match "Failed to remove Teams Reader role assignment id 'first'"
          }
        }
      }
    }
    finally {
      $env:PATH = $oldPath
      $env:TEST_PREDOWN_MODE = $null
      $env:TEST_PREDOWN_TRACE = $null
      $env:TEST_PREDOWN_LIST = $null
      $env:TEST_PREDOWN_DELETED = $null
    }
  }
}


Describe 'Managed ownership evidence in the selected Function environment' {
  It 'uses the guarded environment snapshot for cleanup' {
    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    $env:TEST_PREDOWN_MODE = 'Snapshot'
    $trace = Join-Path $TestDrive 'selected-snapshot.trace'
    $env:TEST_PREDOWN_TRACE = $trace
    try { $output = & pwsh -NoProfile -NonInteractive -File $harness -Hook $preDownPath 2>&1 }
    finally {
      $env:PATH = $oldPath
      $env:TEST_PREDOWN_MODE = $null
      $env:TEST_PREDOWN_TRACE = $null
    }
    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
    @(Get-Content -LiteralPath "$trace.env-reads").Count | Should -Be 1
    (Get-Content -LiteralPath $trace -Raw) | Should -Not -Match 'role assignment delete|33333333-3333-4333-8333-333333333333'
    (Get-Content -LiteralPath $trace -Raw) | Should -Match 'resource list --resource-group rg-test'
  }

  It 'guards <Case> before the pinned cleanup can make provider calls' -ForEach @(
    @{ Case = 'Infrastructure'; Artifact = 'selected/maester-infrastructure-ownership.json'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'Journal'; Artifact = 'selected/maester-setup-ownership.json'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'ReceiptSidecar'; Artifact = 'selected/maester-infrastructure-ownership.json.generation'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'JournalLock'; Artifact = 'selected/maester-setup-ownership.json.lock'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'InfrastructureId'; Key = 'MAESTER_INFRASTRUCTURE_OWNERSHIP_ID'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'ResourceIds'; Key = 'MAESTER_OWNED_RESOURCE_IDS'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'LockIds'; Key = 'MAESTER_OWNED_LOCK_IDS'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'Inherited'; Inherited = 'MAESTER_OWNED_LOCK_IDS'; Refusal = 'Managed Maester ownership evidence' }
    @{ Case = 'Mismatch'; Refusal = 'Could not verify the selected azd environment' }
    @{ Case = 'MissingSelection'; Refusal = 'explicit selected azd environment' }
    @{ Case = 'LinkedDirectory'; Refusal = 'Cannot verify the local azd ownership directory' }
    @{ Case = 'OtherEnvironment'; Artifact = 'other/maester-infrastructure-ownership.json'; Refusal = $null }
  ) {
    $azdRoot = Join-Path $projectRoot '.azure'
    $null = New-Item -ItemType Directory -Path $azdRoot
    $hasArtifact = $Case -in 'Infrastructure','Journal','ReceiptSidecar','JournalLock','OtherEnvironment'
    if ($hasArtifact) {
      $artifactPath = Join-Path $azdRoot $Artifact
      $null = New-Item -ItemType Directory -Path (Split-Path $artifactPath -Parent)
      Set-Content -LiteralPath $artifactPath -Value 'synthetic ownership evidence'
    }
    if ($Case -eq 'LinkedDirectory') {
      $linkTarget = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'linked-environment')).FullName
      $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
      $null = New-Item -ItemType $linkType -Path (Join-Path $azdRoot 'selected') -Target $linkTarget
    }

    $oldPath = $env:PATH
    $env:PATH = "$bin$([IO.Path]::PathSeparator)$oldPath"
    $env:TEST_PREDOWN_MODE = if ($Case -in 'Mismatch','MissingSelection') { $Case } else { 'success' }
    $env:TEST_PREDOWN_OUTPUT = if ($Case -in 'InfrastructureId','ResourceIds','LockIds') { $Key }
    $trace = Join-Path $TestDrive "$Case.trace"
    $env:TEST_PREDOWN_TRACE = $trace
    $originalOutput = if ($Case -eq 'Inherited') { Get-Item -LiteralPath "Env:$Inherited" -ErrorAction SilentlyContinue }
    if ($Case -eq 'Inherited') { Set-Item -LiteralPath "Env:$Inherited" -Value '[]' }
    try {
      $output = & pwsh -NoProfile -NonInteractive -File $harness -Hook $preDownPath 2>&1
      $exitCode = $LASTEXITCODE
      if ($Refusal) {
        $exitCode | Should -Be 1
        ($output -join "`n") | Should -Match ([regex]::Escape($Refusal))
        Test-Path -LiteralPath $trace | Should -BeFalse
      }
      else {
        $exitCode | Should -Be 0 -Because ($output -join "`n")
        (Get-Content -LiteralPath $trace | Where-Object { $_ -like 'az role assignment delete*' }).Count | Should -Be 2
      }
      if ($hasArtifact) { Get-Content -LiteralPath $artifactPath | Should -BeExactly 'synthetic ownership evidence' }
    }
    finally {
      $env:PATH = $oldPath
      $env:TEST_PREDOWN_MODE = $null
      $env:TEST_PREDOWN_TRACE = $null
      $env:TEST_PREDOWN_OUTPUT = $null
      if ($Case -eq 'Inherited') {
        if ($originalOutput) { Set-Item -LiteralPath "Env:$Inherited" -Value $originalOutput.Value }
        else { Remove-Item -LiteralPath "Env:$Inherited" }
      }
      if ($Case -eq 'LinkedDirectory') { [IO.Directory]::Delete((Join-Path $azdRoot 'selected')) }
      Remove-Item -LiteralPath $azdRoot -Recurse -Force
    }
  }
}
