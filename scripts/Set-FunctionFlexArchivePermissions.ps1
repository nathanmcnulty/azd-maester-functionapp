#Requires -Version 7.6

function Set-FunctionFlexArchivePermissions {
  [CmdletBinding(DefaultParameterSetName = 'Path')]
  param(
    [Parameter(Mandatory, ParameterSetName = 'Path')][string]$Path,
    [Parameter(Mandatory, ParameterSetName = 'Stream')][IO.Stream]$Stream
  )

  # Flex mounts the ZIP under another identity. Make the archive entries readable
  # while preserving source and staging permissions.
  $archive = if ($PSCmdlet.ParameterSetName -eq 'Stream') {
    [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Update, $true)
  }
  else {
    [IO.Compression.ZipFile]::Open($Path, [IO.Compression.ZipArchiveMode]::Update)
  }
  try {
    foreach ($entry in $archive.Entries) {
      $mode = $entry.ExternalAttributes -shr 16
      $permissions = [IO.UnixFileMode]'GroupRead,OtherRead'
      if ($entry.FullName.EndsWith('/') -or ($mode -band [int][IO.UnixFileMode]::UserExecute)) {
        $permissions = $permissions -bor [IO.UnixFileMode]'GroupExecute,OtherExecute'
      }
      $entry.ExternalAttributes = $entry.ExternalAttributes -bor ([int]$permissions -shl 16)
    }
  } finally {
    $archive.Dispose()
  }
}
