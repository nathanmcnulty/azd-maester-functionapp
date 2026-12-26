#Requires -Version 7.6
# Compare one retained file with a separately pinned prior deployment record.
# No directory discovery, package rebuild, settings access or hosted operations.
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ZipPath,
  [Parameter(Mandatory)][string]$RecordPath,
  [Parameter(Mandatory)]$ExpectedZipSha256,
  [Parameter(Mandatory)]$ExpectedRecordSha256,
  [Parameter(Mandatory)]$ExpectedTenantId,
  [Parameter(Mandatory)]$ExpectedFunctionResourceId,
  [Parameter(Mandatory)]$ExpectedPlan,
  [Parameter(Mandatory)]$ExpectedDeploymentId
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-Digest($Value) {
  if ($Value -isnot [string] -or $Value -cnotmatch '\A(?!0{64})[0-9A-Fa-f]{64}\z') {
    throw 'custody.invalidDigest'
  }
}

function Assert-Id($Value) {
  $id = [guid]::Empty
  if ($Value -isnot [string] -or -not [guid]::TryParseExact($Value, 'D', [ref]$id) -or
      $id -eq [guid]::Empty -or -not $id.ToString('D').Equals($Value, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'custody.invalidId'
  }
}

function Open-CustodyFile([string]$Path, [long]$MaxLength) {
  $file = Get-Item -LiteralPath $Path -Force
  if ($file -isnot [IO.FileInfo] -or $file.LinkType -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      (-not $IsWindows -and ($file.UnixStat.ItemType -ne 'File' -or $file.UnixStat.HardlinkCount -ne 1)) -or
      $file.Length -le 0 -or $file.Length -gt $MaxLength) { throw 'custody.invalidFile' }
  for ($dir = $file.Directory; $dir; $dir = $dir.Parent) {
    if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'custody.linkedDirectory' }
  }
  [IO.File]::Open($file.FullName, 'Open', 'Read', 'Read')
}

Assert-Digest $ExpectedZipSha256
Assert-Digest $ExpectedRecordSha256
Assert-Id $ExpectedTenantId
if ($ExpectedFunctionResourceId -isnot [string] -or $ExpectedFunctionResourceId -cnotmatch
    '\A/subscriptions/([a-fA-F0-9-]{36})/resourceGroups/[a-zA-Z0-9_.()-]{1,90}(?<!\.)/providers/Microsoft.Web/sites/[a-zA-Z0-9][a-zA-Z0-9-]{0,59}\z') {
  throw 'custody.invalidSite'
}
Assert-Id $Matches[1]
if ($ExpectedPlan -isnot [string] -or $ExpectedPlan -cnotin 'B1','FC1' -or
    $ExpectedDeploymentId -isnot [string] -or $ExpectedDeploymentId -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z') {
  throw 'custody.invalidDeployment'
}

# Parse exactly the bytes that were hashed. Reject duplicate, extra and
# mis-cased members as well as values that would need scalar coercion.
$record = Open-CustodyFile $RecordPath 16KB
try {
  $bytes = [byte[]]::new($record.Length)
  $record.ReadExactly($bytes, 0, $bytes.Length)
  if ($record.ReadByte() -ne -1 -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $ExpectedRecordSha256) {
    throw 'custody.recordMismatch'
  }
}
finally { $record.Dispose() }
$options = [Text.Json.JsonDocumentOptions]@{ AllowDuplicateProperties = $false; MaxDepth = 2 }
$doc = [Text.Json.JsonDocument]::Parse([Text.UTF8Encoding]::new($false,$true).GetString($bytes), $options)
try {
  $root = $doc.RootElement
  $expected = @{
    disposition = 'KnownGood'
    maesterVersion = '2.2.0'
    tenantId = $ExpectedTenantId
    functionResourceId = $ExpectedFunctionResourceId
    plan = $ExpectedPlan
    deploymentId = $ExpectedDeploymentId
    zipSha256 = $ExpectedZipSha256.ToLowerInvariant()
  }
  if (@($root.EnumerateObject()).Count -ne ($expected.Count + 4) -or $root.GetProperty('schemaVersion').GetInt32() -ne 1) {
    throw 'custody.invalidRecord'
  }
  foreach ($name in $expected.Keys) {
    if (-not [StringComparer]::Ordinal.Equals($root.GetProperty($name).GetString(), $expected[$name])) {
      throw 'custody.bindingMismatch'
    }
  }
  $validationId = $root.GetProperty('validationId').GetString()
  Assert-Id $validationId
  Assert-Digest $root.GetProperty('evidenceSha256').GetString()
  $length = $root.GetProperty('zipLength').GetInt64()
}
finally { $doc.Dispose() }

# Keep one handle for the digest and the legacy layout sanity check. Never
# extract, import or execute a member of the retained archive.
$stream = Open-CustodyFile $ZipPath 1GB
try {
  if ($stream.Length -ne $length -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) -ine $ExpectedZipSha256) {
    throw 'custody.zipMismatch'
  }
  $stream.Position = 0
  $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Read, $true)
  try {
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($entry in $zip.Entries) {
      $path = $entry.FullName
      if (-not $seen.Add($path) -or $path -match '\\|:|\A/|//|(?:\A|/)\.{1,2}(?:/|\z)|[. ](?:/|\z)' -or
          (($entry.ExternalAttributes -shr 16) -band 0xf000) -eq 0xa000 -or
          $path -match '\AModules/Maester/(?!2\.2\.0/)|\AMaesterTimerTrigger/(?:Maester300Assessment\.ps1\z|Integrity/)|\A(?:ApprovedDrift|_maester-custom)/') {
        throw 'custody.unexpectedMember'
      }
    }
    foreach ($name in 'host.json','MaesterTimerTrigger/run.ps1','MaesterTimerTrigger/Invoke-MaesterRun.ps1',
        'MaesterValidationTrigger/run.ps1','Modules/Maester/2.2.0/Maester.psd1') {
      $member = $zip.GetEntry($name)
      if (-not $member -or $member.Length -le 0) { throw 'custody.missingMember' }
    }
  }
  finally { $zip.Dispose() }
}
finally { $stream.Dispose() }

[pscustomobject]@{
  LocalBytesVerified = $true
  HostedBytesVerified = $false
  DeploymentId = $ExpectedDeploymentId
  ValidationId = $validationId
  ZipLength = $length
  ZipSha256 = $ExpectedZipSha256.ToLowerInvariant()
  RecordSha256 = $ExpectedRecordSha256.ToLowerInvariant()
}
