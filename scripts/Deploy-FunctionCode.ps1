[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [string]$SubscriptionId,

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
  [string]$ApprovedDriftModulePackageDirectory
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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

# Keep approved input copies beneath an owner-protected, exclusive directory.
$privateBuild = $null
if ($buildApprovedDrift) {
  Import-Module (Join-Path $srcPath 'MaesterDrift/Maester.DriftRun.psm1') -Force
  $privateBuild = New-MaesterDriftRunRoot
  $stagingPath = Join-Path $privateBuild.StagingParent 'package'
  $zipPath = Join-Path ([IO.Path]::GetDirectoryName($ApprovedDriftOutputPath)) ('.maester-zip-' + [guid]::NewGuid().ToString('N'))
}
else {
  $stagingPath = Join-Path ([IO.Path]::GetTempPath()) "func-staging-$([guid]::NewGuid().ToString('N'))"
  $zipPath = $stagingPath + '.zip'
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
  $ownsZip = $true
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


Write-Host "Deploying function code to '$FunctionAppName'..."
$maxRetries = 3
$deployed = $false
for ($attempt = 1; $attempt -le $maxRetries; $attempt++) {
  Write-Host "Zip deploy attempt $attempt of $maxRetries..."
  $deployOutput = & az functionapp deployment source config-zip `
    --subscription $SubscriptionId `
    --resource-group $ResourceGroupName `
    --name $FunctionAppName `
    --src $zipPath `
    --timeout 300 `
    --output none `
    --only-show-errors 2>&1
  foreach ($line in $deployOutput) {
    $text = if ($line -is [System.Management.Automation.ErrorRecord]) { $line.Exception.Message } else { "$line" }
    if ($text -match '^WARNING:\s*(.+)') {
      Write-Host "Deployment status: $($Matches[1])"
    } elseif ($text) {
      Write-Host $text
    }
  }
  if ($LASTEXITCODE -eq 0) {
    $deployed = $true
    break
  }
  if ($attempt -lt $maxRetries) {
    Write-Host "Zip deploy attempt $attempt failed (SCM timeout). Retrying in 30 seconds..."
    Start-Sleep -Seconds 30
  }
}
if (-not $deployed) {
  throw "Function app zip deployment failed for '$FunctionAppName' after $maxRetries attempts."
}

Write-Host "Function code deployed successfully to '$FunctionAppName'."

}
finally {
  if (($ownsZip -or -not $buildApprovedDrift) -and (Test-Path -LiteralPath $zipPath)) {
    Remove-Item -LiteralPath $zipPath -Force -ErrorAction Stop
  }
  if ($privateBuild) {
    Remove-DriftOwnedDirectory -Path $privateBuild.Root -Parent $privateBuild.Parent `
      -LeafPattern ('^' + [regex]::Escape($privateBuild.Leaf) + '\z')
  }
  elseif (Test-Path -LiteralPath $stagingPath) {
    Remove-Item -LiteralPath $stagingPath -Recurse -Force -ErrorAction Stop
  }
}
