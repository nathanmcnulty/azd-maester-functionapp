#Requires -Version 7.6
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$privateFile = [IO.UnixFileMode]'UserRead,UserWrite'
$privateDirectory = [IO.UnixFileMode]'UserRead,UserWrite,UserExecute'
$hashPattern = '\A[0-9a-f]{64}\z'
$idPattern = '\A[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\z'
$targetFields = 'siteResourceId', 'tenantId', 'environment', 'solutionEnvironmentId', 'applicationClientId', 'federatedIdentityClientId'

function Assert-SwaFields {
  param($Record, [string[]]$Fields)
  if ($Record -isnot [System.Collections.IDictionary] -or $Record.Count -ne $Fields.Count) {
    throw 'Invalid SWA publication record fields.'
  }
  foreach ($name in $Fields) {
    if ($Record.Keys -cnotcontains $name) { throw 'Invalid SWA publication record fields.' }
  }
}

function Assert-SwaText {
  param($Value, [string]$Pattern)
  if ($Value -isnot [string] -or $Value -cnotmatch $Pattern) {
    throw 'Invalid SWA publication record value.'
  }
}

function Assert-SwaGeneration {
  param($Value)
  if ($Value -isnot [long] -or $Value -lt 1 -or $Value -gt 9007199254740991L) {
    throw 'Invalid SWA publication generation.'
  }
}

function Assert-SwaActive {
  param($Active)
  if ($null -eq $Active) { return }
  Assert-SwaFields $Active @('generation', 'manifestSha256', 'deploymentId')
  Assert-SwaGeneration $Active.generation
  Assert-SwaText $Active.manifestSha256 $hashPattern
  Assert-SwaText $Active.deploymentId $idPattern
  if ($Active.deploymentId -ieq 'default') { throw 'SWA reconciliation requires a unique deployment identifier.' }
}

function Assert-SwaTarget {
  param($Target)
  Assert-SwaFields $Target $targetFields
  Assert-SwaText $Target.siteResourceId '\A/subscriptions/[0-9a-f-]{36}/resourceGroups/[a-zA-Z0-9._()-]{1,90}/providers/Microsoft\.Web/staticSites/[a-zA-Z0-9-]{1,60}\z'
  foreach ($field in 'tenantId', 'applicationClientId', 'federatedIdentityClientId') {
    Assert-SwaText $Target[$field] '\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z'
    if ([guid]$Target[$field] -eq [guid]::Empty) { throw 'Invalid SWA publication target.' }
  }
  Assert-SwaText $Target.solutionEnvironmentId '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z'
  Assert-SwaText $Target.environment '\Aproduction\z'
  if ($Target.applicationClientId -ceq $Target.federatedIdentityClientId) {
    throw 'Invalid SWA publication target.'
  }
}

function Assert-SwaSameTarget {
  param($Actual, $Expected)
  Assert-SwaTarget $Actual
  foreach ($field in $targetFields) {
    if ($Actual[$field] -cne $Expected[$field]) { throw 'The SWA publication journal is bound to a different target.' }
  }
}

