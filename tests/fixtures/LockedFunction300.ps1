# Bound execution only in this offline harness. First check the complete
# production selection independently, including mixed service controls.
function Get-FixtureExclusions {
  param($Catalog, $EnabledWorkloads)
  $actual = @(& (Get-Command Get-Maester300Exclusions -CommandType Function) @PSBoundParameters)
  $keep = @('MT.1068','MT.1069','MT.1070','MT.1024','MT.1059','MT.1033','DISA.V-267303')
  if (-not $CoreModulesOnly) { $keep += 'CIS.M365.1.3.3','CIS.M365.3.2.1','CIS.M365.8.1.1' }
  if ($Scenario -ceq 'EngineManual') { $keep += 'CISA.MS.AAD.5.4','CISA.MS.EXO.14.4' }
  if ($Scenario -ceq 'CandidateAzureCoverage') { $keep += 'CIS.M365.9.1.1' }
  foreach ($entry in $Catalog) {
    $disabled = $entry.Id -ceq 'MT.1060' -or
      ($env:INCLUDE_AZURE -ceq 'false' -and 'Azure' -cin $entry.Service) -or
      ($CoreModulesOnly -and ('ExchangeOnline' -cin $entry.Service -or 'SecurityCompliance' -cin $entry.Service -or 'Teams' -cin $entry.Service))
    if ($disabled -ne ($entry.Id -cin $actual)) { throw "Incorrect selection for $($entry.Id)" }
    if ($disabled -or $entry.Id -cnotin $keep) { $entry.Id }
  }
}
Set-Alias Get-Maester300Exclusions Get-FixtureExclusions

