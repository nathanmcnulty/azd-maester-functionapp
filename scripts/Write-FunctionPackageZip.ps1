#Requires -Version 7.6
[CmdletBinding(DefaultParameterSetName = 'Archive')]
param(
  [Parameter(Mandatory, ParameterSetName = 'Source')][string]$SourcePath,
  [Parameter(Mandatory, ParameterSetName = 'Archive')][string]$StagingPath,
  [Parameter(Mandatory, ParameterSetName = 'Archive')][IO.FileStream]$Stream,
  [Parameter(Mandatory, ParameterSetName = 'Archive')][ValidateSet('FC1', 'B1')][string]$Plan
)

# Reject linked inputs before copying or rewriting a source tree, and check
# staging again before compression to cover files introduced by the installer.
$root = Get-Item -LiteralPath $(if ($SourcePath) { $SourcePath } else { $StagingPath }) -Force -ErrorAction Stop
if (-not $root.PSIsContainer -or ($root.Attributes -band [IO.FileAttributes]::ReparsePoint) -or
    (Get-ChildItem -LiteralPath $root.FullName -Recurse -Force -ErrorAction Stop |
      Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint } | Select-Object -First 1)) {
  throw 'Function package input directories cannot contain symbolic links or reparse points.'
}
if ($PSCmdlet.ParameterSetName -eq 'Source') { return }

Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($StagingPath, $Stream)
if ($Plan -eq 'FC1' -and ($IsLinux -or $IsMacOS)) {
  . (Join-Path $PSScriptRoot 'Set-FunctionFlexArchivePermissions.ps1')
  Set-FunctionFlexArchivePermissions -Stream $Stream
}
