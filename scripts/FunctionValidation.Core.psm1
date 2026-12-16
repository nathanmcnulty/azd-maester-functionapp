#Requires -Version 7.6
Set-StrictMode -Version Latest

function New-BlobRequestHeaders {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$StorageToken)

  return @{
    'Authorization' = "Bearer $StorageToken"
    'x-ms-version'  = '2021-12-02'
    'x-ms-date'     = [datetimeoffset]::UtcNow.ToString('R')
  }
}

function Get-BytesSha256Hex {
  param([Parameter(Mandatory)][byte[]]$Bytes)
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
}

function Expand-GzipBytes {
  param([Parameter(Mandatory)][byte[]]$CompressedBytes)

  $inputStream = [System.IO.MemoryStream]::new($CompressedBytes, $false)
  $gzipStream = [System.IO.Compression.GzipStream]::new($inputStream, [System.IO.Compression.CompressionMode]::Decompress)
  $outputStream = [System.IO.MemoryStream]::new()
  try {
    $gzipStream.CopyTo($outputStream)
    return ,$outputStream.ToArray()
  }
  finally {
    $outputStream.Dispose()
    $gzipStream.Dispose()
    $inputStream.Dispose()
  }
}

function Test-GzipBytes {
  param([Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes)
  return ($Bytes.Length -ge 2 -and $Bytes[0] -eq 0x1F -and $Bytes[1] -eq 0x8B)
}

function Invoke-RawHttpGet {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][string]$Uri,
    [hashtable]$Headers = @{}
  )

  # Disable transparent HTTP decompression so we inspect the exact stored representation.
  $handler = [System.Net.Http.HttpClientHandler]::new()
  $handler.AutomaticDecompression = [System.Net.DecompressionMethods]::None
  $client = [System.Net.Http.HttpClient]::new($handler)
  $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Uri)
  try {
    foreach ($key in $Headers.Keys) {
      $null = $request.Headers.TryAddWithoutValidation($key, [string]$Headers[$key])
    }
    $response = $client.SendAsync($request).GetAwaiter().GetResult()
    try {
      $statusCode = [int]$response.StatusCode
      if ($statusCode -lt 200 -or $statusCode -ge 300) {
        $err = [Exception]::new("HTTP $statusCode returned for GET $Uri")
        $err | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = $statusCode })
        throw $err
      }
      $rawBytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
      $contentEncoding = @($response.Content.Headers.ContentEncoding) -join ', '
      $contentType = if ($response.Content.Headers.ContentType) { $response.Content.Headers.ContentType.MediaType } else { '' }
      return [pscustomobject]@{
        StatusCode      = $statusCode
        Bytes           = $rawBytes
        ContentEncoding = $contentEncoding
        ContentType     = $contentType
      }
    }
    finally {
      $response.Dispose()
    }
  }
  finally {
    $request.Dispose()
    $client.Dispose()
    $handler.Dispose()
  }
}

function Resolve-MaesterArchiveBytes {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][AllowEmptyCollection()][byte[]]$Bytes,
    [switch]$RequireGzipStored
  )

  if ($Bytes.Length -eq 0) {
    throw 'Archive readback returned empty content.'
  }

  if (Test-GzipBytes -Bytes $Bytes) {
    $plain = Expand-GzipBytes -CompressedBytes $Bytes
    if ($plain.Length -eq 0) {
      throw 'Archive readback expanded to empty content.'
    }
    if (Test-GzipBytes -Bytes $plain) {
      throw 'Archive readback remained gzip-compressed after a single decode.'
    }
    return ,$plain
  }

  if ($RequireGzipStored) {
    throw 'Archive readback was not gzip-compressed in storage.'
  }

  return ,$Bytes
}

