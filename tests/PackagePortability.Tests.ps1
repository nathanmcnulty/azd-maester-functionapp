Describe 'Function deployment ZIP portability' -Skip:$IsWindows {
  It 'preserves <Plan> archive permissions and executable bits in a private workspace' -ForEach @(
    @{ Plan = 'FC1'; FileMode = 0x1A4; ExecutableMode = 0x1ED }
    @{ Plan = 'B1'; FileMode = 0x180; ExecutableMode = 0x1C0 }
  ) {
    $repo = Split-Path $PSScriptRoot -Parent
    $caseRoot = Join-Path $TestDrive $Plan
    $scripts = Join-Path $caseRoot 'scripts'
    $src = Join-Path $caseRoot 'src'
    $null = New-Item -ItemType Directory -Path $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $src -Recurse
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/New-MaesterFunctionPackage.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/Write-FunctionPackageZip.ps1') -Destination $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'scripts/Set-FunctionFlexArchivePermissions.ps1') -Destination $scripts
    # The ZIP mode regression needs no module downloads.
    'param($LockPath, $DestinationRoot, $PackageNames)' |
      Set-Content -LiteralPath (Join-Path $scripts 'Install-LockedModules.ps1')

    $ownerReadWrite = [IO.UnixFileMode]::UserRead -bor [IO.UnixFileMode]::UserWrite
    Get-ChildItem -LiteralPath $src -Recurse -File -Force | ForEach-Object {
      [IO.File]::SetUnixFileMode($_.FullName, $ownerReadWrite)
    }

    $executable = 'MaesterTimerTrigger/run.ps1'
    [IO.File]::SetUnixFileMode((Join-Path $src $executable), ($ownerReadWrite -bor [IO.UnixFileMode]::UserExecute))
    $package = & (Join-Path $scripts 'New-MaesterFunctionPackage.ps1') -TemporaryRoot $caseRoot -Plan $Plan
    $zip = [IO.Compression.ZipFile]::OpenRead($package.Path)
    try {
      $hostEntry = $zip.GetEntry('host.json')
      $hostEntry | Should -Not -BeNullOrEmpty
      (($hostEntry.ExternalAttributes -shr 16) -band 0xFFF) | Should -Be $FileMode
      foreach ($entry in $zip.Entries) {
        if ($entry.Name) {
          $expected = if ($entry.FullName -ceq $executable) { $ExecutableMode } else { $FileMode }
          (($entry.ExternalAttributes -shr 16) -band 0xFFF) | Should -Be $expected -Because $entry.FullName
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
