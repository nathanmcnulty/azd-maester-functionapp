#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)
$ErrorActionPreference = 'Stop'

$repo = Split-Path $PSScriptRoot -Parent
$builder = Join-Path $repo 'scripts/Build-FunctionPackage.ps1'
$revision = & git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Could not identify checkout revision.' }
$work = [IO.Directory]::CreateTempSubdirectory('inspectable-function-test-').FullName
function New-TestBuild([string]$Output, [string]$Mask) {
  if ($IsWindows) { return & $builder @inputArguments -OutputDirectory $Output }

  # Set umask only in the child and compare the published bytes across builds.
  & /bin/sh -c 'umask "$1" && shift && exec "$@"' sh $Mask (Join-Path $PSHOME 'pwsh') `
    -NoProfile -NonInteractive -File $builder -SourceRevision $revision -PackageDirectory $ModulePackageDirectory `
    -Plan $plan -OutputDirectory $Output | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "$plan build failed under umask $Mask." }
  $zip = Join-Path $Output 'function.zip'
  $manifest = Join-Path $Output 'manifest.json'
  if ([int][IO.File]::GetUnixFileMode($Output) -ne 0x1C0 -or
      [int][IO.File]::GetUnixFileMode($zip) -ne 0x180 -or [int][IO.File]::GetUnixFileMode($manifest) -ne 0x180) {
    throw "Expected private $plan package output under umask $Mask."
  }
  [pscustomobject]@{
    OutputDirectory = $Output
    ZipSha256 = (Get-FileHash -LiteralPath $zip).Hash.ToLowerInvariant()
    ManifestSha256 = (Get-FileHash -LiteralPath $manifest).Hash.ToLowerInvariant()
  }
}

function Assert-ViewerMembers([string]$ZipPath) {
  $lock = Get-Content -LiteralPath (Join-Path $repo 'azd-components.lock.json') -Raw | ConvertFrom-Json
  $viewer = $lock.components | Where-Object id -CEQ 'maester-caddy-viewer'
  $zip = [IO.Compression.ZipFile]::OpenRead($ZipPath)
  try {
    if (-not $IsWindows) {
      foreach ($entry in $zip.Entries) {
        $mode = ($entry.ExternalAttributes -shr 16) -band 0xFFF
        if ($mode -notin 0x1A4,0x1ED) { throw "Unexpected ZIP mode for $($entry.FullName)." }
      }
    }
    $members = @($zip.Entries | Where-Object FullName -Like 'MaesterViewer/vendor/*')
    if ($members.Count -ne 2) { throw 'Expected only the two publisher dependencies.' }
    foreach ($name in 'Maester.ViewerContent.psm1', 'Maester.ViewerProjection.psm1') {
      $pin = $viewer.files | Where-Object target -CEQ "viewer/vendor/Azd.MaesterCaddyViewer/scripts/$name"
      $stream = $zip.GetEntry("MaesterViewer/vendor/$name").Open()
      try { $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($stream)) }
      finally { $stream.Dispose() }
      if ($hash -ine $pin.sha256) { throw "Unexpected packaged bytes for $name." }
    }
  }
  finally { $zip.Dispose() }
}

