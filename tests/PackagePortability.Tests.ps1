Describe 'Function deployment ZIP portability' -Skip:$IsWindows {
  It 'preserves <Plan> archive permissions and executable bits in a private workspace' -ForEach @(
    @{ Plan = 'FC1'; FileMode = 0x1A4; ExecutableMode = 0x1ED }
    @{ Plan = 'B1'; FileMode = 0x1A4; ExecutableMode = 0x1ED }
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

Describe 'Function package source boundary' -Skip:$IsWindows {
  It 'rejects a linked host file before copying, rewriting, or installing modules' {
    $repo = Split-Path $PSScriptRoot -Parent
    $root = Join-Path $TestDrive 'linked-source'
    $scripts = Join-Path $root 'scripts'
    $src = Join-Path $root 'src'
    $null = New-Item -ItemType Directory -Path $scripts
    Copy-Item -LiteralPath (Join-Path $repo 'src') -Destination $src -Recurse
    foreach ($name in 'New-FunctionPackage.ps1', 'Write-FunctionPackageZip.ps1', 'Set-FunctionFlexArchivePermissions.ps1') {
      Copy-Item -LiteralPath (Join-Path $repo "scripts/$name") -Destination $scripts
    }
    "throw 'Module installer should not be reached.'" | Set-Content (Join-Path $scripts 'Install-LockedModules.ps1')
    $external = Join-Path $root 'outside.json'
    $hostPath = Join-Path $src 'host.json'
    Copy-Item $hostPath $external
    $original = (Get-FileHash $external).Hash
    Remove-Item -LiteralPath $hostPath
    $null = New-Item -ItemType SymbolicLink -Path $hostPath -Target $external
    $zip = Join-Path $root 'function.zip'

    { & "$scripts/New-FunctionPackage.ps1" -ZipPath $zip -Plan B1 } | Should -Throw '*symbolic links or reparse points*'
    (Get-FileHash $external).Hash | Should -Be $original
    $zip | Should -Not -Exist
  }

  It 'rejects a link introduced in the staged module tree before writing ZIP bytes' {
    $writer = Join-Path $PSScriptRoot '../scripts/Write-FunctionPackageZip.ps1'
    $stage = Join-Path $TestDrive 'stage'
    $null = New-Item -ItemType Directory -Path $stage
    $external = Join-Path $TestDrive 'synthetic.txt'
    Set-Content $external 'synthetic fixture'
    $null = New-Item -ItemType SymbolicLink -Path (Join-Path $stage 'linked.txt') -Target $external
    $stream = [IO.File]::OpenWrite((Join-Path $TestDrive 'staged.zip'))
    try {
      { & $writer -StagingPath $stage -Stream $stream -Plan B1 } | Should -Throw '*symbolic links or reparse points*'
      $stream.Length | Should -Be 0
    }
    finally { $stream.Dispose() }
  }
}

Describe 'Function ZIP mode normalization' -Skip:$IsWindows {
  It 'removes special and shared write bits without changing staging on <_>' -ForEach @('FC1','B1') {
    $plan = $_
    $stage = Join-Path $TestDrive "$plan-modes"
    $null = New-Item -ItemType Directory -Path "$stage/empty" -Force
    Set-Content "$stage/plain" 'plain'
    Set-Content "$stage/run" 'run'
    [IO.File]::SetUnixFileMode("$stage/plain", [IO.UnixFileMode]0x1BF) # 0677, no owner execute
    [IO.File]::SetUnixFileMode("$stage/run", [IO.UnixFileMode]0x3FF) # 01777
    $stream = [IO.File]::Open("$TestDrive/$plan-modes.zip", 'CreateNew', 'ReadWrite')
    try {
      & "$PSScriptRoot/../scripts/Write-FunctionPackageZip.ps1" -StagingPath $stage -Stream $stream -Plan $plan
      $stream.Position = 0
      $archive = [IO.Compression.ZipArchive]::new($stream, 'Read', $true)
      try {
        foreach ($name in 'plain','run','empty/') {
          $expected = if ($name -eq 'plain') { 0x81A4 } elseif ($name -eq 'run') { 0x81ED } else { 0x41ED }
          (($archive.GetEntry($name).ExternalAttributes -shr 16) -band 0xffff) | Should -Be $expected
        }
      }
      finally { $archive.Dispose() }
    }
    finally { $stream.Dispose() }
    [int][IO.File]::GetUnixFileMode("$stage/plain") | Should -Be 0x1BF
    [int][IO.File]::GetUnixFileMode("$stage/run") | Should -Be 0x3FF
  }
}
