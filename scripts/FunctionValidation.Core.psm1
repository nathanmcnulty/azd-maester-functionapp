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

function Assert-MaesterValidationReceipt {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)]$Receipt,
    [Parameter(Mandatory)][guid]$ValidationId,
    [switch]$RequireMaester300,
    [bool]$ExpectWebApp = $false,
    [bool]$ExpectMail = $false
  )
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
    $expectedMailStatus = if ($ExpectMail) { 'Sent' } else { 'Disabled' }
    if ($publication.mail -cne $expectedMailStatus) {
      throw "Validation receipt for '$expected' mail status '$($publication.mail)' did not match expected '$expectedMailStatus'."
    }
  }

  return $true
}

Export-ModuleMember -Function New-BlobRequestHeaders, Get-BytesSha256Hex, Expand-GzipBytes, Assert-MaesterValidationReceipt