try {
  foreach ($plan in 'FC1', 'B1') {
    $inputArguments = @{ SourceRevision = $revision; PackageDirectory = $ModulePackageDirectory; Plan = $plan }
    $first = New-TestBuild (Join-Path $work "$plan-first") '022'
    Start-Sleep -Seconds 2
    $second = New-TestBuild (Join-Path $work "$plan-second") '077'
    if ($first.ZipSha256 -cne $second.ZipSha256 -or $first.ManifestSha256 -cne $second.ManifestSha256) {
      throw "$plan package or manifest was not reproducible across independent builds."
    }
    $verified = & $builder @inputArguments -OutputDirectory $first.OutputDirectory -Verify
    if (-not $verified.Verified -or $verified.ZipSha256 -cne $first.ZipSha256) { throw "$plan verification failed." }
    "$plan ZIP and manifest reproduce and verify independently."

    $zipPath = Join-Path $first.OutputDirectory 'function.zip'
    Assert-ViewerMembers $zipPath
    $manifestPath = Join-Path $first.OutputDirectory 'manifest.json'
    $originalManifest = [IO.File]::ReadAllBytes($manifestPath)
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Update)
    try {
      $entry = $zip.GetEntry('host.json')
      $entry.Delete()
      $replacement = $zip.CreateEntry('host.json')
      $stream = $replacement.Open()
      try { $stream.Write([Text.Encoding]::UTF8.GetBytes('{}')) }
      finally { $stream.Dispose() }
    }
    finally { $zip.Dispose() }

    try {
      & $builder @inputArguments -OutputDirectory $first.OutputDirectory -Verify | Out-Null
      throw 'A modified ZIP with the original manifest passed verification.'
    }
    catch {
      if ($_.Exception.Message -cne 'The ZIP differs from the independently rebuilt package.') { throw }
    }

    $manifest = [Text.Encoding]::UTF8.GetString($originalManifest) | ConvertFrom-Json -AsHashtable
    $manifest.zipSha256 = (Get-FileHash -LiteralPath $zipPath).Hash.ToLowerInvariant()
    $manifest.zipLength = (Get-Item -LiteralPath $zipPath).Length
    $manifest.members.Where({ $_.path -ceq 'host.json' })[0].sha256 =
      [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes('{}'))).ToLowerInvariant()
    [IO.File]::WriteAllText($manifestPath, ($manifest | ConvertTo-Json -Depth 6) + "`n")
    try {
      & $builder @inputArguments -OutputDirectory $first.OutputDirectory -Verify | Out-Null
      throw 'An altered manifest passed verification.'
    }
    catch {
      if ($_.Exception.Message -cne 'The manifest differs from the expected source, options, or package members.') { throw }
    }

    # Separate provenance from the archive mutation by changing the source
    # revision on the untouched second package.
    $secondManifest = Join-Path $second.OutputDirectory 'manifest.json'
    $original = [IO.File]::ReadAllText($secondManifest)
    [IO.File]::WriteAllText($secondManifest, $original.Replace($revision, ('0' * 40)))
    try {
      & $builder @inputArguments -OutputDirectory $second.OutputDirectory -Verify | Out-Null
      throw 'Wrong source provenance passed verification.'
    }
    catch {
      if ($_.Exception.Message -cne 'The manifest differs from the expected source, options, or package members.') { throw }
    }
    "$plan rejected an altered member, an altered manifest, and wrong source provenance."
  }
  $clone = Join-Path $work 'local-attributes'
  & git clone --quiet --no-hardlinks --no-checkout -- $repo $clone
  if ($LASTEXITCODE -ne 0) { throw 'Could not create an isolated Git fixture.' }
  # Leave the viewer absent from disk. Only the committed blobs can supply it.
  & git -C $clone checkout --quiet $revision -- scripts
  if ($LASTEXITCODE -ne 0) { throw 'Could not check out the exact Git fixture revision.' }
  $info = Join-Path $clone '.git/info'
  $null = [IO.Directory]::CreateDirectory($info)
  Set-Content (Join-Path $info 'attributes') 'src/host.json export-ignore', 'viewer/** export-ignore'
  $result = & (Join-Path $clone 'scripts/Build-FunctionPackage.ps1') -SourceRevision $revision `
    -PackageDirectory $ModulePackageDirectory -Plan B1 -OutputDirectory (Join-Path $work 'local-attributes-package')
  if (-not $result.ZipSha256) { throw 'Local export attributes affected the package source.' }
  $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $result.OutputDirectory 'function.zip'))
  try {
    if (-not $zip.GetEntry('host.json')) { throw 'Local export attributes suppressed a committed member.' }
  }
  finally { $zip.Dispose() }
  Assert-ViewerMembers (Join-Path $result.OutputDirectory 'function.zip')
  'Local export attributes and absent working files could not suppress committed package inputs.'

  # Modify only the disposable Git index, keeping the original lock and tool.
  & git -C $clone read-tree $revision
  if ($LASTEXITCODE -ne 0) { throw 'Could not populate the fixture index.' }
  $blob = & git -C $clone rev-parse "${revision}:src/host.json"
  # An unrelated link must stay outside the export, even beside the modules.
  & git -C $clone update-index --add --cacheinfo "120000,$blob,viewer/vendor/Azd.MaesterCaddyViewer/scripts/unrelated"
  if ($LASTEXITCODE -ne 0) { throw 'Could not stage unrelated link.' }
  & git -C $clone -c user.name=Fixture -c user.email=test@example.invalid commit -qm 'Unrelated viewer link'
  if ($LASTEXITCODE -ne 0) { throw 'Could not commit unrelated link.' }
  $scoped = & (Join-Path $clone 'scripts/Build-FunctionPackage.ps1') -SourceRevision (& git -C $clone rev-parse HEAD) `
    -PackageDirectory $ModulePackageDirectory -Plan B1 -OutputDirectory (Join-Path $work 'scoped')
  if ($scoped.ZipSha256 -cne $result.ZipSha256) { throw 'Unrelated viewer input changed the package.' }
  'An unrelated link beside the two modules was outside the export.'
  $module = 'viewer/vendor/Azd.MaesterCaddyViewer/scripts/Maester.ViewerContent.psm1'
  foreach ($mode in '100644', '120000') {
    & git -C $clone update-index --cacheinfo "$mode,$blob,$module"
    if ($LASTEXITCODE -ne 0) { throw 'Could not stage viewer fixture.' }
    & git -C $clone -c user.name=Fixture -c user.email=test@example.invalid commit -qm "Viewer fixture $mode"
    if ($LASTEXITCODE -ne 0) { throw 'Could not commit viewer fixture.' }
    $badRevision = & git -C $clone rev-parse HEAD
    $output = Join-Path $work "invalid-viewer-$mode"
    $expected = if ($mode -eq '120000') { 'contains a Git link' } else { 'mismatched locked Function viewer module' }
    try {
      & (Join-Path $clone 'scripts/Build-FunctionPackage.ps1') -SourceRevision $badRevision `
        -PackageDirectory $ModulePackageDirectory -Plan FC1 -OutputDirectory $output | Out-Null
      throw 'Invalid viewer input passed verification.'
    }
    catch {
      if ($_.Exception.Message -notmatch $expected -or (Test-Path -LiteralPath $output)) { throw }
    }
    "Rejected viewer fixture $mode before publishing output."
  }

}
finally { Remove-Item -LiteralPath $work -Recurse -Force }
