Describe 'Maester 3.0.0 promoted package, worker binding, evidence decoder, mail, headers, and consent gate' {
  BeforeAll {
    $script:repoRoot = Split-Path $PSScriptRoot -Parent
    $script:lockPath = Join-Path $script:repoRoot 'runtime-packages.lock.json'
    $script:deployPath = Join-Path $script:repoRoot 'scripts/Deploy-FunctionCode.ps1'
    $script:runnerPath = Join-Path $script:repoRoot 'src/MaesterTimerTrigger/Invoke-MaesterRun.ps1'
    $adapterPath = Join-Path $script:repoRoot 'src/MaesterTimerTrigger/Maester300Assessment.ps1'
    . $adapterPath
    Import-Module (Join-Path $script:repoRoot 'scripts/FunctionConsentGate.psm1') -Force

    $script:savedPath = $env:PATH
    $fixtureBin = Join-Path $TestDrive 'promotion-cli'
    $null = New-Item -ItemType Directory -Path $fixtureBin
    $fixtureAz = Join-Path $fixtureBin 'az-fixture.ps1'
    @'
param([Parameter(ValueFromRemainingArguments)][string[]]$Arguments)
if ($Arguments[0] -eq 'rest') {
  Write-Output '{"id":"/subscriptions/11111111-1111-4111-8111-111111111111","subscriptionId":"11111111-1111-4111-8111-111111111111","tenantId":"22222222-2222-4222-8222-222222222222","displayName":"Fixture","state":"Enabled"}'
  exit 0
}
if (($Arguments[0..3] -join ' ') -ne 'functionapp deployment source config-zip') { exit 3 }
if ($env:PROMOTION_FIXTURE_FAILURE) {
  Add-Content -LiteralPath $env:PROMOTION_FIXTURE_FAILURE -Value 'synthetic config-zip failure'
  Write-Error 'synthetic config-zip failure'
  exit 1
}
if ($env:SETUP_TEST_DEPLOY_MARKER) {
  $zipPath = $Arguments[[Array]::IndexOf($Arguments, '--src') + 1]
  $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
  try {
    $flags = $zip.Entries.FullName -like 'exo=*'
    Set-Content -LiteralPath $env:SETUP_TEST_DEPLOY_MARKER -Value "deployed:$flags"
  }
  finally { $zip.Dispose() }
}
exit 0
'@ | Set-Content -LiteralPath $fixtureAz
    if ($IsWindows) {
      $launcher = @"
@echo off
"$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File "$fixtureAz" %*
exit /b %ERRORLEVEL%
"@
      Set-Content -LiteralPath (Join-Path $fixtureBin 'az.cmd') -Value $launcher -Encoding ascii
    }
    else {
      $escapedShell = "'" + (Join-Path $PSHOME 'pwsh').Replace("'", "'\''") + "'"
      $escapedFixture = "'" + $fixtureAz.Replace("'", "'\''") + "'"
      $launcher = Join-Path $fixtureBin 'az'
      @('#!/bin/sh', ('exec ' + $escapedShell + ' -NoProfile -NonInteractive -File ' + $escapedFixture + ' "$@"')) |
        Set-Content -LiteralPath $launcher
      & chmod +x $launcher
    }
    $env:PATH = $fixtureBin + [IO.Path]::PathSeparator + $script:savedPath

    $script:buildCandidateZip = @'
param([string]$ZipPath, [string]$Plan, [switch]$IncludeExchange, [switch]$IncludeTeams)
$zip = [IO.Compression.ZipFile]::Open($ZipPath, [IO.Compression.ZipArchiveMode]::Create)
try {
  foreach ($file in 'host.json', 'MaesterTimerTrigger/Maester300Assessment.ps1', 'Modules/Maester/3.0.0/Maester.psd1', "exo=$([bool]$IncludeExchange);teams=$([bool]$IncludeTeams)") {
    $writer = [IO.StreamWriter]::new($zip.CreateEntry($file).Open())
    $writer.Write('@{}')
    $writer.Dispose()
  }
}
finally { $zip.Dispose() }
Write-Host "Deployment package created: $ZipPath"
'@

    function script:New-BaselineZip {
      param([string]$Path)
      $zip = [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Create)
      try {
        foreach ($file in 'host.json', 'Modules/Maester/2.2.0/Maester.psd1') {
          $writer = [IO.StreamWriter]::new($zip.CreateEntry($file).Open())
          $writer.Write('@{}')
          $writer.Dispose()
        }
      }
      finally { $zip.Dispose() }
    }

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

  AfterAll { $env:PATH = $script:savedPath }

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

  It 'enforces #43 consent prerequisite, existing broad Mail.Send review, sender separation, and complete grant delta verification' {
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
    $zeroDeltaPlan.HasExistingMailSend | Should -BeFalse
    $zeroDeltaPlan.CurrentAssignmentIds.Count | Should -Be 8
    (Assert-MaesterConsentGate -GrantPlan $zeroDeltaPlan -ApproveGraphGrantChanges $false -SkipGraphGrantChanges $true).Action |
      Should -BeExactly 'NoGrantChangesRequired'

    # Existing broad Mail.Send grant MUST fail closed without verified mailbox scope (even if ApproveMailSendGrant=$true).
    $existingWithMail = @($existingAll + @([pscustomobject]@{ id = 'assign-Mail.Send'; principalId = $principal; resourceId = $graphSp.id; appRoleId = 'role-Mail.Send' }))
    $existingMailPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId $principal -GraphServicePrincipal $graphSp `
      -CurrentAssignments $existingWithMail -PermissionProfile 'Minimal' -IncludeMailSend $false
    $existingMailPlan.RequiresGrantChanges | Should -BeFalse
    $existingMailPlan.HasExistingMailSend | Should -BeTrue
    { Assert-MaesterConsentGate -GrantPlan $existingMailPlan -ApproveMailSendGrant $true -SkipGraphGrantChanges $true -HasVerifiedMailboxScope $false } |
      Should -Throw '*consent.mailSendBlockedUntilScopeVerified*'
    { Assert-MaesterConsentGate -GrantPlan $existingMailPlan -ApproveMailSendGrant $false -SkipGraphGrantChanges $true -HasVerifiedMailboxScope $true } |
      Should -Throw '*consent.mailSendScopeApprovalRequired*'
    (Assert-MaesterConsentGate -GrantPlan $existingMailPlan -ApproveMailSendGrant $true -SkipGraphGrantChanges $true -HasVerifiedMailboxScope $true).Action |
      Should -BeExactly 'NoGrantChangesRequired'

    # Missing grants MUST NOT bypass #43 via -ApproveGraphGrantChanges when HasTenantSetupClient is $false.
    $mailDeltaPlan = Resolve-MaesterGraphGrantPlan -PrincipalObjectId $principal -GraphServicePrincipal $graphSp `
      -CurrentAssignments $existingAll -PermissionProfile 'Minimal' -IncludeMailSend $true
    $mailDeltaPlan.RequiresGrantChanges | Should -BeTrue
    $mailDeltaPlan.MissingRoles | Should -Contain 'Mail.Send'

    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $true -HasVerifiedMailboxScope $false } |
      Should -Throw '*consent.mailSendBlockedUntilScopeVerified*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $false -HasVerifiedMailboxScope $true } |
      Should -Throw '*consent.mailSendScopeApprovalRequired*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $true -HasVerifiedMailboxScope $true -MailSender 'secops@contoso.example' -MailRecipient 'secops@contoso.example' } |
      Should -Throw '*consent.mailSenderSeparationRequired*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $true -HasVerifiedMailboxScope $true -MailSender 'sender@contoso.example' -MailRecipient 'secops@contoso.example' -HasTenantSetupClient $false } |
      Should -Throw '*consent.setupClientPrerequisiteRequired*'
    { Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -SkipGraphGrantChanges $true -ApproveMailSendGrant $true -HasVerifiedMailboxScope $true -MailSender 'sender@contoso.example' -MailRecipient 'secops@contoso.example' } |
      Should -Throw '*consent.grantChangesRequiredWhileSkipped*'
    (Assert-MaesterConsentGate -GrantPlan $mailDeltaPlan -ApproveGraphGrantChanges $true -ApproveMailSendGrant $true -HasVerifiedMailboxScope $true -HasTenantSetupClient $true -MailSender 'sender@contoso.example' -MailRecipient 'secops@contoso.example').Action |
      Should -BeExactly 'ApplyApprovedGrantChanges'

    # Complete post-grant delta verification (including assignment ID replacement and out-of-band non-Graph grants).
    (Assert-MaesterGraphGrantDelta -GrantPlan $zeroDeltaPlan -PreGrantAssignments $existingAll -PostGrantAssignments $existingAll -ApprovedAddedRoles @()).Verified | Should -BeTrue
    { Assert-MaesterGraphGrantDelta -GrantPlan $zeroDeltaPlan -PreGrantAssignments $existingAll -PostGrantAssignments $existingWithMail -ApprovedAddedRoles @() } |
      Should -Throw '*consent.unexpectedGrantDelta*'
    { Assert-MaesterGraphGrantDelta -GrantPlan $zeroDeltaPlan -PreGrantAssignments $existingAll -PostGrantAssignments @($existingAll[0..6]) -ApprovedAddedRoles @() } |
      Should -Throw '*consent.unexpectedGrantRemoval*'
    $replacedId = @($existingAll[0..6] + @([pscustomobject]@{ id = 'replaced-assign-id'; principalId = $principal; resourceId = $graphSp.id; appRoleId = $existingAll[7].appRoleId }))
    { Assert-MaesterGraphGrantDelta -GrantPlan $zeroDeltaPlan -PreGrantAssignments $existingAll -PostGrantAssignments $replacedId -ApprovedAddedRoles @() } |
      Should -Throw '*consent.unexpectedGrantRemoval*'
    $addedExo = @($existingAll + @([pscustomobject]@{ id = 'assign-exo'; principalId = $principal; resourceId = '00000002-0000-0ff1-ce00-000000000000'; appRoleId = 'dc50a0fb-09a3-484d-be87-e023b12c6440' }))
    { Assert-MaesterGraphGrantDelta -GrantPlan $zeroDeltaPlan -PreGrantAssignments $existingAll -PostGrantAssignments $addedExo -ApprovedAddedRoles @() } |
      Should -Throw '*consent.unexpectedGrantDelta*'
  }

  It 'blocks mail-enabled 3.0.0 promotion, existing live host mail, unverifiable host state, and PACKAGE_ONLY through Run-AzdPreProvision.ps1 before Bicep provisioning' {
    $preProv = Join-Path $script:repoRoot 'scripts/Run-AzdPreProvision.ps1'
    try {
      $env:MAIL_RECIPIENT = 'secops@contoso.example'
      $env:MAIL_SENDER = ''
      $env:PACKAGE_ONLY = ''
      $env:SKIP_GRAPH_GRANT_CHANGES = ''
      { & $preProv } | Should -Throw '*mail.v3.unsupportedBeforeScopeVerification*'

      $env:MAIL_RECIPIENT = ''
      $env:MAIL_SENDER = 'sender@contoso.example'
      { & $preProv } | Should -Throw '*mail.v3.unsupportedBeforeScopeVerification*'

      $env:MAIL_SENDER = ''
      $env:PACKAGE_ONLY = 'true'
      { & $preProv } | Should -Throw '*consent.packageOnlyMustBypassProvisioning*'
    }
    finally {
      foreach ($v in 'MAIL_RECIPIENT', 'MAIL_SENDER', 'PACKAGE_ONLY', 'SKIP_GRAPH_GRANT_CHANGES') {
        [Environment]::SetEnvironmentVariable($v, $null, 'Process')
      }
    }

    # Existing live 2.2.0 host with MAIL_RECIPIENT while operator shell is empty -> blocked without exposing value;
    # unreadable host state (ARM 500) -> fails closed safely without exposing values.
    $preDriver = @'
param([string]$PreProvScript, [string]$Mode)
$env:MAIL_RECIPIENT = ''
$env:MAIL_SENDER = ''
$env:PACKAGE_ONLY = ''
$env:SKIP_GRAPH_GRANT_CHANGES = ''
$env:AZURE_SUBSCRIPTION_ID = '11111111-1111-4111-8111-111111111111'
$env:AZURE_ENV_NAME = 'test'
$env:AZURE_RESOURCE_GROUP = $null
$env:FUNCTION_APP_NAME = 'func-stale'
$groupPath = '/subscriptions/11111111-1111-4111-8111-111111111111/resourceGroups/Rg-Live'
$targetName = 'func-maester-abcdefghijkl'
function Import-Module { param($Name, [switch]$Force) }
function Invoke-MaesterPreProvision {
  param($SolutionName, $SubscriptionId, $TenantId, $Location)
  $script:wizardFinished = $true
}
function Get-AzdEnvironmentValues {
  param($EnvironmentName)
  if (-not $script:wizardFinished -or $EnvironmentName -cne 'test') { throw 'Incorrect azd environment context' }
  return @{ AZURE_ENV_NAME = 'test'; AZURE_SUBSCRIPTION_ID = $env:AZURE_SUBSCRIPTION_ID; AZURE_RESOURCE_GROUP = 'rg-live' }
}
function az {
  $global:LASTEXITCODE = 0
  if ($args[0] -eq 'account') { return 'arm-token' }
  if ($args[0] -eq 'bicep' -and $args[1] -eq 'build-params' -and $args[3] -like '*preflight-target.bicepparam' -and
      $env:MAESTER_PREFLIGHT_RESOURCE_GROUP_ID -ceq $groupPath -and $env:MAESTER_PREFLIGHT_ENVIRONMENT_NAME -ceq 'test') {
    return (@{ parametersJson = (@{ parameters = @{ functionAppName = @{ value = $targetName } } } | ConvertTo-Json -Depth 6) } | ConvertTo-Json)
  }
  throw 'Unexpected az call'
}
function Throw-NotFound {
  $exception = [Exception]::new('synthetic 404')
  $exception | Add-Member -MemberType NoteProperty -Name Response -Value ([pscustomobject]@{ StatusCode = 404 })
  throw $exception
}
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $Body, $ContentType, $ErrorAction)
  if ($Method -eq 'GET' -and $Uri -ieq "https://management.azure.com${groupPath}?api-version=2021-04-01") {
    return [pscustomobject]@{ id = $groupPath }
  }
  if ($Method -eq 'GET' -and $Uri -like '*/sites/func-stale?*') { Throw-NotFound }
  if ($Method -eq 'GET' -and $Uri -like "*/sites/$targetName`?*") {
    if ($Mode -eq 'arm-error') { throw 'Simulated ARM 500 error' }
    if ($Mode -eq 'greenfield') { Throw-NotFound }
    return [pscustomobject]@{ name = $targetName; kind = 'functionapp,linux' }
  }
  if ($Method -eq 'POST' -and $Uri -like "*/sites/$targetName/config/appsettings/list?*") {
    if ($Mode -eq 'unreadable-settings') { return [pscustomobject]@{ properties = 'malformed' } }
    return [pscustomobject]@{ properties = [pscustomobject]@{ MAIL_RECIPIENT = 'secret-live-220@contoso.example'; MAIL_SENDER = '' } }
  }
  throw "Unexpected ARM call: $Method $Uri"
}
& $PreProvScript -SubscriptionId '11111111-1111-4111-8111-111111111111'
'@
    $preDriverPath = Join-Path $TestDrive 'preprov-host-check.ps1'
    Set-Content -LiteralPath $preDriverPath -Value $preDriver

    $hostMailOut = & pwsh -NoProfile -File $preDriverPath -PreProvScript $preProv -Mode 'host-mail' 2>&1
    $LASTEXITCODE | Should -Be 1
    $hostMailText = @($hostMailOut) -join "`n"
    $hostMailText | Should -Match 'mail\.v3\.existingHostMailBlocked'
    $hostMailText | Should -Not -Match 'secret-live-220@contoso\.example'

    $armErrOut = & pwsh -NoProfile -File $preDriverPath -PreProvScript $preProv -Mode 'arm-error' 2>&1
    $LASTEXITCODE | Should -Be 1
    (@($armErrOut) -join "`n") | Should -Match 'mail\.v3\.hostStateUnverifiable'

    $unreadable = & pwsh -NoProfile -File $preDriverPath -PreProvScript $preProv -Mode 'unreadable-settings' 2>&1
    $LASTEXITCODE | Should -Be 1
    (@($unreadable) -join "`n") | Should -Match 'Could not read hosted app settings'

    $greenfield = & pwsh -NoProfile -File $preDriverPath -PreProvScript $preProv -Mode 'greenfield' 2>&1
    $LASTEXITCODE | Should -Be 0 -Because (@($greenfield) -join "`n")
  }

  It 'returns a single strict-mode PassThru object and retains previous ZIP instead of deleting it' {
    $retainDir = Join-Path $TestDrive 'retain-test'
    New-Item -ItemType Directory -Path $retainDir | Out-Null
    $retainZip = Join-Path $retainDir 'dev-function-package.zip'
    New-BaselineZip -Path $retainZip
    $oldHash = (Get-FileHash -LiteralPath $retainZip -Algorithm SHA256).Hash.ToLowerInvariant()

    # Copy Deploy-FunctionCode.ps1 with a stub New-FunctionPackage.ps1 in the same temp dir that emits a replacement ZIP.
    $stubDir = Join-Path $TestDrive 'deploy-wrapper-test'
    New-Item -ItemType Directory -Path $stubDir | Out-Null
    Copy-Item -LiteralPath $script:deployPath -Destination (Join-Path $stubDir 'Deploy-FunctionCode.ps1')
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/FunctionValidation.Core.psm1') -Destination $stubDir
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/vendor') -Destination $stubDir -Recurse
    Set-Content -LiteralPath (Join-Path $stubDir 'New-FunctionPackage.ps1') -Value $script:buildCandidateZip

    $harness = @'
param([string]$DeployScript, [string]$RetainPath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$result = & $DeployScript -SubscriptionId '11111111-1111-4111-8111-111111111111' `
  -TenantId '22222222-2222-4222-8222-222222222222' `
  -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' `
  -RetainPackagePath $RetainPath -PassThru
if ($result -is [array]) { throw "Deploy-FunctionCode.ps1 polluted success stream with $($result.Count) items." }
[pscustomobject]@{
  PackageSha256         = $result.PackageSha256
  PackagePath           = $result.PackagePath
  PreviousPackageSha256 = $result.PreviousPackageSha256
  PreviousPackagePath   = $result.PreviousPackagePath
  BaselinePackageSha256 = $result.BaselinePackageSha256
  BaselinePackagePath   = $result.BaselinePackagePath
  Retained              = $result.Retained
} | ConvertTo-Json -Compress
'@
    $harnessPath = Join-Path $TestDrive 'wrapper-output-harness.ps1'
    Set-Content -LiteralPath $harnessPath -Value $harness

    $raw = & pwsh -NoProfile -File $harnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $retainZip 2>&1
    $LASTEXITCODE | Should -Be 0
    $json = @($raw | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $json.Retained | Should -BeTrue
    $json.PackagePath | Should -BeExactly $retainZip
    $json.PreviousPackageSha256 | Should -BeExactly $oldHash
    $json.BaselinePackageSha256 | Should -BeExactly $oldHash
    (Test-Path -LiteralPath $json.PreviousPackagePath -PathType Leaf) | Should -BeTrue
    (Test-Path -LiteralPath $json.BaselinePackagePath -PathType Leaf) | Should -BeTrue
    (Get-FileHash -LiteralPath $json.PreviousPackagePath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $oldHash
    (Get-FileHash -LiteralPath $json.BaselinePackagePath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $oldHash

    # A second promotion/retry MUST keep the original 2.2.0 BaselinePackageSha256 and never relabel 3.0.0 as baseline.
    $rawRetry = & pwsh -NoProfile -File $harnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $retainZip 2>&1
    $LASTEXITCODE | Should -Be 0
    $jsonRetry = @($rawRetry | Where-Object { $_.ToString().StartsWith('{') }) | ConvertFrom-Json
    $jsonRetry.BaselinePackageSha256 | Should -BeExactly $oldHash
    (Get-FileHash -LiteralPath $jsonRetry.BaselinePackagePath -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $oldHash

    # Failed config-zip MUST preserve the last known-good retained ZIP untouched without rotating it.
    $failDir = Join-Path $TestDrive 'retain-fail-test'
    New-Item -ItemType Directory -Path $failDir | Out-Null
    $failRetainZip = Join-Path $failDir 'dev-function-package.zip'
    New-BaselineZip -Path $failRetainZip
    $lastGoodHash = (Get-FileHash -LiteralPath $failRetainZip -Algorithm SHA256).Hash.ToLowerInvariant()
    $failHarness = @'
param([string]$DeployScript, [string]$RetainPath)
# Keep exception messages on one plain-text line regardless of the runner's console width.
$ErrorView = 'NormalView'
$PSStyle.OutputRendering = 'PlainText'
$env:PROMOTION_FIXTURE_FAILURE = Join-Path (Split-Path -Parent $RetainPath) 'submissions.log'
& $DeployScript -SubscriptionId '11111111-1111-4111-8111-111111111111' `
  -TenantId '22222222-2222-4222-8222-222222222222' `
  -ResourceGroupName 'rg-test' -FunctionAppName 'func-test' `
  -RetainPackagePath $RetainPath -PassThru
'@
    $failHarnessPath = Join-Path $TestDrive 'wrapper-fail-harness.ps1'
    Set-Content -LiteralPath $failHarnessPath -Value $failHarness
    $failOut = & pwsh -NoProfile -File $failHarnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $failRetainZip 2>&1
    $LASTEXITCODE | Should -Be 1
    (Get-FileHash -LiteralPath $failRetainZip -Algorithm SHA256).Hash.ToLowerInvariant() | Should -BeExactly $lastGoodHash
    @(Get-ChildItem -LiteralPath $failDir -Filter '*.prev-*.zip').Count | Should -Be 0
    @(Get-ChildItem -LiteralPath $failDir -Filter '*.build-*.zip').Count | Should -Be 1
    @(Get-Content -LiteralPath (Join-Path $failDir 'submissions.log')).Count | Should -Be 1
    ($failOut -join "`n") | Should -Match 'did not confirm completion'
    $failJournal = Get-Content -LiteralPath (Join-Path $failDir 'dev-function-package.baseline.json') -Raw | ConvertFrom-Json
    (Get-FileHash -LiteralPath $failJournal.baselinePackagePath).Hash | Should -Be $lastGoodHash

    Set-Content -LiteralPath $failJournal.baselinePackagePath -Value 'damaged ZIP'
    $corrupt = & pwsh -NoProfile -File $failHarnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $failRetainZip 2>&1
    $LASTEXITCODE | Should -Be 1
    (@($corrupt) -join "`n") | Should -Match 'does not identify an intact retained Maester'
    (@($corrupt) -join "`n") | Should -Not -Match 'config-zip failure'

    Remove-Item -LiteralPath $failJournal.baselinePackagePath
    $missing = & pwsh -NoProfile -File $failHarnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $failRetainZip 2>&1
    $LASTEXITCODE | Should -Be 1
    (@($missing) -join "`n") | Should -Match 'does not identify an intact retained Maester'
    (@($missing) -join "`n") | Should -Not -Match 'config-zip failure'

    $invalidZip = Join-Path $failDir 'invalid.zip'
    Set-Content -LiteralPath $invalidZip -Value 'invalid ZIP'
    $invalid = & pwsh -NoProfile -File $failHarnessPath -DeployScript (Join-Path $stubDir 'Deploy-FunctionCode.ps1') -RetainPath $invalidZip 2>&1
    $LASTEXITCODE | Should -Be 1
    $invalidMessage = "Retained Function package '$invalidZip' is missing or is not a valid Maester 2.2.0 or 3.0.0 ZIP."
    @($invalid | ForEach-Object { $_.ToString() }) | Should -Contain $invalidMessage
    (@($invalid) -join "`n") | Should -Not -Match 'config-zip failure'

  }

  It 'configures/verifies private Easy Auth before Deploy-FunctionCode.ps1 and uses exact principalId for Exchange RBAC' {
    $setupSource = Get-Content -LiteralPath (Join-Path $script:repoRoot 'scripts/Setup-PostDeploy.ps1') -Raw
    $easyAuthIndex = $setupSource.IndexOf('authsettingsV2?api-version=2023-12-01')
    $deployIndex = $setupSource.IndexOf('Deploy-FunctionCode.ps1')
    $easyAuthIndex | Should -BeGreaterThan 0
    $deployIndex | Should -BeGreaterThan $easyAuthIndex
    $setupSource | Should -Match "New-ManagementRoleAssignment -Role 'View-Only Configuration' -App \`$principalId"
    $setupSource | Should -Not -Match "New-ManagementRoleAssignment.*-App \`$miSp\.displayName"
    $setupSource | Should -Match '\$hasTenantSetupClient = \$false'
    $setupSource | Should -Match '-HasTenantSetupClient \$hasTenantSetupClient'
    $setupSource | Should -Match '-HasVerifiedMailboxScope \$false'
    $setupSource | Should -Match 'Assert-MaesterGraphGrantDelta'
  }

  It 'executes Promote-FunctionPackageOnly.ps1 with zero RBAC/Graph/EasyAuth writes, preserves cleanup ownership journals, and blocks hosted mail or missing grants' {
    $sandbox = Join-Path $TestDrive 'setup-package-only'
    New-Item -ItemType Directory -Path (Join-Path $sandbox 'scripts/vendor/Azd.MaesterHooks') -Force | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/Promote-FunctionPackageOnly.ps1') -Destination (Join-Path $sandbox 'scripts/Promote-FunctionPackageOnly.ps1')
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/Setup-PostDeploy.ps1') -Destination (Join-Path $sandbox 'scripts/Setup-PostDeploy.ps1')
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/FunctionConsentGate.psm1') -Destination (Join-Path $sandbox 'scripts/FunctionConsentGate.psm1')
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/FunctionValidation.Core.psm1') -Destination (Join-Path $sandbox 'scripts/FunctionValidation.Core.psm1')
    @'
function Get-AzCliSubscriptionContext { param($SubscriptionId, $TenantId) return @{ id = $SubscriptionId; tenantId = '22222222-2222-4222-8222-222222222222' } }
function ConvertTo-BoolOrDefault { param($Value, $Default) if ([string]::IsNullOrWhiteSpace($Value)) { return $Default }; return ($Value.Trim().ToLower() -eq 'true') }
function Invoke-GraphRestRequest {
  param($Method, $Uri, $TenantId, $Body, $ContentType)
  if ($Method -ne 'GET') { throw "FORBIDDEN_GRAPH_WRITE:$Method $Uri" }
  if ($Uri -like '*servicePrincipals?*$filter=appId*') {
    return [pscustomobject]@{
      value = @([pscustomobject]@{
        id = '33333333-3333-4333-8333-333333333333'
        appId = '00000003-0000-0000-c000-000000000000'
        appRoles = @(
          'Directory.Read.All', 'DirectoryRecommendations.Read.All', 'IdentityRiskEvent.Read.All',
          'Policy.Read.All', 'Policy.Read.ConditionalAccess', 'RoleManagement.Read.All',
          'Reports.Read.All', 'UserAuthenticationMethod.Read.All', 'Mail.Send'
        ) | ForEach-Object { [pscustomobject]@{ id = "role-$_"; value = $_; isEnabled = $true; allowedMemberTypes = @('Application') } }
      })
    }
  }
  if ($Uri -like '*/appRoleAssignments') {
    $roles = if ($env:SETUP_TEST_MISSING_GRANT -eq '1') { @('Directory.Read.All') } else {
      @('Directory.Read.All', 'DirectoryRecommendations.Read.All', 'IdentityRiskEvent.Read.All',
        'Policy.Read.All', 'Policy.Read.ConditionalAccess', 'RoleManagement.Read.All',
        'Reports.Read.All', 'UserAuthenticationMethod.Read.All')
    }
    return [pscustomobject]@{
      value = @($roles | ForEach-Object {
        [pscustomobject]@{ id = "assign-$_"; principalId = '44444444-4444-4444-8444-444444444444'; resourceId = '33333333-3333-4333-8333-333333333333'; appRoleId = "role-$_" }
      })
    }
  }
  throw "UNEXPECTED_GRAPH_GET:$Uri"
}
function Connect-MgGraphSilent { throw 'FORBIDDEN_ADVANCED_GRAPH_CONNECT' }
function Grant-ServicePrincipalAppRoleAssignment { throw 'FORBIDDEN_EXO_GRANT' }
function Test-DirectoryRoleAssignment { throw 'FORBIDDEN_TEAMS_GRANT' }
function Test-AzureReaderRoleAssignment { throw 'FORBIDDEN_AZURE_GRANT' }
Export-ModuleMember -Function *
'@ | Set-Content -LiteralPath (Join-Path $sandbox 'scripts/vendor/Azd.MaesterHooks/Maester-SetupHelpers.psm1')
    Copy-Item -LiteralPath (Join-Path $script:repoRoot 'scripts/Resolve-DeploymentTargets.ps1'), $script:deployPath -Destination (Join-Path $sandbox 'scripts')
    Set-Content -LiteralPath (Join-Path $sandbox 'scripts/New-FunctionPackage.ps1') -Value $script:buildCandidateZip

    $driver = @'
param([string]$EntryScript, [string]$DisableWorkload, [string]$RetainPackagePath)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$env:AZURE_ENV_NAME = 'dev'
$env:INCLUDE_EXCHANGE = if ($env:SETUP_TEST_STALE_LOCAL_FLAGS -eq '1') { 'true' } else { 'false' }
$env:INCLUDE_TEAMS = $env:INCLUDE_EXCHANGE
$env:INCLUDE_AZURE = 'false'
$subscriptionId = '11111111-1111-4111-8111-111111111111'
$resourceGroup = 'rg-test'
$principalId = '44444444-4444-4444-8444-444444444444'
$scope = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroup"
$tags = @{ workload = 'maester'; solution = 'function-app'; environment = 'dev'; managedBy = 'azd' }
function azd {
  $global:LASTEXITCODE = 0
  if ($args[0] -eq 'env' -and $args[1] -eq 'get-values') {
    return (@{
      AZURE_SUBSCRIPTION_ID = $subscriptionId
      AZURE_ENV_NAME = 'dev'
      AZURE_RESOURCE_GROUP = $resourceGroup
      functionAppName = 'func-test'
      functionAppPrincipalId = $principalId
      STORAGE_ACCOUNT_NAME = 'sttest'
      WEB_APP_NAME = if ($env:SETUP_TEST_VIEWERLESS -eq '1') { '' } else { 'web-test' }
      WEB_APP_ENABLED = if ($env:SETUP_TEST_VIEWERLESS -eq '1') { 'false' } else { 'true' }
    } | ConvertTo-Json)
  }
  if ($args[0] -eq 'env' -and $args[1] -eq 'set') {
    $name = $args[4]
    if ($name -in 'SETUP_EXCHANGE_STATUS', 'SETUP_TEAMS_STATUS', 'SETUP_AZURE_STATUS', 'EXO_SERVICE_PRINCIPAL_DISPLAY_NAME',
        'EXO_APPROLE_ASSIGNMENT_IDS', 'TEAMS_READER_ROLE_ASSIGNMENT_IDS', 'AZURE_ROLE_ASSIGNMENT_IDS') {
      throw "FORBIDDEN_JOURNAL_OVERWRITE:$name"
    }
    if ($name -eq 'BASELINE_FUNCTION_PACKAGE_SHA256' -and $env:SETUP_TEST_METADATA_FAILURE -eq '1') {
      $global:LASTEXITCODE = 1
    }
    return
  }
  throw "UNEXPECTED_AZD:$args"
}
function az {
  $global:LASTEXITCODE = 0
  if ($args[0] -eq 'account') { return 'arm-token' }
  if (($args[0..3] -join ' ') -eq 'functionapp deployment source config-zip') {
    $zipPath = $args[[array]::IndexOf($args, '--src') + 1]
    $zip = [IO.Compression.ZipFile]::OpenRead($zipPath)
    try {
      $flags = $zip.Entries.FullName -like 'exo=*'
      Set-Content -LiteralPath $env:SETUP_TEST_DEPLOY_MARKER -Value "deployed:$flags"
    }
    finally { $zip.Dispose() }
    return
  }
  throw "UNEXPECTED_AZ:$args"
}
function Invoke-RestMethod {
  param($Method, $Uri, $Headers, $Body, $ContentType, $ErrorAction)
  if ($Method -eq 'POST' -and $Uri -like '*config/appsettings/list*') {
    if ($env:SETUP_TEST_UNREADABLE_SETTINGS -eq '1') { return [pscustomobject]@{ id = 'settings-without-properties' } }
    $viewerName = if ($env:SETUP_TEST_VIEWERLESS -eq '1') { '' } else { 'web-test' }
    $mailRecip = if ($env:SETUP_TEST_HOSTED_MAIL -eq '1') { 'secops@contoso.example' } else { '' }
    $hostGroup = if ($env:SETUP_TEST_MISSING_HOST_GROUP -eq '1') { '' } else { '55555555-5555-4555-8555-555555555555' }
    $hostTeams = if ($env:SETUP_TEST_HOSTED_TEAMS -eq '1') { 'true' } else { 'false' }
    return [pscustomobject]@{
      properties = [pscustomobject]@{
        MAIL_RECIPIENT           = $mailRecip
        MAIL_SENDER              = ''
        INCLUDE_EXCHANGE         = if ($env:SETUP_TEST_HOSTED_TEAMS -eq '1') { 'true' } else { 'false' }
        INCLUDE_TEAMS            = $hostTeams
        WEB_APP_NAME             = $viewerName
        WEB_APP_RESOURCE_GROUP_NAME = if ($viewerName) { $resourceGroup } else { '' }
        INCLUDE_AZURE            = 'false'
        STORAGE_ACCOUNT_NAME     = if ($env:SETUP_TEST_WRONG_STORAGE -eq '1') { 'stother' } elseif ($env:SETUP_TEST_WRONG_STORAGE -ne '2') { 'sttest' }
        SECURITY_GROUP_OBJECT_ID = $hostGroup
      }
    }
  }
  if ($Method -ne 'GET') { throw "FORBIDDEN_ARM_WRITE:$Method $Uri" }
  if ($Uri -like '*/storageAccounts/sttest?api-version=*') {
    return [pscustomobject]@{ id = "$scope/providers/Microsoft.Storage/storageAccounts/sttest"; name = 'sttest'; type = 'Microsoft.Storage/storageAccounts'; tags = $tags }
  }
  if ($Uri -like '*/sites/func-test?api-version=*') {
    return [pscustomobject]@{ id = "$scope/providers/Microsoft.Web/sites/func-test"; name = 'func-test'; type = 'Microsoft.Web/sites'; kind = 'functionapp,linux'; tags = $tags; identity = @{ type = 'SystemAssigned'; principalId = $principalId } }
  }
  if ($Uri -like '*/sites/web-test?api-version=*') {
    return [pscustomobject]@{ id = "$scope/providers/Microsoft.Web/sites/web-test"; name = 'web-test'; type = 'Microsoft.Web/sites'; kind = 'app'; tags = $tags; properties = @{ defaultHostName = 'web-test.azurewebsites.net' } }
  }
  if ($Uri -like '*roleAssignments*') {
    return [pscustomobject]@{ value = @() }
  }
  if ($Uri -like '*config/authsettingsV2*') {
    $isAuthed = ($env:SETUP_TEST_UNAUTH_WEBAPP -ne '1')
    return [pscustomobject]@{
      properties = [pscustomobject]@{
        platform = [pscustomobject]@{ enabled = $isAuthed }
        globalValidation = [pscustomobject]@{ requireAuthentication = $isAuthed; unauthenticatedClientAction = if ($isAuthed) { 'RedirectToLoginPage' } else { 'AllowAnonymous' }; excludedPaths = @() }
        httpSettings = [pscustomobject]@{ requireHttps = $true }
        identityProviders = [pscustomobject]@{
          azureActiveDirectory = [pscustomobject]@{
            enabled = $isAuthed
            validation = [pscustomobject]@{
              defaultAuthorizationPolicy = [pscustomobject]@{
                allowedPrincipals = [pscustomobject]@{ groups = if ($isAuthed) { @('55555555-5555-4555-8555-555555555555') } else { @() } }
              }
            }
          }
        }
      }
    }
  }
  throw "UNEXPECTED_ARM_GET:$Uri"
}
$params = @{
  SubscriptionId = $subscriptionId; TenantId = '22222222-2222-4222-8222-222222222222'; EnvironmentName = 'dev'; ResourceGroupName = $resourceGroup
  SecurityGroupObjectId = '55555555-5555-4555-8555-555555555555'; PermissionProfile = 'Minimal'
}
if ($RetainPackagePath) { $params['RetainPackagePath'] = $RetainPackagePath }
if ($DisableWorkload) { $params[$DisableWorkload] = $false }
& $EntryScript @params
'@
    $promote = Join-Path $sandbox 'scripts/Promote-FunctionPackageOnly.ps1'
    $driverPath = Join-Path $sandbox 'driver.ps1'
    Set-Content -LiteralPath $driverPath -Value $driver

    try {
      # Case 1: Package-only with hosted INCLUDE_TEAMS=true and fresh operator shell (no -IncludeTeams passed):
      # adopts hosted INCLUDE_TEAMS=true, performs zero RBAC/Graph/EasyAuth writes, preserves cleanup journals, and deploys with Teams.
      $markerOk = Join-Path $sandbox 'deployed-ok'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerOk
      $env:SETUP_TEST_MISSING_GRANT = '0'
      $env:SETUP_TEST_HOSTED_MAIL = '0'
      $env:SETUP_TEST_HOSTED_TEAMS = '1'
      $env:SETUP_TEST_MISSING_HOST_GROUP = '0'
      $env:SETUP_TEST_UNAUTH_WEBAPP = '0'
      $okOut = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 0 -Because (@($okOut) -join "`n")
      (Get-Content -LiteralPath $markerOk -Raw).Trim() | Should -BeExactly 'deployed:exo=True;teams=True'

      $noDeploy = Join-Path $sandbox 'must-not-deploy'
      $env:SETUP_TEST_DEPLOY_MARKER = $noDeploy
      foreach ($workload in 'IncludeExchange', 'IncludeTeams') {
        $mismatch = & pwsh -NoProfile -File $driverPath -EntryScript $promote -DisableWorkload $workload 2>&1
        $LASTEXITCODE | Should -Be 1
        (@($mismatch) -join "`n") | Should -Match "packageOnly.hostedWorkloadMismatch: -$workload"
        (Test-Path -LiteralPath $noDeploy) | Should -BeFalse
      }
      foreach ($storageFailure in '1', '2') {
        $env:SETUP_TEST_WRONG_STORAGE = $storageFailure
        $wrongStorage = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
        $LASTEXITCODE | Should -Be 1
        (@($wrongStorage) -join "`n") | Should -Match 'storage destination differs'
        (Test-Path -LiteralPath $noDeploy) | Should -BeFalse
      }
      $env:SETUP_TEST_WRONG_STORAGE = $null

      $env:SETUP_TEST_UNREADABLE_SETTINGS = '1'
      $env:SETUP_TEST_VIEWERLESS = '1'
      $unreadable = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($unreadable) -join "`n") | Should -Match 'app settings could not be read'
      (Test-Path -LiteralPath $noDeploy) | Should -BeFalse
      $env:SETUP_TEST_UNREADABLE_SETTINGS = $null
      $env:SETUP_TEST_VIEWERLESS = $null

      $env:SETUP_TEST_HOSTED_TEAMS = '0'
      $env:SETUP_TEST_STALE_LOCAL_FLAGS = '1'
      $staleFlags = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 0 -Because (@($staleFlags) -join "`n")
      (Get-Content -LiteralPath $noDeploy -Raw).Trim() | Should -BeExactly 'deployed:exo=False;teams=False'
      $env:SETUP_TEST_STALE_LOCAL_FLAGS = $null

      $retainZip = Join-Path $sandbox 'metadata-failure.zip'
      New-BaselineZip -Path $retainZip
      $baselineHash = (Get-FileHash -LiteralPath $retainZip).Hash
      $env:SETUP_TEST_METADATA_FAILURE = '1'
      $metadataError = & pwsh -NoProfile -File $driverPath -EntryScript $promote -RetainPackagePath $retainZip 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($metadataError) -join "`n") | Should -Match 'Failed to persist BASELINE_FUNCTION_PACKAGE_SHA256'
      $journalPath = Join-Path $sandbox 'metadata-failure.baseline.json'
      $baselineJournal = Get-Content -LiteralPath $journalPath -Raw
      $baseline = $baselineJournal | ConvertFrom-Json
      $baseline.baselinePackageSha256 | Should -Be $baselineHash
      (Get-FileHash -LiteralPath $baseline.baselinePackagePath).Hash | Should -Be $baselineHash
      (Get-FileHash -LiteralPath $retainZip).Hash | Should -Not -Be $baselineHash
      $env:SETUP_TEST_METADATA_FAILURE = $null
      $retry = & pwsh -NoProfile -File $driverPath -EntryScript $promote -RetainPackagePath $retainZip 2>&1
      $LASTEXITCODE | Should -Be 0 -Because (@($retry) -join "`n")
      (Get-Content -LiteralPath $journalPath -Raw) | Should -BeExactly $baselineJournal
      (Get-FileHash -LiteralPath $baseline.baselinePackagePath).Hash | Should -Be $baselineHash

      # Case 2: Hosted Function App missing SECURITY_GROUP_OBJECT_ID -> fails closed before deployment.
      $markerNoHostGrp = Join-Path $sandbox 'deployed-no-host-group'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerNoHostGrp
      $env:SETUP_TEST_MISSING_HOST_GROUP = '1'
      $noGrpOut = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($noGrpOut) -join "`n") | Should -Match 'webapp\.hostedSecurityGroupMissing'
      (Test-Path -LiteralPath $markerNoHostGrp) | Should -BeFalse

      # Case 3: Hosted MAIL_RECIPIENT present -> fails closed before ANY write or code deployment.
      $markerMail = Join-Path $sandbox 'deployed-mail'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerMail
      $env:SETUP_TEST_MISSING_HOST_GROUP = '0'
      $env:SETUP_TEST_HOSTED_MAIL = '1'
      $mailOut = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($mailOut) -join "`n") | Should -Match 'mail\.v3\.unsupportedBeforeScopeVerification'
      (Test-Path -LiteralPath $markerMail) | Should -BeFalse

      # Case 4: Missing Graph grant -> fails closed before ANY write or code deployment (preserves existing deployment).
      $markerBlocked = Join-Path $sandbox 'deployed-blocked'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerBlocked
      $env:SETUP_TEST_HOSTED_MAIL = '0'
      $env:SETUP_TEST_MISSING_GRANT = '1'
      $badOut = & pwsh -NoProfile -File $driverPath -EntryScript $promote 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($badOut) -join "`n") | Should -Match 'consent\.grantChangesRequiredWhileSkipped'
      (Test-Path -LiteralPath $markerBlocked) | Should -BeFalse

      # Case 5: Normal Setup-PostDeploy.ps1 with unconfigured Easy Auth -> blocks viewer-app AllPrincipals consent without #43.
      $markerNoEasyAuth = Join-Path $sandbox 'deployed-no-easyauth'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerNoEasyAuth
      $env:SETUP_TEST_MISSING_GRANT = '0'
      $env:SETUP_TEST_UNAUTH_WEBAPP = '1'
      $noEasyOut = & pwsh -NoProfile -File $driverPath -EntryScript (Join-Path $sandbox 'scripts/Setup-PostDeploy.ps1') 2>&1
      $LASTEXITCODE | Should -Be 1
      (@($noEasyOut) -join "`n") | Should -Match 'consent\.easyAuthConsentRequiresSetupClient'
      (Test-Path -LiteralPath $markerNoEasyAuth) | Should -BeFalse

      # Case 6: Normal Setup-PostDeploy.ps1 with workloads disabled and already-protected Web App -> preserves existing optional ownership journals!
      $markerNormal = Join-Path $sandbox 'deployed-normal'
      $env:SETUP_TEST_DEPLOY_MARKER = $markerNormal
      $env:SETUP_TEST_UNAUTH_WEBAPP = '0'
      $normalOut = & pwsh -NoProfile -File $driverPath -EntryScript (Join-Path $sandbox 'scripts/Setup-PostDeploy.ps1') 2>&1
      $LASTEXITCODE | Should -Be 0 -Because (@($normalOut) -join "`n")
      (Test-Path -LiteralPath $markerNormal) | Should -BeTrue
    }
    finally {
      foreach ($v in 'SETUP_TEST_DEPLOY_MARKER', 'SETUP_TEST_MISSING_GRANT', 'SETUP_TEST_HOSTED_MAIL', 'SETUP_TEST_HOSTED_TEAMS', 'SETUP_TEST_MISSING_HOST_GROUP', 'SETUP_TEST_UNAUTH_WEBAPP', 'SETUP_TEST_STALE_LOCAL_FLAGS', 'SETUP_TEST_UNREADABLE_SETTINGS', 'SETUP_TEST_VIEWERLESS', 'SETUP_TEST_METADATA_FAILURE', 'SETUP_TEST_WRONG_STORAGE') {
        [Environment]::SetEnvironmentVariable($v, $null, 'Process')
      }
    }
  }

  It 'rejects strict malformed-evidence matrix mutation: <Mutation>' -TestCases @(
    @{ Mutation = 'ArrayRoot' }
    @{ Mutation = 'ScalarRoot' }
    @{ Mutation = 'ArraySelection' }
    @{ Mutation = 'ScalarSelection' }
    @{ Mutation = 'NullSelection' }
    @{ Mutation = 'NullRunMetadata' }
    @{ Mutation = 'BadRunId' }
    @{ Mutation = 'MismatchedRunId' }
    @{ Mutation = 'ScalarTests' }
    @{ Mutation = 'NullTests' }
    @{ Mutation = 'RankTwoTests' }
    @{ Mutation = 'ArrayRow' }
    @{ Mutation = 'ScalarRow' }
    @{ Mutation = 'NullRow' }
    @{ Mutation = 'BooleanResult' }
    @{ Mutation = 'ArrayFormat' }
    @{ Mutation = 'ArrayReasonCode' }
    @{ Mutation = 'ArraySchemaVersion' }
    @{ Mutation = 'ArrayCatalogVersion' }
    @{ Mutation = 'ArrayExecutedAt' }
    @{ Mutation = 'StringDryRun' }
    @{ Mutation = 'TrueDryRun' }
    @{ Mutation = 'StringTotalCount' }
    @{ Mutation = 'BooleanErrorCount' }
    @{ Mutation = 'MissingReasonCode' }
    @{ Mutation = 'MissingReasonDetail' }
    @{ Mutation = 'NulSchemaVersion' }
    @{ Mutation = 'NulCatalogVersion' }
    @{ Mutation = 'NulFormat' }
    @{ Mutation = 'NulResult' }
    @{ Mutation = 'NulId' }
    @{ Mutation = 'FormatCase' }
    @{ Mutation = 'ResultCase' }
    @{ Mutation = 'IdCase' }
    @{ Mutation = 'DuplicateId' }
    @{ Mutation = 'NoExecutedRows' }
    @{ Mutation = 'ForgedErrorCount' }
    @{ Mutation = 'WrongPassedCount' }
    @{ Mutation = 'WrongFailedCount' }
    @{ Mutation = 'WrongInvestigateCount' }
    @{ Mutation = 'WrongSkippedCount' }
    @{ Mutation = 'WrongNotRunCount' }
    @{ Mutation = 'WrongTotalCount' }
    @{ Mutation = 'StringFailedCount' }
    @{ Mutation = 'MissingFailedCount' }
    @{ Mutation = 'BadTenantId' }
    @{ Mutation = 'MismatchedExpectedTenantId' }
    @{ Mutation = 'SpoofedCoreSource' }
    @{ Mutation = 'SpoofedCoreFile' }
  ) {
    param($Mutation)
    $ev = New-ValidEvidence
    $runId = $ev.RunMetadata.RunId
    $expectedTenants = @()
    switch ($Mutation) {
      'ArrayRoot'               { $ev = @($ev) }
      'ScalarRoot'              { $ev = 'not-an-object' }
      'ArraySelection'          { $ev.Selection = @([pscustomobject]@{ DryRun = $false }) }
      'ScalarSelection'         { $ev.Selection = 'false' }
      'NullSelection'           { $ev.Selection = $null }
      'NullRunMetadata'         { $ev.RunMetadata = $null }
      'BadRunId'                { $ev.RunMetadata.RunId = 'not-a-guid' }
      'MismatchedRunId'         { $runId = [guid]::NewGuid().ToString('D') }
      'ScalarTests'             { $ev.Tests = 'not-an-array' }
      'NullTests'               { $ev.Tests = $null }
      'RankTwoTests'            { $ev.Tests = [object[,]]::new(1, 1); $ev.Tests[0, 0] = $ev.Tests }
      'ArrayRow'                { $ev.Tests = [object[]]@(, @($ev.Tests[0])) }
      'ScalarRow'               { $ev.Tests = [object[]]@('scalar-row') }
      'NullRow'                 { $ev.Tests = [object[]]@($null) }
      'BooleanResult'           { $ev.Result = $true }
      'ArrayFormat'             { $ev.Tests[0].Format = @('Native') }
      'ArrayReasonCode'         { $ev.Tests[0].ReasonCode = @('None') }
      'ArraySchemaVersion'      { $ev.SchemaVersion = @('2.1') }
      'ArrayCatalogVersion'     { $ev.CatalogVersion = @('3.0.0') }
      'ArrayExecutedAt'         { $ev.ExecutedAt = @([datetime]::UtcNow) }
      'StringDryRun'            { $ev.Selection.DryRun = 'false' }
      'TrueDryRun'              { $ev.Selection.DryRun = $true }
      'StringTotalCount'        { $ev.TotalCount = '2' }
      'BooleanErrorCount'       { $ev.ErrorCount = $false }
      'MissingReasonCode'       { $ev.Tests[0].PSObject.Properties.Remove('ReasonCode') }
      'MissingReasonDetail'     { $ev.Tests[0].PSObject.Properties.Remove('ReasonDetail') }
      'NulSchemaVersion'        { $ev.SchemaVersion = "2.1`0" }
      'NulCatalogVersion'       { $ev.CatalogVersion = "3.0.0`0" }
      'NulFormat'               { $ev.Tests[0].Format = "Native`0" }
      'NulResult'               { $ev.Tests[0].Result = "Passed`0" }
      'NulId'                   { $ev.Tests[0].Id = "MT.1068`0" }
      'FormatCase'              { $ev.Tests[0].Format = 'native' }
      'ResultCase'              { $ev.Tests[0].Result = 'passed' }
      'IdCase'                  { $ev.Tests[0].Id = 'mt.1068' }
      'DuplicateId'             { $ev.Tests = [object[]]@($ev.Tests[0], $ev.Tests[0]); $ev.PassedCount = 2; $ev.FailedCount = 0 }
      'NoExecutedRows'          { $ev.Tests[0].Result = 'Skipped'; $ev.Tests[1].Result = 'Skipped'; $ev.PassedCount = 0; $ev.FailedCount = 0; $ev.SkippedCount = 2 }
      'ForgedErrorCount'        { $ev.Tests[1].Result = 'Error'; $ev.FailedCount = 0; $ev.ErrorCount = 0 }
      'WrongPassedCount'        { $ev.PassedCount = 99 }
      'WrongFailedCount'        { $ev.FailedCount = 99 }
      'WrongInvestigateCount'   { $ev.InvestigateCount = 1 }
      'WrongSkippedCount'       { $ev.SkippedCount = 1 }
      'WrongNotRunCount'        { $ev.NotRunCount = 1 }
      'WrongTotalCount'         { $ev.TotalCount = 99 }
      'StringFailedCount'       { $ev.FailedCount = '1' }
      'MissingFailedCount'      { $ev.PSObject.Properties.Remove('FailedCount') }
      'BadTenantId'             { $ev.TenantId = 'not-a-tenant-guid' }
      'MismatchedExpectedTenantId' { $expectedTenants = @('99999999-9999-4999-8999-999999999999') }
      'SpoofedCoreSource'       { $ev.Tests[0].Source = 'Custom' }
      'SpoofedCoreFile'         { $ev.Tests[0].ScriptBlockFile = 'custom/Test.MT.1068.ps1' }
    }
    { ConvertFrom-Maester300Evidence -Evidence $ev -Source 'pass-through' -RunId $runId -ExpectedTenantIds $expectedTenants } | Should -Throw
  }

  It 'verifies retained rollback package SHA-256 before config-zip deployment' {
    $retainedZip = Join-Path $TestDrive 'retained-220.zip'
    Set-Content -LiteralPath $retainedZip -Value 'retained-2.2.0-bytes' -NoNewline
    $realHash = (Get-FileHash -LiteralPath $retainedZip -Algorithm SHA256).Hash.ToLowerInvariant()
    $wrongHash = '0' * 64

    $harness = @'
param([string]$Zip, [string]$ExpectedHash, [string]$DeployScript)
try {
  & $DeployScript -SubscriptionId '11111111-1111-4111-8111-111111111111' `
  -TenantId '22222222-2222-4222-8222-222222222222' `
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
