#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$OutputDirectory,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{40}\z')][string]$SourceRevision,
  [Parameter(Mandatory)][string]$PackageDirectory,
  [Parameter(Mandatory)][ValidateSet('FC1', 'B1')][string]$Plan,
  [switch]$IncludeExchange,
  [switch]$IncludeTeams,
  [switch]$Verify
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function New-PackageDirectory([string]$Path) {
  if ($IsWindows) { return [IO.Directory]::CreateDirectory($Path) }
  [IO.Directory]::CreateDirectory($Path, [IO.UnixFileMode]'UserRead,UserWrite,UserExecute')
}

function Get-FileSha256([string]$Path) {
  (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Export-PackageSource([string]$Destination, [string]$Inventory) {
  # Read Git's raw tree and blobs, bypassing export attributes, filters, and the working tree.
  & $git --no-replace-objects -C $repo ls-tree -r -z $SourceRevision -- @sourcePaths > $Inventory
  if ($LASTEXITCODE -ne 0) { throw 'Could not inspect the expected source tree.' }
  $paths = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
  $records = [IO.File]::ReadAllText($Inventory, [Text.UTF8Encoding]::new($false, $true)).Split(
    [char]0, [StringSplitOptions]::RemoveEmptyEntries)
  if ($records.Count -eq 0) { throw 'The package source tree is empty.' }

  foreach ($record in $records) {
    if ($record -cnotmatch '\A(100644|100755) blob ([0-9a-f]{40})	([A-Za-z0-9 ._/-]+)\z') {
      throw 'Function package source contains a Git link, submodule, or unsupported path.'
    }
    $mode = $Matches[1]
    $objectId = $Matches[2]
    $relative = $Matches[3]
    if ($relative -match '(?:\A|/)\.{0,2}(?:/|\z)|[ .](?:/|\z)' -or -not $paths.Add($relative)) {
      throw 'Function package source contains an ambiguous path.'
    }
    # A pathspec naming a directory would also select all its descendants.
    if ($relative.StartsWith('viewer/') -and $relative -cnotin $viewerPaths) {
      throw 'Unexpected viewer input in Function package source.'
    }
    $path = Join-Path $Destination $relative
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    if (Test-Path -LiteralPath $path) { throw 'Function package source paths overlap.' }
    & $git --no-replace-objects -C $repo cat-file blob $objectId > $path
    if ($LASTEXITCODE -ne 0) { throw 'Could not export a package source blob.' }
    if (-not $IsWindows -and $mode -ceq '100755') {
      $fileMode = [IO.File]::GetUnixFileMode($path)
      [IO.File]::SetUnixFileMode($path, ($fileMode -bor [IO.UnixFileMode]'UserExecute,GroupExecute,OtherExecute'))
    }
  }

  $lock = Get-Content -LiteralPath (Join-Path $Destination 'azd-components.lock.json') -Raw | ConvertFrom-Json
  $viewer = @($lock.components | Where-Object id -CEQ 'maester-caddy-viewer')
  if ($viewer.Count -ne 1) { throw 'Expected one locked Caddy viewer component.' }
  foreach ($relative in $viewerPaths) {
    $pin = @($viewer[0].files | Where-Object target -CEQ $relative)
    if (-not $paths.Contains($relative) -or $pin.Count -ne 1 -or $pin[0].sha256 -isnot [string] -or
        (Get-FileSha256 (Join-Path $Destination $relative)) -ine $pin[0].sha256) {
      throw "Missing or mismatched locked Function viewer module: $relative"
    }
  }
}

function Write-ReproducibleZip([string]$InputPath, [string]$OutputPath) {
  $inputZip = [IO.Compression.ZipFile]::OpenRead($InputPath)
  try {
    $options = [IO.FileStreamOptions]::new()
    $options.Mode = [IO.FileMode]::CreateNew
    $options.Access = [IO.FileAccess]::Write
    if (-not $IsWindows) {
      $options.UnixCreateMode = [IO.UnixFileMode]'UserRead,UserWrite'
    }
    $stream = [IO.File]::Open($OutputPath, $options)
    try {
      $zip = [IO.Compression.ZipArchive]::new($stream, [IO.Compression.ZipArchiveMode]::Create, $true)
      try {
        $entries = [Collections.Generic.SortedDictionary[string,IO.Compression.ZipArchiveEntry]]::new([StringComparer]::Ordinal)
        foreach ($entry in $inputZip.Entries) { $entries.Add($entry.FullName, $entry) }
        foreach ($entry in $entries.Values) {
          $copy = $zip.CreateEntry($entry.FullName, [IO.Compression.CompressionLevel]::Optimal)
          $copy.LastWriteTime = [DateTimeOffset]::new(1980, 1, 1, 0, 0, 0, [TimeSpan]::Zero)
          $copy.ExternalAttributes = $entry.ExternalAttributes
          $inputStream = $entry.Open()
          try {
            $outputStream = $copy.Open()
            try { $inputStream.CopyTo($outputStream) }
            finally { $outputStream.Dispose() }
          }
          finally { $inputStream.Dispose() }
        }
      }
      finally { $zip.Dispose() }
    }
    finally { $stream.Dispose() }
  }
  finally { $inputZip.Dispose() }
}

function Get-PackageMembers([string]$Path) {
  $zip = [IO.Compression.ZipFile]::OpenRead($Path)
  try {
    foreach ($entry in $zip.Entries) {
      $stream = $entry.Open()
      try {
        [ordered]@{
          path = $entry.FullName
          length = $entry.Length
          externalAttributes = $entry.ExternalAttributes
          sha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)).ToLowerInvariant()
        }
      }
      finally { $stream.Dispose() }
    }
  }
  finally { $zip.Dispose() }
}

