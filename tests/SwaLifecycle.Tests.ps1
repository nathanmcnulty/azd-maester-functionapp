Describe 'Offline SWA lifecycle contract' -Skip:(-not $IsLinux) {
  It 'matches only the approved role, credential, owned rollback and cleanup observations' {
    $suite = Join-Path $PSScriptRoot 'swa/lifecycle.test.cjs'
    $output = & node $suite 2>&1
    $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
  }

  It 'fails the command with a sanitized error for invalid inputs' {
    $entrypoint = Join-Path $PSScriptRoot '../viewer/review-swa-lifecycle.cjs'
    $output = & node $entrypoint invalid 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -Match 'SWA lifecycle evidence did not match its offline contract'
  }
}
