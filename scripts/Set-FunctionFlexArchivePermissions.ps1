#Requires -Version 7.6

function Set-FunctionFlexArchivePermissions {
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream
  )

  # Both Linux plans need readable entries independent of the builder's umask.
  # Normalize only ZIP metadata, leaving the workspace and ZIP file private.
  $archive = if ($PSCmdlet.ParameterSetName -eq 'Stream') {
    [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Update, $true)
  }
  else {
    [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Update)
  }
  try {
    foreach ($entry in $archive.Entries) {
      $mode = $entry.ExternalAttributes -shr 16
      $permissions = 0x1A4 # 0644
      if ($entry.FullName.EndsWith('/') -or ($mode -band [int][IO.UnixFileMode]::UserExecute)) {
        $permissions = 0x1ED # 0755
      }
      # Replace all permission and special bits. Keep file type and DOS attributes.
      $entry.ExternalAttributes = ($entry.ExternalAttributes -band 0xF000FFFF) -bor ($permissions -shl 16)
    }
  } finally {
    $archive.Dispose()
  }
}
