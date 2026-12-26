#Requires -Version 7.6
Set-StrictMode -Version Latest


function New-DriftSafeError {
    param([Parameter(Mandatory)][string]$Code)
    [InvalidOperationException]::new($Code)
}

function Get-DriftFullPath {
    param([Parameter(Mandatory)][string]$Path)
    [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($Path))
}

function Test-DriftOwnedChildPath {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$LeafPattern
    )
    $fullPath = Get-DriftFullPath $Path
    $fullParent = Get-DriftFullPath $Parent
    $comparison = if ($IsWindows) { [StringComparison]::OrdinalIgnoreCase } else { [StringComparison]::Ordinal }
    if (-not [string]::Equals([IO.Path]::GetDirectoryName($fullPath), $fullParent, $comparison)) { return $false }
    [IO.Path]::GetFileName($fullPath) -cmatch $LeafPattern
}

function Remove-DriftOwnedDirectory {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Parent,
        [Parameter(Mandatory)][string]$LeafPattern
    )
    $fullPath = Get-DriftFullPath $Path
    if (-not (Test-DriftOwnedChildPath -Path $fullPath -Parent $Parent -LeafPattern $LeafPattern)) {
        throw (New-DriftSafeError 'drift.unsafeCleanupPath')
    }
    if ([IO.Directory]::Exists($fullPath)) {
        Remove-Item -LiteralPath $fullPath -Recurse -Force -ErrorAction Stop
    }
    if ([IO.Directory]::Exists($fullPath) -or [IO.File]::Exists($fullPath)) {
        throw (New-DriftSafeError 'drift.cleanupIncomplete')
    }
}

