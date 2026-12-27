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
      $Receipt.schemaVersion -ne 2 -or $Receipt.validationId -isnot [string] -or
      -not [guid]::TryParse($Receipt.validationId, [ref]$actual) -or $actual -ne $ValidationId -or
      $Receipt.invocationId -isnot [string] -or
      -not [guid]::TryParse($Receipt.invocationId, [ref]$invocation) -or $invocation -eq [guid]::Empty) {
    throw "Validation receipt for '$expected' has missing or mismatched invocation identity."
  }
  if (-not $Receipt.PSObject.Properties['maesterVersion'] -or $Receipt.maesterVersion -isnot [string] -or $Receipt.maesterVersion -cne '3.0.0') {
    throw "Validation receipt for '$expected' does not establish Maester 3.0.0 execution."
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

Export-ModuleMember -Function Assert-MaesterValidationReceipt
