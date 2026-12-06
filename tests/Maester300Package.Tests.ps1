Describe 'Maester 3.0.0 promoted package, worker binding, evidence decoder, mail, headers, and consent gate' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:lockPath = Join-Path $script:repoRoot 'runtime-packages.lock.json'
    $script:deployPath = Join-Path $script:repoRoot 'scripts/Deploy-FunctionCode.ps1'
    $script:runnerPath = Join-Path $script:repoRoot 'src/MaesterTimerTrigger/Invoke-MaesterRun.ps1'
    $adapterPath = Join-Path $script:repoRoot 'src/MaesterTimerTrigger/Maester300Assessment.ps1'
    . $adapterPath
    Import-Module (Join-Path $script:repoRoot 'scripts/FunctionConsentGate.psm1') -Force

    function script:New-ValidEvidence {
      param([object[]]$ExtraTests = @())
      $runId = [guid]::NewGuid().ToString('D')
      $coreTests = @(
        [pscustomobject]@{
          Id              = 'MT.1068'
          Name            = 'MT.1068: Restrict tenant creation'
          Block           = 'Entra ID'
          Format          = 'Native'
          Source          = 'Maester'
          ScriptBlockFile = 'tests/maester/entra/Test.MT.1068.ps1'
          Result          = 'Passed'
          ReasonCode      = $null
          ReasonDetail    = $null
        }
        [pscustomobject]@{
          Id              = 'MT.1069'
          Name            = 'MT.1069: Restrict security group creation'
          Block           = 'Entra ID'
          Format          = 'Native'
          Source          = 'Maester'
          ScriptBlockFile = 'tests/maester/entra/Test.MT.1069.ps1'
          Result          = 'Failed'
          ReasonCode      = $null
          ReasonDetail    = $null
        }
      )
      $allTests = @($coreTests + $ExtraTests)
      $passed = @($allTests | Where-Object Result -CEQ 'Passed').Count
      $failed = @($allTests | Where-Object Result -CEQ 'Failed').Count
      $investigate = @($allTests | Where-Object Result -CEQ 'Investigate').Count
      $skipped = @($allTests | Where-Object Result -CEQ 'Skipped').Count
      $notRun = @($allTests | Where-Object Result -CEQ 'NotRun').Count
      $err = @($allTests | Where-Object Result -CEQ 'Error').Count
      return [pscustomobject]@{
        SchemaVersion    = '2.1'
        CatalogVersion   = '3.0.0'
        EndOfJson        = 'EndOfJson'
        Result           = if ($failed -gt 0) { 'Failed' } else { 'Passed' }
        TenantId         = '22222222-3333-4444-8555-666666666666'
        ExecutedAt       = [datetime]::UtcNow
        Selection        = [pscustomobject]@{ DryRun = $false }
        RunMetadata      = [pscustomobject]@{ RunId = $runId }
        PassedCount      = $passed
        FailedCount      = $failed
        InvestigateCount = $investigate
        SkippedCount     = $skipped
        NotRunCount      = $notRun
        ErrorCount       = $err
        TotalCount       = $allTests.Count
        Tests            = $allTests
      }
    }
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

  It 'matches Azure Functions PowerShell worker parameter binding rules on every function entry point' {
    # Models Azure/azure-functions-powershell-worker FunctionInfo.cs (lines 66-120):
    # Every declared param in run.ps1 must match an input binding in function.json or TriggerMetadata.
    $functionDirs = @(Get-ChildItem -LiteralPath (Join-Path $script:repoRoot 'src') -Directory | Where-Object {
      Test-Path -LiteralPath (Join-Path $_.FullName 'function.json') -PathType Leaf
    })
    $functionDirs.Count | Should -Be 2

    foreach ($dir in $functionDirs) {
      $functionJson = Get-Content -LiteralPath (Join-Path $dir.FullName 'function.json') -Raw | ConvertFrom-Json
      $inBindings = @($functionJson.bindings | Where-Object { $_.direction -eq 'in' } | ForEach-Object { [string]$_.name })
      $runScript = Join-Path $dir.FullName 'run.ps1'
      $tokens = $null
      $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($runScript, [ref]$tokens, [ref]$errors)
      $errors.Count | Should -Be 0
      $declaredParams = if ($ast.ParamBlock) {
        @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
      } else {
        @()
      }
      $allowed = @($inBindings + @('TriggerMetadata'))
      $leftover = @($declaredParams | Where-Object { $_ -notin $allowed })
      $leftover.Count | Should -Be 0 -Because "Function '$($dir.Name)' run.ps1 declares unbound parameter(s): $($leftover -join ', ')"
      foreach ($binding in $inBindings) {
        $declaredParams | Should -Contain $binding -Because "Function '$($dir.Name)' run.ps1 must declare input binding '$binding'"
      }
    }
  }

  It 'accepts valid schema 2.1 evidence with shipped core controls MT.1068 and MT.1069' {
    $evidence = New-ValidEvidence
    $decoded = ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' -RunId $evidence.RunMetadata.RunId
    $decoded.CoreCases['MT.1068'] | Should -BeExactly 'Passed'
    $decoded.CoreCases['MT.1069'] | Should -BeExactly 'Failed'
  }

  It 'rejects evidence that only executes a custom fixture without shipped core controls' {
    $evidence = New-ValidEvidence
    $evidence.Tests = [object[]]@(
      [pscustomobject]@{
        Id = 'FIXTURE.1001'; Name = 'Custom fixture'; Block = 'Custom'; Format = 'Native'
        Source = 'Custom'; ScriptBlockFile = 'Custom/Test.FIXTURE.1001.ps1'
        Result = 'Failed'; ReasonCode = $null; ReasonDetail = $null
      }
    )
    $evidence.PassedCount = 0; $evidence.FailedCount = 1; $evidence.TotalCount = 1

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' -RunId $evidence.RunMetadata.RunId } |
      Should -Throw '*missing required shipped core control*'
  }

  It 'requires executed shipped controls for each enabled workload and rejects skipped-only workloads' {
    $catalog = @(
      [pscustomobject]@{ Id = 'CIS.M365.1.3.3'; Source = 'CIS'; File = 'tests/cis/Test.CIS.M365.1.3.3.ps1'; Service = @('ExchangeOnline') }
      [pscustomobject]@{ Id = 'CIS.M365.8.1.1'; Source = 'CIS'; File = 'tests/cis/Test.CIS.M365.8.1.1.ps1'; Service = @('Teams') }
      [pscustomobject]@{ Id = 'CIS.M365.9.1.1'; Source = 'CIS'; File = 'tests/cis/Test.CIS.M365.9.1.1.ps1'; Service = @('Azure') }
    )
    $exoRow = [pscustomobject]@{
      Id = 'CIS.M365.1.3.3'; Name = 'EXO test'; Block = 'Microsoft 365'; Format = 'Native'
      Source = 'CIS'; ScriptBlockFile = 'tests/cis/Test.CIS.M365.1.3.3.ps1'
      Result = 'Passed'; ReasonCode = $null; ReasonDetail = $null
    }
    $skippedTeamsRow = [pscustomobject]@{
      Id = 'CIS.M365.8.1.1'; Name = 'Teams test'; Block = 'Teams'; Format = 'Native'
      Source = 'CIS'; ScriptBlockFile = 'tests/cis/Test.CIS.M365.8.1.1.ps1'
      Result = 'Skipped'; ReasonCode = 'ServiceNotConnected'; ReasonDetail = 'Teams not connected'
    }
    $evidence = New-ValidEvidence -ExtraTests @($exoRow, $skippedTeamsRow)

    $decoded = ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' `
      -RunId $evidence.RunMetadata.RunId -EnabledWorkloads @('ExchangeOnline') -Catalog $catalog
    $decoded.Workloads['ExchangeOnline'].ExecutedCount | Should -Be 1

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' `
        -RunId $evidence.RunMetadata.RunId -EnabledWorkloads @('ExchangeOnline', 'Teams') -Catalog $catalog } |
      Should -Throw "*no executed shipped controls for enabled workload 'Teams'*"
  }

  It 'rejects forged summary counters that disagree with decoded rows' {
    $evidence = New-ValidEvidence
    $evidence.PassedCount = 2
    $evidence.FailedCount = 0

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' -RunId $evidence.RunMetadata.RunId } |
      Should -Throw '*PassedCount must be an integer matching the decoded rows (expected 1)*'
  }

  It 'rejects execution errors in schema 2.1 evidence' {
    $errorRow = [pscustomobject]@{
      Id = 'MT.9999'; Name = 'Error test'; Block = 'Entra ID'; Format = 'Native'
      Source = 'Maester'; ScriptBlockFile = 'tests/maester/entra/Test.MT.9999.ps1'
      Result = 'Error'; ReasonCode = 'RuntimeError'; ReasonDetail = 'boom'
    }
    $evidence = New-ValidEvidence -ExtraTests @($errorRow)

    { ConvertFrom-Maester300Evidence -Evidence $evidence -Source 'pass-through' -RunId $evidence.RunMetadata.RunId } |
      Should -Throw '*returned execution errors*'
  }

  It 'sends fresh RFC1123 GMT x-ms-date and x-ms-version headers on Blob PUT requests' {
    $tokens = $null; $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:runnerPath, [ref]$tokens, [ref]$errors)
    $fn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Set-BlobContent' }, $true)
    $harness = $fn.Extent.Text + @'

