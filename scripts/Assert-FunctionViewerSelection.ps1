#Requires -Version 7.6
[CmdletBinding()]
param(
  [switch]$IncludeWebApp,
  [switch]$IncludeContainerWebApp,
  [switch]$IncludeStaticWebApp,
  [switch]$RejectStaticWebApp,
  [switch]$CheckWizard,
  [switch]$PassThru,
  [hashtable]$AzdValues = @{}
)

$flags = @{
  IncludeWebApp = 'INCLUDE_WEB_APP'
  IncludeContainerWebApp = 'INCLUDE_CONTAINER_WEB_APP'
  IncludeStaticWebApp = 'INCLUDE_STATIC_WEB_APP'
}

if ($CheckWizard) {
  # The shared wizard reads and writes the active environment without -e.
  # Its best-effort reader returns an empty map on errors, which is unsafe here.
  try {
    $saved = & azd env get-values --output json 2>$null | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
    if ($LASTEXITCODE -ne 0 -or $saved -isnot [hashtable] -or $saved['AZURE_ENV_NAME'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($saved['AZURE_ENV_NAME']) -or
        ($env:AZURE_ENV_NAME -and -not [string]::Equals($saved['AZURE_ENV_NAME'], $env:AZURE_ENV_NAME, [StringComparison]::Ordinal))) {
      throw 'Unexpected active environment.'
    }
    foreach ($name in $flags.Values) {
      if ($saved.ContainsKey($name) -and $saved[$name] -isnot [string]) { throw 'Expected a string viewer setting.' }
    }
    $AzdValues = $saved
  }
  catch { throw 'Cannot verify viewer choices for the active azd environment.' }
}

function Test-ViewerFlag([string]$Name, $Value) {
  if ($null -eq $Value) { return $false }
  if ($Value -is [string]) {
    if ($Value.Length -eq 0 -or $Value.Equals('false', [StringComparison]::OrdinalIgnoreCase)) { return $false }
    if ($Value.Equals('true', [StringComparison]::OrdinalIgnoreCase)) { return $true }
  }
  throw "Invalid boolean for $Name."
}

$enabled = @(
  foreach ($flag in $flags.Keys) {
    $name = $flags[$flag]
    if ($PSBoundParameters.ContainsKey($flag)) { $value = [string][bool]$PSBoundParameters[$flag] }
    elseif ($AzdValues.ContainsKey($name)) { $value = $AzdValues[$name] }
    else { $value = [Environment]::GetEnvironmentVariable($name) }
    $selected = Test-ViewerFlag $name $value
    # A saved false must not mask a different viewer enabled in the process.
    if ($CheckWizard -and (Test-ViewerFlag $name ([Environment]::GetEnvironmentVariable($name)))) {
      $selected = $true
    }
    if ($selected) { $name }
  }
)
if ($enabled.Count -gt 1) { throw 'Choose only one of IncludeWebApp, IncludeContainerWebApp, or IncludeStaticWebApp.' }

if ($RejectStaticWebApp -and 'INCLUDE_STATIC_WEB_APP' -cin $enabled) {
  throw 'Function App SWA publication requires the separate trusted publisher. Disable INCLUDE_STATIC_WEB_APP before azd provision.'
}

if ($PassThru) { $enabled }
