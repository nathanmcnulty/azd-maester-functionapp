#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

  [Parameter(Mandatory = $false)]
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
  [ValidateSet('FC1', 'B1', 'Y1')]
  [string]$Plan = 'FC1',

  [string]$ApprovedDriftApprovalPath,
  [string]$ApprovedDriftApprovalSha256,
  [string]$ApprovedDriftInputRoot,
  [string]$ApprovedDriftOutputPath,
  [string]$ApprovedDriftModulePackageDirectory,

  [Parameter(Mandatory = $false)]
  [ValidateRange(1, 3600)]
  [int]$DeploymentTimeoutSeconds = 600
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$driftParameters = @('ApprovedDriftApprovalPath','ApprovedDriftApprovalSha256','ApprovedDriftInputRoot','ApprovedDriftOutputPath','ApprovedDriftModulePackageDirectory')
$buildApprovedDrift = @($driftParameters.Where({ $PSBoundParameters.ContainsKey($_) })).Count -gt 0
if ($buildApprovedDrift) {
  foreach ($parameter in $driftParameters) {
    if (-not $PSBoundParameters.ContainsKey($parameter) -or [string]::IsNullOrWhiteSpace($PSBoundParameters[$parameter])) {
      throw 'An approved drift build requires all approval, input and offline output arguments.'
    }
  }
  $ApprovedDriftModulePackageDirectory = (Resolve-Path -LiteralPath $ApprovedDriftModulePackageDirectory).Path
  if (-not [IO.Directory]::Exists($ApprovedDriftModulePackageDirectory)) {
    throw 'Approved drift build requires a local directory of locked module archives.'
  }
  $ApprovedDriftOutputPath = [IO.Path]::GetFullPath($ApprovedDriftOutputPath)
  if ([IO.Path]::GetExtension($ApprovedDriftOutputPath) -ine '.zip' -or
      -not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($ApprovedDriftOutputPath)) -or
      (Test-Path -LiteralPath $ApprovedDriftOutputPath)) {
    throw 'Approved drift output must be a new ZIP in an existing directory.'
  }
}
else {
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
}

$projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$srcPath = Join-Path -Path $projectRoot -ChildPath 'src'
if (-not (Test-Path -Path $srcPath -PathType Container)) {
  throw "Function app source directory was not found: $srcPath"
}

$requiredFiles = @('host.json', 'requirements.psd1', 'profile.ps1')
foreach ($file in $requiredFiles) {
  $filePath = Join-Path -Path $srcPath -ChildPath $file
  if (-not (Test-Path -Path $filePath)) {
    throw "Required function app file is missing: $filePath"
  }
}

$triggerPath = Join-Path -Path $srcPath -ChildPath 'MaesterTimerTrigger'
if (-not (Test-Path -Path $triggerPath -PathType Container)) {
  throw "Timer trigger function directory was not found: $triggerPath"
}

