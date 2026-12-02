function Invoke-Maester300Assessment {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$OutputDirectory)

  Set-StrictMode -Version Latest
  $ErrorActionPreference = 'Stop'
  $emptyTests = Join-Path $OutputDirectory 'no-custom-tests'
  $null = New-Item -ItemType Directory -Path $emptyTests
  $parameters = @{
    Path                 = $emptyTests
    Config               = @{}
    OutputFolder         = $OutputDirectory
    OutputFolderFileName = 'assessment'
    SkipPack             = $true
    SkipGraphConnect     = $true
    SkipVersionCheck     = $true
    DisableTelemetry     = $true
    NonInteractive       = $true
    PassThru             = $true
  }

  $output = @(Invoke-Maester @parameters 2>&1)
  if ($output.Count -ne 1 -or $output[0] -is [Management.Automation.ErrorRecord]) {
    throw 'Maester 3.0 returned unexpected output or a PowerShell error.'
  }
  $jsonPath = Join-Path $OutputDirectory 'assessment.json'
  $json = Get-Content -LiteralPath $jsonPath -Raw | ConvertFrom-Json -NoEnumerate -ErrorAction Stop
  $result = $output[0]
  # JUnit can represent native runtime errors as skips. Validate both typed sources.
  foreach ($evidence in $result, $json) {
    if ($evidence.SchemaVersion -isnot [string] -or $evidence.SchemaVersion -cne '2.1' -or
        $evidence.CatalogVersion -isnot [string] -or $evidence.CatalogVersion -cne '3.0.0' -or
        $evidence.Selection -isnot [pscustomobject] -or
        $evidence.Selection.DryRun -isnot [bool] -or $evidence.Selection.DryRun -or
        $evidence.Tests -isnot [array] -or
        ($evidence.TotalCount -isnot [int] -and $evidence.TotalCount -isnot [long]) -or
        $evidence.TotalCount -le 0 -or $evidence.TotalCount -ne $evidence.Tests.Count -or
        ($evidence.ErrorCount -isnot [int] -and $evidence.ErrorCount -isnot [long]) -or $evidence.ErrorCount -ne 0) {
      throw 'Maester 3.0 returned invalid or failed assessment evidence.'
    }
  }
  $rows = [Collections.Generic.Dictionary[string,object]]::new([StringComparer]::OrdinalIgnoreCase)
  foreach ($test in $result.Tests) {
    if ($test.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($test.Id) -or
        $test.Format -isnot [string] -or $test.Format -cnotin 'Native', 'Pester' -or
        $test.Result -isnot [string] -or $test.Result -cnotin 'Passed', 'Failed', 'Skipped', 'NotRun', 'Investigate' -or
        ($null -ne $test.ReasonCode -and $test.ReasonCode -isnot [string]) -or
        -not $rows.TryAdd($test.Id, $test)) {
      throw 'Maester 3.0 returned an invalid, duplicate, or failed typed result row.'
    }
  }
  if ($result.TotalCount -ne $json.TotalCount -or
      $result.ExecutedAt -isnot [datetime] -or $json.ExecutedAt -isnot [datetime] -or
      $result.ExecutedAt -ne $json.ExecutedAt) {
    throw 'Maester 3.0 pass-through and JSON run metadata disagree.'
  }
  foreach ($test in $json.Tests) {
    if ($test.Id -isnot [string] -or [string]::IsNullOrWhiteSpace($test.Id) -or -not $rows.ContainsKey($test.Id)) {
      throw 'Maester 3.0 JSON contains an unexpected or duplicate row.'
    }
    $expected = $rows[$test.Id]
    if ($test.Format -isnot [string] -or $test.Result -isnot [string] -or
        ($null -ne $test.ReasonCode -and $test.ReasonCode -isnot [string])) {
      throw "Maester 3.0 JSON contains an invalid result row for '$($test.Id)'."
    }
    if ($test.Id -cne $expected.Id -or $test.Format -cne $expected.Format -or $test.Result -cne $expected.Result -or
        $test.ReasonCode -cne $expected.ReasonCode) {
      throw "Maester 3.0 JSON disagrees with pass-through for '$($test.Id)'."
    }
    $null = $rows.Remove($test.Id)
  }
  if (-not ($result.Tests | Where-Object { $_.Result -cin 'Passed', 'Failed', 'Investigate' } | Select-Object -First 1)) {
    throw 'Maester 3.0 returned no executed controls.'
  }

  $report = Get-Item -LiteralPath (Join-Path $OutputDirectory 'assessment.html') -ErrorAction Stop
  if ($report.PSIsContainer -or $report.Length -le 0) { throw 'Maester 3.0 generated no nonempty HTML report.' }
  return $report.FullName
}
