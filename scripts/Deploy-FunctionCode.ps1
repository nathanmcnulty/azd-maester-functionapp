#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

  [string]$TenantId,

  [Parameter(Mandatory = $true)]
  [string]$ResourceGroupName,

  [Parameter(Mandatory = $true)]
  [string]$FunctionAppName,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [ValidateSet('FC1', 'B1')]
  [string]$Plan = 'FC1',

  [Parameter(Mandatory = $false)]
  [string]$PackagePath,

  [Parameter(Mandatory = $false)]
  [string]$ExpectedPackageSha256,

  [Parameter(Mandatory = $false)]
  [string]$RetainPackagePath,

  [Parameter(Mandatory = $false)]
  [switch]$PassThru,

  [ValidateRange(1, 3600)]
  [int]$DeploymentTimeoutSeconds = 330
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

Import-Module (Join-Path $PSScriptRoot 'FunctionValidation.Core.psm1') -Force

Import-Module (Join-Path $PSScriptRoot 'vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1') -Force
if ([string]::IsNullOrWhiteSpace($TenantId)) { $TenantId = $env:AZURE_TENANT_ID }
if ([string]::IsNullOrWhiteSpace($TenantId)) {
  throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
}
# Fail before package preparation or module downloads, independently of the caller.
$target = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
$SubscriptionId = $target.id
$TenantId = $target.tenantId

$temporaryPath = if ([string]::IsNullOrWhiteSpace($env:TEMP)) { [IO.Path]::GetTempPath() } else { $env:TEMP }
$temporaryRoot = (Resolve-Path -LiteralPath $temporaryPath -ErrorAction Stop).ProviderPath

function ConvertTo-PowerShellLiteral {
  param([Parameter(Mandatory = $true)][string]$Value)
  "'" + $Value.Replace("'", "''") + "'"
}

function Invoke-BoundedAzDeployment {
  param(
    [Parameter(Mandatory = $true)][string]$AzPath,
    [Parameter(Mandatory = $true)][string[]]$Arguments,
    [Parameter(Mandatory = $true)][ValidateRange(1, 3600)][int]$TimeoutSeconds
  )

  $pwshName = if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' }
  $pwshPath = Join-Path -Path $PSHOME -ChildPath $pwshName
  if (-not (Test-Path -LiteralPath $pwshPath -PathType Leaf)) {
    throw 'The current PowerShell executable could not be found.'
  }
  $useMsiPython = $false
  if ([IO.Path]::GetExtension($AzPath) -in '.cmd', '.bat') {
    $cliPython = [IO.Path]::GetFullPath((Join-Path (Split-Path $AzPath) '../python.exe'))
    if (Test-Path -LiteralPath $cliPython -PathType Leaf) {
      # Match the MSI launcher without passing deployment arguments through cmd.exe.
      $AzPath = $cliPython
      $Arguments = @('-IBm', 'azure.cli') + $Arguments
      $useMsiPython = $true
    }
    elseif ($AzPath -match '["%&|<>^!\r\n]' -or @($Arguments | Where-Object { $_ -match '["%&|<>^!()\r\n]' }).Count -gt 0) {
      # Parentheses remain valid in executable paths such as Program Files (x86).
      throw 'Azure CLI batch launcher or argument contains unsupported shell-expansion characters.'
    }
  }

  $literalArguments = @($Arguments | ForEach-Object { ConvertTo-PowerShellLiteral -Value $_ }) -join ' '
  $encodedScript = "`$ErrorActionPreference = 'Stop'`n& " + (ConvertTo-PowerShellLiteral -Value $AzPath) + ' ' + $literalArguments + "`n`$exitCode = `$LASTEXITCODE`nif (`$null -eq `$exitCode) { exit 1 }`nexit `$exitCode"
  $encodedCommand = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($encodedScript))

  $startInfo = [Diagnostics.ProcessStartInfo]::new()
  $startInfo.FileName = $pwshPath
  foreach ($argument in @('-NoLogo', '-NoProfile', '-NonInteractive', '-EncodedCommand', $encodedCommand)) {
    [void]$startInfo.ArgumentList.Add($argument)
  }
  if ($useMsiPython) { $startInfo.Environment['AZ_INSTALLER'] = 'MSI' }
  $startInfo.UseShellExecute = $false
  $startInfo.CreateNoWindow = $true
  $startInfo.RedirectStandardOutput = $true
  $startInfo.RedirectStandardError = $true
  $startInfo.WorkingDirectory = (Get-Location).Path

  $process = [Diagnostics.Process]::new()
  $process.StartInfo = $startInfo
  $started = $false
  $exited = $false
  $timedOut = $false
  $streamsDrained = $false
  $stdoutTask = $null
  $stderrTask = $null
  try {
    if (-not $process.Start()) { throw 'The Azure CLI deployment process could not be started.' }
    $started = $true
    $stdoutTask = $process.StandardOutput.ReadToEndAsync()
    $stderrTask = $process.StandardError.ReadToEndAsync()
    $deadline = [Diagnostics.Stopwatch]::GetTimestamp() + [int64]($TimeoutSeconds * [Diagnostics.Stopwatch]::Frequency)
    while (-not $process.HasExited -and [Diagnostics.Stopwatch]::GetTimestamp() -lt $deadline) {
      Start-Sleep -Milliseconds 100
    }
    if (-not $process.HasExited) {
      $timedOut = $true
      try { $process.Kill($true) } catch { }
      $exited = $process.WaitForExit(5000)
    }
    else {
      $exited = $true
    }
    $stdoutComplete = $stdoutTask.Wait(5000)
    $stderrComplete = $stderrTask.Wait(5000)
    $streamsDrained = $stdoutComplete -and $stderrComplete
    $stdout = if ($stdoutComplete) { $stdoutTask.GetAwaiter().GetResult() } else { '' }
    $stderr = if ($stderrComplete) { $stderrTask.GetAwaiter().GetResult() } else { '' }
    [pscustomobject]@{
      ExitCode = if ($exited) { $process.ExitCode } else { $null }
      TimedOut = $timedOut
      StreamsTimedOut = -not $streamsDrained
      Output = @($stdout -split "`r?`n", 0) + @($stderr -split "`r?`n", 0)
    }
  }
  finally {
    if ($started -and -not $process.HasExited) {
      try { $process.Kill($true) } catch { }
      try { [void]$process.WaitForExit(2000) } catch { }
    }
    $process.Dispose()
  }
}