$script:captured = $null
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $Body, $InFile, $ContentType, $ErrorAction)
  $script:captured = [pscustomobject]@{ Method = $Method; Uri = $Uri; Headers = $Headers; ContentType = $ContentType; ByteLength = $Body.Length }
}
Set-BlobContent -AccountName 'sttest' -Container 'latest' -BlobName 'latest.html' `
  -SourceBytes ([Text.Encoding]::UTF8.GetBytes('<html>ok</html>')) -StorageToken 'tok' -ContentType 'text/html'
$script:captured | ConvertTo-Json -Depth 5 -Compress
'@
    $harnessFile = Join-Path $TestDrive 'blob-headers.ps1'
    Set-Content -LiteralPath $harnessFile -Value $harness
    $raw = & pwsh -NoProfile -File $harnessFile
    $LASTEXITCODE | Should -Be 0
    $captured = $raw | ConvertFrom-Json
    $captured.Headers.'x-ms-version' | Should -BeExactly '2021-12-02'
    $captured.Headers.'x-ms-date' | Should -Match '^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} GMT$'
    $captured.Headers.'x-ms-blob-type' | Should -BeExactly 'BlockBlob'
    $captured.ByteLength | Should -Be 15
  }

  It 'enforces explicit consent gate before Graph grant changes while allowing already-approved identities' {
    $graphSp = [pscustomobject]@{
      id       = '33333333-3333-4333-8333-333333333333'
      appId    = '00000003-0000-0000-c000-000000000000'
      appRoles = @(Get-MaesterExpectedGraphRoleNames -PermissionProfile 'Minimal' -IncludeMailSend $true | ForEach-Object {
        [pscustomobject]@{ id = "role-$_"; value = $_; isEnabled = $true; allowedMemberTypes = @('Application') }
      })
    }
    $principal = '22222222-2222-4222-8222-222222222222'
    $existingAll = @(Get-MaesterExpectedGraphRoleNames -PermissionProfile 'Minimal' -IncludeMailSend $false | ForEach-Object {
      [pscustomobject]@{ id = "assign-$_"; principalId = $principal; resourceId = $graphSp.id; appRoleId = "role-$_" }
    })

    $zeroDeltaPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId $principal -GraphServicePrincipal $graphSp `
      -CurrentAssignments $existingAll -PermissionProfile 'Minimal' -IncludeMailSend $false
    $zeroDeltaPlan.RequiresGrantChanges | Should -BeFalse
    $zeroDeltaPlan.CurrentAssignmentIds.Count | Should -Be 8
    (Assert-MaesterConsentGate -GrantPlan $zeroDeltaPlan -ApproveGraphGrantChanges $false -SkipGraphGrantChanges $true).Action |
      Should -BeExactly 'NoGrantChangesRequired'

    $mailDeltaPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId $principal -GraphServicePrincipal $graphSp `
      -CurrentAssignments $existingAll -PermissionProfile 'Minimal' -IncludeMailSend $true
    $mailDeltaPlan.RequiresGrantChanges | Should -BeTrue
    $mailDeltaPlan.MissingRoles | Should -Contain 'Mail.Send'

    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $false } |
      Should -Throw '*consent.explicitApprovalRequired*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $false } |
      Should -Throw '*consent.mailSendScopeApprovalRequired*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -SkipGraphGrantChanges $true } |
      Should -Throw '*consent.grantChangesRequiredWhileSkipped*'
    (Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $true).Action |
      Should -BeExactly 'ApplyApprovedGrantChanges'
  }

  It 'verifies retained rollback package SHA-256 before config-zip deployment' {
    $retainedZip = Join-Path $TestDrive 'retained-220.zip'
    Set-Content -LiteralPath $retainedZip -Value 'retained-2.2.0-bytes' -NoNewline
    $realHash = (Get-FileHash -LiteralPath $retainedZip -Algorithm SHA256).Hash.ToLowerInvariant()
    $wrongHash = '0' * 64

    $harness = @'
param([string]$Zip, [string]$ExpectedHash, [string]$DeployScript)
function az { $global:LASTEXITCODE = 0 }
try {
  & $DeployScript -SubscriptionId '11111111-1111-4111-8111-111111111111' `
    -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' `
    -PackagePath $Zip -ExpectedPackageSha256 $ExpectedHash -PassThru | ConvertTo-Json -Compress
}
catch {
  Write-Output "ERR: $($_.Exception.Message)"
  exit 1
}
'@
    $harnessPath = Join-Path $TestDrive 'deploy-retained.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness

    $ok = & pwsh -NoProfile -File $harnessPath -Zip $retainedZip -ExpectedHash $realHash -DeployScript $script:deployPath 2>&1
    $LASTEXITCODE | Should -Be 0
    $json = @($ok | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $json.PackageSha256 | Should -BeExactly $realHash
    $json.Retained | Should -BeTrue

    $bad = & pwsh -NoProfile -File $harnessPath -Zip $retainedZip -ExpectedHash $wrongHash -DeployScript $script:deployPath 2>&1
    $LASTEXITCODE | Should -Be 1
    (@($bad | ForEach-Object { if ($_ -is [Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" } }) -join "`n") |
      Should -Match 'did not match expected'
  }
}