# Keep approved input copies beneath an owner-protected, exclusive directory.
$privateBuild = $null
if ($buildApprovedDrift) {
  Import-Module (Join-Path $srcPath 'MaesterDrift/Maester.DriftRun.psm1') -Force
  $privateBuild = New-MaesterDriftRunRoot
  $stagingPath = Join-Path $privateBuild.StagingParent 'package'
  $zipPath = Join-Path ([IO.Path]::GetDirectoryName($ApprovedDriftOutputPath)) ('.maester-zip-' + [guid]::NewGuid().ToString('N'))
}
else {
  $stagingPath = Join-Path -Path $temporaryRoot -ChildPath "func-staging-$([guid]::NewGuid().ToString('N'))"
  $zipFileName = "function-app-deploy-$(Get-Date -Format 'yyyyMMddHHmmss')-$([guid]::NewGuid().ToString('N')).zip"
  $zipPath = Join-Path -Path $temporaryRoot -ChildPath $zipFileName
}
$ownsZip = $false
try {
  Copy-Item -Path $srcPath -Destination $stagingPath -Recurse -Force

  # An explicit, independently approved input is the only package opt-in.
  if (Test-Path -LiteralPath (Join-Path $stagingPath 'ApprovedDrift')) {
    throw 'The Function source tree must not contain an approved drift package.'
  }
  if ($buildApprovedDrift) {
    Import-Module (Join-Path $stagingPath 'MaesterDrift/Maester.FunctionDrift.psm1') -Force
    Add-FunctionDriftPackage -PackageRoot $stagingPath -FunctionAppName $FunctionAppName `
      -ApprovalPath $ApprovedDriftApprovalPath -ExpectedApprovalSha256 $ApprovedDriftApprovalSha256 -InputRoot $ApprovedDriftInputRoot
  }

  # Adjust functionTimeout in host.json based on hosting plan.
  # Y1 (Consumption) maxes out at 10 minutes. B1/FC1 support longer timeouts.
  $hostJsonPath = Join-Path -Path $stagingPath -ChildPath 'host.json'
  if (Test-Path -Path $hostJsonPath) {
    $hostJson = Get-Content -Path $hostJsonPath -Raw | ConvertFrom-Json

    switch ($Plan) {
      'Y1' {
        # Consumption plan: max 10 minutes
        $hostJson.functionTimeout = '00:10:00'
      }
      'B1' {
        # App Service Basic (Dedicated): allow 30 minutes
        $hostJson.functionTimeout = '00:30:00'
      }
      'FC1' {
        # Flex Consumption: allow 30 minutes
        $hostJson.functionTimeout = '00:30:00'
      }
    }

    $hostJson | ConvertTo-Json -Depth 10 | Set-Content -Path $hostJsonPath -Encoding utf8
    Write-Host "Set functionTimeout to $($hostJson.functionTimeout) for plan $Plan"
  }

  # Bundle exact, SHA-256 verified modules for every hosting plan. Managed
  # dependencies and Save-Module can otherwise drift between deployments.
  $hostJson = Get-Content -LiteralPath $hostJsonPath -Raw | ConvertFrom-Json
  $hostJson.managedDependency = [pscustomobject]@{ enabled = $false }
  $hostJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $hostJsonPath -Encoding utf8
  Set-Content -LiteralPath (Join-Path $stagingPath 'requirements.psd1') -Value '@{}' -Encoding utf8

  $moduleNames = @('Az.Accounts', 'Microsoft.Graph.Authentication', 'Maester', 'Pester', 'DnsClient-PS')
  if ($IncludeExchange) { $moduleNames += @('ExchangeOnlineManagement', 'PackageManagement', 'PowerShellGet') }
  if ($IncludeTeams) { $moduleNames += 'MicrosoftTeams' }
  $modulesPath = Join-Path $stagingPath 'Modules'
  New-Item -ItemType Directory -Path $modulesPath -Force | Out-Null
  $installerParameters = @{
    LockPath = Join-Path $projectRoot 'runtime-packages.lock.json'
    DestinationRoot = $modulesPath
    PackageNames = $moduleNames
  }
  if ($buildApprovedDrift) {
    $installerParameters['PackageDirectory'] = $ApprovedDriftModulePackageDirectory
  }
  & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @installerParameters
  if (-not $?) { throw 'Locked module installer did not complete.' }

  Write-Host "Creating deployment package from staging directory"

  if (Test-Path -LiteralPath $zipPath) {
    throw "Refusing to overwrite an existing deployment package: $zipPath"
  }

  # Use .NET compression to create the zip reliably
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  if ($buildApprovedDrift) {
    if ($IsWindows) {
      $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
      $acl = [Security.AccessControl.FileSecurity]::new()
      $acl.SetOwner($sid)
      $acl.SetAccessRuleProtection($true, $false)
      $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
      $stream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($zipPath), 'CreateNew', 'FullControl', 'None', 4096, 'None', $acl)
    }
    else {
      $options = [IO.FileStreamOptions]::new()
      $options.Mode = [IO.FileMode]::CreateNew
      $options.Access = [IO.FileAccess]::Write
      $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
      $stream = [IO.File]::Open($zipPath, $options)
    }
    $ownsZip = $true
    try { [IO.Compression.ZipFile]::CreateFromDirectory($stagingPath, $stream) }
    finally { $stream.Dispose() }
  }
  else {
    [IO.Compression.ZipFile]::CreateFromDirectory($stagingPath, $zipPath)
  }

  $zipSizeKB = [math]::Round((Get-Item -LiteralPath $zipPath -Force).Length / 1024, 1)
  Write-Host "Deployment package created: $zipPath ($zipSizeKB KB)"

  if ($buildApprovedDrift) {
    # This ZIP contains explicitly approved private input data. A native submission
    # requires its own reviewed artifact, target and runtime approval.
    [IO.File]::Move($zipPath, $ApprovedDriftOutputPath, $false)
    [pscustomobject]@{
      Path = $ApprovedDriftOutputPath
      Sha256 = (Get-FileHash -LiteralPath $ApprovedDriftOutputPath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return
  }
}
finally {
  if ($privateBuild) {
    if ($ownsZip -and (Test-Path -LiteralPath $zipPath)) {
      Remove-Item -LiteralPath $zipPath -Force -ErrorAction Stop
    }
    Remove-DriftOwnedDirectory -Path $privateBuild.Root -Parent $privateBuild.Parent `
      -LeafPattern ('^' + [regex]::Escape($privateBuild.Leaf) + '\z')
  }
}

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

Write-Host "Deploying function code to '$FunctionAppName'..."
$azCommand = Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1
$azPath = [IO.Path]::GetFullPath([string]$azCommand.Source)
# Packaging can take time. Re-read ARM immediately before the ZIP mutation.
$null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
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

Write-Host "Function code deployed successfully to '$FunctionAppName'."

# Clean up temp artifacts
try {
  $temporaryPrefix = $temporaryRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
  $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
  foreach ($target in @($zipPath, $stagingPath)) {
    if (-not [IO.Path]::GetFullPath($target).StartsWith($temporaryPrefix, $comparison)) {
      throw 'Temporary artifact cleanup target is outside the selected temporary directory.'
    }
  }
  Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
  if (Test-Path -LiteralPath $stagingPath) {
    Remove-Item -LiteralPath $stagingPath -Recurse -Force -ErrorAction SilentlyContinue
  }
}
catch {
  Write-Verbose "Could not remove temporary deployment artifacts."
}
