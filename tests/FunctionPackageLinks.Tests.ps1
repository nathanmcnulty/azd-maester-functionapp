Describe 'Function package directory boundaries' {
  It 'rejects a <Mode> directory link without writing archive content' -ForEach @(
    @{ Mode = 'Source' }, @{ Mode = 'Archive' }
  ) {
    $writer = Join-Path $PSScriptRoot '../scripts/Write-FunctionPackageZip.ps1'
    $outside = Join-Path $TestDrive "$Mode-target"
    $link = Join-Path $TestDrive "$Mode-link"
    $null = New-Item -ItemType Directory -Path $outside
    Set-Content -LiteralPath (Join-Path $outside 'fixture.txt') -Value 'Synthetic content'
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path $link -Target $outside

    if ($Mode -eq 'Source') {
      { & $writer -SourcePath $link } | Should -Throw '*symbolic links or reparse points*'
    }
    else {
      $stream = [IO.File]::OpenWrite((Join-Path $TestDrive 'linked-stage.zip'))
      try {
        { & $writer -StagingPath $link -Stream $stream -Plan FC1 } | Should -Throw '*symbolic links or reparse points*'
        $stream.Length | Should -Be 0
      }
      finally { $stream.Dispose() }
    }
  }
}
