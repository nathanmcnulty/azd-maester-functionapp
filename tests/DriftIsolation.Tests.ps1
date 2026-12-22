#Requires -Version 7.6
BeforeAll {
    $script:assessmentHealthModule = Join-Path $PSScriptRoot '../src/Maester.AssessmentHealth.psm1'
    Import-Module $script:assessmentHealthModule
    $script:runner = Get-Content (Join-Path $PSScriptRoot '../src/MaesterTimerTrigger/Invoke-MaesterRun.ps1') -Raw
    $start = $script:runner.IndexOf('Write-Step "Running Invoke-Maester')
    $end = $script:runner.IndexOf("Write-Step 'Invoke-Maester execution completed'", $start)
    if ($start -lt 0 -or $end -lt $start) { throw 'Production invocation block was not found.' }
    $script:invokeBlock = [scriptblock]::Create($script:runner.Substring($start, $end - $start))
    $script:originalDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
    $script:originalMarker = [Environment]::GetEnvironmentVariable('DRIFT_TEST_MARKER', 'Process')
    function Write-Step { param([string]$Message) }
    function Invoke-Maester {
        $script:observedDriftRoot = [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')
        if ($script:throwDuringRun) { throw 'controlled Maester failure' }
    }
}
Describe 'Default-disabled drift isolation' {
    AfterEach {
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $script:originalDriftRoot, 'Process')
        [Environment]::SetEnvironmentVariable('DRIFT_TEST_MARKER', $script:originalMarker, 'Process')
    }
    It 'isolates and restores an inherited root when failure is <fails>' -ForEach @(@{fails=$false}, @{fails=$true}) {
        $maesterInvokeParameters = @{}; $testsPath = 'fixture-tests'
        $script:throwDuringRun = $fails
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'unapproved-inherited-folder', 'Process')
        if ($fails) { { & $script:invokeBlock } | Should -Throw '*controlled Maester failure*' }
        else { & $script:invokeBlock | Out-Null }
        $script:observedDriftRoot | Should -BeNullOrEmpty
        [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeExactly 'unapproved-inherited-folder'
    }
    It 'preserves an unset root after the run' {
        $maesterInvokeParameters = @{}; $testsPath = 'fixture-tests'; $script:throwDuringRun = $false
        [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', $null, 'Process')
        & $script:invokeBlock | Out-Null
        $script:observedDriftRoot | Should -BeNullOrEmpty
        [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeNullOrEmpty
    }
    It 'holds process context through SDK sign-in, assessment, and mail across two runspaces' {
        $lockStart = $script:runner.IndexOf('$assessmentLock = [string]::Intern(''azd-maester-functionapp.worker-assessment'')')
        $enter = '[Threading.Monitor]::Enter($assessmentLock)'
        $lockEnd = $script:runner.IndexOf($enter, $lockStart)
        $exit = '[Threading.Monitor]::Exit($assessmentLock)'
        $connect = 'Connect-MgGraph -Identity -Environment Global -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null'
        $send = '$null = Send-MtMail -MaesterResults $maesterResult -Recipient $MailRecipient -UserId $MailRecipient -ErrorAction Stop'
        if ($script:runner.IndexOf($connect, $lockEnd) -lt 0 -or $script:runner.IndexOf($send, $lockEnd) -lt 0 -or
            $script:runner.IndexOf($exit, $script:runner.IndexOf($send, $lockEnd)) -lt 0) {
            throw 'Production SDK, mail, or monitor boundary was not found.'
        }
        $block = @(
            $script:runner.Substring($lockStart, $lockEnd + $enter.Length - $lockStart)
            'try {'
            $connect
            $script:invokeBlock.ToString()
            $send
            '} finally {'
            $exit
            '}'
        ) -join "`n"
        $harness = {
            param($Ready, $Connected, $AtMail, $Release, $Block, $AssessmentHealthModule)
            $ErrorActionPreference = 'Stop'
            Import-Module $AssessmentHealthModule
            $maesterInvokeParameters = @{}
            $testsPath = 'fixture-tests'
            function Write-Step { param([string]$Message) }
            function Connect-MgGraph { $Connected.Set() }
            function Invoke-Maester {
                if ([Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process')) {
                    throw 'The assessment inherited a drift root.'
                }
            }
            function Send-MtMail {
                $AtMail.Set()
                if (-not $Release.Wait(10000)) { throw 'Timed out awaiting fixture release.' }
            }
            $Ready.Set()
            & ([scriptblock]::Create($Block))
        }.ToString()

        $firstReady = [Threading.ManualResetEventSlim]::new()
        $firstConnected = [Threading.ManualResetEventSlim]::new()
        $firstAtMail = [Threading.ManualResetEventSlim]::new()
        $firstRelease = [Threading.ManualResetEventSlim]::new()
        $secondReady = [Threading.ManualResetEventSlim]::new()
        $secondConnected = [Threading.ManualResetEventSlim]::new()
        $secondAtMail = [Threading.ManualResetEventSlim]::new()
        $secondRelease = [Threading.ManualResetEventSlim]::new($true)
        $first = [powershell]::Create()
        $second = [powershell]::Create()
        try {
            [Environment]::SetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'inherited-root', 'Process')
            $null = $first.AddScript($harness).AddArgument($firstReady).AddArgument($firstConnected).
                AddArgument($firstAtMail).AddArgument($firstRelease).AddArgument($block).AddArgument($script:assessmentHealthModule)
            $firstCall = $first.BeginInvoke()
            $firstAtMail.Wait(5000) | Should -BeTrue
            $firstConnected.IsSet | Should -BeTrue

            $null = $second.AddScript($harness).AddArgument($secondReady).AddArgument($secondConnected).
                AddArgument($secondAtMail).AddArgument($secondRelease).AddArgument($block).AddArgument($script:assessmentHealthModule)
            $secondCall = $second.BeginInvoke()
            $secondReady.Wait(5000) | Should -BeTrue
            $secondConnected.Wait(500) | Should -BeFalse
            $secondAtMail.IsSet | Should -BeFalse

            $firstRelease.Set()
            $firstCall.AsyncWaitHandle.WaitOne(5000) | Should -BeTrue
            $secondCall.AsyncWaitHandle.WaitOne(5000) | Should -BeTrue
            $first.EndInvoke($firstCall) | Should -BeNullOrEmpty
            $second.EndInvoke($secondCall) | Should -BeNullOrEmpty
            $secondConnected.IsSet | Should -BeTrue
            $secondAtMail.IsSet | Should -BeTrue
            [Environment]::GetEnvironmentVariable('MAESTER_FOLDER_DRIFT', 'Process') | Should -BeExactly 'inherited-root'
        }
        finally {
            $firstRelease.Set()
            $first.Dispose()
            $second.Dispose()
            foreach ($signal in $firstReady, $firstConnected, $firstAtMail, $firstRelease, $secondReady, $secondConnected, $secondAtMail, $secondRelease) {
                $signal.Dispose()
            }
        }
    }
    It 'excludes the upstream drift file before Pester discovery while ordinary tests run' {
        $testsPath = Join-Path $TestDrive 'suite'
        $drift = Join-Path $testsPath 'Maester/Drift'; $null = New-Item -ItemType Directory -Path $drift
        @'
Describe 'Ordinary assessment fixture' { It 'runs' { 1 | Should -Be 1 } }
'@ | Set-Content (Join-Path $testsPath 'Ordinary.Tests.ps1')
        @'
BeforeDiscovery {
    [IO.File]::WriteAllText($env:DRIFT_TEST_MARKER, 'unapproved discovery')
    throw 'Drift discovery must not run in the default assessment.'
}
Describe 'Drift' { It 'must not run' { $false | Should -BeTrue } }
'@ | Set-Content (Join-Path $drift 'MT1060Drift.tests.ps1')
        $configStart = $script:runner.IndexOf('$pesterConfig = [PesterConfiguration]@{')
        $configEnd = $script:runner.IndexOf('$maesterInvokeParameters =', $configStart)
        if ($configStart -lt 0 -or $configEnd -lt $configStart) { throw 'Production Pester configuration was not found.' }
        $configuration = $script:runner.Substring($configStart, $configEnd - $configStart)
        $harness = @'
param([string]$TestsPath)
$ErrorActionPreference = 'Stop'
Import-Module Pester -RequiredVersion 6.2.0 -Force
$junitPath = Join-Path $TestsPath 'pester-junit.xml'
'@ + "`n" + $configuration + @'

$pesterConfig.Run.Path = $TestsPath
$pesterConfig.Run.PassThru = $true
$pesterConfig.Output.Verbosity = 'None'
$result = Invoke-Pester -Configuration $pesterConfig
if ($result.TotalCount -ne 1 -or $result.PassedCount -ne 1 -or $result.FailedContainers.Count -ne 0) { exit 1 }
'@
        $path = Join-Path $TestDrive 'discovery-harness.ps1'; $harness | Set-Content $path
        $env:DRIFT_TEST_MARKER = Join-Path $TestDrive 'discovery-marker'
        $exe = Join-Path $PSHOME $(if ($IsWindows) { 'pwsh.exe' } else { 'pwsh' })
        $output = & $exe -NoProfile -File $path -TestsPath $testsPath 2>&1
        $LASTEXITCODE | Should -Be 0 -Because ($output -join "`n")
        Test-Path $env:DRIFT_TEST_MARKER | Should -BeFalse
    }
}