function Invoke-LockedFixture {
  param($Options, $Capture)
  $global:AzureContextChecks = 0
  & (Get-Module Maester) {
    function script:Get-AzContext { @{Subscription=@{Id='33333333-3333-4333-8333-333333333333'}} }
    function script:Invoke-AzRestMethod {
      [CmdletBinding()]param($Method,$Path)
      if ($Method -cne 'GET' -or $Path -cne 'subscriptions?api-version=2022-12-01') { throw 'Unexpected local ARM fixture command.' }
      $global:AzureContextChecks++
      @{StatusCode=200;Content='{"value":[]}'}
    }
    function script:Get-MgContext {
      [pscustomobject]@{
        TenantId = '11111111-1111-4111-8111-111111111111'
        ClientId = '22222222-2222-4222-8222-222222222222'
        AuthType = 'AppOnly'
        Account = ''
        Environment = 'Global'
        Scopes = @('Policy.Read.All')
      }
    }

    function script:Invoke-MgGraphRequest {
      [CmdletBinding()]
      param([string]$Uri, [string]$OutputType)
      if ($Uri -cne '/v1.0/organization/11111111-1111-4111-8111-111111111111/branding/localizations/default/bannerLogo' -or
          $OutputType -cne 'HttpResponseMessage') {
        $script:OfflineAttempts.Add('Graph')
        throw 'Unexpected fixture Graph SDK read.'
      }
      [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::NotFound)
    }

    function script:Invoke-MtGraphRequest {
      [CmdletBinding()]
      param([string]$RelativeUri, [string]$ApiVersion, [string]$OutputType)
      switch -CaseSensitive ($RelativeUri) {
        'organization' { @{ id = '11111111-1111-4111-8111-111111111111'; displayName = 'Offline fixture' } }
        'subscribedSkus' { return }
        'policies/deviceRegistrationPolicy' {
          @{ azureADJoin = @{ allowedToJoin = @{ '@odata.type' = '#microsoft.graph.noDeviceRegistrationMembership' } } }
        }
        'directory/recommendations?$expand=impactedResources' {
          @{ value = @(foreach ($id in 'one','two') {
            @{ id = "fixture_$id"; displayName = "Fixture $id"; priority = 'medium'; status = 'completedBySystem'
               recommendationType = $id; actionSteps = @(); insights = 'fixture' }
          }) }
        }
        'security/identities/healthIssues' { @{ value = @() } }
        'policies/authorizationPolicy?$select=defaultUserRolePermissions' {
          @{ defaultUserRolePermissions = @{ allowedToCreateTenants = $false; allowedToCreateSecurityGroups = $false } }
        }
        default { $script:OfflineAttempts.Add('Graph'); throw 'Unexpected fixture Graph read.' }
      }
    }
    function script:Get-MtExo {
      param($Request)
      switch ($Request) {
        'SharingPolicy' { [pscustomobject]@{ Enabled = $false; Name = 'Fixture'; ExchangeObjectId = 'fixture' } }
        'DlpCompliancePolicy' { return }
        default { throw 'Unexpected Exchange request.' }
      }
    }
    function script:Get-CsTeamsClientConfiguration {
      [pscustomobject]@{ AllowDropbox = $false; AllowBox = $false; AllowGoogleDrive = $false; AllowShareFile = $false; AllowEgnyte = $false }
    }
    function script:Get-MtFabricTenantSettings {
      [pscustomobject]@{ settingName = 'AllowGuestUserToAccessSharedContent'; enabled = $false }
    }
  }
  $Options.Config.Environment = @{
    Services = @{ ExchangeOnline = $true; SecurityCompliance = $true; Teams = ($Scenario -cne 'EnginePrerequisite'); Azure = $true }
    Licenses = @(if ($Scenario -ceq 'EngineLicense') { 'OTHER' } else { 'EXCHANGE_DLP' })
  }
  $invoke = Get-Command Invoke-Maester300Engine -CommandType Function
  $rows = & $invoke -Parameters $Options -Capture $Capture
  $xml = $Options.PesterConfiguration.TestResult.OutputPath
  $folder = $Options.OutputFolder
  $jsonPath = "$folder/assessment.json"
  Write-Host "Locked native plan $($Capture.Controls.Count), families $($Capture.Families.Count), native rows $($Capture.Outcomes.Count), genuine NUnit3 $(Test-Path -LiteralPath $xml)"
  if ($Capture.Controls.Count -ne 914 -or $Capture.Families.Count -ne 2 -or $Capture.Outcomes.Count -ne 915 -or
      $Capture.Controls['MT.1033'].Reason -cne 'LongRunning' -or $Capture.Controls['DISA.V-267303'].Reason -cne 'Preview' -or
      $rows.Tests.Count -ne 917 -or -not (Test-Path -LiteralPath $xml)) { throw 'Unexpected locked engine result.' }

  # Retain the genuine witness for native controls. Change matching projections
  # and regenerate HTML so no negative succeeds solely on stale report bytes.
  $child = $rows.Tests | Where-Object Id -CEQ 'MT.1024.two'
  switch ($Scenario) {
    'EngineManual' {
      foreach ($id in 'CISA.MS.AAD.5.4','CISA.MS.EXO.14.4') {
        $row = $rows.Tests | Where-Object Id -CEQ $id
        Write-Host "Native $id $($Capture.Controls[$id].Disposition) $($row.Result) $($row.ReasonCode)"
        if ($Capture.Controls[$id].Disposition -cne 'Run' -or $row.Result -cne 'Skipped' -or $row.ReasonCode -cne 'TestSkipped') {
          throw 'Expected genuine manual skips.'
        }
      }
      return $rows
    }
    'EngineTenantTyped' { $rows.TenantId = '22222222-2222-4222-8222-222222222222'; return $rows }
    'EngineTenantJson' {
      $json = Get-Content -Raw -LiteralPath $jsonPath | ConvertFrom-Json
      $json.TenantId = '22222222-2222-4222-8222-222222222222'
      $json | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
      return $rows
    }
    'EngineTenantBoth' { $rows.TenantId = '22222222-2222-4222-8222-222222222222' }
    'EngineParent' { $child.ParentId = 'MT.1059' }
    'EngineInstance' { $child.InstanceId = 'MT.1024.one' }
    'EngineWrongFile' { $child.ScriptBlockFile = 'other.ps1' }
    'EngineEmpty' { ($rows.Tests | Where-Object Id -CEQ 'MT.1059').ReasonCode = 'TestSkipped' }
    'EngineRun' { $rows.RunMetadata.RunId = [guid]::NewGuid().ToString() }
    'EngineOutcome' { $child.Result = 'Failed'; $rows.PassedCount--; $rows.FailedCount++ }
    'EnginePesterId' { ($rows.Tests | Where-Object Id -CEQ 'FUNCTION.3001').Id = 'FUNCTION.3003' }
    { $_ -cin 'EngineCase','EngineCaseFailure' } {
      $doc = [xml][IO.File]::ReadAllText($xml)
      $case = $doc.SelectSingleNode('//test-case')
      if ($Scenario -ceq 'EngineCase') { $case.methodname = $case.methodname.Replace('3001','3003') }
      else { $case.result = 'Failed' }
      $doc.Save($xml)
      return $rows
    }
    { $_ -cin 'CandidateCoreMissing','CandidateWorkloadMissing','EngineDropChild','EngineDropSingleton' } {
      $drop = switch ($Scenario) {
        'CandidateCoreMissing' { 'MT.1069' }
        'CandidateWorkloadMissing' { 'CIS.M365.8.1.1' }
        'EngineDropChild' { 'MT.1024.two' }
        'EngineDropSingleton' { 'MT.1070' }
      }
      $rows.Tests = @($rows.Tests | Where-Object Id -CNE $drop)
      $rows.TotalCount--
      $rows.PassedCount--
    }
    'CandidateWorkloadSkipped' {
      $row = $rows.Tests | Where-Object Id -CEQ 'CIS.M365.8.1.1'
      $row.Result = 'Skipped'
      $row.ReasonCode = 'ServiceNotConnected'
      $rows.SkippedCount++
      $rows.PassedCount--
    }
    'CandidateCatalogConflict' { ($rows.Tests | Where-Object Id -CEQ 'MT.1068').Source = "M$([char]0)aester" }
    { $_ -cin 'CandidateCoverageConflict','ReorderedJson' } {
      $json = Get-Content -Raw -LiteralPath $jsonPath | ConvertFrom-Json
      if ($Scenario -ceq 'ReorderedJson') { [array]::Reverse($json.Tests) }
      else { ($json.Tests | Where-Object Id -CEQ 'MT.1068').Source = 'ConflictingSource' }
      $json | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
      return $rows
    }
    default { return $rows }
  }
  $rows | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $jsonPath
  Maester\Get-MtHtmlReport -MaesterResults $rows -RedactUserIdentity None | Set-Content -LiteralPath "$folder/assessment.html"
  return $rows
}
