Describe 'Function package directory boundaries' {
  It 'rejects a <Mode> directory link without writing archive content' -ForEach @(
    @{ Mode = 'Source' }, @{ Mode = 'Archive' }
  ) {
    $writer = Join-Path $PSScriptRoot '../scripts/Write-FunctionPackageZip.ps1'
    $outside = Join-Path $TestDrive "$Mode-target"
    $link = Join-Path $TestDrive "$Mode-link"
    $null = New-Item -ItemType Directory -Path $outside
    Set-Content -LiteralPath (Join-Path $outside 'fixture.txt') -Value 'Synthetic content'
    $linkType = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $linkType -Path $link -Target $outside

    if ($Mode -eq 'Source') {
      { & $writer -SourcePath $link } | Should -Throw '*symbolic links or reparse points*'
    }
    else {
      $stream = [IO.File]::OpenWrite((Join-Path $TestDrive 'linked-stage.zip'))
      try {
        { & $writer -StagingPath $link -Stream $stream -Plan FC1 } | Should -Throw '*symbolic links or reparse points*'
        $stream.Length | Should -Be 0
      }
      finally { $stream.Dispose() }
    }
  }
}

Describe 'Direct Function viewer package inputs' {
  BeforeEach {
    $repo = Split-Path $PSScriptRoot -Parent
    $root = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
    $scripts = Join-Path $root 'scripts'
    $viewer = Join-Path $root 'viewer/vendor/Azd.MaesterCaddyViewer/scripts'
    $null = New-Item -ItemType Directory -Path $scripts, $viewer -Force
    Copy-Item "$repo/src" $root -Recurse
    Copy-Item "$repo/azd-components.lock.json" $root
    foreach ($fixtureFile in 'Maester.ViewerContent.psm1','Maester.ViewerProjection.psm1') {
      Copy-Item "$repo/viewer/vendor/Azd.MaesterCaddyViewer/scripts/$fixtureFile" $viewer
    }
    foreach ($fixtureFile in 'New-FunctionPackage.ps1','Write-FunctionPackageZip.ps1','Set-FunctionFlexArchivePermissions.ps1') {
      Copy-Item "$repo/scripts/$fixtureFile" $scripts
    }
    $installer = Join-Path $scripts 'Install-LockedModules.ps1'
    "throw 'Unexpected module installation.'" | Set-Content $installer
    $builder = Join-Path $scripts 'New-FunctionPackage.ps1'
    $zip = Join-Path $root 'direct.zip'
  }

  It 'rejects a linked <_> ancestor even with identical target bytes' -ForEach @(
    'viewer', 'viewer/vendor', 'viewer/vendor/Azd.MaesterCaddyViewer', 'viewer/vendor/Azd.MaesterCaddyViewer/scripts'
  ) {
    $path = Join-Path $root $_
    $target = Join-Path $root 'outside'
    Move-Item -LiteralPath $path -Destination $target
    $type = if ($IsWindows) { 'Junction' } else { 'SymbolicLink' }
    $null = New-Item -ItemType $type -Path $path -Target $target
    { & $builder -ZipPath $zip } | Should -Throw '*ordinary directory in Function viewer path*'
    $zip | Should -Not -Exist
  }

  It 'rejects <Kind> on <Name> before installing packages' -ForEach @(
    foreach ($name in 'Maester.ViewerProjection.psm1','Maester.ViewerContent.psm1','azd-components.lock.json') {
      @{ Name = $name; Kind = 'HardLink' }
      if (-not $IsWindows) { @{ Name = $name; Kind = 'SymbolicLink' } }
    }
  ) {
    $path = if ($Name.EndsWith('.json')) { Join-Path $root $Name } else { Join-Path $viewer $Name }
    $target = Join-Path $root 'outside'
    Move-Item -LiteralPath $path -Destination $target
    $null = New-Item -ItemType $Kind -Path $path -Target $target
    { & $builder -ZipPath $zip } | Should -Throw '*ordinary unlinked Function viewer file*'
    $zip | Should -Not -Exist
  }

  It 'rejects a modified <_> before installing packages' -ForEach @('Maester.ViewerContent.psm1','Maester.ViewerProjection.psm1') {
    Add-Content -LiteralPath (Join-Path $viewer $_) -Value '# fixture'
    { & $builder -ZipPath $zip } | Should -Throw '*Mismatched locked Function viewer module*'
    $zip | Should -Not -Exist
  }

  It 'rejects a duplicate pin even with the expected hash' {
    $lock = Join-Path $root 'azd-components.lock.json'
    $manifest = Get-Content $lock -Raw | ConvertFrom-Json
    $component = $manifest.components | Where-Object id -CEQ 'maester-caddy-viewer'
    $component.files += @($component.files | Where-Object target -CLike '*/Maester.ViewerContent.psm1')
    $manifest | ConvertTo-Json -Depth 10 | Set-Content $lock
    { & $builder -ZipPath $zip } | Should -Throw '*Expected one SHA-256 pin*'
    $zip | Should -Not -Exist
  }

  It 'rejects <Change> in staging before creating the ZIP' -ForEach @(
    @{ Change = 'altered bytes'; Expected = '*Mismatched staged Function viewer module*' }
    @{ Change = 'additional files'; Expected = '*Unexpected staged Function viewer files*' }
    @{ Change = 'a hard link'; Expected = '*ordinary unlinked Function viewer file*' }
  ) {
    @'
param($DestinationRoot)
$stage = Split-Path $DestinationRoot -Parent
$file = "$stage/MaesterViewer/vendor/Maester.ViewerProjection.psm1"
switch ($Change) {
  'altered bytes' { Add-Content $file '# staged fixture' }
  'additional files' { Set-Content "$file.extra" '# extra' }
  'a hard link' { $null = New-Item -ItemType HardLink -Path "$stage/linked" -Target $file }
}
'@ | Set-Content $installer
    { & $builder -ZipPath $zip -Plan B1 } | Should -Throw $Expected
    $zip | Should -Not -Exist
  }
}
