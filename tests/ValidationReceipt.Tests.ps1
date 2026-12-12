BeforeAll {
  Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/FunctionValidation.Core.psm1') -Force
}

Describe 'Current invocation receipt' {
  BeforeEach {
    $script:id = [guid]::NewGuid()
    $script:runId = [guid]::NewGuid().ToString('D')
    $script:digest = 'a' * 64
    $script:receipt = [pscustomobject]@{
      schemaVersion = 1
      validationId  = $script:id.ToString('D')
      invocationId  = [guid]::NewGuid().ToString('D')
      status        = 'Succeeded'
      runtime       = [pscustomobject]@{
        powerShell = '7.4.17'
        dotnet     = '8.0.28'
        maester    = '3.0.0'
      }
      assessment    = [pscustomobject]@{
        runId        = $script:runId
        reportSha256 = $script:digest
        jsonSha256   = 'b' * 64
        counts       = [pscustomobject]@{
          PassedCount      = 2
          FailedCount      = 0
          InvestigateCount = 0
          SkippedCount     = 0
          NotRunCount      = 0
          ErrorCount       = 0
          TotalCount       = 2
        }
        coreCases    = [pscustomobject]@{
          'MT.1068' = 'Passed'
          'MT.1069' = 'Passed'
        }
        workloads    = [pscustomobject]@{}
      }
      publication   = [pscustomobject]@{
        archive     = 'Published'
        archiveBlob = "maester-report-2026-12-06-230000-$($script:runId).html.gz"
        latest      = 'Published'
        webApp      = 'Disabled'
        mail        = 'Disabled'
      }
    }
  }

  It 'accepts a completed run with this request and an invocation identity' {
    Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id | Should -BeTrue
  }
  It 'accepts a complete Maester 3.0.0 receipt with runtime, core cases, digests, and publication' {
    Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 | Should -BeTrue
  }
  It 'rejects a stale or unrelated request receipt' {
    $script:receipt.validationId = [guid]::NewGuid().ToString('D')
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*mismatched invocation identity*'
  }
  It 'rejects a missing invocation identity' {
    $script:receipt.invocationId = $null
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*mismatched invocation identity*'
  }
  It 'rejects a failed run' {
    $script:receipt.status = 'Failed'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*failed*'
  }
  It 'rejects an unknown completion state' {
    $script:receipt.status = 'Running'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id } | Should -Throw '*unknown status*'
  }
  It 'rejects a Maester 3.0.0 receipt missing report digest or archive identifier' {
    $script:receipt.assessment.reportSha256 = 'not-a-hash'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 } | Should -Throw '*SHA-256*'
  }
  It 'rejects a Maester 3.0.0 receipt missing shipped core control evidence' {
    $script:receipt.assessment.coreCases.'MT.1069' = 'Skipped'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 } | Should -Throw '*MT.1069*'
  }
  It 'rejects a Maester 3.0.0 receipt when expected Web App publication was skipped' {
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 -ExpectWebApp $true } | Should -Throw '*webApp status*'
  }
  It 'rejects a Maester 3.0.0 receipt when archive publication did not succeed' {
    $script:receipt.publication.archive = 'Failed'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 } | Should -Throw '*storage publication*'
  }
  It 'rejects a Maester 3.0.0 receipt missing assessment.workloads' {
    $script:receipt.assessment.PSObject.Properties.Remove('workloads')
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 } | Should -Throw '*missing assessment.workloads*'
  }
  It 'validates expected optional workloads on a Maester 3.0.0 receipt' {
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 -ExpectedWorkloads @('ExchangeOnline') } |
      Should -Throw "*expected workload 'ExchangeOnline'*"
    $script:receipt.assessment.workloads = [pscustomobject]@{
      ExchangeOnline = [pscustomobject]@{ ExecutedCount = 1; SampleControls = @('CIS.M365.1.3.6') }
    }
    Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 -ExpectedWorkloads @('ExchangeOnline') | Should -BeTrue
  }
  It 'requires GraphAccepted rather than Sent when mail notification is expected' {
    $script:receipt.publication.mail = 'Sent'
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 -ExpectMail $true } |
      Should -Throw "*did not match expected 'GraphAccepted'*"
    $script:receipt.publication.mail = 'GraphAccepted'
    Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireMaester300 -ExpectMail $true | Should -BeTrue
  }
  It 'rejects a Maester 3.0.0 receipt under -RequireLegacyMaester220 and accepts a genuine 2.2.0 receipt' {
    { Assert-MaesterValidationReceipt -Receipt $script:receipt -ValidationId $script:id -RequireLegacyMaester220 } |
      Should -Throw '*Legacy Maester 2.2.0 validation rejected receipt*'

    $legacyReceipt = [pscustomobject]@{
      schemaVersion = 1
      validationId  = $script:id.ToString('D')
      invocationId  = [guid]::NewGuid().ToString('D')
      status        = 'Succeeded'
      runtime       = [pscustomobject]@{ powerShell = '7.4.17'; dotnet = '8.0.28'; maester = '2.2.0' }
    }
    Assert-MaesterValidationReceipt -Receipt $legacyReceipt -ValidationId $script:id -RequireLegacyMaester220 | Should -BeTrue
  }
}
