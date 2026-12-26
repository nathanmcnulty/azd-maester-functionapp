#Requires -Version 7.6
Set-StrictMode -Version Latest

function Assert-MaesterValidationReceipt {
  param(
    [Parameter(Mandatory)]$Receipt,
    [Parameter(Mandatory)][guid]$ValidationId,
    [switch]$RequireApprovedDrift
  )
  $expected = $ValidationId.ToString('D')
  $actual = [guid]::Empty
  $invocation = [guid]::Empty
  if ($Receipt -is [array] -or ($Receipt.schemaVersion -isnot [int] -and $Receipt.schemaVersion -isnot [long]) -or
      $Receipt.schemaVersion -ne 1 -or $Receipt.validationId -isnot [string] -or
      -not [guid]::TryParse($Receipt.validationId, [ref]$actual) -or $actual -ne $ValidationId -or
      $Receipt.invocationId -isnot [string] -or
      -not [guid]::TryParse($Receipt.invocationId, [ref]$invocation) -or $invocation -eq [guid]::Empty) {
    throw "Validation receipt for '$expected' has missing or mismatched invocation identity."
  }
  if ($Receipt.status -isnot [string]) { throw "Validation receipt for '$expected' has an invalid status." }
  if ($Receipt.status -eq 'Failed') {
    throw "Validation invocation for request '$expected' failed. Inspect Function worker logs for invocation '$($invocation.ToString('D'))'."
  }
  if ($Receipt.status -ne 'Succeeded') { throw "Validation receipt for '$expected' has unknown status '$($Receipt.status)'." }
  if ($RequireApprovedDrift -and (
    -not $Receipt.PSObject.Properties['assessmentMode'] -or $Receipt.assessmentMode -isnot [string] -or
    $Receipt.assessmentMode -cne 'ApprovedDrift'
  )) {
    throw "Validation receipt for '$expected' does not establish approved drift completion."
  }
  return $true
}

function ConvertFrom-MaesterCandidateReceipt {
  param([Parameter(Mandatory)][string]$Json)
  if ($Json.Length -gt 64KB) { throw 'assessment.candidateReceiptInvalid' }
  function Assert-UniqueReceiptMembers([Text.Json.JsonElement]$Element) {
    if ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Object) {
      $names = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
      foreach ($property in $Element.EnumerateObject()) {
        if (-not $names.Add($property.Name)) { throw 'assessment.candidateReceiptInvalid' }
        Assert-UniqueReceiptMembers $property.Value
      }
    } elseif ($Element.ValueKind -eq [Text.Json.JsonValueKind]::Array) {
      foreach ($item in $Element.EnumerateArray()) { Assert-UniqueReceiptMembers $item }
    }
  }
  $document = [Text.Json.JsonDocument]::Parse($Json)
  try {
    if ($document.RootElement.ValueKind -ne [Text.Json.JsonValueKind]::Object) { throw 'assessment.candidateReceiptInvalid' }
    Assert-UniqueReceiptMembers $document.RootElement
  } finally { $document.Dispose() }
  ConvertFrom-Json -InputObject $Json -NoEnumerate
}

