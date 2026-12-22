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

  [guid]$ExpectedPrincipalId,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeExchange,

  [Parameter(Mandatory = $false)]
  [switch]$IncludeTeams,

  [Parameter(Mandatory = $false)]
  [ValidateSet('FC1', 'B1')]
  [string]$Plan = 'FC1',

  [string]$ApprovedDriftApprovalPath,
  [string]$ApprovedDriftApprovalSha256,
  [string]$ApprovedDriftInputRoot,
  [string]$ApprovedDriftOutputPath,
  [string]$ApprovedDriftModulePackageDirectory,

  [Parameter(Mandatory = $false)]
  [ValidateRange(1, 3600)]
  [int]$DeploymentTimeoutSeconds = 600,

  [switch]$EnableCustomTests,
  [string]$CustomPackageRoot,
  [string]$CustomManifestSha256,

  [string]$PreparedPackageDirectory,
  [ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$PreparedPackageSha256,
  [ValidatePattern('\A[0-9a-f]{40}\z')][string]$PreparedSourceRevision,
  [string]$PreparedModulePackageDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$driftParameters = @('ApprovedDriftApprovalPath','ApprovedDriftApprovalSha256','ApprovedDriftInputRoot','ApprovedDriftOutputPath','ApprovedDriftModulePackageDirectory')
$buildApprovedDrift = @($driftParameters.Where({ $PSBoundParameters.ContainsKey($_) })).Count -gt 0
$preparedParameters = 'PreparedPackageDirectory', 'PreparedPackageSha256', 'PreparedSourceRevision', 'PreparedModulePackageDirectory'
$deployPrepared = @($preparedParameters.Where({ $PSBoundParameters.ContainsKey($_) })).Count -gt 0
if ($deployPrepared) {
  foreach ($parameter in $preparedParameters + @('TenantId', 'Plan', 'ExpectedPrincipalId')) {
    if (-not $PSBoundParameters.ContainsKey($parameter) -or [string]::IsNullOrWhiteSpace($PSBoundParameters[$parameter])) {
      throw 'Prepared deployment requires all package approval inputs and an explicit tenant, plan and principal.'
    }
  }
  if ($ExpectedPrincipalId -eq [guid]::Empty) { throw 'Prepared deployment requires a nonzero expected principal.' }
  if ($buildApprovedDrift -or $EnableCustomTests -or $PSBoundParameters.ContainsKey('CustomPackageRoot') -or
      $PSBoundParameters.ContainsKey('CustomManifestSha256')) {
    throw 'Prepared deployment cannot be combined with custom or approved drift package arguments.'
  }
}
if ($buildApprovedDrift -and ($EnableCustomTests -or $PSBoundParameters.ContainsKey('CustomPackageRoot') -or
    $PSBoundParameters.ContainsKey('CustomManifestSha256'))) {
  throw 'Approved drift and custom test package arguments cannot be combined.'
}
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
  if (-not $PSBoundParameters.ContainsKey('TenantId')) { $TenantId = $env:AZURE_TENANT_ID }
  if ([string]::IsNullOrWhiteSpace($TenantId)) {
    throw 'TenantId is required. Pass -TenantId or set AZURE_TENANT_ID to the expected tenant.'
  }
  # Fail before package preparation or module downloads, independently of the caller.
  $target = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
  $SubscriptionId = $target.id
  $TenantId = $target.tenantId

  if (-not $deployPrepared) {
    $temporaryPath = if ([string]::IsNullOrWhiteSpace($env:TEMP)) { [IO.Path]::GetTempPath() } else { $env:TEMP }
    $temporaryRoot = (Resolve-Path -LiteralPath $temporaryPath -ErrorAction Stop).ProviderPath
  }
}

