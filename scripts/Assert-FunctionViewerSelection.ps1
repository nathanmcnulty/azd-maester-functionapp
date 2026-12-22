#Requires -Version 7.6
[CmdletBinding()]
param(
  [switch]$IncludeWebApp,
  [switch]$IncludeContainerWebApp,
  [switch]$IncludeStaticWebApp,
  [switch]$RejectStaticWebApp,
  [hashtable]$AzdValues = @{}
)

$flags = @{
  IncludeWebApp = 'INCLUDE_WEB_APP'
  IncludeContainerWebApp = 'INCLUDE_CONTAINER_WEB_APP'
  IncludeStaticWebApp = 'INCLUDE_STATIC_WEB_APP'
}
$enabled = @(
  foreach ($flag in $flags.Keys) {
    $name = $flags[$flag]
    if ($PSBoundParameters.ContainsKey($flag)) { $value = [string][bool]$PSBoundParameters[$flag] }
    elseif ($AzdValues.ContainsKey($name)) { $value = $AzdValues[$name] }
    else { $value = [Environment]::GetEnvironmentVariable($name) }
    if ($null -eq $value -or ($value -is [string] -and $value -iin '', 'false')) { continue }
    if ($value -isnot [string]) { throw "Invalid boolean for $name." }
    if ($value -ine 'true') { throw "Invalid boolean for $name." }
    $name
  }
)
if ($enabled.Count -gt 1) { throw 'Choose only one of IncludeWebApp, IncludeContainerWebApp, or IncludeStaticWebApp.' }

if ($RejectStaticWebApp -and 'INCLUDE_STATIC_WEB_APP' -cin $enabled) {
  throw 'Function App SWA publication requires the separate trusted publisher. Disable INCLUDE_STATIC_WEB_APP before azd provision.'
}
