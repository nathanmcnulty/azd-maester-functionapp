#Requires -Version 7.6
Describe 'Function assessment process isolation' {
    BeforeAll {
        $script:runner = Get-Content (Join-Path $PSScriptRoot '../src/MaesterTimerTrigger/Invoke-MaesterRun.ps1') -Raw
        $script:originalDriftRoot = $env:MAESTER_FOLDER_DRIFT
    }
    AfterEach { $env:MAESTER_FOLDER_DRIFT = $script:originalDriftRoot }
    It 'holds process context through SDK sign-in, assessment, and mail across two runspaces' {
        $lockStart = $script:runner.IndexOf('$assessmentLock = [string]::Intern(''azd-maester-functionapp.worker-assessment'')')
        $enter = '[Threading.Monitor]::Enter($assessmentLock)'
        $lockEnd = $script:runner.IndexOf($enter, $lockStart)
        $exit = '[Threading.Monitor]::Exit($assessmentLock)'
        $connect = 'Connect-MgGraph -Identity -Environment Global -ContextScope Process -NoWelcome -ErrorAction Stop | Out-Null'
        $send = '$null = Send-MtMail -MaesterResults $hostedAssessment.Result -Recipient $MailRecipient -UserId $MailRecipient -ErrorAction Stop'
        if ($script:runner.IndexOf($connect, $lockEnd) -lt 0 -or $script:runner.IndexOf($send, $lockEnd) -lt 0 -or
            $script:runner.IndexOf($exit, $script:runner.IndexOf($send, $lockEnd)) -lt 0) {
            throw 'Production SDK, mail, or monitor boundary was not found.'
        }
        $block = @(
            $script:runner.Substring($lockStart, $lockEnd + $enter.Length - $lockStart)
            'try {'
            $connect
            '$hostedAssessment = Invoke-MaesterHostedAssessment'
            $send
            '} finally {'
            $exit
            '}'
        ) -join "`n"
        $harness = {
            param($Ready, $Connected, $AtMail, $Release, $Block, $AssessmentHealthModule)
            $ErrorActionPreference = 'Stop'
            $maesterInvokeParameters = @{}
            $testsPath = 'fixture-tests'
            function Write-Step { param([string]$Message) }
            function Connect-MgGraph { $Connected.Set() }
            function Invoke-MaesterHostedAssessment { @{ Result = "fixture" } }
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
}
