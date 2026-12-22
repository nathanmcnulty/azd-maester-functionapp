#Requires -Version 7.6

function Repair-Maester22WhatIfDiscovery {
  param([Parameter(Mandatory)][string]$TestsPath)
  # Maester 2.2.0 emits a scalar for a single user. Its bundled CA What-If
  # discovery calls IndexOf on those results. Keep every test and API call;
  # Normalize the five collection assignments in this exact locked file. Pester
  # 6.2 must also explicitly allow empty data on these two contexts; other
  # discovery failures and all real user cases remain enabled.
  $ErrorActionPreference = 'Stop'
  $path = Join-Path $TestsPath 'Maester/Entra/Test-ConditionalAccessWhatIf.Tests.ps1'
  $file = Get-Item -LiteralPath $path -ErrorAction Stop
  if ($file -isnot [IO.FileInfo] -or $file.LinkType) { throw 'assessment.whatIfSourceInvalid' }
  $source = [IO.File]::ReadAllText($path).TrimStart([char]0xFEFF).Replace("`r`n", "`n")
  $originalHash = '4EAFA3104AA711BB186E0633AC1EF8BA9074F9160AF8573D35570559B03BA384'
  $patchedHash = '0E54A2CD565BEFEF542D2F31AAB002A007108D8A04878791AE905A59DB1BF31C'
  $encoding = [Text.UTF8Encoding]::new($false)
  $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source)))
  if ($hash -cne $originalHash) { throw 'assessment.whatIfSourceUnrecognized' }
  $before = @'
BeforeDiscovery {
    try {
        $EntraIDPlan = Get-MtLicenseInformation -Product 'EntraID'
        $RegularUsers = Get-MtUser -Count 5 -UserType 'Member'
        $AdminUsers = Get-MtUser -Count 5 -UserType 'Admin'
        $EmergencyAccessUsers = Get-MtUser -Count 5 -UserType 'EmergencyAccess'
        # Remove emergency access users from regular users
        $RegularUsers = $RegularUsers | Where-Object { $_.id -notin $EmergencyAccessUsers.id }
        # Remove emergency access users from admin users
        $AdminUsers = $AdminUsers | Where-Object { $_.id -notin $EmergencyAccessUsers.id }
        Write-Verbose "EntraIDPlan: $EntraIDPlan"
        Write-Verbose "RegularUsers: $($RegularUsers.id)"
        Write-Verbose "AdminUsers: $($AdminUsers.id)"
    } catch {
        $EntraIDPlan = "NotConnected"
    }
}
'@
  $after = @'
BeforeDiscovery {
    $WhatIfDiscoveryComplete = $false
    $RegularUsers = @()
    $EmergencyAccessUsers = @()
    $EntraIDPlan = Get-MtLicenseInformation -Product 'EntraID' -ErrorAction Stop
    $memberCandidates = @(Get-MtUser -Count 5 -UserType 'Member' -ErrorAction Stop -WarningVariable memberWarnings)
    $adminCandidates = @(Get-MtUser -Count 5 -UserType 'Admin' -ErrorAction Stop -WarningVariable adminWarnings)
    $emergencyCandidates = @(Get-MtUser -Count 5 -UserType 'EmergencyAccess' -ErrorAction Stop -WarningVariable emergencyWarnings)
    if ($memberWarnings.Count -or $adminWarnings.Count -or $emergencyWarnings.Count) {
        throw 'assessment.whatIfDiscoveryIncomplete'
    }

    $EmergencyAccessUsers = $emergencyCandidates
    $RegularUsers = @($memberCandidates | Where-Object { $_.id -notin $EmergencyAccessUsers.id })
    $AdminUsers = @($adminCandidates | Where-Object { $_.id -notin $EmergencyAccessUsers.id })
    Write-Verbose "EntraIDPlan: $EntraIDPlan"
    Write-Verbose "RegularUsers: $($RegularUsers.id)"
    $WhatIfDiscoveryComplete = $true
    Write-Verbose "AdminUsers: $($AdminUsers.id)"
}
'@
  $describe = "Describe 'Maester/Entra' -Tag 'CA', 'CAWhatIf', 'LongRunning', 'Maester' {"
  $source = $source.Replace($before, $after).Replace(
    $describe, ($describe + "`n    " + 'if (-not $WhatIfDiscoveryComplete) { return }')).Replace(
    '-ForEach @( $RegularUsers ) {', '-ForEach @( $RegularUsers ) -AllowNullOrEmptyForEach {').Replace(
    '-ForEach @( $EmergencyAccessUsers ) {', '-ForEach @( $EmergencyAccessUsers ) -AllowNullOrEmptyForEach {')
  if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($encoding.GetBytes($source))) -cne $patchedHash) {
    throw 'assessment.whatIfPatchInvalid'
  }
  if ($file.IsReadOnly) { $file.IsReadOnly = $false }
  [IO.File]::WriteAllText($path, $source, $encoding)
}