function Assert-MaesterCandidateReportReadback {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Receipt, [Parameter(Mandatory)][guid]$ValidationId,
    [Parameter(Mandatory)][string]$StorageAccountName, [string]$ExpectedWebAppName,
    [string[]]$ExpectedWorkloads = @(),
    [Parameter(Mandatory)][scriptblock]$ReadBytes
  )

  $null = Assert-MaesterValidationReceipt -Receipt $Receipt -ValidationId $ValidationId
  if ($StorageAccountName -cnotmatch '^[a-z0-9]{3,24}$' -or
      ($ExpectedWebAppName -and $ExpectedWebAppName -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9-]{0,59}$')) {
    throw 'assessment.invalidReadbackTarget'
  }
  $report = $Receipt.PSObject.Properties['report']?.Value
  $mode = $Receipt.PSObject.Properties['assessmentMode']?.Value
  if ($mode -isnot [string] -or $mode -cne 'Maester300Candidate' -or
      $report -isnot [pscustomobject] -or
      @('sha256', 'storageAccountName', 'archiveBlob', 'webAppName').Where({ -not $report.PSObject.Properties[$_] }).Count -gt 0 -or $report.sha256 -isnot [string] -or
      $report.storageAccountName -isnot [string] -or $report.storageAccountName -cne $StorageAccountName -or
      $report.sha256 -cnotmatch '\A[0-9a-f]{64}\z' -or $report.archiveBlob -isnot [string] -or
      $report.archiveBlob -cnotmatch '\Amaester-report-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-[0-9a-f]{32}\.html\.gz\z' -or
      -not $report.archiveBlob.EndsWith('-' + $ValidationId.ToString('N') + '.html.gz', [StringComparison]::Ordinal) -or
      ($null -ne $report.webAppName -and $report.webAppName -isnot [string]) -or
      ([string]$report.webAppName -cne $ExpectedWebAppName)) {
    throw 'assessment.candidateReceiptInvalid'
  }
  $core = $report.PSObject.Properties['core']?.Value
  $workloads = $report.PSObject.Properties['workloads']?.Value
  if ($core -isnot [pscustomobject] -or $workloads -isnot [pscustomobject] -or
      @($core.PSObject.Properties).Count -ne 2 -or @($workloads.PSObject.Properties).Count -ne $ExpectedWorkloads.Count) {
    throw 'assessment.candidateCoverageInvalid'
  }
  foreach ($id in 'MT.1068', 'MT.1069') {
    $case = $core.PSObject.Properties[$id]
    if ($null -eq $case -or -not [string]::Equals($case.Name, $id, [StringComparison]::Ordinal) -or
        $case.Value -isnot [string] -or [Array]::IndexOf(@('Passed', 'Failed'), $case.Value) -lt 0) {
      throw 'assessment.candidateCoverageInvalid'
    }
  }
  $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
  foreach ($name in $ExpectedWorkloads) {
    $count = $workloads.PSObject.Properties[$name]
    if ([Array]::IndexOf(@('ExchangeOnline', 'SecurityCompliance', 'Teams', 'Azure'), $name) -lt 0 -or -not $seen.Add($name) -or
        $null -eq $count -or -not [string]::Equals($count.Name, $name, [StringComparison]::Ordinal) -or
        ($count.Value -isnot [long] -and $count.Value -isnot [int]) -or $count.Value -lt 1 -or $count.Value -gt 909) {
      throw 'assessment.candidateCoverageInvalid'
    }
  }
  $limit = 32MB
  $origin = "https://$StorageAccountName.blob.core.windows.net"
  $destinations = [ordered]@{
    archive = "$origin/archive/$($report.archiveBlob)"
    latest = "$origin/latest/latest.html"
  }
  if ($ExpectedWebAppName) { $destinations.webApp = "https://$ExpectedWebAppName.scm.azurewebsites.net/api/vfs/site/wwwroot/index.html" }
  foreach ($name in $destinations.Keys) {
    $bytes = & $ReadBytes $name $destinations[$name]
    if ($bytes -isnot [byte[]] -or $bytes.Length -eq 0 -or $bytes.Length -gt $limit) {
      throw "assessment.reportReadbackInvalid:$name"
    }
    # The HTTP client may already decompress an Azure Content-Encoding response.
    if ($name -ceq 'archive' -and $bytes.Length -ge 2 -and $bytes[0] -eq 0x1f -and $bytes[1] -eq 0x8b) {
      $inputStream = [IO.MemoryStream]::new($bytes, $false)
      $decoded = [IO.MemoryStream]::new()
      try {
        $gzip = [IO.Compression.GzipStream]::new($inputStream, [IO.Compression.CompressionMode]::Decompress)
        try {
          $buffer = [byte[]]::new(65536)
          while (($size = $gzip.Read($buffer, 0, $buffer.Length)) -gt 0) {
            if ($decoded.Length + $size -gt $limit) { throw 'assessment.reportReadbackTooLarge:archive' }
            $decoded.Write($buffer, 0, $size)
          }
          $bytes = $decoded.ToArray()
        } finally { $gzip.Dispose() }
      } finally { $decoded.Dispose(); $inputStream.Dispose() }
    }
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant() -cne $report.sha256) {
      throw "assessment.reportReadbackMismatch:$name"
    }
  }
  return $report.sha256
}

