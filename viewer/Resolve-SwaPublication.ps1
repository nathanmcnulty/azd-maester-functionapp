#Requires -Version 7.6
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Reconcile')]
param(
  [Parameter(Mandatory)][string]$StateDirectory,
  [Parameter(Mandatory)][string]$AuthorityPath,
  [Parameter(Mandatory)][ValidateScript({ $_ -cmatch '\A[0-9a-f]{64}\z' })][string]$AuthoritySha256,
  [Parameter(Mandatory, ParameterSetName = 'Initialize')][switch]$InitializeState,
  [Parameter(Mandatory, ParameterSetName = 'Reconcile')][string]$EvidencePath,
  [Parameter(Mandatory, ParameterSetName = 'Reconcile')][ValidateScript({ $_ -cmatch '\A[0-9a-f]{64}\z' })][string]$EvidenceSha256
)

$ErrorActionPreference = 'Stop'
if (-not $IsLinux) { throw 'Resolve SWA publication state on the isolated Linux publisher.' }

Import-Module (Join-Path $PSScriptRoot 'SwaPublicationState.psm1') -Force -DisableNameChecking
$action = if ($InitializeState) { 'Initialize publication state from reviewed empty-site evidence' } else { 'Reconcile pending publication' }
if (-not $PSCmdlet.ShouldProcess($StateDirectory, $action)) { return }
$store = Open-SwaPublicationStore -StateDirectory $StateDirectory -AuthorityPath $AuthorityPath `
  -AuthoritySha256 $AuthoritySha256 -Initialize:$InitializeState
try {
  if ($InitializeState) {
    [pscustomobject]@{ State = 'Initialized'; AuthoritySha256 = $AuthoritySha256 }
  }
  else { Resolve-SwaPublicationState $store $EvidencePath $EvidenceSha256 }
}
finally { $store.Lock.Dispose() }