function Get-RetainedPackageVersion {
  param([Parameter(Mandatory)][string]$Path)

  try {
    $stream = [IO.File]::OpenRead($Path)
    try { Get-MaesterFunctionPackageVersion -ZipStream $stream }
    finally { $stream.Dispose() }
  }
  catch {
    throw "Retained Function package '$Path' is missing or is not a valid Maester 2.2.0 or 3.0.0 ZIP."
  }
}

$isCallerPackage = -not [string]::IsNullOrWhiteSpace($PackagePath)
$shouldDeleteZip = $false
$submissionAttempted = $false
$submissionConfirmed = $false
$zipPath = $null
$buildZipPath = $null
$resolvedRetain = $null
$retainParent = $null
$previousPackagePath = $null
$previousPackageSha256 = $null
$baselinePackagePath = $null
$baselinePackageSha256 = $null

try {
  if ($isCallerPackage) {
    $zipPath = (Resolve-Path -LiteralPath $PackagePath -ErrorAction Stop).Path
    if (-not (Test-Path -LiteralPath $zipPath -PathType Leaf)) {
      throw "Specified deployment package does not exist: $PackagePath"
    }
  }
  else {
    if (-not [string]::IsNullOrWhiteSpace($RetainPackagePath)) {
      $resolvedRetain = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RetainPackagePath)
      $retainParent = Split-Path -Path $resolvedRetain -Parent
      if (-not [string]::IsNullOrWhiteSpace($retainParent) -and -not (Test-Path -LiteralPath $retainParent -PathType Container)) {
        $null = New-Item -ItemType Directory -Path $retainParent -Force
      }

      # Durably persist the original non-3.0.0 baseline BEFORE config-zip runs, so activation
      # failures, timeouts, metadata-recording failures, or retries NEVER relabel a 3.0.0 candidate
      # as the prior baseline.
      $retainStem = [IO.Path]::GetFileNameWithoutExtension($resolvedRetain)
      $retainExt = [IO.Path]::GetExtension($resolvedRetain)
      $baselineJournalPath = Join-Path $retainParent "$retainStem.baseline.json"
      if (Test-Path -LiteralPath $baselineJournalPath) {
        $journal = Get-Content -LiteralPath $baselineJournalPath -Raw | ConvertFrom-Json -AsHashtable
        $baselinePackagePath = [string]$journal['baselinePackagePath']
        $baselinePackageSha256 = ([string]$journal['baselinePackageSha256']).ToLowerInvariant()
        if (-not $baselinePackagePath -or $baselinePackageSha256 -cnotmatch '^[a-f0-9]{64}\z' -or
            -not (Test-Path -LiteralPath $baselinePackagePath -PathType Leaf) -or
            (Get-FileHash -LiteralPath $baselinePackagePath -Algorithm SHA256).Hash -ine $baselinePackageSha256 -or
            (Get-RetainedPackageVersion -Path $baselinePackagePath) -ne '2.2.0') {
          throw "Baseline package journal '$baselineJournalPath' does not identify an intact retained Maester 2.2.0 ZIP."
        }
      }
      elseif ((Test-Path -LiteralPath $resolvedRetain -PathType Leaf) -and
          (Get-RetainedPackageVersion -Path $resolvedRetain) -eq '2.2.0') {
        $baselinePackageSha256 = (Get-FileHash -LiteralPath $resolvedRetain -Algorithm SHA256).Hash.ToLowerInvariant()
        $baseShort = $baselinePackageSha256.Substring(0, 8)
        $baselinePackagePath = Join-Path $retainParent "$retainStem.baseline-$baseShort$retainExt"
        $tempSuffix = [guid]::NewGuid().ToString('N')
        $tmpBaseCopy = "$baselinePackagePath.$tempSuffix.tmp"
        $tmpJournal = "$baselineJournalPath.$tempSuffix.tmp"
        try {
          if (-not (Test-Path -LiteralPath $baselinePackagePath -PathType Leaf)) {
            Copy-Item -LiteralPath $resolvedRetain -Destination $tmpBaseCopy
            if ((Get-FileHash -LiteralPath $tmpBaseCopy -Algorithm SHA256).Hash -ine $baselinePackageSha256) {
              throw 'The retained ZIP changed while it was being copied.'
            }
            [IO.File]::Move($tmpBaseCopy, $baselinePackagePath)
          }
          if ((Get-FileHash -LiteralPath $baselinePackagePath -Algorithm SHA256).Hash -ine $baselinePackageSha256 -or
              (Get-RetainedPackageVersion -Path $baselinePackagePath) -ne '2.2.0') {
            throw "Existing baseline ZIP '$baselinePackagePath' is not the expected Maester 2.2.0 package."
          }
          [ordered]@{
            baselinePackagePath   = $baselinePackagePath
            baselinePackageSha256 = $baselinePackageSha256
            recordedAt            = (Get-Date).ToUniversalTime().ToString('o')
          } | ConvertTo-Json | Set-Content -LiteralPath $tmpJournal -Encoding utf8
          [IO.File]::Move($tmpJournal, $baselineJournalPath)
        }
        finally {
          Remove-Item -LiteralPath $tmpBaseCopy, $tmpJournal -Force -ErrorAction SilentlyContinue
        }
        Write-Host "Recorded baseline package at '$baselinePackagePath' (SHA-256: $baselinePackageSha256)."
      }

      $buildZipPath = "$resolvedRetain.build-$([guid]::NewGuid().ToString('N')).zip"
      & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $buildZipPath | Out-Null
      $zipPath = $buildZipPath
    }
    else {
      $shouldDeleteZip = $true
      $zipPath = Join-Path $temporaryRoot "function-app-deploy-$([guid]::NewGuid().ToString('N')).zip"
      & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $zipPath | Out-Null
    }
  }

  $packageSha256 = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
  if (-not [string]::IsNullOrWhiteSpace($ExpectedPackageSha256) -and
      -not [StringComparer]::OrdinalIgnoreCase.Equals($packageSha256, $ExpectedPackageSha256.Trim())) {
    throw "Deployment ZIP SHA-256 ($packageSha256) did not match expected ($($ExpectedPackageSha256.Trim()))."
  }

  Write-Host "Deploying function code to '$FunctionAppName' (ZIP SHA-256: $packageSha256)..."
  $azCommand = Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1
  $azPath = [IO.Path]::GetFullPath([string]$azCommand.Source)
  # Packaging can take time. Re-read ARM immediately before the ZIP mutation.
  $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
  $submissionAttempted = $true
  $deployResult = Invoke-BoundedAzDeployment -AzPath $azPath -Arguments @(
    'functionapp', 'deployment', 'source', 'config-zip',
    '--subscription', $SubscriptionId,
    '--resource-group', $ResourceGroupName,
    '--name', $FunctionAppName,
    '--src', $zipPath,
    '--timeout', '300',
    '--output', 'none',
    '--only-show-errors'
  ) -TimeoutSeconds $DeploymentTimeoutSeconds
  $deployOutput = $deployResult.Output
  $deployExitCode = $deployResult.ExitCode
  foreach ($line in $deployOutput) {
    $text = "$line"
    if ($text -match '^WARNING:\s*(.+)') {
      Write-Host "Deployment status: $($Matches[1])"
    } elseif ($text) {
      Write-Host $text
    }
  }
  if ($deployResult.TimedOut -or $deployResult.StreamsTimedOut -or $null -eq $deployExitCode) {
    throw "Function app ZIP deployment did not confirm completion before the local deadline. The remote deployment may still be active. Inspect its existing deployment before submitting another package. Preserved package: $zipPath"
  }
  if ($deployExitCode -ne 0) {
    # A CLI timeout can leave an active server deployment. Never upload another
    # package until that operation's actual result has been established.
    throw "Function app ZIP deployment did not confirm completion for '$FunctionAppName'. Inspect its existing deployment before submitting another package. Preserved package: $zipPath"
  }
  $submissionConfirmed = $true

  # Rotate any prior retained ZIP and promote the newly built ZIP ONLY AFTER config-zip succeeds,
  # so a failed deployment never overwrites the last known-good retained package.
  if ($resolvedRetain -and $buildZipPath) {
    if (Test-Path -LiteralPath $resolvedRetain -PathType Leaf) {
      $previousPackageSha256 = (Get-FileHash -LiteralPath $resolvedRetain -Algorithm SHA256 -ErrorAction Stop).Hash.ToLowerInvariant()
      $stem = [IO.Path]::GetFileNameWithoutExtension($resolvedRetain)
      $ext = [IO.Path]::GetExtension($resolvedRetain)
      $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddHHmmss')
      $shortHash = $previousPackageSha256.Substring(0, 8)
      $candidate = Join-Path $retainParent "$stem.prev-$stamp-$shortHash$ext"
      $suffix = 1
      while (Test-Path -LiteralPath $candidate) {
        $candidate = Join-Path $retainParent "$stem.prev-$stamp-$shortHash-$suffix$ext"
        $suffix++
      }
      [IO.File]::Copy($resolvedRetain, $candidate)
      $previousPackagePath = $candidate
      Write-Host "Preserved previous retained package at '$previousPackagePath' (SHA-256: $previousPackageSha256)."
    }
    [IO.File]::Move($buildZipPath, $resolvedRetain, $true)
    $buildZipPath = $null
    $zipPath = $resolvedRetain
  }

  Write-Host "Function code deployed successfully to '$FunctionAppName' (ZIP SHA-256: $packageSha256)."
  if ($PassThru) {
    return [pscustomobject]@{
      FunctionAppName       = $FunctionAppName
      PackagePath           = if ($shouldDeleteZip) { $null } else { $zipPath }
      PackageSha256         = $packageSha256
      Retained              = (-not $shouldDeleteZip)
      PreviousPackagePath   = $previousPackagePath
      PreviousPackageSha256 = $previousPackageSha256
      BaselinePackagePath   = $baselinePackagePath
      BaselinePackageSha256 = $baselinePackageSha256
    }
  }
}
finally {
  if (-not $submissionAttempted -and $buildZipPath -and (Test-Path -LiteralPath $buildZipPath)) {
    Remove-Item -LiteralPath $buildZipPath -Force -ErrorAction SilentlyContinue
  }
  if ($shouldDeleteZip -and $zipPath -and (-not $submissionAttempted -or $submissionConfirmed)) {
    try {
      Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
    }
    catch {
      Write-Verbose "Could not remove temporary deployment artifacts."
    }
  }
}
