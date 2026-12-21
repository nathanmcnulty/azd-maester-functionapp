#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ReportPath,
  [Parameter(Mandatory)][string]$TemplatePath,
  [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9]{3,24}\z')][string]$ProjectionAccount,
  [Parameter(Mandatory)][string]$TenantId,
  [Parameter(Mandatory)][string]$EnvironmentName,
  [Parameter(Mandatory)][guid]$RunId,
  [Parameter(Mandatory)][datetimeoffset]$RunStartedAtUtc
)

$ErrorActionPreference = 'Stop'
$context = Get-AzContext -ErrorAction Stop
$graph = Get-MgContext -ErrorAction Stop
if ($context.Account.Type -cne 'ManagedService' -or $context.Tenant.Id -ine $TenantId -or
    $graph.TenantId -ine $TenantId -or $RunId -eq [guid]::Empty) {
  throw 'The Caddy projection target did not match the running Function identity and invocation.'
}

function Read-ProjectionFile {
  param([string]$Path, [int]$Limit)
  $stream = [IO.File]::OpenRead($Path)
  try {
    if ($stream.Length -lt 1 -or $stream.Length -gt $Limit) {
      throw 'The Caddy projection input size is invalid.'
    }
    $bytes = [byte[]]::new($stream.Length)
    $stream.ReadExactly($bytes)
    if ($stream.ReadByte() -ne -1) { throw 'The Caddy projection input changed during the read.' }
    return ,$bytes
  }
  finally { $stream.Dispose() }
}

Import-Module (Join-Path $PSScriptRoot 'vendor/Maester.ViewerContent.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'vendor/Maester.ViewerProjection.psm1') -Force
$templateBytes = Read-ProjectionFile -Path $TemplatePath -Limit 8MB
$reportBytes = Read-ProjectionFile -Path $ReportPath -Limit 20MB
$projection = ConvertTo-MaesterViewerReportProjection -ReportBytes $reportBytes -TemplateBytes $templateBytes
$tokenProvider = {
  (Get-AzAccessToken -ResourceUrl 'https://storage.azure.com/' -DefaultProfile $context -AsSecureString -ErrorAction Stop).Token
}.GetNewClosure()
$store = New-MaesterAzureBlobProjectionStore -AccountName $ProjectionAccount -ContainerName 'viewer-projection' -TokenProvider $tokenProvider
Publish-MaesterViewerProjection -HtmlBytes $projection.HtmlBytes -TemplateBytes $templateBytes `
  -TenantId $TenantId -Environment $EnvironmentName -RunId $RunId.ToString('D') -RunStartedAtUtc $RunStartedAtUtc -Store $store
