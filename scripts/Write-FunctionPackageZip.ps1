#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$StagingPath,
  [Parameter(Mandatory)][IO.FileStream]$Stream,
  [Parameter(Mandatory)][ValidateSet('FC1', 'B1')][string]$Plan
)

Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($StagingPath, $Stream)
if ($Plan -eq 'FC1' -and ($IsLinux -or $IsMacOS)) {
  . (Join-Path $PSScriptRoot 'Set-FunctionFlexArchivePermissions.ps1')
  Set-FunctionFlexArchivePermissions -Stream $Stream
}
