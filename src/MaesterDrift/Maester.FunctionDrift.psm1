#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
Import-Module (Join-Path $PSScriptRoot 'Maester.DriftInputs.psm1') -Force
Import-Module (Join-Path $PSScriptRoot 'Maester.DriftRun.psm1') -Force

function Add-FunctionDriftPackage {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PackageRoot,
        [Parameter(Mandatory)][string]$FunctionAppName,
        [Parameter(Mandatory)][string]$ApprovalPath,
        [Parameter(Mandatory)][string]$ExpectedApprovalSha256,
        [Parameter(Mandatory)][string]$InputRoot
    )
    $approval = Read-FunctionDriftApproval -Path $ApprovalPath -ExpectedSha256 $ExpectedApprovalSha256
    if ($approval.Value.functionAppName -cne $FunctionAppName.ToLowerInvariant()) { throw 'drift.functionTargetMismatch' }
    $destination = Join-Path $PackageRoot 'ApprovedDrift'
    if (Test-Path -LiteralPath $destination) { throw 'drift.packageDestinationExists' }

    $scratch = New-MaesterDriftRunRoot
    try {
        $parameters = Get-FunctionDriftInputParameters -Approval $approval.Value
        $prepared = Initialize-MaesterDriftInput @parameters -InputRoot $InputRoot -StagingParent $scratch.StagingParent -RetainValidatedPackageInputs
        $null = [IO.Directory]::CreateDirectory($destination)
        try {
            Copy-Item -LiteralPath $prepared.PackageInputs -Destination (Join-Path $destination 'inputs') -Recurse -ErrorAction Stop
            [IO.File]::WriteAllBytes((Join-Path $destination 'approval.json'), $approval.Bytes)
        }
        catch {
            Remove-DriftOwnedDirectory -Path $destination -Parent $PackageRoot -LeafPattern '^ApprovedDrift\z'
            throw 'drift.packageCopyFailed'
        }
    }
    finally {
        Remove-DriftOwnedDirectory -Path $scratch.Root -Parent $scratch.Parent -LeafPattern ('^' + [regex]::Escape($scratch.Leaf) + '\z')
    }
}

function Get-FunctionDriftRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$PackageRoot,
        [string]$ValidationId,
        [string]$FunctionAppName,
        [string]$EnvironmentName
    )
    # Only the dedicated validation trigger supplies a request identifier.
    if ([string]::IsNullOrEmpty($ValidationId)) { return }
    $directory = Join-Path $PackageRoot 'ApprovedDrift'
    if (-not (Test-Path -LiteralPath $directory)) { return }
    $approval = (Read-FunctionDriftApproval -Path (Join-Path $directory 'approval.json')).Value
    if ($approval.runId -cne $ValidationId) { throw 'drift.validationRequestMismatch' }
    if ([string]::IsNullOrWhiteSpace($FunctionAppName) -or $approval.functionAppName -cne $FunctionAppName.ToLowerInvariant() -or
        $approval.environment -cne $EnvironmentName) { throw 'drift.functionTargetMismatch' }
    [pscustomobject]@{
        TenantId = $approval.tenantId
        Parameters = Get-FunctionDriftInputParameters -Approval $approval
        InputRoot = Join-Path $directory 'inputs'
    }
}

Export-ModuleMember -Function Add-FunctionDriftPackage, Get-FunctionDriftRequest
