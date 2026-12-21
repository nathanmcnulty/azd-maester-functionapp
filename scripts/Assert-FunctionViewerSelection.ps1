#Requires -Version 7.6
[CmdletBinding()]
param(
  [switch]$IncludeWebApp,
  [switch]$IncludeContainerWebApp,
  [switch]$IncludeStaticWebApp,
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
    $value = if ($PSBoundParameters.ContainsKey($flag)) { [string][bool]$PSBoundParameters[$flag] }
      elseif ($AzdValues.ContainsKey($name)) { [string]$AzdValues[$name] }
      else { [Environment]::GetEnvironmentVariable($name) }
    if ([string]::IsNullOrEmpty($value) -or $value -ieq 'false') { continue }
    if ($value -ine 'true') { throw "Invalid boolean for $name." }
    $name
  }
)
if ($enabled.Count -gt 1) { throw 'Choose only one of IncludeWebApp, IncludeContainerWebApp, or IncludeStaticWebApp.' }
