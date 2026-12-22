BeforeAll {
  $preDownPath = Join-Path $PSScriptRoot '../scripts/Run-AzdPreDown.ps1'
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
  @{
    AZURE_SUBSCRIPTION_ID = $sub
    AZURE_RESOURCE_GROUP = 'rg-test'
    AZURE_ROLE_ASSIGNMENT_IDS = ConvertTo-Json -InputObject @($failed, $other) -Compress
  } | ConvertTo-Json -Compress
  exit 0
}
Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value "$Tool $command"
if ($Tool -eq 'az' -and $env:TEST_PREDOWN_MODE -eq 'partial') {
  if ($command -ceq "role assignment delete --ids $failed --subscription $sub") { exit 1 }
  if ($command -ceq "role assignment delete --ids $other --subscription $sub") { exit 0 }
  if ($command -ceq "resource list --resource-group rg-test --resource-type Microsoft.Web/sites --query [].name -o tsv --subscription $sub") { exit 0 }
  if ($command -ceq "account get-access-token --subscription $sub --resource https://management.azure.com/ --query accessToken -o tsv") {
    'offline-token'
    exit 0
  }
}
exit 9
'@
  Set-Content -LiteralPath $harness -Value @'
param([string]$Hook)
function global:Invoke-RestMethod {
  param($Method, $Uri, $Headers)
  Add-Content -LiteralPath $env:TEST_PREDOWN_TRACE -Value "$Method $Uri"
  if ($Method -cne 'GET' -or $Headers.Authorization -cne 'Bearer offline-token') { throw 'Unexpected mock REST request.' }
  @{ value = @() }
}
& $Hook 3>&1 | ForEach-Object {
  if ($_ -is [Management.Automation.WarningRecord]) { "WARNING: $($_.Message)" }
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
  It 'retains the emitted warning on <Mode> without implying terminal absence' -ForEach @(
    @{ Mode = 'skip'; Warning = 'Could not load azd environment values during predown cleanup. Skipping.' }
    @{ Mode = 'partial'; Warning = 'Failed to remove Azure RBAC role assignment id' }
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
    $LASTEXITCODE | Should -Be 0
    $warnings = @($output | Where-Object { $_ -like 'WARNING:*' })
    $warnings.Count | Should -Be 1
    $warnings[0] | Should -Match ([regex]::Escape($Warning))
    if ($Mode -eq 'skip') {
      Test-Path -LiteralPath $trace | Should -BeFalse
    }
    else {
      $sub = '11111111-1111-4111-8111-111111111111'
      $prefix = "/subscriptions/$sub/providers/Microsoft.Authorization/roleAssignments/"
      $failed = $prefix + '22222222-2222-4222-8222-222222222222'
      $other = $prefix + '33333333-3333-4333-8333-333333333333'
      $warnings[0] | Should -BeExactly "WARNING: Failed to remove Azure RBAC role assignment id '$failed'."
      (Get-Content -LiteralPath $trace) -join "`n" | Should -BeExactly (@(
        "az role assignment delete --ids $failed --subscription $sub"
        "az role assignment delete --ids $other --subscription $sub"
        "az resource list --resource-group rg-test --resource-type Microsoft.Web/sites --query [].name -o tsv --subscription $sub"
        "az account get-access-token --subscription $sub --resource https://management.azure.com/ --query accessToken -o tsv"
        "GET https://management.azure.com/subscriptions/$sub/resourceGroups/rg-test/providers/Microsoft.Authorization/locks?api-version=2016-09-01"
      ) -join "`n")
    }
  }
}