function Assert-MaesterCandidateViewer {
  param($Web, $Auth, $ExpectedSecurityGroupId, $TenantId, $WebAppName)
  $fail = 'assessment.candidateViewerPrivacy'
  $config = $Auth.properties
  $validation = $config.globalValidation
  $providers = $config.identityProviders
  $aad = $providers.azureActiveDirectory
  $policy = $aad.validation.defaultAuthorizationPolicy
  $principals = $policy.allowedPrincipals
  foreach ($node in $Web.properties,$config,$config.platform,$config.httpSettings,$validation,$providers,
      $aad,$aad.registration,$aad.validation,$policy,$principals) {
    if ($null -eq $node -or $node.GetType() -ne [Management.Automation.PSCustomObject]) { throw $fail }
  }
  foreach ($flag in $Web.properties.httpsOnly,$config.platform.enabled,$config.httpSettings.requireHttps,
      $validation.requireAuthentication,$aad.enabled) {
    if (-not [object]::Equals($flag, $true)) { throw $fail }
  }
  # The inline policy cannot establish the contents of an external auth file.
  $external = $config.platform.PSObject.Properties['configFilePath']
  if ($external -and $null -ne $external.Value -and -not [object]::Equals($external.Value,'')) { throw $fail }
  $action = $validation.unauthenticatedClientAction
  if ($action -isnot [string] -or [array]::IndexOf(@('RedirectToLoginPage','Return401','Return403'),$action) -lt 0) {
    throw $fail
  }
  $redirect = $validation.PSObject.Properties['redirectToProvider']
  if ($redirect -and ($redirect.Value -isnot [string] -or
      -not [StringComparer]::OrdinalIgnoreCase.Equals($redirect.Value,'azureactivedirectory'))) { throw $fail }
  foreach ($property in $validation.PSObject.Properties['excludedPaths'],$principals.PSObject.Properties['identities'],
      $policy.PSObject.Properties['allowedApplications']) {
    if ($property -and ($property.Value -isnot [array] -or $property.Value.Count -ne 0)) { throw $fail }
  }
  foreach ($provider in $providers.PSObject.Properties) {
    if ([object]::Equals($provider.Name,'azureActiveDirectory')) { continue }
    $value = $provider.Value
    if ($null -eq $value -or $value.GetType() -ne [Management.Automation.PSCustomObject]) { throw $fail }
    if ($provider.Name -ceq 'customOpenIdConnectProviders') {
      if (@($value.PSObject.Properties).Count) { throw $fail }
    } elseif (-not [object]::Equals($value.enabled,$false)) { throw $fail }
  }
  $groups = $principals.groups
  $audiences = $aad.validation.allowedAudiences
  $hostName = "$WebAppName.azurewebsites.net"
  $client = $aad.registration.clientId
  $guid = [guid]::Empty
  if ($client -isnot [string] -or -not [guid]::TryParseExact($client,'D',[ref]$guid) -or $guid -eq [guid]::Empty -or
      -not [object]::Equals($client.ToLowerInvariant(),$guid.ToString('D')) -or
      -not [object]::Equals($Web.properties.defaultHostName,$hostName) -or
      -not [object]::Equals($aad.registration.openIdIssuer,"https://login.microsoftonline.com/$TenantId/v2.0") -or
      $audiences -isnot [array] -or $audiences.Count -ne 1 -or -not [object]::Equals($audiences[0],"https://$hostName") -or
      $groups -isnot [array] -or $groups.Count -ne 1 -or $groups[0] -isnot [string] -or
      -not [StringComparer]::OrdinalIgnoreCase.Equals($groups[0],$ExpectedSecurityGroupId)) { throw $fail }
}

function Assert-MaesterCandidateDestinations {
  param($Settings, $StorageAccountName, $WebAppName, $ResourceGroupName)
  $fail = 'assessment.candidateDestinations'
  if ($null -eq $Settings -or $Settings.GetType() -ne [Management.Automation.PSCustomObject] -or
      -not [object]::Equals($Settings.STORAGE_ACCOUNT_NAME,$StorageAccountName)) { throw $fail }
  if (-not [object]::Equals($Settings.PSObject.Properties['STORAGE_ACCOUNT_NAME'].Name,'STORAGE_ACCOUNT_NAME')) { throw $fail }
  $web = $Settings.PSObject.Properties['WEB_APP_NAME']
  $group = $Settings.PSObject.Properties['WEB_APP_RESOURCE_GROUP_NAME']
  if (-not $WebAppName -and -not $web -and -not $group) { return }
  $expectedGroup = if ($WebAppName) { $ResourceGroupName } else { '' }
  if (-not $web -or -not $group -or -not [object]::Equals($web.Name,'WEB_APP_NAME') -or
      -not [object]::Equals($group.Name,'WEB_APP_RESOURCE_GROUP_NAME') -or -not [object]::Equals($web.Value,$WebAppName) -or
      -not [object]::Equals($group.Value,$expectedGroup)) { throw $fail }
}

Export-ModuleMember -Function Assert-MaesterValidationReceipt, Assert-MaesterCandidateReportReadback, ConvertFrom-MaesterCandidateReceipt, Assert-MaesterCandidateViewer, Assert-MaesterCandidateDestinations