function Set-DriftPrivateDirectory {
    param([Parameter(Mandatory)][string]$Path)
    if ($IsWindows) {
        $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User
        $acl = [Security.AccessControl.DirectorySecurity]::new()
        $acl.SetOwner($sid)
        $acl.SetAccessRuleProtection($true, $false)
        $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new($sid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow'))
        Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
    }
    else {
        [IO.File]::SetUnixFileMode($Path, [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)
        if ([IO.File]::GetUnixFileMode($Path) -ne ([IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite -bor [IO.UnixFileMode]::UserExecute)) {
            throw (New-DriftSafeError 'drift.privateOutputNotProtected')
        }
    }
}

function New-MaesterDriftRunRoot {
    [CmdletBinding()]
    param()
    # Native exclusive creation retries collisions and returns only a fresh child.
    $directory = [IO.Directory]::CreateTempSubdirectory('maester-approved-drift-')
    try {
        $root = Get-DriftFullPath $directory.FullName
        $parent = Get-DriftFullPath $directory.Parent.FullName
        $leaf = $directory.Name
        $leafPattern = '^' + [regex]::Escape($leaf) + '\z'
        if (-not $leaf.StartsWith('maester-approved-drift-', [StringComparison]::Ordinal) -or -not (Test-DriftOwnedChildPath -Path $root -Parent $parent -LeafPattern $leafPattern)) { throw (New-DriftSafeError 'drift.runAllocationInvalid') }
        Set-DriftPrivateDirectory -Path $root
        $staging = Join-Path $root 'staging'
        $output = Join-Path $root 'output'
        [IO.Directory]::CreateDirectory($staging) | Out-Null
        [IO.Directory]::CreateDirectory($output) | Out-Null
        Set-DriftPrivateDirectory -Path $staging
        Set-DriftPrivateDirectory -Path $output
        [pscustomobject]@{ Root=$root; StagingParent=$staging; OutputParent=$output; Parent=$parent; Leaf=$leaf }
    }
    catch {
        $setupException = $_.Exception
        # Bind recovery directly to the exclusive allocator receipt, including
        # failures before path normalization or privacy setup completed.
        $root = $directory.FullName
        $parent = $directory.Parent.FullName
        $leafPattern = '^' + [regex]::Escape($directory.Name) + '\z'
        try { Remove-DriftOwnedDirectory -Path $root -Parent $parent -LeafPattern $leafPattern }
        catch {
            $cleanup = New-DriftSafeError 'drift.runCleanupFailed'
            $cleanup.Data['RunRoot'] = [IO.Path]::GetFullPath($root)
            $cleanup.Data['SetupException'] = $setupException
            $cleanup.Data['CleanupException'] = $_.Exception
            throw $cleanup
        }
        $failure = New-DriftSafeError 'drift.privateOutputSetupFailed'
        $failure.Data['RunRoot'] = [IO.Path]::GetFullPath($root)
        $failure.Data['SetupException'] = $setupException
        throw $failure
    }
}

function Assert-MaesterDriftTenantContext {
    param(
        [Parameter(Mandatory)][string]$ExpectedTenantId,
        [Parameter(Mandatory)][string]$ArmTenantId,
        [Parameter(Mandatory)][string]$GraphTenantId
    )
    $expected = [guid]::Empty
    if (-not [guid]::TryParse($ExpectedTenantId, [ref]$expected) -or $expected -eq [guid]::Empty) {
        throw (New-DriftSafeError 'drift.tenantConfigurationInvalid')
    }
    $mgTenant = $null
    $azTenant = $null
    try { $mgTenant = [guid]::Parse($GraphTenantId) } catch { $mgTenant = $null }
    try { $azTenant = [guid]::Parse($ArmTenantId) } catch { $azTenant = $null }
    if ($null -eq $mgTenant -or $null -eq $azTenant -or $mgTenant -ne $expected -or $azTenant -ne $expected) {
        throw (New-DriftSafeError 'drift.tenantMismatch')
    }
}

function Assert-MaesterDriftResults {
    param([Parameter(Mandatory)]$MaesterResult, [Parameter(Mandatory)]$Receipt)

    if ([string]$MaesterResult.CurrentVersion -cne '3.0.0' -or $MaesterResult.CatalogVersion -cne '3.0.0' -or
        $MaesterResult.SchemaVersion -cne '2.1' -or $MaesterResult.EndOfJson -cne 'EndOfJson') {
        throw (New-DriftSafeError 'drift.resultAccounting')
    }
    $expected = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($caseId in @($Receipt.CaseIds)) {
        foreach ($suffix in 1..4) { [void]$expected.Add("MT.1060.$caseId.$suffix") }
    }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $source = 'tests/maester/drift/Test.MT.1060.ps1'
    foreach ($test in $MaesterResult.Tests) {
        if ($test.Id -cnotmatch '^MT\.1060(?:\.|$)' -and $test.ScriptBlockFile -cne $source) { continue }
        if ($test.Id -ceq 'MT.1060' -and $test.Result -ceq 'NotRun' -and $test.ScriptBlockFile -ceq $source) { continue }
        if ($test.Source -cne 'Maester' -or $test.Format -cne 'Native' -or $test.ScriptBlockFile -cne $source -or
            -not $expected.Contains($test.Id) -or -not $seen.Add($test.Id)) {
            throw (New-DriftSafeError 'drift.resultAccounting')
        }
        if ($test.Result -cne 'Passed' -and ($test.Result -cne 'Failed' -or $test.Id -cnotmatch '\.[34]\z')) {
            throw (New-DriftSafeError 'drift.resultAccounting')
        }
    }
    if ($Receipt.CaseCount -lt 1 -or $expected.Count -ne 4 * $Receipt.CaseCount -or $seen.Count -ne $expected.Count) {
        throw (New-DriftSafeError 'drift.resultAccounting')
    }
}

function Invoke-MaesterApprovedDrift {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Receipt,
        [Parameter(Mandatory)][string]$RunRoot,
        [Parameter(Mandatory)][string]$OutputParent,
        [Parameter(Mandatory)][scriptblock]$Assessment
    )
    $expectedStageParent = Join-Path (Get-DriftFullPath $RunRoot) 'staging'
    if (-not (Test-DriftOwnedChildPath -Path $OutputParent -Parent $RunRoot -LeafPattern '^output\z')) {
        throw (New-DriftSafeError 'drift.outputScope')
    }
    if (-not (Test-DriftOwnedChildPath -Path $Receipt.StageRoot -Parent $expectedStageParent -LeafPattern '^maester-drift-[0-9a-f]{32}\z')) {
        throw (New-DriftSafeError 'drift.stageScope')
    }
    $invokeError = $null
    try {
        $result = & $Assessment $Receipt $OutputParent
        Assert-MaesterDriftResults -MaesterResult $result.Result -Receipt $Receipt
        foreach ($extension in 'html','json','md') {
            $path = Join-Path $OutputParent "assessment.$extension"
            $file = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if ($file -isnot [IO.FileInfo] -or $file.LinkType -or $file.Length -le 0) {
                throw (New-DriftSafeError 'drift.reportMissing')
            }
        }
        $result
    } catch {
        $invokeError = $_.Exception
        $failure = New-DriftSafeError 'drift.runFailed'
        $failure.Data['InvocationException'] = $invokeError
        throw $failure
    } finally {
        try { Remove-DriftOwnedDirectory -Path $Receipt.StageRoot -Parent $expectedStageParent -LeafPattern '^maester-drift-[0-9a-f]{32}\z' }
        catch {
            $cleanup = New-DriftSafeError 'drift.stagingCleanupFailed'
            $cleanup.Data['StageRoot'] = [IO.Path]::GetFullPath($Receipt.StageRoot)
            if ($null -ne $invokeError) { $cleanup.Data['InvocationException'] = $invokeError }
            throw $cleanup
        }
    }
}

Export-ModuleMember -Function New-MaesterDriftRunRoot, Assert-MaesterDriftTenantContext, Assert-MaesterDriftResults, Invoke-MaesterApprovedDrift, Remove-DriftOwnedDirectory