if ($buildApprovedDrift) {
  $projectRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
  $srcPath = Join-Path -Path $projectRoot -ChildPath 'src'
  & (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -SourcePath $srcPath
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
  Import-Module (Join-Path $srcPath 'MaesterDrift/Maester.DriftRun.psm1') -Force
  $privateBuild = New-MaesterDriftRunRoot
  $stagingPath = Join-Path $privateBuild.StagingParent 'package'
  $zipPath = Join-Path ([IO.Path]::GetDirectoryName($ApprovedDriftOutputPath)) ('.maester-zip-' + [guid]::NewGuid().ToString('N'))
  $ownsZip = $false
  try {
    Copy-Item -Path $srcPath -Destination $stagingPath -Recurse -Force

    # An explicit, independently approved input is the only package opt-in.
    if (Test-Path -LiteralPath (Join-Path $stagingPath '_maester-custom')) {
      throw 'The Function source tree must not contain an approved custom test package.'
    }
    if (Test-Path -LiteralPath (Join-Path $stagingPath 'ApprovedDrift')) {
      throw 'The Function source tree must not contain an approved drift package.'
    }
    if (Test-Path -LiteralPath (Join-Path $stagingPath 'MaesterTimerTrigger/Maester300Assessment.ps1')) {
      throw 'Approved drift packages require Maester 2.2.0.'
    }
    $lockPath = Join-Path $projectRoot 'runtime-packages.lock.json'
    $lock = Get-Content -LiteralPath $lockPath -Raw | ConvertFrom-Json
    $maester = @($lock.packages | Where-Object name -CEQ 'Maester')
    if ($maester.Count -ne 1 -or $maester[0].version -cne '2.2.0') {
      throw 'Approved drift packages require Maester 2.2.0.'
    }
    Import-Module (Join-Path $stagingPath 'MaesterDrift/Maester.FunctionDrift.psm1') -Force
    Add-FunctionDriftPackage -PackageRoot $stagingPath -FunctionAppName $FunctionAppName `
      -ApprovalPath $ApprovedDriftApprovalPath -ExpectedApprovalSha256 $ApprovedDriftApprovalSha256 -InputRoot $ApprovedDriftInputRoot

    $hostJsonPath = Join-Path -Path $stagingPath -ChildPath 'host.json'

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
      LockPath = $lockPath
      DestinationRoot = $modulesPath
      PackageNames = $moduleNames
    }
    $installerParameters['PackageDirectory'] = $ApprovedDriftModulePackageDirectory
    & (Join-Path $PSScriptRoot 'Install-LockedModules.ps1') @installerParameters
    if (-not $?) { throw 'Locked module installer did not complete.' }

    Write-Host "Creating deployment package from staging directory"

    if (Test-Path -LiteralPath $zipPath) {
      throw "Refusing to overwrite an existing deployment package: $zipPath"
    }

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
      $options.Access = [IO.FileAccess]::ReadWrite
      $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
      $stream = [IO.File]::Open($zipPath, $options)
    }
    $ownsZip = $true
    try { & (Join-Path $PSScriptRoot 'Write-FunctionPackageZip.ps1') -StagingPath $stagingPath -Stream $stream -Plan $Plan }
    finally { $stream.Dispose() }

    $zipSizeKB = [math]::Round((Get-Item -LiteralPath $zipPath -Force).Length / 1024, 1)
    Write-Host "Deployment package created: $zipPath ($zipSizeKB KB)"

    # This ZIP contains explicitly approved private input data. A native submission
    # requires its own reviewed artifact, target and runtime approval.
    [IO.File]::Move($zipPath, $ApprovedDriftOutputPath, $false)
    $ownsZip = $false
    [pscustomobject]@{
      Path = $ApprovedDriftOutputPath
      Sha256 = (Get-FileHash -LiteralPath $ApprovedDriftOutputPath -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return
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
      StandardOutput = $stdout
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

function Get-FunctionWorkerBinding {
  $query = if ($deployPrepared) {
    '{id:id,kind:kind,identity:identity,planId:appServicePlanId}'
  } else { '{id:id,kind:kind,identity:identity}' }
  $siteJson = & $azPath functionapp show @siteArguments --query $query --output json --only-show-errors 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $siteJson) { throw 'Could not verify the exact Function app identity before ZIP deployment.' }
  $site = ($siteJson -join "`n") | ConvertFrom-Json -AsHashtable -NoEnumerate
  $resourceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName"
  $sami = [guid]::Empty
  if ($site -isnot [Collections.IDictionary] -or $site['id'] -isnot [string] -or $site['id'] -ine $resourceId -or
      $site['kind'] -isnot [string] -or 'functionapp' -notin ($site['kind'] -split ',') -or
      $site['identity'] -isnot [Collections.IDictionary] -or $site['identity']['type'] -isnot [string] -or
      'SystemAssigned' -notin ($site['identity']['type'] -split ',\s*') -or
      $site['identity']['tenantId'] -isnot [string] -or $site['identity']['tenantId'] -ine $TenantId -or
      $site['identity']['principalId'] -isnot [string] -or
      -not [guid]::TryParseExact($site['identity']['principalId'], 'D', [ref]$sami) -or $sami -eq [guid]::Empty -or
      ($hasExpectedPrincipal -and $sami -ne $ExpectedPrincipalId)) {
    throw 'The Function app system-assigned identity does not match the selected deployment.'
  }
  if ($deployPrepared) {
    if ('linux' -notin ($site['kind'] -split ',\s*')) {
      throw 'Prepared deployment requires a Linux Function app.'
    }
    $planId = $site['planId']
    $scope = [regex]::Escape("/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName")
    if ($planId -isnot [string] -or $planId -notmatch "\A$scope/providers/Microsoft\.Web/serverfarms/[A-Za-z0-9-]+\z") {
      throw 'The prepared deployment hosting plan is outside the selected scope or missing.'
    }
    $planJson = & $azPath appservice plan show --ids $planId --subscription $SubscriptionId `
      --query '{id:id,sku:sku.name,linux:reserved}' --output json --only-show-errors 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $planJson) { throw 'Could not verify the prepared deployment hosting plan.' }
    $actualPlan = ($planJson -join "`n") | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($actualPlan -isnot [Collections.IDictionary] -or $actualPlan['id'] -isnot [string] -or $actualPlan['id'] -ine $planId -or
        $actualPlan['sku'] -isnot [string] -or $actualPlan['sku'] -ine $Plan) {
      throw 'The Function hosting plan differs from the approved package plan.'
    }
    if ($actualPlan['linux'] -isnot [bool] -or -not $actualPlan['linux']) {
      throw 'Prepared deployment requires a Linux hosting plan.'
    }
  }
  [pscustomobject]@{
    Setting = "$($FunctionAppName.ToLowerInvariant()):${SubscriptionId}:${TenantId}:$($sami.ToString('D'))"
    PlanId = if ($deployPrepared) { $planId }
  }
}

function Write-FunctionDeploymentIntent {
  param([string]$Path, [System.Collections.IDictionary]$Record)

  if ($IsWindows) {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
    $acl = [Security.AccessControl.FileSecurity]::new()
    $acl.SetOwner($sid)
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'Allow'))
    $intentStream = [IO.FileSystemAclExtensions]::Create([IO.FileInfo]::new($Path), 'CreateNew', 'FullControl', 'None', 4096, 'None', $acl)
  }
  else {
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::CreateNew
    $options.Access = [IO.FileAccess]::Write
    $options.UnixCreateMode = [IO.UnixFileMode]'UserRead,UserWrite'
    $intentStream = [IO.File]::Open($Path, $options)
  }
  try {
    $bytes = [Text.Encoding]::UTF8.GetBytes(($Record | ConvertTo-Json -Compress) + "`n")
    $intentStream.Write($bytes, 0, $bytes.Length)
    $intentStream.Flush($true)
  }
  finally { $intentStream.Dispose() }
}

