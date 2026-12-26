#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repo = Split-Path $PSScriptRoot -Parent
$builder = Join-Path $repo 'scripts/Build-FunctionPackage.ps1'
$check = Join-Path $repo 'scripts/Test-FunctionRollbackCustody.ps1'
$revision = git -C $repo rev-parse HEAD
if ($LASTEXITCODE) { throw 'Missing package source revision.' }

function Digest($Path) { (Get-FileHash -LiteralPath $Path).Hash.ToLowerInvariant() }
function Reject($Label, [scriptblock]$Action, $Pattern = '*') {
  try { & $Action | Out-Null }
  catch {
    if ($_.Exception.Message -notlike $Pattern) { throw }
    Write-Host "Rejected $Label"
    return
  }
  throw "Accepted $Label"
}

# Synthetic prior success only. The record and independent anchors would come
# from a protected historical source outside the builder and verifier.
function New-FixtureBindings($Plan, $ZipPath) {
  $record = [ordered]@{
    schemaVersion = 1
    disposition = 'KnownGood'
    maesterVersion = '2.2.0'
    plan = $Plan
    tenantId = '22222222-2222-4222-8222-222222222222'
    functionResourceId = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/rg-test/providers/Microsoft.Web/sites/func-test'
    deploymentId = 'fixture-009'
    validationId = '33333333-3333-4333-8333-333333333333'
    evidenceSha256 = 'f' * 64
    zipSha256 = Digest $ZipPath
    zipLength = (Get-Item -LiteralPath $ZipPath).Length
  }
  $path = Join-Path $work "$Plan-record.json"
  $record | ConvertTo-Json -Compress | Set-Content -LiteralPath $path
  @{
    ZipPath = $ZipPath
    RecordPath = $path
    ExpectedZipSha256 = $record.zipSha256
    ExpectedRecordSha256 = Digest $path
    ExpectedTenantId = $record.tenantId
    ExpectedFunctionResourceId = $record.functionResourceId
    ExpectedPlan = $Plan
    ExpectedDeploymentId = $record.deploymentId
  }
}

