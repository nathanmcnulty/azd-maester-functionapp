BeforeAll {
  $repo = Split-Path $PSScriptRoot -Parent
  . "$repo/scripts/Maester300Assessment.ps1"
}

Describe 'Offline Function candidate selection' {
  It 'omits any control that needs a disabled service including mixed controls' {
    $catalog = @(
      @{ Id = 'MT.1060'; Service = @() }
      @{ Id = 'Core'; Service = @('Graph') }
      @{ Id = 'MixedAzure'; Service = @('Graph','Azure') }
      @{ Id = 'MixedExchange'; Service = @('Teams','ExchangeOnline') }
      @{ Id = 'Compliance'; Service = @('Graph','SecurityCompliance') }
      @{ Id = 'Team'; Service = @('Teams') }
    )
    @(Get-Maester300Exclusions $catalog @('Teams')) | Should -Be @('MT.1060','MixedAzure','MixedExchange','Compliance')
    @(Get-Maester300Exclusions $catalog @('ExchangeOnline','SecurityCompliance')) | Should -Be @('MT.1060','MixedAzure','MixedExchange','Team')
    @(Get-Maester300Exclusions $catalog @('ExchangeOnline','SecurityCompliance','Teams','Azure')) | Should -Be @('MT.1060')
  }

  It 'rejects a <Reason> omission of a selected Graph singleton' -ForEach @(
    @{ Reason = 'DisabledByConfig' }, @{ Reason = 'LicenseNotFound' }, @{ Reason = 'ServiceNotConnected' }
  ) {
    $entry = @{ Id = 'ID'; Service = @('Graph'); Source = 'source'; File = 'file'; Lifecycle = 'Stable' }
    $decision = @{ Source = 'source'; File = 'file'; Disposition = 'NotRun'; Reason = $Reason }
    $capture = @{ Controls = @{ ID = $decision }; Excluded = [Collections.Generic.HashSet[string]]::new() }
    { Assert-Maester300Plan @($entry) $capture } | Should -Throw "*assessment.nativePrerequisite:ID:$Reason*"
  }

  It 'requires the default disposition even for a control with both lifecycle flags' {
    $entry = @{ Id = 'ID'; Service = @('Graph'); Source = 'source'; File = 'file'; Lifecycle = 'Preview'; LongRunning = $true }
    $decision = @{ Source = 'source'; File = 'file'; Disposition = 'NotRun'; Reason = 'Preview' }
    $capture = @{ Controls = @{ ID = $decision }; Excluded = [Collections.Generic.HashSet[string]]::new() }
    { Assert-Maester300Plan @($entry) $capture } | Should -Not -Throw
    $decision.Reason = 'LongRunning'
    { Assert-Maester300Plan @($entry) $capture } | Should -Throw '*assessment.nativeDefaultMismatch*'
    $decision.ExactlyNamed = $true
    { Assert-Maester300Plan @($entry) $capture } | Should -Throw '*assessment.nativePlanMismatch*'
  }
}

Describe 'Candidate package integrity boundary' {
  It 'locks the two local cases to a reviewed file digest' {
    (Get-FileHash -LiteralPath "$repo/scripts/Maester300Integrity.ps1").Hash |
      Should -BeExactly 'E172D57D5C400C7FC29F83D9ABDD15F17BDE58BCDD3F59E6911DBA0038E8680F'
  }

  It 'refuses a modified source profile before module installation' {
    $scripts = New-Item -ItemType Directory -Path "$TestDrive/scripts"
    Copy-Item -LiteralPath "$repo/src" -Destination "$TestDrive/src" -Recurse
    Copy-Item -LiteralPath "$repo/runtime-packages.lock.json" -Destination $TestDrive
    foreach ($file in 'New-FunctionPackage.ps1','Write-FunctionPackageZip.ps1','Maester300Assessment.ps1') {
      Copy-Item -LiteralPath "$repo/scripts/$file" -Destination $scripts
    }
    Set-Content -LiteralPath "$scripts/Maester300Integrity.ps1" -Value "throw 'unexpected'"
    { & "$scripts/New-FunctionPackage.ps1" -ZipPath "$TestDrive/offline.zip" -PackageDirectory $TestDrive -Maester300Candidate } |
      Should -Throw '*Candidate integrity profile mismatch*'
    Test-Path -LiteralPath "$TestDrive/offline.zip" | Should -BeFalse
  }
}

Describe 'Worker tenant evidence for the explicit 3.0 candidate' {
  BeforeAll {
    . (Join-Path (Split-Path $PSScriptRoot -Parent) 'scripts/Maester300Assessment.ps1')
    $expected = 'abcd1234-abcd-4321-abcd-123456789abc'
  }
  It 'requires the worker ID independently on both projections for <Case>' -ForEach @(
    @{ Case = 'foreign'; Value = '11111111-1111-4111-8111-111111111111' }
    @{ Case = 'disconnected'; Value = 'TenantId (not connected to Graph)' }
    @{ Case = 'empty GUID'; Value = [guid]::Empty.ToString() }
    @{ Case = 'missing'; Value = $null }
    @{ Case = 'array'; Value = @('abcd1234-abcd-4321-abcd-123456789abc') }
    @{ Case = 'boolean'; Value = $true }
    @{ Case = 'whitespace'; Value = 'abcd1234-abcd-4321-abcd-123456789abc ' }
    @{ Case = 'mis-cased key'; Value = 'abcd1234-abcd-4321-abcd-123456789abc' }
    @{ Case = 'null'; Value = $null }
  ) {
    $evidence = [pscustomobject]@{
      Selection = [pscustomobject]@{ DryRun = $false }; Tests = @()
      SchemaVersion = '2.1'; CatalogVersion = '3.0.0'; ExecutedAt = [datetime]::UtcNow
    }
    if ($Case -eq 'mis-cased key') { $evidence | Add-Member tenantId $Value }
    elseif ($Case -ne 'missing') { $evidence | Add-Member TenantId $Value }
    foreach ($source in 'pass-through','JSON') {
      { ConvertFrom-Maester300Evidence $evidence $source -ExpectedTenantId $expected } |
        Should -Throw "*assessment.tenantMismatch:$source*"
    }
  }
  It 'permits GUID case only and rejects a malformed trusted identity even when repeated' {
    { Assert-Maester300Tenant $expected $expected.ToUpperInvariant() 'JSON' } | Should -Not -Throw
    foreach ($bad in [guid]::Empty.ToString(), 'TenantId (not connected to Graph)', "$expected ") {
      { Assert-Maester300Tenant $bad $bad 'worker' } | Should -Throw '*assessment.tenantMismatch:worker*'
    }
  }
}