function Read-SwaRecord {
  param([string]$Path, [string]$ExpectedSha256, [switch]$Private)
  $info = Get-Item -LiteralPath $Path -Force
  if ($info -isnot [IO.FileInfo] -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      $info.Length -lt 2 -or $info.Length -gt 16384 -or ($Private -and [IO.File]::GetUnixFileMode($info.FullName) -ne $privateFile)) {
    throw 'Invalid SWA publication record file.'
  }
  $bytes = [IO.File]::ReadAllBytes($info.FullName)
  if ($bytes.Length -lt 2 -or $bytes.Length -gt 16384 -or ($ExpectedSha256 -and
      [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -ine $ExpectedSha256)) {
    throw 'The SWA publication record did not match the approved evidence.'
  }
  try {
    $text = [Text.UTF8Encoding]::new($false, $true).GetString($bytes)
    $options = [Text.Json.JsonDocumentOptions]@{ MaxDepth = 12; AllowDuplicateProperties = $false }
    ([Text.Json.JsonDocument]::Parse([string]$text, $options)).Dispose()
    ConvertFrom-Json -InputObject $text -AsHashtable -NoEnumerate -DateKind String -Depth 12
  }
  catch {
    throw 'Invalid SWA publication record JSON.'
  }
}

function Write-SwaPublicationState {
  param($Store, $State)
  $tempPath = Join-Path $Store.Directory ('.publication-' + [guid]::NewGuid().ToString('N'))
  $options = [IO.FileStreamOptions]@{
    Mode = [IO.FileMode]::CreateNew
    Access = [IO.FileAccess]::Write
    Share = [IO.FileShare]::None
    UnixCreateMode = $privateFile
  }
  try {
    $file = [IO.File]::Open($tempPath, $options)
    try {
      $bytes = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $State -Depth 12 -Compress))
      $file.Write($bytes)
      $file.Flush($true)
    }
    finally { $file.Dispose() }

    [IO.File]::Move($tempPath, $Store.StatePath, $true)
    & $Store.Sync -f -- $Store.Directory
    if ($LASTEXITCODE -ne 0) { throw 'Could not flush the durable SWA publication journal.' }
  }
  finally { [IO.File]::Delete($tempPath) }
}

