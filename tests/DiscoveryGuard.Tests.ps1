BeforeAll {
  $repo = Split-Path $PSScriptRoot -Parent
  $path = if (Test-Path "$repo/src/Maester.AssessmentHealth.psm1") { "$repo/src/Maester.AssessmentHealth.psm1" }
    else { "$repo/scripts/Maester.AssessmentEvidence.psm1" }
  $gate = Import-Module -Name $path -Force -PassThru
  & $gate {
    function script:Get-MgContext { [CmdletBinding()]param() @{ Environment = 'Global' } }
    function script:Get-MgEnvironment { [CmdletBinding()]param($Name) @{ GraphEndpoint = 'https://graph.microsoft.com' } }
    function script:Invoke-MgGraphRequest {
      [CmdletBinding()]
      param($Method, $Uri, $Headers, $OutputType, $StatusCodeVariable, [switch]$SkipHttpErrorCheck)
      if ($Uri.Host -cne 'graph.microsoft.com') { throw 'unapprovedGraphTarget' }
      $fixture = $script:discoveryFixture
      $body = if ($fixture.Body.ContainsKey($Uri.PathAndQuery)) { $fixture.Body[$Uri.PathAndQuery] }
        elseif ($fixture.Body.ContainsKey($Uri.AbsolutePath)) { $fixture.Body[$Uri.AbsolutePath] }
        else { '{"value":[]}' }
      $status = if ($fixture.Status.ContainsKey($Uri.AbsolutePath)) { $fixture.Status[$Uri.AbsolutePath] } else { 200 }
      $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]$status)
      $response.Content = [Net.Http.StringContent]::new($body)
      $response
    }
  }
}
Describe 'Raw Graph discovery health' {
  BeforeEach {
    & $gate { $script:discoveryFixture = @{ Body = @{}; Status = @{} } }
  }
  AfterAll {
    Remove-Module -ModuleInfo $gate -Force
  }

  It 'accepts successful empty collections and requires zero recommendation and health instances' {
    $witness = & $gate { Get-MaesterDiscoveryWitness }
    $witness['MT.1024'].Count | Should -Be 0
    $witness['MT.1059'].Count | Should -Be 0
    & $gate { param($w) Assert-MaesterDiscoveryWitness $w @() } $witness
  }

  It 'paginates the validated collection and checks exact native row provenance' {
    $witness = & $gate {
      $discoveryFixture.Body['/beta/directory/recommendations'] = '{"value":[{"id":"tenant_first","displayName":"First"}],"@odata.nextLink":"https://graph.microsoft.com/beta/directory/recommendations?$skiptoken=fixture"}'
      $discoveryFixture.Body['/beta/directory/recommendations?$skiptoken=fixture'] = '{"value":[{"id":"tenant_second","displayName":"Second"}]}'
      Get-MaesterDiscoveryWitness
    }
    $witness['MT.1024'] | Should -Be @('MT.1024.first','MT.1024.second')
    {
      & $gate {
        param($w)
        $duplicate = @{ Id = 'MT.1024.first'; Source = 'Custom'; Format = 'Pester'; Result = 'Passed' }
        Assert-MaesterDiscoveryWitness $w @($duplicate, $duplicate)
      } $witness
    } | Should -Throw '*assessment.discoveryCoverageIncomplete*'
  }

  It 'fails closed on Graph 401, 403, 429 or 503 (<_>)' -ForEach @(401,403,429,503) {
    & $gate { param($Status) $discoveryFixture.Status['/beta/security/identities/healthIssues'] = $Status } $_
    { & $gate { Get-MaesterDiscoveryWitness } } | Should -Throw "*family=MT.1059 reason=http$_*"
  }

  It 'rejects malformed or ambiguous successful Graph data (<_>)' -ForEach @(
    '{"value":null}', '{"value":[],"Value":[]}', '{"value":[],"error":{}}',
    '{"value":[],"@odata.nextLink":"https://foreign.invalid/beta/directory/recommendations"}',
    '{"value":[],"@odata.nextLink":"https://graph.microsoft.com/beta/users"}',
    '{"value":[],"@odata.nextLink":"https://graph.microsoft.com/beta/directory/recommendations?$expand=impactedResources"}'
  ) {
    & $gate { param($Body) $discoveryFixture.Body['/beta/directory/recommendations'] = $Body } $_
    { & $gate { Get-MaesterDiscoveryWitness } } | Should -Throw '*assessment.discoveryFailed family=MT.1024*'
  }

  It 'blocks report evidence on a health issue with an unknown status' {
    & $gate { $discoveryFixture.Body['/beta/security/identities/healthIssues'] = '{"value":[{"displayName":"Sensor","severity":"Medium","status":"Unknown"}]}' }
    { & $gate { Get-MaesterDiscoveryWitness } } | Should -Throw '*unrecognizedHealthIssueStatus*'
  }
}
