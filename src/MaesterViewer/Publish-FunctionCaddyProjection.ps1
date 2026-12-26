#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$ReportPath,
  [Parameter(Mandatory)][string]$TemplatePath,
  [Parameter(Mandatory)][ValidatePattern('\A[a-z0-9]{3,24}\z')][string]$ProjectionAccount,
  [Parameter(Mandatory)][string]$TenantId,
  [Parameter(Mandatory)]$AzProfile,
  [Parameter(Mandatory)][guid]$PrincipalId,
  [Parameter(Mandatory)][guid]$ClientId,
  [Parameter(Mandatory)][string]$EnvironmentName,
  [Parameter(Mandatory)][guid]$RunId,
  [Parameter(Mandatory)][datetimeoffset]$RunStartedAtUtc
)

$ErrorActionPreference = 'Stop'
$assertBinding = {
  $context = $AzProfile.Context
  # Bicep uses the same suffix for assessment and projection storage, and
  # the first twelve characters for the Function site name.
  $storage = $env:STORAGE_ACCOUNT_NAME
  if ($RunId -eq [guid]::Empty -or $PrincipalId -eq [guid]::Empty -or $ClientId -eq [guid]::Empty -or
      $context.Account.Type -cne 'ManagedService' -or $context.Tenant.Id -ine $TenantId -or
      $storage -cnotmatch '\Astmaester([a-z0-9]{13})\z') {
    throw 'The Caddy projection target did not match the running Function identity and invocation.'
  }
  $suffix = $Matches[1]
  if ($env:WEBSITE_SITE_NAME -cne ('func-maester-' + $suffix.Substring(0, 12)) -or
      $ProjectionAccount -cne "stproj$suffix" -or $env:CADDY_PROJECTION_ACCOUNT -cne $ProjectionAccount -or
      $env:CADDY_PROJECTION_TENANT_ID -ine $TenantId -or $env:MAESTER_ENVIRONMENT_NAME -cne $EnvironmentName -or
      $env:CADDY_PROJECTION_ENVIRONMENT -cne $EnvironmentName) {
    throw 'The Caddy projection target did not match the running Function identity and invocation.'
  }
}.GetNewClosure()
& $assertBinding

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
$templateBytes = Read-ProjectionFile -Path $TemplatePath -Limit 8MB
$reportBytes = Read-ProjectionFile -Path $ReportPath -Limit 20MB
$projection = ConvertTo-MaesterViewerReportProjection -ReportBytes $reportBytes -TemplateBytes $templateBytes
$tokenProvider = {
  & $assertBinding
  $token = (Get-AzAccessToken -ResourceUrl 'https://storage.azure.com/' -DefaultProfile $AzProfile -AsSecureString -ErrorAction Stop).Token
  if ($token -isnot [Security.SecureString]) { throw 'The Caddy storage token is not secure.' }
  $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($token)
  try {
    $segments = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer).Split('.')
    if ($segments.Count -ne 3 -or $segments[1] -cnotmatch '^[A-Za-z0-9_-]+$') { throw 'Invalid token.' }
    $payload = $segments[1].Replace('-', '+').Replace('_', '/')
    $payload += '=' * ((4 - $payload.Length % 4) % 4)
    $claims = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($payload)) |
      ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
    if ($claims -isnot [Collections.IDictionary] -or $claims['aud'] -isnot [string] -or
        $claims['aud'].TrimEnd('/') -cne 'https://storage.azure.com' -or $claims.Contains('scp') -or
        $claims['tid'] -isnot [string] -or $claims['tid'] -ine $TenantId -or
        $claims['oid'] -isnot [string] -or $claims['oid'] -ine $PrincipalId.ToString('D') -or
        $claims['appid'] -isnot [string] -or $claims['appid'] -ine $ClientId.ToString('D')) {
      throw 'Invalid token binding.'
    }
  }
  catch { throw 'The Caddy storage token does not match the verified publisher.' }
  finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer) }
  & $assertBinding
  return $token
}.GetNewClosure()
$null = & $tokenProvider
Import-Module (Join-Path $PSScriptRoot 'vendor/Maester.ViewerProjection.psm1') -Force
$store = New-MaesterAzureBlobProjectionStore -AccountName $ProjectionAccount -ContainerName 'viewer-projection' -TokenProvider $tokenProvider
$receipt = Publish-MaesterViewerProjection -HtmlBytes $projection.HtmlBytes -TemplateBytes $templateBytes `
  -TenantId $TenantId -Environment $EnvironmentName -RunId $RunId.ToString('D') -RunStartedAtUtc $RunStartedAtUtc -Store $store
$null = & $tokenProvider
$receipt
