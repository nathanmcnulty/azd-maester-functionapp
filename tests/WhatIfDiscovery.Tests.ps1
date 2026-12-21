BeforeAll {
  . (Join-Path $PSScriptRoot '../src/MaesterTimerTrigger/Repair-Maester22WhatIfDiscovery.ps1')
  $fixture = Join-Path $PSScriptRoot 'fixtures/maester-22-whatif/WhatIfDiscovery.ps1'
  $harness = Join-Path $PSScriptRoot 'fixtures/Invoke-WhatIfDiscovery.ps1'

  function New-WhatIfFixture {
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path (Join-Path $root 'Maester/Entra') -Force
    $target = Join-Path $root 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1'
    Copy-Item -LiteralPath $fixture -Destination $target
    @{ Root = $root; Target = $target }
  }

  function Invoke-WhatIfFixture {
    param($InputFixture, [int]$Members, [int]$Emergency, [switch]$FilterMemberToOne, [string]$Failure)
    $output = Join-Path $InputFixture.Root 'result.json'
    & ([Environment]::ProcessPath) -NoProfile -NonInteractive -File $harness -TestPath $InputFixture.Target `
      -ResultPath $output -MemberCount $Members -EmergencyCount $Emergency -FilterMemberToOne:$FilterMemberToOne -Failure $Failure *> (Join-Path $InputFixture.Root 'child.log')
    $LASTEXITCODE | Should -Be 0
    Get-Content -LiteralPath $output -Raw | ConvertFrom-Json
  }
}

Describe 'Locked Maester What-If user discovery' {
  It 'reproduces the shipped singleton discovery failure' {
    $inputFixture = New-WhatIfFixture
    $result = Invoke-WhatIfFixture $inputFixture -Members 2 -Emergency 1
    ($result.containerErrors + $result.blockErrors) | Should -BeGreaterThan 0
  }

  It 'runs <Expected> original checks after normalizing discovery' -ForEach @(
    @{ Members = 2; Emergency = 1; Filter = $false; Expected = 3 }
    @{ Members = 1; Emergency = 2; Filter = $false; Expected = 3 }
    @{ Members = 2; Emergency = 2; Filter = $false; Expected = 4 }
    @{ Members = 2; Emergency = 1; Filter = $true; Expected = 2 }
    @{ Members = 0; Emergency = 0; Filter = $false; Expected = 0 }
  ) {
    $inputFixture = New-WhatIfFixture
    Repair-Maester22WhatIfDiscovery -TestsPath $inputFixture.Root
    $result = Invoke-WhatIfFixture $inputFixture -Members $Members -Emergency $Emergency -FilterMemberToOne:$Filter
    ($result.containerErrors + $result.blockErrors + $result.failed) | Should -Be 0
    $result.passed | Should -Be $Expected
    @($result.calls).Count | Should -Be $Expected
    @($result.calls | Where-Object operation -eq 'emergency').Count | Should -Be $Emergency
  }

  It 'fails discovery on <Failure> even when member discovery can return a valid user' -ForEach @(
    @{ Failure = 'LicenseDenied'; Diagnostic = 'Synthetic license read denied.' }
    @{ Failure = 'UserDenied'; Diagnostic = 'Synthetic user read denied.' }
    @{ Failure = 'IncompleteUsers'; Diagnostic = 'assessment.whatIfDiscoveryIncomplete' }
  ) {
    $inputFixture = New-WhatIfFixture
    Repair-Maester22WhatIfDiscovery -TestsPath $inputFixture.Root
    $result = Invoke-WhatIfFixture $inputFixture -Members 1 -Emergency 0 -Failure $Failure
    $result.containerErrors | Should -BeGreaterThan 0
    $result.containerMessages | Should -Contain $Diagnostic
    @($result.calls).Count | Should -Be 0
  }

  It 'rejects unknown locked test bytes without rewriting them' {
    $inputFixture = New-WhatIfFixture
    Add-Content -LiteralPath $inputFixture.Target -Value '# unknown upstream bytes'
    $original = (Get-FileHash -LiteralPath $inputFixture.Target).Hash
    { Repair-Maester22WhatIfDiscovery -TestsPath $inputFixture.Root } | Should -Throw '*whatIfSourceUnrecognized*'
    (Get-FileHash -LiteralPath $inputFixture.Target).Hash | Should -BeExactly $original
  }
}
