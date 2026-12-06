Describe 'Maester 3.0.0 promoted package and evidence decoder' {
  BeforeAll {
    $repoRoot = Split-Path $PSScriptRoot -Parent
    $script:lockPath = Join-Path $repoRoot 'runtime-packages.lock.json'
    $script:deployPath = Join-Path $repoRoot 'scripts/Deploy-FunctionCode.ps1'
    $adapterPath = Join-Path $repoRoot 'src/MaesterTimerTrigger/Maester300Assessment.ps1'
    . $adapterPath
  }

  It 'pins Maester 3.0.0 with the verified PowerShell Gallery SHA-256 in runtime-packages.lock.json' {
    $lock = Get-Content -LiteralPath $script:lockPath -Raw | ConvertFrom-Json
    $maester = @($lock.packages | Where-Object { $_.name -ceq 'Maester' })
    $maester.Count | Should -Be 1
    $maester[0].version | Should -BeExactly '3.0.0'
    $maester[0].sha256.ToLowerInvariant() | Should -BeExactly '56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10'
  }

  It 'routes Deploy-FunctionCode.ps1 through the default New-FunctionPackage.ps1 3.0.0 path' {
    $deploySource = Get-Content -LiteralPath $script:deployPath -Raw
    $deploySource | Should -Match "New-FunctionPackage\.ps1"
    $deploySource | Should -Not -Match 'Maester220Baseline|Maester300Candidate'
  }

  It 'accepts valid schema 2.1 evidence with reconciled counters' {
    $evidence = [pscustomobject]@{
      SchemaVersion    = '2.1'
      CatalogVersion   = '3.0.0'
      ExecutedAt       = [datetime]::UtcNow
      Selection        = [pscustomobject]@{ DryRun = $false }
      PassedCount      = 0
      FailedCount      = 1
      InvestigateCount = 0
      SkippedCount     = 0
      NotRunCount      = 0
      ErrorCount       = 0
      TotalCount       = 1
      Tests            = @(
        [pscustomobject]@{
          Id         = 'FIXTURE.1001'
          Format     = 'Native'
          Result     = 'Failed'
          ReasonCode = $null
        }
      )
    }

    $decoded = ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through'
    $decoded.Rows.Count | Should -Be 1
    $decoded.Rows['FIXTURE.1001'].Result | Should -BeExactly 'Failed'
  }

  It 'rejects forged summary counters that disagree with decoded rows' {
    $evidence = [pscustomobject]@{
      SchemaVersion    = '2.1'
      CatalogVersion   = '3.0.0'
      ExecutedAt       = [datetime]::UtcNow
      Selection        = [pscustomobject]@{ DryRun = $false }
      PassedCount      = 1
      FailedCount      = 0
      InvestigateCount = 0
      SkippedCount     = 0
      NotRunCount      = 0
      ErrorCount       = 0
      TotalCount       = 1
      Tests            = @(
        [pscustomobject]@{
          Id         = 'FIXTURE.1001'
          Format     = 'Native'
          Result     = 'Failed'
          ReasonCode = $null
        }
      )
    }

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' } |
      Should -Throw '*PassedCount must be an integer matching the decoded rows (expected 0)*'
  }

  It 'rejects execution errors in schema 2.1 evidence' {
    $evidence = [pscustomobject]@{
      SchemaVersion    = '2.1'
      CatalogVersion   = '3.0.0'
      ExecutedAt       = [datetime]::UtcNow
      Selection        = [pscustomobject]@{ DryRun = $false }
      PassedCount      = 1
      FailedCount      = 0
      InvestigateCount = 0
      SkippedCount     = 0
      NotRunCount      = 0
      ErrorCount       = 1
      TotalCount       = 2
      Tests            = @(
        [pscustomobject]@{ Id = 'FIXTURE.1001'; Format = 'Native'; Result = 'Passed'; ReasonCode = $null }
        [pscustomobject]@{ Id = 'FIXTURE.1002'; Format = 'Native'; Result = 'Error'; ReasonCode = 'RuntimeError' }
      )
    }

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' } |
      Should -Throw '*returned execution errors*'
  }
}