function Test-RetainedZip($Plan, $Retained, $Rebuilt, $Candidate) {
  $binding = New-FixtureBindings $Plan $Retained
  $record = $binding.RecordPath
  $original = [IO.File]::ReadAllText($record)
  $fresh = Join-Path $work "$Plan-newest.zip"
  Copy-Item -LiteralPath $Rebuilt -Destination $fresh
  [IO.File]::SetLastWriteTimeUtc($fresh, [datetime]::UtcNow.AddDays(1))
  $result = & $check @binding
  if (-not $result.LocalBytesVerified -or $result.HostedBytesVerified -or $result.ZipSha256 -cne (Digest $Retained) -or
      $result.RecordSha256 -cne (Digest $record)) { throw 'Unexpected custody result.' }
  Write-Host "$Plan matched only the retained ZIP despite a newer 2.2 build. No hosted proof."

  $bad = $binding.Clone()
  $bad.ZipPath = $fresh
  Reject 'different fresh 2.2 ZIP' { & $check @bad } 'custody.zipMismatch'
  $bad.ZipPath = $Candidate
  Reject '3.0 ZIP substitution' { & $check @bad } 'custody.zipMismatch'
  $bad.ZipPath = Join-Path $work 'absent.zip'
  Reject 'missing file despite newer ZIP' { & $check @bad }
  $bad.ZipPath = $work
  Reject 'directory selection' { & $check @bad } 'custody.invalidFile'
  if (-not $IsWindows) {
    $bad.ZipPath = Join-Path $work "$Plan-link.zip"
    $null = New-Item -ItemType SymbolicLink -Path $bad.ZipPath -Target $Retained
    Reject 'linked ZIP' { & $check @bad } 'custody.invalidFile'
    $bad = $binding.Clone()
    $bad.RecordPath = Join-Path $work "$Plan-link.json"
    $null = New-Item -ItemType SymbolicLink -Path $bad.RecordPath -Target $record
    Reject 'linked record' { & $check @bad } 'custody.invalidFile'
  }
  $bad = $binding.Clone()
  $bad.ZipPath = Join-Path $work "$Plan-altered.zip"
  Copy-Item -LiteralPath $Retained -Destination $bad.ZipPath
  $file = [IO.File]::OpenWrite($bad.ZipPath)
  try { $file.WriteByte(0) } finally { $file.Dispose() }
  Reject 'same-length corruption' { & $check @bad } 'custody.zipMismatch'

  $changes = @{
    ExpectedPlan = $(if ($Plan -eq 'B1') { 'FC1' } else { 'B1' })
    ExpectedTenantId = '44444444-4444-4444-8444-444444444444'
    ExpectedFunctionResourceId = $binding.ExpectedFunctionResourceId + '-other'
    ExpectedDeploymentId = 'fixture-010'
    ExpectedRecordSha256 = 'a' * 64
    ExpectedZipSha256 = 'a' * 64
  }
  foreach ($name in $changes.Keys) {
    $bad = $binding.Clone()
    $bad[$name] = $changes[$name]
    Reject "wrong $name" { & $check @bad } 'custody.*'
  }
  $bad = $binding.Clone()
  $bad.ExpectedZipSha256 = @($binding.ExpectedZipSha256)
  Reject 'array digest' { & $check @bad } 'custody.invalidDigest'
  [IO.File]::AppendAllText($record, ' ')
  Reject 'record byte change' { & $check @binding } 'custody.recordMismatch'
  foreach ($case in 'duplicate','alias','extra','missing','type','disposition','validation','length','evidence','trailing') {
    $text = switch ($case) {
      'duplicate' { $original.Replace('{','{"plan":"B1",') }
      'alias' { $original.Replace('"plan"', '"Plan"') }
      'extra' { $original.Replace('{','{"extra":true,') }
      'missing' { $original.Replace('"schemaVersion":1,','') }
      'type' { $original.Replace('"KnownGood"','["KnownGood"]') }
      'disposition' { $original.Replace('KnownGood','Pending') }
      'validation' { $original.Replace('33333333-3333-4333-8333-333333333333',[guid]::Empty.ToString()) }
      'length' { $original -replace '"zipLength":\d+', '"zipLength":1' }
      'evidence' { $original.Replace(('f' * 64), 'absent') }
      'trailing' { $original + '{}' }
    }
    [IO.File]::WriteAllText($record, $text)
    $bad = $binding.Clone()
    $bad.ExpectedRecordSha256 = Digest $record
    Reject "re-pinned invalid record $case" { & $check @bad }
  }
  $bad = New-FixtureBindings $Plan $Candidate
  Reject 'candidate mislabeled as legacy even with matching digests' { & $check @bad } 'custody.unexpectedMember'
  $invalid = Join-Path $work "$Plan-empty.zip"
  [IO.Compression.ZipFile]::Open($invalid, [IO.Compression.ZipArchiveMode]::Create).Dispose()
  $bad = New-FixtureBindings $Plan $invalid
  Reject 'empty ZIP with matching digests' { & $check @bad } 'custody.missingMember'
  if ((Digest $Retained) -cne $binding.ExpectedZipSha256) { throw 'Retained file changed.' }
}

