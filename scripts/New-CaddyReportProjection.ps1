#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ReportPath,
  [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F]{64}\z')][string]$ReportSha256,
  [Parameter(Mandatory)][string]$MaesterPackagePath,
  [Parameter(Mandatory)][string]$OutputPath
)

$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path $PSScriptRoot -Parent
$lock = Get-Content -LiteralPath (Join-Path $projectRoot 'runtime-packages.lock.json') -Raw | ConvertFrom-Json
$maester = @($lock.packages | Where-Object name -CEQ 'Maester')
if ($maester.Count -ne 1 -or $maester[0].version -cne '2.2.0') {
  throw 'The Function runtime Maester lock is outside the reviewed Caddy source integration.'
}

$package = Get-Item -LiteralPath $MaesterPackagePath
$report = Get-Item -LiteralPath $ReportPath
if ($package -isnot [IO.FileInfo] -or $report -isnot [IO.FileInfo]) {
  throw 'Projection inputs must be regular files.'
}
$packageStream = [IO.File]::OpenRead($package.FullName)
try {
  $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($packageStream))
  if ($digest -ine $maester[0].sha256) { throw 'The local Maester package does not match the Function runtime lock.' }
  $packageStream.Position = 0
  $archive = [IO.Compression.ZipArchive]::new($packageStream, [IO.Compression.ZipArchiveMode]::Read, $true)
  try {
    $template = $archive.GetEntry('assets/ReportTemplate.html')
    if (-not $template -or $template.Length -lt 1 -or $template.Length -gt 8MB) {
      throw 'The locked Maester report template is missing or oversized.'
    }
    $templateBytes = [byte[]]::new($template.Length)
    $stream = $template.Open()
    try { $stream.ReadExactly($templateBytes) }
    finally { $stream.Dispose() }
  }
  finally { $archive.Dispose() }
}
finally { $packageStream.Dispose() }

$reportStream = [IO.File]::OpenRead($report.FullName)
try {
  if ($reportStream.Length -lt 1 -or $reportStream.Length -gt 20MB) { throw 'Report size is outside the Caddy projection limit.' }
  $reportBytes = [byte[]]::new($reportStream.Length)
  $reportStream.ReadExactly($reportBytes)
  if ($reportStream.ReadByte() -ne -1 -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($reportBytes)) -ine $ReportSha256) {
    throw 'The report does not match the reviewed digest.'
  }
}
finally { $reportStream.Dispose() }

$vendorScripts = Join-Path $projectRoot 'viewer/vendor/Azd.MaesterCaddyViewer/scripts'
Import-Module (Join-Path $vendorScripts 'Maester.ViewerContent.psm1') -Force
$projection = ConvertTo-MaesterViewerReportProjection -ReportBytes $reportBytes -TemplateBytes $templateBytes
$verified = Assert-MaesterViewerReportProjection -HtmlBytes $projection.HtmlBytes -TemplateBytes $templateBytes

$destination = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
$options = [IO.FileStreamOptions]::new()
$options.Mode = [IO.FileMode]::CreateNew
$options.Access = [IO.FileAccess]::Write
if (-not $IsWindows) { $options.UnixCreateMode = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite }
$stream = [IO.File]::Open($destination, $options)
try { $stream.Write($projection.HtmlBytes) }
finally { $stream.Dispose() }
[pscustomobject]@{ Path = $destination; Sha256 = $verified.HtmlSha256; TemplateSha256 = $verified.TemplateSha256 }