function Get-StagedFunctionWorkerBinding {
  $result = Invoke-BoundedAzDeployment -AzPath $azPath -Arguments (@(
    'functionapp', 'config', 'appsettings', 'list'
  ) + $siteArguments + @(
    '--query', "[?name=='MAESTER_WORKER_IDENTITY'].value", '--output', 'json', '--only-show-errors'
  )) -TimeoutSeconds $bindingTimeoutSeconds
  if ($result.TimedOut -or $result.StreamsTimedOut -or $result.ExitCode -ne 0 -or
      [string]::IsNullOrWhiteSpace($result.StandardOutput)) {
    throw 'Could not read the Function app identity binding before ZIP deployment.'
  }
  try { $values = $result.StandardOutput | ConvertFrom-Json -NoEnumerate }
  catch { throw 'The Function app identity binding returned an unexpected response.' }
  if ($values -isnot [array] -or $values.Count -gt 1 -or ($values.Count -eq 1 -and $values[0] -isnot [string])) {
    throw 'The Function app identity binding returned an unexpected shape.'
  }
  if ($values.Count -eq 1) { return $values[0] }
}

$preparedRoot = $null
$preparedStream = $null
$retainPreparedRoot = $false
try {
  $package = $null
  if ($deployPrepared) {
    Import-Module (Join-Path $PSScriptRoot '../src/MaesterDrift/Maester.DriftRun.psm1') -Force
    $preparedRoot = New-MaesterDriftRunRoot
    $inputDirectory = Get-Item -LiteralPath $PreparedPackageDirectory -Force
    if ($inputDirectory -isnot [IO.DirectoryInfo] -or $inputDirectory.LinkType) {
      throw 'The prepared package directory must be an ordinary directory.'
    }
    foreach ($name in 'function.zip', 'manifest.json') {
      $inputFile = Get-Item -LiteralPath (Join-Path $inputDirectory.FullName $name) -Force
      if ($inputFile -isnot [IO.FileInfo] -or $inputFile.LinkType) {
        throw 'The prepared ZIP and manifest must be ordinary files.'
      }
      [IO.File]::Copy($inputFile.FullName, (Join-Path $preparedRoot.StagingParent $name), $false)
    }
    $zipPath = Join-Path $preparedRoot.StagingParent 'function.zip'
    if ((Get-FileHash -LiteralPath $zipPath).Hash -ine $PreparedPackageSha256) {
      throw 'The prepared ZIP does not match the approved SHA-256.'
    }
    $verifiedPackage = & (Join-Path $PSScriptRoot 'Build-FunctionPackage.ps1') -Verify `
      -OutputDirectory $preparedRoot.StagingParent -SourceRevision $PreparedSourceRevision `
      -PackageDirectory $PreparedModulePackageDirectory -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams
    if (-not $verifiedPackage.Verified -or $verifiedPackage.ZipSha256 -ine $PreparedPackageSha256) {
      throw 'The independently verified ZIP does not match the approved SHA-256.'
    }
  }
  elseif ($EnableCustomTests -or $PSBoundParameters.ContainsKey('CustomPackageRoot') -or $PSBoundParameters.ContainsKey('CustomManifestSha256')) {
    $packageOptions = @{
      Plan = $Plan
      IncludeExchange = $IncludeExchange
      IncludeTeams = $IncludeTeams
      TemporaryRoot = $temporaryRoot
    }
    foreach ($name in 'EnableCustomTests', 'CustomPackageRoot', 'CustomManifestSha256') {
      if ($PSBoundParameters.ContainsKey($name)) { $packageOptions[$name] = $PSBoundParameters[$name] }
    }
    $package = & (Join-Path $PSScriptRoot 'New-MaesterFunctionPackage.ps1') @packageOptions
    $zipPath = $package.Path
    Write-Host "Deployment package SHA-256: $($package.Sha256)"
  }
  else {
    $zipFileName = "function-app-deploy-$(Get-Date -Format 'yyyyMMddHHmmss')-$([guid]::NewGuid().ToString('N')).zip"
    $zipPath = Join-Path -Path $temporaryRoot -ChildPath $zipFileName
    & (Join-Path $PSScriptRoot 'New-FunctionPackage.ps1') -Plan $Plan -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams -ZipPath $zipPath
  }

  Write-Host "Deploying function code to '$FunctionAppName'..."
  $azCommand = Get-Command az -CommandType Application -ErrorAction Stop | Select-Object -First 1
  $azPath = [IO.Path]::GetFullPath([string]$azCommand.Source)
  # Packaging can take time. Re-read ARM immediately before the ZIP mutation.
  $null = Get-AzCliSubscriptionContext -SubscriptionId $SubscriptionId -TenantId $TenantId
  $siteArguments = @('--subscription', $SubscriptionId, '--resource-group', $ResourceGroupName, '--name', $FunctionAppName)
  $hasExpectedPrincipal = $PSBoundParameters.ContainsKey('ExpectedPrincipalId')
  $targetBinding = Get-FunctionWorkerBinding
  $binding = $targetBinding.Setting
  $bindingTimeoutSeconds = [Math]::Min(30, $DeploymentTimeoutSeconds)
  $bindingIntentPath = $null
  $bindingWriteAcknowledged = $true
  if (-not [string]::Equals((Get-StagedFunctionWorkerBinding), $binding, [StringComparison]::Ordinal)) {
    $bindingIntentPath = "$zipPath.worker-identity-intent.json"
    Write-FunctionDeploymentIntent -Path $bindingIntentPath -Record ([ordered]@{
      schemaVersion = 1
      operation = 'FunctionWorkerIdentitySettingIntent'
      preparedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
      resourceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName"
      settingName = 'MAESTER_WORKER_IDENTITY'
      valueSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($binding))).ToLowerInvariant()
    })
    Write-Host "Local worker identity setting intent: $bindingIntentPath"
    $retainPreparedRoot = $deployPrepared
    try {
      $bindingWrite = Invoke-BoundedAzDeployment -AzPath $azPath -Arguments (@(
        'functionapp', 'config', 'appsettings', 'set'
      ) + $siteArguments + @(
        '--settings', "MAESTER_WORKER_IDENTITY=$binding", '--output', 'none', '--only-show-errors'
      )) -TimeoutSeconds $bindingTimeoutSeconds
      $bindingWriteAcknowledged = -not $bindingWrite.TimedOut -and -not $bindingWrite.StreamsTimedOut -and $bindingWrite.ExitCode -eq 0
    }
    catch { $bindingWriteAcknowledged = $false }
  }
  $currentBinding = Get-FunctionWorkerBinding
  if ($currentBinding.Setting -cne $binding -or $currentBinding.PlanId -ine $targetBinding.PlanId) {
    throw 'The Function app identity or hosting plan changed before ZIP deployment.'
  }
  try { $readBackBinding = Get-StagedFunctionWorkerBinding }
  catch { throw 'The Function app identity binding was not confirmed before ZIP deployment. Verify its setting before retrying.' }
  if (-not [string]::Equals($readBackBinding, $binding, [StringComparison]::Ordinal)) {
    throw 'The Function app identity binding was not confirmed before ZIP deployment. Verify its setting before retrying.'
  }
  if (-not $bindingWriteAcknowledged) {
    Write-Host 'Exact readback confirmed the worker identity setting after an unconfirmed write.'
  }
  if ($deployPrepared) {
    $preparedStream = [IO.File]::Open($zipPath, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read)
    $submissionHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($preparedStream)).ToLowerInvariant()
    if ($submissionHash -ine $PreparedPackageSha256) { throw 'The verified prepared ZIP changed before submission.' }
  }
  else { $submissionHash = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant() }
  # Preserve local intent before starting the CLI. It grants no authority and says
  # nothing about whether the request reached Azure.
  $intentPath = "$zipPath.submission-intent.json"
  $intent = [ordered]@{
    schemaVersion = 1
    operation = 'FunctionZipSubmissionIntent'
    preparedAtUtc = [DateTimeOffset]::UtcNow.ToString('o')
    tenantId = $TenantId
    resourceId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Web/sites/$FunctionAppName"
    principalId = ($binding -split ':')[-1]
    plan = $Plan
    sha256 = $submissionHash
  }
  if ($deployPrepared) {
    $intent.sourceRevision = $PreparedSourceRevision
    $intent.manifestSha256 = $verifiedPackage.ManifestSha256
  }
  Write-FunctionDeploymentIntent -Path $intentPath -Record $intent
  Write-Host "Local ZIP submission intent: $intentPath"

  $retainPreparedRoot = $deployPrepared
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

  $retainPreparedRoot = $false
  Write-Host "Function code deployed successfully to '$FunctionAppName'."

  if ($deployPrepared) { return }

  # Preserve the private workspace on an unconfirmed submission and remove it only after success.
  try {
    if ($package) {
      $workspace = [IO.Path]::GetFullPath($package.Workspace)
      $parent = [IO.Path]::GetDirectoryName($workspace)
      $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
      if (-not [string]::Equals($parent, [IO.Path]::TrimEndingDirectorySeparator($temporaryRoot), $comparison) -or
          -not [string]::Equals([IO.Path]::GetFullPath($zipPath), (Join-Path $workspace 'function-app.zip'), $comparison)) {
        throw 'Temporary artifact cleanup target is outside the selected package workspace.'
      }
      Remove-Item -LiteralPath $workspace -Recurse -Force -ErrorAction Stop
    }
    else {
      $temporaryPrefix = $temporaryRoot.TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
      $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
      if (-not [IO.Path]::GetFullPath($zipPath).StartsWith($temporaryPrefix, $comparison)) {
        throw 'Temporary artifact cleanup target is outside the selected temporary directory.'
      }
      Remove-Item -LiteralPath $zipPath -Force -ErrorAction Stop
      Remove-Item -LiteralPath $intentPath -Force -ErrorAction Stop
      if ($bindingIntentPath) { Remove-Item -LiteralPath $bindingIntentPath -Force -ErrorAction Stop }
    }
  }
  catch {
    Write-Verbose 'Could not remove temporary deployment artifacts.'
  }
}
finally {
  if ($preparedStream) { $preparedStream.Dispose() }
  if ($preparedRoot -and -not $retainPreparedRoot) {
    try {
      Remove-DriftOwnedDirectory -Path $preparedRoot.Root -Parent $preparedRoot.Parent `
        -LeafPattern ('^' + [regex]::Escape($preparedRoot.Leaf) + '\z')
    }
    catch { Write-Warning "Could not remove temporary prepared deployment artifacts: $($preparedRoot.Root)" }
  }
}