function Assert-WebAppPrivateAuth {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$AuthSettings,
    [Parameter(Mandatory)][string]$WebAppName,
    [Parameter(Mandatory)][string]$ExpectedSecurityGroupId
  )

  $expectedGroupGuid = [guid]::Empty
  if ([string]::IsNullOrWhiteSpace($ExpectedSecurityGroupId) -or
      -not [guid]::TryParse($ExpectedSecurityGroupId.Trim(), [ref]$expectedGroupGuid) -or
      $expectedGroupGuid -eq [guid]::Empty) {
    throw "Web App '$WebAppName' private Easy Auth verification requires an independently configured non-empty security group GUID (ExpectedSecurityGroupId)."
  }
  $expectedGroup = $expectedGroupGuid.ToString('D')

  $props = if ($null -ne $AuthSettings -and $AuthSettings.PSObject.Properties['properties']) { $AuthSettings.properties } else { $null }
  $platformEnabled = ($null -ne $props -and $props.PSObject.Properties['platform'] -and $props.platform -and $props.platform.enabled -eq $true)
  $gv = if ($null -ne $props -and $props.PSObject.Properties['globalValidation']) { $props.globalValidation } else { $null }
  $requireAuth = ($null -ne $gv -and $gv.PSObject.Properties['requireAuthentication'] -and $gv.requireAuthentication -eq $true)
  $unauthAction = if ($null -ne $gv -and $gv.PSObject.Properties['unauthenticatedClientAction'] -and $gv.unauthenticatedClientAction) {
    [string]$gv.unauthenticatedClientAction
  }
  else { '' }
  $validUnauthAction = ($unauthAction -cin @('RedirectToLoginPage', 'Return401', 'Return403'))

  $excludedPaths = @()
  if ($null -ne $gv -and $gv.PSObject.Properties['excludedPaths'] -and $null -ne $gv.excludedPaths) {
    $excludedPaths = @($gv.excludedPaths | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
  }
  if ($excludedPaths.Count -gt 0) {
    throw "Web App '$WebAppName' has Easy Auth excludedPaths ($($excludedPaths -join ', ')) that can expose report routes."
  }

  $requireHttps = ($null -ne $props -and $props.PSObject.Properties['httpSettings'] -and $props.httpSettings -and $props.httpSettings.requireHttps -eq $true)
  if ($null -ne $props -and $props.PSObject.Properties['identityProviders'] -and $props.identityProviders) {
    foreach ($provider in $props.identityProviders.PSObject.Properties) {
      if ($provider.Name -ieq 'azureActiveDirectory' -or $null -eq $provider.Value) { continue }
      if ($provider.Name -ieq 'customOpenIdConnectProviders') {
        foreach ($customProvider in $provider.Value.PSObject.Properties) {
          $enabled = $customProvider.Value.PSObject.Properties['enabled']
          if (-not $enabled -or $enabled.Value -isnot [bool] -or $enabled.Value) {
            throw "Web App '$WebAppName' has a custom OpenID Connect provider that is not explicitly disabled."
          }
        }
        continue
      }
      $enabled = $provider.Value.PSObject.Properties['enabled']
      if ($enabled -and $enabled.Value -is [bool] -and -not $enabled.Value) { continue }
      $registration = $provider.Value.PSObject.Properties['registration']
      $isRegistered = $registration -and $registration.Value -and
        @($registration.Value.PSObject.Properties | Where-Object Value).Count -gt 0
      if (($enabled -and $enabled.Value -eq $true) -or $isRegistered) {
        throw "Web App '$WebAppName' has a non-Entra identity provider that is enabled or registered without an explicit disable setting."
      }
    }
  }
  $aad = if ($null -ne $props -and $props.PSObject.Properties['identityProviders'] -and $props.identityProviders -and $props.identityProviders.PSObject.Properties['azureActiveDirectory']) {
    $props.identityProviders.azureActiveDirectory
  }
  else {
    $null
  }
  $aadEnabled = ($null -ne $aad -and $aad.PSObject.Properties['enabled'] -and $aad.enabled -eq $true)
  $allowedPrincipals = $null
  if ($null -ne $aad -and
      $aad.PSObject.Properties['validation'] -and $aad.validation -and
      $aad.validation.PSObject.Properties['defaultAuthorizationPolicy'] -and $aad.validation.defaultAuthorizationPolicy -and
      $aad.validation.defaultAuthorizationPolicy.PSObject.Properties['allowedPrincipals']) {
    $allowedPrincipals = $aad.validation.defaultAuthorizationPolicy.allowedPrincipals
  }

  $allowedGroups = @()
  if ($null -ne $allowedPrincipals -and $allowedPrincipals.PSObject.Properties['groups'] -and $null -ne $allowedPrincipals.groups) {
    $allowedGroups = @($allowedPrincipals.groups | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) } | ForEach-Object { ([string]$_).Trim() })
  }
  $allowedIdentities = @()
  if ($null -ne $allowedPrincipals -and $allowedPrincipals.PSObject.Properties['identities'] -and $null -ne $allowedPrincipals.identities) {
    $allowedIdentities = @($allowedPrincipals.identities | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) })
  }
  if ($allowedIdentities.Count -gt 0) {
    throw "Web App '$WebAppName' Easy Auth allows unexpected non-group identities ($($allowedIdentities -join ', '))."
  }

  if (-not ($platformEnabled -and $requireAuth -and $validUnauthAction -and $requireHttps -and $aadEnabled -and $allowedGroups.Count -ge 1)) {
    throw "Web App '$WebAppName' is not protected by private Easy Auth with HTTPS, Entra ID authentication, strict unauthenticated denial, and an allowed security group."
  }

  if ($allowedGroups.Count -ne 1 -or -not [StringComparer]::OrdinalIgnoreCase.Equals($allowedGroups[0], $expectedGroup)) {
    throw "Web App '$WebAppName' Easy Auth allowed groups ($($allowedGroups -join ', ')) did not match expected security group '$expectedGroup'."
  }

  return $true
}

