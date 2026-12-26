Describe 'Offline SWA lifecycle contract' -Skip:(-not $IsLinux) {
  It 'requires Linux viewer tests to run under the selected Node.js LTS major' {
    (Get-Content -LiteralPath (Join-Path $PSScriptRoot '../.nvmrc') -Raw).Trim() | Should -BeExactly '26'
    (& node -p 'process.versions.node.split(".")[0] + " " + process.release.lts') | Should -BeExactly '26 Lithium'
  }

  It 'rejects <Runtime> before <Command> processes its inputs' -ForEach @(
    @{ Runtime = 'another major'; Command = 'prepare-swa-report.cjs'; Override = "Object.defineProperty(process.versions, 'node', { value: '24.0.0' });" }
    @{ Runtime = 'a non-LTS build'; Command = 'review-swa-lifecycle.cjs'; Override = "Object.defineProperty(process.release, 'lts', { value: undefined });" }
  ) {
    $preload = Join-Path $TestDrive 'runtime.cjs'
    Set-Content -LiteralPath $preload -Value $Override
    $output = & node --require $preload (Join-Path $PSScriptRoot "../viewer/$Command") invalid 2>&1
    $LASTEXITCODE | Should -Be 1
    ($output -join "`n") | Should -BeExactly 'The local SWA viewer tools require Node.js 26 LTS.'
  }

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
