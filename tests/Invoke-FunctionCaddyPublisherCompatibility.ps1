#Requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ModulePackageDirectory)

$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$work = [IO.Directory]::CreateTempSubdirectory('function-caddy-binding-').FullName
$environmentKeys = 'WEBSITE_SITE_NAME', 'STORAGE_ACCOUNT_NAME', 'CADDY_PROJECTION_ACCOUNT',
  'CADDY_PROJECTION_TENANT_ID', 'CADDY_PROJECTION_ENVIRONMENT', 'MAESTER_ENVIRONMENT_NAME'
$saved = @{}
foreach ($key in $environmentKeys) { $saved[$key] = [Environment]::GetEnvironmentVariable($key) }
try {
  & "$repo/scripts/Install-LockedModules.ps1" -LockPath "$repo/runtime-packages.lock.json" `
    -DestinationRoot "$work/modules" -PackageDirectory $ModulePackageDirectory -PackageNames Az.Accounts,Maester
  Import-Module "$work/modules/Az.Accounts/5.5.3/Az.Accounts.psd1"
  $tokenType = (Get-Command Get-AzAccessToken).OutputType[0].Type
  if ($tokenType.FullName -cne 'Microsoft.Azure.Commands.Profile.Models.PSSecureAccessToken' -or
      $tokenType.GetProperty('Token').PropertyType -ne [Security.SecureString]) {
    throw 'Locked Az.Accounts does not declare the expected SecureString Blob token response.'
  }
  "Locked token: $($tokenType.FullName), $($tokenType.GetProperty('Token').PropertyType.FullName)"
  Add-Type -TypeDefinition @'
using System.Collections.Generic;
using System.Net;
using System.Net.Http;
using System.Threading;
using System.Threading.Tasks;

public sealed class FunctionCaddyTestHandler : HttpMessageHandler
{
    public List<string> Requests { get; } = new List<string>();
    protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
    {
        if (request.Headers.Authorization == null || request.Headers.Authorization.Scheme != "Bearer")
            throw new System.InvalidOperationException("The real store did not use the SecureString token.");
        Requests.Add(request.Method + " " + request.RequestUri.Authority + request.RequestUri.AbsolutePath);
        return Task.FromResult(new HttpResponseMessage(request.Method == HttpMethod.Put ? HttpStatusCode.Created : HttpStatusCode.NotFound));
    }
}
'@
  $vendor = "$repo/viewer/vendor/Azd.MaesterCaddyViewer/scripts"
  $null = New-Item -ItemType Directory "$work/vendor"
  Copy-Item "$vendor/Maester.ViewerContent.psm1" "$work/vendor"
  Copy-Item "$vendor/Maester.ViewerProjection.psm1" "$work/vendor/LockedProjection.psm1"
  Copy-Item "$repo/src/MaesterViewer/Publish-FunctionCaddyProjection.ps1" $work
  @'
Import-Module (Join-Path $PSScriptRoot 'LockedProjection.psm1')
function New-MaesterAzureBlobProjectionStore {
  param($AccountName,$ContainerName,$TokenProvider)
  LockedProjection\New-MaesterAzureBlobProjectionStore @PSBoundParameters -HttpMessageHandler $global:CaddyHandler
}
function Publish-MaesterViewerProjection {
  param($HtmlBytes,$TemplateBytes,$TenantId,$Environment,$RunId,$RunStartedAtUtc,$Store)
  LockedProjection\Publish-MaesterViewerProjection @PSBoundParameters
}
Export-ModuleMember -Function New-MaesterAzureBlobProjectionStore,Publish-MaesterViewerProjection
'@ | Set-Content "$work/vendor/Maester.ViewerProjection.psm1"

  $template = "$work/modules/Maester/2.2.0/assets/ReportTemplate.html"
  $report = "$work/fixture.html"
  $templateText = [IO.File]::ReadAllText($template)
  $end = [regex]::Match($templateText, 'EndOfJson:(?:"EndOfJson"|`EndOfJson`)\}')
  $start = [regex]::Matches($templateText.Substring(0, $end.Index), '(?:var|const|let)\s+\w+\s*=')[-1]
  [IO.File]::WriteAllText($report, $templateText.Substring(0, $start.Index + $start.Length) +
    '{"EndOfJson":"EndOfJson"}' + $templateText.Substring($end.Index + $end.Length))
  $tenant = '11111111-1111-4111-8111-111111111111'
  $principal = '22222222-2222-4222-8222-222222222222'
  $client = '33333333-3333-4333-8333-333333333333'
  $profile = @{ Context = @{ Account = @{ Type = 'ManagedService' }; Tenant = @{ Id = $tenant } } }
  $global:CaddyFixture = @{ TokenType = $tokenType; Profile = $profile; Tenant = $tenant; Principal = $principal; Client = $client }
  function global:Get-AzAccessToken {
    param($ResourceUrl,$DefaultProfile,[switch]$AsSecureString,$ErrorAction)
    $fixture = $global:CaddyFixture
    if ($ResourceUrl -cne 'https://storage.azure.com/' -or -not [object]::ReferenceEquals($DefaultProfile, $fixture.Profile) -or -not $AsSecureString) {
      throw 'The publisher did not request Storage with the verified profile.'
    }
    $fixture.Calls++
    $claims = @{ tid=$fixture.Tenant; oid=$fixture.Principal; appid=$fixture.Client; aud='https://storage.azure.com/' }
    if ($fixture.Case -ceq 'foreign-principal') { $claims.oid = [guid]::NewGuid().ToString('D') }
    if ($fixture.Case -ceq 'foreign-audience') { $claims.aud = 'https://management.azure.com/' }
    if (($fixture.Case -ceq 'before-pointer' -and $global:CaddyHandler.Requests.Count -eq 3) -or
        ($fixture.Case -ceq 'before-receipt' -and $global:CaddyHandler.Requests.Count -eq 4)) {
      $env:CADDY_PROJECTION_ACCOUNT = 'stprojforeign0000'
    }
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress)))
    $token = ConvertTo-SecureString "fixture.$($payload.TrimEnd('=').Replace('+','-').Replace('/','_')).offline" -AsPlainText
    $result = [Activator]::CreateInstance($fixture.TokenType)
    $result.Token = $token
    return $result
  }
  foreach ($case in 'valid', 'wrong-storage', 'foreign-principal', 'foreign-audience', 'before-pointer', 'before-receipt') {
    $env:WEBSITE_SITE_NAME = 'func-maester-abc123def456'
    $env:STORAGE_ACCOUNT_NAME = 'stmaesterabc123def456g'
    $env:CADDY_PROJECTION_ACCOUNT = 'stprojabc123def456g'
    $env:CADDY_PROJECTION_TENANT_ID = $tenant
    $env:CADDY_PROJECTION_ENVIRONMENT = 'fixture'
    $env:MAESTER_ENVIRONMENT_NAME = 'fixture'
    $global:CaddyFixture.Case = $case
    $global:CaddyFixture.Calls = 0
    $global:CaddyHandler = [FunctionCaddyTestHandler]::new()
    $destination = if ($case -ceq 'wrong-storage') { 'stprojforeign0000' } else { $env:CADDY_PROJECTION_ACCOUNT }
    $arguments = @{
      ReportPath=$report; TemplatePath=$template; ProjectionAccount=$destination; TenantId=$tenant; AzProfile=$profile
      EnvironmentName='fixture'; RunId=[guid]::NewGuid(); RunStartedAtUtc=[datetimeoffset]::UtcNow
    }
    $command = Get-Command "$work/Publish-FunctionCaddyProjection.ps1"
    if ($command.Parameters.ContainsKey('PrincipalId')) {
      $arguments.PrincipalId=$principal
      $arguments.ClientId=$client
    }
    $receipt = @()
    $failure = $null
    try { $receipt = @(& $command @arguments) } catch { $failure = $_.Exception.Message }
    $requests = $global:CaddyHandler.Requests
    $expected = switch ($case) { valid { 4 }; 'before-pointer' { 3 }; 'before-receipt' { 4 }; default { 0 } }
    $expectedFailure = switch ($case) {
      'wrong-storage' { 'The Caddy projection target did not match the running Function identity and invocation.' }
      'foreign-principal' { 'The Caddy storage token does not match the verified publisher.' }
      'foreign-audience' { 'The Caddy storage token does not match the verified publisher.' }
      'before-pointer' { 'Projection storage operation failed.' }
      'before-receipt' { 'The Caddy projection target did not match the running Function identity and invocation.' }
    }
    "$case requests=$($requests.Count) receipts=$($receipt.Count) failure=$failure"
    if ($requests.Count -ne $expected -or ($case -ceq 'valid' -and ($failure -or $receipt.Count -ne 1 -or $receipt[0].disposition -cne 'advanced')) -or
        ($case -cne 'valid' -and ($failure -cne $expectedFailure -or $receipt.Count))) {
      throw "Unexpected publisher outcome for $case."
    }
    if ($requests -cmatch '^\w+ (?!stprojabc123def456g\.blob\.core\.windows\.net/viewer-projection/)') {
      throw 'Projection request escaped the approved account and container.'
    }
  }
}
finally {
  Remove-Item -LiteralPath $work -Recurse -Force
  foreach ($key in $environmentKeys) { [Environment]::SetEnvironmentVariable($key, $saved[$key]) }
  Remove-Item Function:global:Get-AzAccessToken -ErrorAction Ignore
  Remove-Variable CaddyFixture,CaddyHandler -Scope Global -ErrorAction Ignore
}