$repo = Split-Path $PSScriptRoot -Parent
$git = (Get-Command git -CommandType Application | Select-Object -First 1).Source
$head = & $git --no-replace-objects -C $repo rev-parse --verify 'HEAD^{commit}'
if ($LASTEXITCODE -ne 0 -or $head -cne $SourceRevision) {
  throw 'The checkout does not match the expected source revision.'
}
& $git --no-replace-objects -C $repo diff --quiet HEAD -- scripts/Build-FunctionPackage.ps1
if ($LASTEXITCODE -ne 0) { throw 'Commit the exact offline package tool before using it.' }
# Only the two modules consumed by the Function publisher belong in this export.
$viewerPaths = 'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerContent.psm1',
  'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerProjection.psm1'
$sourcePaths = @('src', 'scripts', 'runtime-packages.lock.json', 'azd-components.lock.json') + $viewerPaths
$packages = (Resolve-Path -LiteralPath $PackageDirectory).ProviderPath
if (-not (Test-Path -LiteralPath $packages -PathType Container)) { throw 'A local package directory is required.' }

$target = [IO.Path]::TrimEndingDirectorySeparator($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory))
$parent = Get-Item -LiteralPath ([IO.Path]::GetDirectoryName($target)) -Force
if (-not $parent.PSIsContainer -or $parent.LinkType) { throw 'Choose an existing ordinary output parent directory.' }
if ($Verify) {
  $existing = Get-Item -LiteralPath $target -Force
  if (-not $existing.PSIsContainer -or $existing.LinkType) { throw 'The package directory must be an ordinary directory.' }
  foreach ($name in 'function.zip', 'manifest.json') {
    $item = Get-Item -LiteralPath (Join-Path $target $name) -Force
    if ($item -isnot [IO.FileInfo] -or $item.LinkType) { throw 'The package and manifest must be ordinary files.' }
  }
}
elseif (Test-Path -LiteralPath $target) { throw 'The output directory already exists.' }

# Work beside the output so the final directory rename publishes the ZIP and
# manifest together. Source files are taken from Git objects, including on verify.
$workPath = Join-Path $parent.FullName ('.function-package-' + [guid]::NewGuid().ToString('N'))
$work = New-PackageDirectory $workPath
try {
  $source = Join-Path $work.FullName 'source'
  Export-PackageSource $source (Join-Path $work.FullName 'tree.bin')

  $rawZip = Join-Path $work.FullName 'raw.zip'
  & (Join-Path $source 'scripts/New-FunctionPackage.ps1') -ZipPath $rawZip -Plan $Plan -PackageDirectory $packages `
    -IncludeExchange:$IncludeExchange -IncludeTeams:$IncludeTeams | Out-Null

  $resultDir = New-PackageDirectory (Join-Path $work.FullName 'result')
  $zip = Join-Path $resultDir.FullName 'function.zip'
  Write-ReproducibleZip $rawZip $zip
  $zipHash = Get-FileSha256 $zip
  $manifest = [ordered]@{
    schemaVersion = 1
    sourceRevision = $SourceRevision
    plan = $Plan.ToUpperInvariant()
    includeExchange = [bool]$IncludeExchange
    includeTeams = [bool]$IncludeTeams
    runtimePackageLockSha256 = Get-FileSha256 (Join-Path $source 'runtime-packages.lock.json')
    componentLockSha256 = Get-FileSha256 (Join-Path $source 'azd-components.lock.json')
    runtime = [Runtime.InteropServices.RuntimeInformation]::RuntimeIdentifier
    powershell = $PSVersionTable.PSVersion.ToString()
    dotnet = [Environment]::Version.ToString()
    zipLength = (Get-Item -LiteralPath $zip).Length
    zipSha256 = $zipHash
    members = @(Get-PackageMembers $zip)
  }
  $manifestPath = Join-Path $resultDir.FullName 'manifest.json'
  [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6).Replace("`r`n", "`n") + "`n", [Text.UTF8Encoding]::new($false))
  if (-not $IsWindows) { [IO.File]::SetUnixFileMode($manifestPath, [IO.UnixFileMode]'UserRead,UserWrite') }
  $manifestHash = Get-FileSha256 $manifestPath

  if ($Verify) {
    if ((Get-FileSha256 (Join-Path $target 'manifest.json')) -cne $manifestHash) {
      throw 'The manifest differs from the expected source, options, or package members.'
    }
    if ((Get-FileSha256 (Join-Path $target 'function.zip')) -cne $zipHash) {
      throw 'The ZIP differs from the independently rebuilt package.'
    }
  }
  else {
    [IO.Directory]::Move($resultDir.FullName, $target)
  }

  [pscustomobject]@{
    OutputDirectory = $target
    SourceRevision = $SourceRevision
    ZipSha256 = $zipHash
    ManifestSha256 = $manifestHash
    Verified = [bool]$Verify
  }
}
finally {
  [IO.Directory]::Delete($work.FullName, $true)
}