$work = [IO.Directory]::CreateTempSubdirectory('function-custody-').FullName
try {
  $broken = New-Item -ItemType Directory -Path (Join-Path $work 'broken')
  foreach ($file in 'Az.Accounts.5.5.3.nupkg','Microsoft.Graph.Authentication.2.41.0.nupkg','Maester.2.2.0.nupkg') {
    Copy-Item -LiteralPath (Join-Path $ModulePackageDirectory $file) -Destination $broken.FullName
  }
  $output = Join-Path $work 'unexpected'
  $tryCandidate = {
    & $builder -SourceRevision $revision -PackageDirectory $broken.FullName -Plan B1 -OutputDirectory $output -Maester300Candidate
  }
  Reject 'absent candidate archive despite local 2.2' $tryCandidate '*Maester/3.0.0*missing*'
  Set-Content -LiteralPath (Join-Path $broken.FullName 'Maester.3.0.0.nupkg') -Value 'altered'
  Reject 'wrong candidate archive hash' $tryCandidate '*Maester/3.0.0*failed SHA-256*'
  if (Test-Path -LiteralPath $output) { throw 'Published an incomplete package.' }

  foreach ($plan in 'B1','FC1') {
    $retained = Join-Path $work "$plan-retained.zip"
    & "$repo/scripts/New-FunctionPackage.ps1" -Plan $plan -ZipPath $retained -PackageDirectory $ModulePackageDirectory | Out-Null
    $options = @{ Plan = $plan; SourceRevision = $revision; PackageDirectory = $ModulePackageDirectory }
    $legacy = Join-Path $work "$plan-default"
    $candidate = Join-Path $work "$plan-candidate"
    $normal = & $builder @options -OutputDirectory $legacy
    $built = & $builder @options -OutputDirectory $candidate -Maester300Candidate
    $verified = & $builder @options -OutputDirectory $candidate -Maester300Candidate -Verify
    $lock = Join-Path $candidate 'runtime-packages.candidate.lock.json'
    $manifest = Join-Path $candidate 'manifest.json'
    $zip = Join-Path $candidate 'function.zip'
    $data = Get-Content -Raw -LiteralPath $manifest | ConvertFrom-Json
    $old = Get-Content -Raw -LiteralPath "$legacy/manifest.json" | ConvertFrom-Json
    $modules = (Get-Content -Raw -LiteralPath $lock | ConvertFrom-Json).packages
    $maester = @($modules | Where-Object name -CEQ Maester)
    $other = @($modules | Where-Object name -CNE Maester)
    $base = (Get-Content -Raw -LiteralPath "$repo/runtime-packages.lock.json" | ConvertFrom-Json).packages
    if (-not $verified.Verified -or $verified.ZipSha256 -cne $built.ZipSha256 -or
        $verified.ManifestSha256 -cne $built.ManifestSha256 -or $data.zipSha256 -cne (Digest $zip) -or
        $data.schemaVersion -ne 2 -or -not $data.maester300Candidate -or $data.plan -cne $plan -or
        $data.runtimePackageLockSha256 -cne (Digest $lock) -or $data.baseRuntimePackageLockSha256 -cne (Digest "$repo/runtime-packages.lock.json") -or
        $maester.Count -ne 1 -or $maester[0].version -cne '3.0.0' -or
        $maester[0].sha256 -cne '56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10' -or
        ($other | ConvertTo-Json) -cne ($base | Where-Object name -CNE Maester | ConvertTo-Json) -or
        'Modules/Maester/3.0.0/Maester.psd1' -cnotin $data.members.path -or
        'MaesterTimerTrigger/Maester300Assessment.ps1' -cnotin $data.members.path -or
        'MaesterTimerTrigger/Integrity/Custom/Integrity.Tests.ps1' -cnotin $data.members.path -or
        $old.schemaVersion -ne 1 -or @(Get-ChildItem -LiteralPath $legacy).Count -ne 2 -or
        'Modules/Maester/2.2.0/Maester.psd1' -cnotin $old.members.path -or
        $old.members.path -match 'Maester300|/Integrity/Custom/|Modules/Maester/3\.0\.0/' -or
        $old.runtimePackageLockSha256 -cne $data.baseRuntimePackageLockSha256) { throw 'Package separation failed.' }
    Write-Host "$plan verified candidate $($built.ZipSha256) manifest $($built.ManifestSha256) effective lock $($data.runtimePackageLockSha256)"
    Write-Host "$plan default $($normal.ZipSha256) manifest $($normal.ManifestSha256)"
    Test-RetainedZip $plan $retained "$legacy/function.zip" $zip
    Reject 'candidate in default verification' { & $builder @options -OutputDirectory $candidate -Verify } '*manifest differs*'
    Reject 'default in candidate verification' { & $builder @options -OutputDirectory $legacy -Verify -Maester300Candidate }
    Reject 'overwrite' { & $builder @options -OutputDirectory $candidate -Maester300Candidate } '*already exists*'
    $verify = { & $builder @options -OutputDirectory $candidate -Maester300Candidate -Verify }
    foreach ($target in $lock,$manifest,$zip) {
      $saved = [IO.File]::ReadAllBytes($target)
      [IO.File]::AppendAllText($target,' ')
      Reject "changed $([IO.Path]::GetFileName($target))" $verify '*differs*'
      [IO.File]::WriteAllBytes($target,$saved)
    }
  }
}
finally { Remove-Item -LiteralPath $work -Recurse -Force }
