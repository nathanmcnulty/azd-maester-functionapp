#Requires -Version 7.6
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$StagingPath,
  [Parameter(Mandatory)][IO.FileStream]$Stream
)

Add-Type -AssemblyName System.IO.Compression.FileSystem
[IO.Compression.ZipFile]::CreateFromDirectory($StagingPath, $Stream)
if (-not $IsWindows) {
  $archive = [IO.Compression.ZipArchive]::new($Stream, [IO.Compression.ZipArchiveMode]::Update, $true)
  try {
    # Flex extracts these modes. Record regular 0644 files while keeping staging private.
    foreach ($entry in $archive.Entries) {
      if ($entry.Name) {
        $entry.ExternalAttributes = ($entry.ExternalAttributes -band 0xFFFF) -bor 0x81A40000
      }
    }
  }
  finally { $archive.Dispose() }
}
