Describe 'Function deployment ZIP portability' -Skip:$IsWindows {
  It 'publishes readable member modes from restrictive producer files in a private workspace' {
    $repo = Split-Path $PSScriptRoot -Parent
    $scripts = Join-Path $TestDrive 'scripts'
    $src = Join-Path $TestDrive 'src'
    $null = New-Item -ItemType Directory -Path $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $src -Recurse
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/New-MaesterFunctionPackage.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/Write-FunctionPackageZip.ps1') -Destination $scripts
    # The ZIP mode regression needs no module downloads.
    'param($LockPath, $DestinationRoot, $PackageNames)' |
      Set-Content -LiteralPath (Join-Path $scripts 'Install-LockedModules.ps1')

    $ownerReadWrite = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
    Get-ChildItem -LiteralPath $src -Recurse -File -Force | ForEach-Object {
      [IO.File]::SetUnixFileMode($_.FullName, $ownerReadWrite)
    }

    $package = & (Join-Path $scripts 'New-MaesterFunctionPackage.ps1') -TemporaryRoot $TestDrive
    $zip = [IO.Compression.ZipFile]::OpenRead($package.Path)
    try {
      $hostEntry = $zip.GetEntry('host.json')
      $hostEntry | Should -Not -BeNullOrEmpty
      (($hostEntry.ExternalAttributes -shr 16) -band 0xFFF) | Should -Be 0x1A4
      foreach ($entry in $zip.Entries) {
        if ($entry.Name) {
          (($entry.ExternalAttributes -shr 16) -band 0xFFF) | Should -Be 0x1A4 -Because $entry.FullName
        }
      }
      [IO.File]::GetUnixFileMode($package.Path) | Should -Be $ownerReadWrite
      [IO.File]::GetUnixFileMode($package.Workspace) |
        Should -Be ($ownerReadWrite -bor [IO.UnixFileMode]::UserExecute)
      [IO.File]::GetUnixFileMode((Join-Path $src 'host.json')) | Should -Be $ownerReadWrite
    }
    finally {
      $zip.Dispose()
    }
  }
}