function Assert-MaesterValidationReceipt {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Receipt,
    [Parameter(Mandatory)][guid]$ValidationId,
    [switch]$RequireMaester300,
    [switch]$RequireLegacyMaester220,
    [bool]$ExpectWebApp = $false,
    [bool]$ExpectMail = $false,
    [string[]]$ExpectedWorkloads = @()
  )
  if ($RequireMaester300 -and $RequireLegacyMaester220) {
    throw 'RequireMaester300 and RequireLegacyMaester220 cannot both be set.'
  }
  $expected = $ValidationId.ToString('D')
  $actual = [guid]::Empty
  $invocation = [guid]::Empty
  if ($Receipt.schemaVersion -ne 1 -or
      -not [guid]::TryParse([string]$Receipt.validationId, [ref]$actual) -or $actual -ne $ValidationId -or
      -not [guid]::TryParse([string]$Receipt.invocationId, [ref]$invocation) -or $invocation -eq [guid]::Empty) {
    throw "Validation receipt for '$expected' has missing or mismatched invocation identity."
  }
  if ($Receipt.status -eq 'Failed') { throw "Validation invocation '$expected' failed." }
  if ($Receipt.status -ne 'Succeeded') { throw "Validation receipt for '$expected' has unknown status '$($Receipt.status)'." }

  if ($RequireLegacyMaester220) {
    $runtime = if ($Receipt.PSObject.Properties['runtime']) { $Receipt.runtime } else { $null }
    if ($null -ne $runtime -and $runtime.PSObject.Properties['maester'] -and -not [string]::IsNullOrWhiteSpace([string]$runtime.maester)) {
      if ([string]$runtime.maester -cne '2.2.0') {
        throw "Legacy Maester 2.2.0 validation rejected receipt for '$expected' because runtime.maester was '$($runtime.maester)'."
      }
    }
    $assessment = if ($Receipt.PSObject.Properties['assessment']) { $Receipt.assessment } else { $null }
    if ($null -ne $assessment) {
      throw "Legacy Maester 2.2.0 validation rejected receipt for '$expected' because Maester 3.0.0 assessment evidence is still present."
    }
  }

  if ($RequireMaester300) {
    $runtime = if ($Receipt.PSObject.Properties['runtime']) { $Receipt.runtime } else { $null }
    if ($null -eq $runtime -or $runtime.maester -cne '3.0.0' -or [string]::IsNullOrWhiteSpace([string]$runtime.powerShell)) {
      throw "Validation receipt for '$expected' is missing Maester 3.0.0 runtime evidence."
    }

    $assessment = if ($Receipt.PSObject.Properties['assessment']) { $Receipt.assessment } else { $null }
    if ($null -eq $assessment) {
      throw "Validation receipt for '$expected' is missing assessment evidence."
    }
    $runGuid = [guid]::Empty
    if (-not [guid]::TryParseExact([string]$assessment.runId, 'D', [ref]$runGuid) -or $runGuid -eq [guid]::Empty) {
      throw "Validation receipt for '$expected' has an invalid assessment runId."
    }
    if ([string]$assessment.reportSha256 -cnotmatch '^[0-9a-f]{64}\z' -or
        [string]$assessment.jsonSha256 -cnotmatch '^[0-9a-f]{64}\z') {
      throw "Validation receipt for '$expected' is missing valid SHA-256 artifact digests."
    }
    $counts = $assessment.counts
    if ($null -eq $counts -or $counts.ErrorCount -ne 0 -or $counts.TotalCount -le 0) {
      throw "Validation receipt for '$expected' reported invalid or failed assessment counts."
    }
    $sum = [long]$counts.PassedCount + [long]$counts.FailedCount + [long]$counts.InvestigateCount +
      [long]$counts.SkippedCount + [long]$counts.NotRunCount + [long]$counts.ErrorCount
    if ($sum -ne [long]$counts.TotalCount) {
      throw "Validation receipt for '$expected' has inconsistent assessment counts."
    }
    $coreCases = $assessment.coreCases
    foreach ($coreId in 'MT.1068', 'MT.1069') {
      $prop = if ($null -ne $coreCases) { $coreCases.PSObject.Properties[$coreId] } else { $null }
      if (-not $prop -or $prop.Value -cnotin @('Passed', 'Failed')) {
        throw "Validation receipt for '$expected' is missing shipped core control '$coreId' evidence."
      }
    }

    $workloadsProp = $assessment.PSObject.Properties['workloads']
    if (-not $workloadsProp -or $null -eq $workloadsProp.Value) {
      throw "Validation receipt for '$expected' is missing assessment.workloads evidence."
    }
    $workloads = $workloadsProp.Value
    foreach ($workload in @($ExpectedWorkloads | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)) {
      $entryProp = if ($workloads -is [Collections.IDictionary]) {
        if ($workloads.Contains($workload)) { [pscustomobject]@{ Value = $workloads[$workload] } } else { $null }
      }
      else {
        $workloads.PSObject.Properties[$workload]
      }
      $entry = if ($entryProp) { $entryProp.Value } else { $null }
      $executedCount = if ($null -ne $entry -and $entry.PSObject.Properties['ExecutedCount']) { [int]$entry.ExecutedCount } else { 0 }
      $samples = @(if ($null -ne $entry -and $entry.PSObject.Properties['SampleControls']) {
        $entry.SampleControls | Where-Object { -not [string]::IsNullOrWhiteSpace([string]$_) }
      })
      if ($executedCount -lt 1 -or @($samples).Count -lt 1) {
        throw "Validation receipt for '$expected' is missing executed shipped control evidence for expected workload '$workload'."
      }
    }

    $publication = if ($Receipt.PSObject.Properties['publication']) { $Receipt.publication } else { $null }
    if ($null -eq $publication -or
        $publication.archive -cne 'Published' -or
        [string]$publication.archiveBlob -cnotmatch '^maester-report-[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}-[a-zA-Z0-9-]+\.html\.gz\z' -or
        $publication.latest -cne 'Published') {
      throw "Validation receipt for '$expected' is missing complete storage publication evidence."
    }
    $expectedWebAppStatus = if ($ExpectWebApp) { 'Published' } else { 'Disabled' }
    if ($publication.webApp -cne $expectedWebAppStatus) {
      throw "Validation receipt for '$expected' webApp status '$($publication.webApp)' did not match expected '$expectedWebAppStatus'."
    }
    $expectedMailStatus = if ($ExpectMail) { 'GraphAccepted' } else { 'Disabled' }
    if ($publication.mail -cne $expectedMailStatus) {
      throw "Validation receipt for '$expected' mail status '$($publication.mail)' did not match expected '$expectedMailStatus'."
    }
  }

  return $true
}