function Open-SwaPublicationStore {
  param([string]$StateDirectory, [string]$AuthorityPath, [string]$AuthoritySha256, [switch]$Initialize)
  if (-not [IO.Path]::IsPathFullyQualified($StateDirectory)) {
    throw 'SWA requires an absolute path to its authoritative publication state directory.'
  }
  $directory = Get-Item -LiteralPath $StateDirectory -Force
  if ($directory -isnot [IO.DirectoryInfo] -or ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
      [IO.File]::GetUnixFileMode($directory.FullName) -ne $privateDirectory) {
    throw 'SWA requires an existing private publication state directory with mode 0700.'
  }
  Assert-SwaText $AuthoritySha256 $hashPattern
  $authority = Read-SwaRecord $AuthorityPath $AuthoritySha256
  Assert-SwaFields $authority @('schemaVersion', 'stateDirectory', 'target', 'observationReference', 'empty', 'settled')
  Assert-SwaText $authority.schemaVersion '\A1\.0\z'
  Assert-SwaText $authority.observationReference $idPattern
  Assert-SwaTarget $authority.target
  if ($authority.stateDirectory -isnot [string] -or $authority.stateDirectory -cne $directory.FullName -or
      $authority.empty -isnot [bool] -or -not $authority.empty -or $authority.settled -isnot [bool] -or -not $authority.settled) {
    throw 'SWA authority must bind the exact canonical state directory and an independently observed empty, settled site.'
  }
  $statePath = Join-Path $directory.FullName 'publication.json'
  $lockPath = Join-Path $directory.FullName 'publication.lock'
  $sync = (Get-Command sync -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
  $lock = $null
  try {
    if ($Initialize) {
      if ((Test-Path -LiteralPath $lockPath) -or (Test-Path -LiteralPath $statePath)) {
        throw 'SWA publication state already exists or requires repair. Initialization cannot replace it.'
      }
      $options = [IO.FileStreamOptions]@{
        Mode = [IO.FileMode]::CreateNew
        Access = [IO.FileAccess]::ReadWrite
        Share = [IO.FileShare]::None
        UnixCreateMode = $privateFile
      }
      try { $lock = [IO.File]::Open($lockPath, $options) }
      catch [IO.IOException] { throw 'Could not initialize a new SWA publication lock.' }
    }
    elseif (-not (Test-Path -LiteralPath $lockPath)) {
      throw 'The SWA authority has no publication lock. Use the offline initializer for a new site or recover its original state.'
    }

    $info = Get-Item -LiteralPath $lockPath -Force
    if ($info -isnot [IO.FileInfo] -or ($info.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
        [IO.File]::GetUnixFileMode($info.FullName) -ne $privateFile) {
      throw 'Invalid SWA publication lock file.'
    }
    $store = @{
      Directory = $directory.FullName; StatePath = $statePath; Sync = $sync; Lock = $lock
      Authority = $authority; AuthoritySha256 = $AuthoritySha256
    }
    if ($null -eq $lock) {
      try { $lock = [IO.File]::Open($lockPath, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None) }
      catch [IO.IOException] { throw 'SWA publication state is locked by another process or cannot be opened.' }
      $store.Lock = $lock
    }
    else {
      Write-SwaPublicationState $store ([ordered]@{
        schemaVersion = '1.0'; target = $authority.target; authoritySha256 = $AuthoritySha256
        active = $null; attempt = $null; lastReconciliationSha256 = $null
      })
    }
    $store
  }
  catch {
    if ($null -ne $lock) { $lock.Dispose() }
    throw
  }
}

function Read-SwaPublicationState {
  param($Store)
  $state = Read-SwaRecord $Store.StatePath -Private
  Assert-SwaFields $state @('schemaVersion', 'target', 'authoritySha256', 'active', 'attempt', 'lastReconciliationSha256')
  if ($state.schemaVersion -isnot [string] -or $state.schemaVersion -cne '1.0') { throw 'Unknown SWA publication journal schema.' }
  Assert-SwaSameTarget $state.target $Store.Authority.target
  Assert-SwaText $state.authoritySha256 $hashPattern
  if ($state.authoritySha256 -cne $Store.AuthoritySha256) { throw 'The SWA journal is bound to different authority evidence.' }
  Assert-SwaActive $state.active
  if ($null -ne $state.lastReconciliationSha256) { Assert-SwaText $state.lastReconciliationSha256 $hashPattern }
  if ($null -ne $state.active -and $null -eq $state.lastReconciliationSha256) {
    throw 'SWA active state has no reconciliation evidence.'
  }
  $attempt = $state.attempt
  if ($null -ne $attempt) {
    Assert-SwaFields $attempt @('status', 'id', 'manifestSha256', 'generation', 'runId', 'retainedManifestSha256')
    Assert-SwaText $attempt.status '\A(?:pending|retry)\z'
    Assert-SwaText $attempt.id '\A[0-9a-f]{32}\z'
    Assert-SwaText $attempt.manifestSha256 $hashPattern
    Assert-SwaText $attempt.runId '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z'
    Assert-SwaGeneration $attempt.generation
    if ($null -ne $attempt.retainedManifestSha256) { Assert-SwaText $attempt.retainedManifestSha256 $hashPattern }
    $expectedGeneration = if ($null -eq $state.active) { 1L } else { $state.active.generation + 1L }
    if ($attempt.generation -ne $expectedGeneration -or
        ($null -ne $attempt.retainedManifestSha256 -and $attempt.generation -lt 3) -or
        ($null -ne $state.active -and $attempt.manifestSha256 -ceq $state.active.manifestSha256) -or
        ($attempt.status -ceq 'retry' -and $null -eq $state.lastReconciliationSha256)) {
      throw 'Invalid SWA publication attempt history.'
    }
  }
  $state
}

function Assert-SwaNextSubmission {
  param($State, $Target, $Manifest, [string]$Digest, $RetainedDigest)
  Assert-SwaTarget $Target
  Assert-SwaSameTarget $State.target $Target
  if ($null -ne $State.attempt -and $State.attempt.status -ceq 'pending') {
    throw 'SWA publication has a pending attempt. Resolve it with separately reviewed reconciliation evidence before submitting again.'
  }
  $previousGeneration = 0L
  $previousDigest = $null
  if ($null -ne $State.active) {
    $previousGeneration = $State.active.generation
    $previousDigest = $State.active.manifestSha256
  }
  Assert-SwaGeneration $Manifest.projection.generation
  Assert-SwaText $Manifest.projection.runId '\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z'
  if ($Manifest.previous.generation -isnot [long]) { throw 'Invalid SWA publication predecessor generation.' }
  if ($null -ne $Manifest.previous.artifactSha256) { Assert-SwaText $Manifest.previous.artifactSha256 $hashPattern }
  if ($Manifest.projection.generation -ne ($previousGeneration + 1L) -or
      $Manifest.previous.generation -ne $previousGeneration -or $Manifest.previous.artifactSha256 -cne $previousDigest) {
    throw 'The approved SWA bundle is not the next generation of the reconciled publication.'
  }
  if ($null -ne $State.attempt -and ($State.attempt.manifestSha256 -cne $Digest -or
      $State.attempt.retainedManifestSha256 -cne $RetainedDigest)) {
    throw 'SWA reconciliation authorized a retry of only the exact pending bundle.'
  }
}

function Resolve-SwaPublicationState {
  param($Store, [string]$EvidencePath, [string]$EvidenceSha256)
  $state = Read-SwaPublicationState $Store
  if ($null -eq $state.attempt -or $state.attempt.status -cne 'pending') {
    throw 'There is no pending SWA publication attempt to reconcile.'
  }
  $evidence = Read-SwaRecord $EvidencePath $EvidenceSha256
  Assert-SwaFields $evidence @('schemaVersion', 'target', 'attemptId', 'manifestSha256', 'generation',
    'retainedManifestSha256', 'outcome', 'observationReference', 'settled', 'active')
  Assert-SwaSameTarget $evidence.target $state.target
  Assert-SwaText $evidence.schemaVersion '\A1\.0\z'
  Assert-SwaText $evidence.attemptId '\A[0-9a-f]{32}\z'
  Assert-SwaText $evidence.manifestSha256 $hashPattern
  Assert-SwaGeneration $evidence.generation
  Assert-SwaText $evidence.outcome '\A(?:applied|notApplied)\z'
  Assert-SwaText $evidence.observationReference $idPattern
  Assert-SwaActive $evidence.active
  if ($null -ne $evidence.retainedManifestSha256) { Assert-SwaText $evidence.retainedManifestSha256 $hashPattern }
  if ($evidence.settled -isnot [bool] -or -not $evidence.settled -or
      $evidence.attemptId -cne $state.attempt.id -or $evidence.manifestSha256 -cne $state.attempt.manifestSha256 -or
      $evidence.retainedManifestSha256 -cne $state.attempt.retainedManifestSha256 -or
      $evidence.generation -ne $state.attempt.generation) {
    throw 'SWA reconciliation does not identify the exact settled pending attempt.'
  }

  if ($evidence.outcome -ceq 'applied') {
    if ($null -eq $evidence.active -or $evidence.active.manifestSha256 -cne $state.attempt.manifestSha256 -or
        $evidence.active.generation -ne $state.attempt.generation -or
        ($null -ne $state.active -and $evidence.active.deploymentId -ieq $state.active.deploymentId)) {
      throw 'Applied SWA reconciliation requires the exact bundle and a new deployment identifier.'
    }
    $state.active = $evidence.active
    $state.attempt = $null
  }
  else {
    if (($null -eq $evidence.active) -ne ($null -eq $state.active) -or ($null -ne $state.active -and
        ($evidence.active.generation -ne $state.active.generation -or
         $evidence.active.manifestSha256 -cne $state.active.manifestSha256 -or
         $evidence.active.deploymentId -cne $state.active.deploymentId))) {
      throw 'Not-applied SWA reconciliation requires the exact unchanged active deployment.'
    }
    $state.attempt.status = 'retry'
  }
  $state.lastReconciliationSha256 = $EvidenceSha256
  Write-SwaPublicationState $Store $state
  [pscustomobject]@{ State = 'Reconciled'; Outcome = $evidence.outcome; AttemptId = $evidence.attemptId; EvidenceSha256 = $EvidenceSha256 }
}

Export-ModuleMember -Function Open-SwaPublicationStore, Read-SwaPublicationState, Write-SwaPublicationState,
  Assert-SwaNextSubmission, Resolve-SwaPublicationState
