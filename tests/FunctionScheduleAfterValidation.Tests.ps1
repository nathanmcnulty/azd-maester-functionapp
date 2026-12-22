Describe 'Function schedule activation after validation' {
  BeforeAll {
    $enableSchedule = Join-Path $PSScriptRoot '../scripts/Enable-FunctionScheduleAfterValidation.ps1'
    function Get-AzCliSubscriptionContext { param($SubscriptionId, $TenantId) }
    function az { $global:LASTEXITCODE = 0 }
    $target = @{ SubscriptionId='sub'; TenantId='tenant'; ResourceGroupName='rg'; FunctionAppName='fixture' }
  }

  BeforeEach {
    $receipt = [pscustomobject]@{
      ValidationPassed=$true; ExecutionComplete=$true; FinalStatus='Succeeded'
      SubscriptionId='sub'; ResourceGroupName='rg'; FunctionAppName='fixture'
      ValidationId=[guid]::NewGuid().ToString('D'); InvocationId=[guid]::NewGuid().ToString('D')
    }
    Mock az {
      $global:LASTEXITCODE = 0
      if ($args -contains 'list') { '["false"]' }
    }
    Mock Get-AzCliSubscriptionContext {}
  }

  It 'updates and reads back the exact timer setting after a valid receipt' {
    & $enableSchedule @target -ValidationResult $receipt | Should -BeTrue
    Should -Invoke Get-AzCliSubscriptionContext -Exactly 1
    Should -Invoke az -Exactly 1 -ParameterFilter {
      $args -contains 'set' -and $args -contains 'AzureWebJobs.MaesterTimerTrigger.Disabled=false' -and
      $args -contains 'fixture' -and $args -contains 'sub' -and $args -contains 'rg'
    }
    Should -Invoke az -Exactly 1 -ParameterFilter { $args -contains 'list' }
  }

  It 'leaves a <State> deployment schedule disabled' -ForEach @(
    @{ State='declined'; Value=$false }, @{ State='skipped'; Value='skipped' }, @{ State='string-valued'; Value='true' }
  ) {
    $receipt.ValidationPassed = $Value
    & $enableSchedule @target -ValidationResult $receipt | Should -BeFalse
    Should -Invoke az -Exactly 0
  }

  It 'prevents a foreign successful receipt from enabling the timer' {
    $receipt.FunctionAppName = 'different'
    { & $enableSchedule @target -ValidationResult $receipt } | Should -Throw '*correlated successful validation*'
    Should -Invoke az -Exactly 0
  }
}