function Assert-FunctionHostedReportDestinations {
  param([pscustomobject]$Settings, [string]$StorageAccountName, [AllowEmptyString()][string]$WebAppName, [string]$ResourceGroupName)

  if (-not $Settings.PSObject.Properties['STORAGE_ACCOUNT_NAME'] -or $Settings.STORAGE_ACCOUNT_NAME -ine $StorageAccountName) {
    throw 'Hosted Function App storage destination differs from the expected account.'
  }

  $name = $Settings.PSObject.Properties['WEB_APP_NAME']
  $group = $Settings.PSObject.Properties['WEB_APP_RESOURCE_GROUP_NAME']
  $hostedName = if ($name) { [string]$name.Value } else { '' }
  $hostedGroup = if ($group) { [string]$group.Value } else { '' }
  $expectViewer = -not [string]::IsNullOrWhiteSpace($WebAppName)
  $destinationMatches = if ($expectViewer) {
    $hostedName -ieq $WebAppName -and $hostedGroup -ieq $ResourceGroupName
  }
  else {
    [string]::IsNullOrWhiteSpace($hostedName) -and [string]::IsNullOrWhiteSpace($hostedGroup)
  }
  if (-not $destinationMatches) {
    throw 'Hosted Function App Web App destination differs from the expected name or resource group.'
  }
}

function Get-MaesterFunctionPackageVersion {
  param([Parameter(Mandatory)][IO.Stream]$ZipStream)

  $archive = [IO.Compression.ZipArchive]::new($ZipStream, [IO.Compression.ZipArchiveMode]::Read, $true)
  try {
    $paths = @($archive.Entries.FullName.Replace('\', '/'))
    if ('host.json' -notin $paths) { throw 'The ZIP is missing host.json.' }
    $hasLegacy = 'Modules/Maester/2.2.0/Maester.psd1' -in $paths
    $hasAdapter = 'MaesterTimerTrigger/Maester300Assessment.ps1' -in $paths
    $hasCandidate = @($paths -like 'Modules/Maester/3.0.0/*').Count -gt 0
    if ($hasLegacy -and -not ($hasAdapter -or $hasCandidate)) { return '2.2.0' }
    if ($hasCandidate -and $hasAdapter -and -not $hasLegacy) { return '3.0.0' }
    throw 'The ZIP does not identify an unambiguous Maester 2.2.0 or 3.0.0 Function package.'
  }
  finally { $archive.Dispose() }
}

Export-ModuleMember -Function New-BlobRequestHeaders, Get-BytesSha256Hex, Expand-GzipBytes, Test-GzipBytes, Invoke-RawHttpGet, Resolve-MaesterArchiveBytes, Assert-WebAppPrivateAuth, Assert-MaesterValidationReceipt, Assert-FunctionHostedReportDestinations, Get-MaesterFunctionPackageVersion
