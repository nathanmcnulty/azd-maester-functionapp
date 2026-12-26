#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)
$ErrorActionPreference = 'Stop'

$repo = Split-Path $PSScriptRoot -Parent
$builder = Join-Path $repo 'scripts/Build-FunctionPackage.ps1'
$revision = & git -C $repo rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw 'Could not identify checkout revision.' }
$work = [IO.Directory]::CreateTempSubdirectory('inspectable-function-test-').FullName
try {
  foreach ($plan in 'FC1', 'B1') {
    $inputArguments = @{ SourceRevision = $revision; PackageDirectory = $ModulePackageDirectory; Plan = $plan }
    $first = & $builder @inputArguments -OutputDirectory (Join-Path $work "$plan-first")
    Start-Sleep -Seconds 2
    $second = & $builder @inputArguments -OutputDirectory (Join-Path $work "$plan-second")
    if ($first.ZipSha256 -cne $second.ZipSha256 -or $first.ManifestSha256 -cne $second.ManifestSha256) {
      throw "$plan package or manifest was not reproducible across independent builds."
    }
    $verified = & $builder @inputArguments -OutputDirectory $first.OutputDirectory -Verify
    if (-not $verified.Verified -or $verified.ZipSha256 -cne $first.ZipSha256) { throw "$plan verification failed." }
    "$plan ZIP and manifest reproduce and verify independently."

    $zipPath = Join-Path $first.OutputDirectory 'function.zip'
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
  & git -C $clone checkout --quiet --detach $revision
  if ($LASTEXITCODE -ne 0) { throw 'Could not check out the exact Git fixture revision.' }
  $info = Join-Path $clone '.git/info'
  $null = [IO.Directory]::CreateDirectory($info)
  Set-Content (Join-Path $info 'attributes') 'src/host.json export-ignore'
  $result = & (Join-Path $clone 'scripts/Build-FunctionPackage.ps1') -SourceRevision $revision `
    -PackageDirectory $ModulePackageDirectory -Plan B1 -OutputDirectory (Join-Path $work 'local-attributes-package')
  if (-not $result.ZipSha256) { throw 'Local export attributes affected the package source.' }
  $zip = [IO.Compression.ZipFile]::OpenRead((Join-Path $result.OutputDirectory 'function.zip'))
  try {
    if (-not $zip.GetEntry('host.json')) { throw 'Local export attributes suppressed a committed member.' }
  }
  finally { $zip.Dispose() }
  'Local export attributes could not suppress a committed package input.'

}
finally { Remove-Item -LiteralPath $work -Recurse -Force }
