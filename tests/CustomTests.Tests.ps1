Describe 'Function custom assessment diagnostics' -Skip:(-not $IsLinux) {
  BeforeAll {
    Import-Module (Join-Path (Split-Path $PSScriptRoot -Parent) 'src/Maester.CustomTests.psm1') -Force
  }

  It 'reports the expected result for <Case>' -ForEach @(
    @{ Case = 'currentVersion'; Change = { param($result) $result.CurrentVersion = 'private marker' } }
    @{ Case = 'endOfJson'; Change = { param($result) $result.EndOfJson = 'private marker' } }
    @{ Case = 'testsEmpty'; Change = { param($result) $result.Tests = @() } }
    @{ Case = 'totalCount'; Change = { param($result) $result.TotalCount = 2 } }
    @{ Case = 'errorCount'; Change = { param($result) $result.ErrorCount = 1 } }
    @{ Case = 'rowStatus'; Change = { param($result) $result.Tests[0].Result = 'private marker' } }
    @{ Case = 'junitRoot'; Change = { param($result, $xml) $xml.Replace('<testsuites', '<private') } }
    @{ Case = 'junitErrors'; Change = { param($result, $xml) $xml.Replace('errors="0"', 'errors="1"') }
       Diagnostic = 'custom.junitDiagnostic state=positive errors=1 discoveryCases=0 nonDiscoveryErrors=1 eidsca=0 caWhatIf=0 entraRecommendations=0 entraConnect=0 defenderMdi=0 aiAgent=0 xspm=0 custom=0 other=0' }
    @{ Case = 'junitErrors missing'; Change = { param($result, $xml) $xml.Replace('errors="0"', '') }
       Diagnostic = 'custom.junitDiagnostic state=missing' }
    @{ Case = 'junitErrors invalid'; Change = { param($result, $xml) $xml.Replace('errors="0"', 'errors="private marker"') }
       Diagnostic = 'custom.junitDiagnostic state=invalid' }
    @{ Case = 'junitTestCount'; Change = { param($result, $xml) $xml.Replace('tests="1"', 'tests="2"') } }
    @{ Case = 'valid assessment'; Change = {} }
  ) {
    $folder = (Get-Item -LiteralPath $TestDrive).FullName
    $report = Join-Path $folder 'report.html'
    $junit = Join-Path $folder 'pester.xml'
    Set-Content -LiteralPath $report -Value '<html>fixture</html>'
    $result = [pscustomobject]@{
      CurrentVersion = '2.2.0'; EndOfJson = 'EndOfJson'; TotalCount = 1; ErrorCount = 0
      Tests = @([pscustomobject]@{ Result = 'Passed'; ErrorRecord = @() })
      OutputFiles = @{ OutputHtmlFile = $report }
    }
    $validXml = '<testsuites errors="0" tests="1" />'
    $changedXml = & $Change $result $validXml
    Set-Content -LiteralPath $junit -Value ($changedXml ?? $validXml)

    $expected = if ($Case -ceq 'valid assessment') { $report } else { "custom.assessmentInvalid.$(($Case -split ' ')[0])" }
    $actual = @(InModuleScope Maester.CustomTests -Parameters @{ Result = $result; Junit = $junit; Folder = $folder } {
      try { Assert-FunctionCustomAssessment @($Result) $Junit $Folder }
      catch { $_.Exception.Message }
    } 6>&1)
    $actual[-1] | Should -BeExactly $expected
    $messages = @($actual | Where-Object { $_ -is [Management.Automation.InformationRecord] } | ForEach-Object { [string]$_.MessageData })
    if ($Diagnostic) {
      $messages.Count | Should -Be 1
      $messages[0] | Should -BeExactly $Diagnostic
    } else {
      $messages.Count | Should -Be 0
    }
  }
}

Describe 'Reviewed local custom packages' -Skip:(-not $IsLinux) {
  BeforeAll {
    $repo = Split-Path $PSScriptRoot -Parent
    Import-Module (Join-Path $repo 'src/Maester.CustomTests.psm1') -Force
    $tenant = [guid]'11111111-1111-4111-8111-111111111111'
    $subscription = [guid]'22222222-2222-4222-8222-222222222222'
    function New-FixturePackage {
      param([string[]]$Gaps = @())
      New-MaesterCustomPackage -SourcePath $source -Destination $destination -PackageId DEMO `
        -SourceRepository https://example.org/reviewed -SourceRevision ('a' * 40) `
        -TenantId $tenant -SubscriptionId $subscription -PermissionGaps $Gaps
    }

    function Update-FixtureManifest {
      param([scriptblock]$Change)
      $manifestPath = Join-Path $destination 'manifest.json'
      $manifest = Get-Content -LiteralPath $manifestPath -Raw | ConvertFrom-Json -AsHashtable
      & $Change $manifest
      $manifest | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $manifestPath
      (Get-FileHash -LiteralPath $manifestPath).Hash.ToLowerInvariant()
    }
  }

  BeforeEach {
    $root = (New-Item -ItemType Directory -Path (Join-Path $TestDrive ([guid]::NewGuid()))).FullName
    $source = (New-Item -ItemType Directory -Path "$root/source").FullName
    $destination = "$root/package"
    $composite = (New-Item -ItemType Directory -Path "$root/tests").FullName
    @'
Describe 'Inert fixture' {
    It 'CUSTOM.DEMO.1: Synthetic arithmetic' { 42 | Should -Be 42 }
}
'@ | Set-Content "$source/Arithmetic.Tests.ps1"
  }

  It 'binds deterministic package bytes to the approved Function manifest digest' {
    $built = New-FixturePackage
    $second = New-MaesterCustomPackage $source "$root/second" DEMO https://example.org/reviewed ('a' * 40) $tenant $subscription
    $second.ManifestSha256 | Should -BeExactly $built.ManifestSha256
    $verified = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $verified.Manifest.Host | Should -BeExactly 'function-app'
    $verified.Manifest.Maester | Should -BeExactly '2.2.0'
    $verified.Manifest.ArchiveSha256 | Should -BeExactly $built.ArchiveSha256
  }

  It 'rejects a wrong manifest pin and changed archive bytes' {
    $built = New-FixturePackage
    { Read-MaesterCustomPackage $destination ('b' * 64) } | Should -Throw '*custom.manifestHashMismatch*'
    Add-Content "$destination/package.zip" 'changed'
    { Read-MaesterCustomPackage $destination $built.ManifestSha256 } | Should -Throw '*custom.archiveMismatch*'
  }

  It 'rejects paths and ID collisions before returning any package' -ForEach @(
    @{ Path = '../Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'dir/%2e%2e/Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'C:/Arithmetic.Tests.ps1'; Failure = 'invalidPath' },
    @{ Path = 'arithmetic.Tests.ps1'; Failure = 'pathCollision' },
    @{ Path = 'Other.Tests.ps1'; Failure = 'invalidTestId' }
  ) {
    $null = New-FixturePackage
    $pin = Update-FixtureManifest {
      param($manifest)
      $original = $manifest.Files[0]
      $manifest.Files += @{ Path = $Path; Length = $original.Length; Sha256 = $original.Sha256; TestIds = $original.TestIds }
    }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw "*custom.$Failure*"
  }

  It 'rejects ZIP members with unexpected names, link attributes or claimed expansion' -ForEach @(
    @{ Entry = '../Arithmetic.Tests.ps1'; Attributes = 0; ExtraBytes = 0; Failure = 'unsafeArchiveEntry' },
    @{ Entry = 'Arithmetic.Tests.ps1'; Attributes = -1577058304; ExtraBytes = 0; Failure = 'unsafeArchiveEntry' },
    @{ Entry = 'Arithmetic.Tests.ps1'; Attributes = 0; ExtraBytes = 2MB; Failure = 'inventoryMismatch' }
  ) {
    $null = New-FixturePackage
    $zipPath = "$destination/package.zip"
    Remove-Item -LiteralPath $zipPath
    $zip = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Create)
    try {
      $item = $zip.CreateEntry($Entry)
      $item.ExternalAttributes = $Attributes
      $inputBytes = [IO.File]::ReadAllBytes("$source/Arithmetic.Tests.ps1")
      $stream = $item.Open()
      try {
        $stream.Write($inputBytes)
        $stream.Write([byte[]]::new($ExtraBytes))
      } finally { $stream.Dispose() }
    } finally { $zip.Dispose() }
    $pin = Update-FixtureManifest {
      param($manifest)
      $manifest.ArchiveLength = (Get-Item -LiteralPath $zipPath).Length
      $manifest.ArchiveSha256 = (Get-FileHash -LiteralPath $zipPath).Hash.ToLowerInvariant()
    }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw "*custom.$Failure*"
  }

  It 'rejects incompatible runtime metadata and a foreign host before discovery' -ForEach @(
    @{ Key = 'Maester'; Value = '2.3.0' },
    @{ Key = 'Pester'; Value = '5.7.1' },
    @{ Key = 'PowerShellMinimum'; Value = '7.4' },
    @{ Key = 'Host'; Value = 'container-app-job' }
  ) {
    $null = New-FixturePackage
    $pin = Update-FixtureManifest { param($manifest) $manifest[$Key] = $Value }
    { Read-MaesterCustomPackage $destination $pin } | Should -Throw '*custom.invalidManifest*'
  }

  It 'rejects a linked input and leaves the destination absent' -ForEach @(
    @{ LinkType = 'SymbolicLink' }, @{ LinkType = 'HardLink' }
  ) {
    $null = New-Item -ItemType $LinkType -Path "$source/linked.ps1" -Target "$source/Arithmetic.Tests.ps1"
    { New-FixturePackage } | Should -Throw '*custom.invalidLocalPath*'
    Test-Path $destination | Should -BeFalse
  }

  It 'records unresolved permission metadata and refuses staging or Function inclusion' {
    $built = New-FixturePackage -Gaps 'Graph Example.Read'
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $package.Manifest.PermissionGaps[0] | Should -BeExactly 'Graph Example.Read'
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.unresolvedPermissions*'
    { & "$repo/scripts/New-MaesterFunctionPackage.ps1" -EnableCustomTests -CustomPackageRoot $destination -CustomManifestSha256 $built.ManifestSha256 } | Should -Throw '*custom.unresolvedPermissions*'
    Test-Path "$composite/Custom" | Should -BeFalse
  }

  It 'rejects built-in collisions and checks for changed bytes before invocation' {
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $builtIn = "$composite/BuiltIn.Tests.ps1"
    'CUSTOM.DEMO.1: collision' | Set-Content $builtIn
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInTestIdCollision*'
    'built-in fixture' | Set-Content $builtIn
    $null = New-Item -ItemType Directory "$composite/custom"
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInPathCollision*'
    Remove-Item "$composite/custom"
    $inventory = Add-MaesterCustomTests $package $composite
    { Assert-MaesterCustomComposite $composite $inventory } | Should -Not -Throw
    'changed' | Set-Content $builtIn
    { Assert-MaesterCustomComposite $composite $inventory } | Should -Throw '*custom.compositeChanged*'
  }

  It 'adds package files beside locked Custom members and accounts only for the package' {
    $locked = (New-Item -ItemType Directory "$composite/Custom/nested" -Force).FullName
    $null = New-Item -ItemType Directory "$source/nested"
    'reviewed helper' | Set-Content "$source/nested/notes.md"
    'upstream readme' | Set-Content "$composite/Custom/README.md"
    "# Locked placeholder case" | Set-Content "$locked/Placeholder.Tests.ps1"
    $hash = (Get-FileHash "$composite/Custom/README.md").Hash
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $inventory = Add-MaesterCustomTests $package $composite
    $inventory['Custom/README.md'] | Should -BeExactly $hash
    Test-Path "$locked/notes.md" | Should -BeTrue
    $packageCase = @{ ScriptBlockFile = "$composite/Custom/Arithmetic.Tests.ps1"; Id = 'CUSTOM.DEMO.1'; Result = 'Passed' }
    $lockedCase = @{ ScriptBlockFile = "$locked/Placeholder.Tests.ps1"; Id = 'LOCKED.1'; Result = 'Passed' }
    $output = [pscustomobject]@{ Tests = @($lockedCase, $packageCase) }
    (Get-MaesterCustomEvidence $package @($output) $composite).ExecutedIds | Should -BeExactly 'CUSTOM.DEMO.1'
    $lockedCase.Id = 'custom.demo.1'
    { Get-MaesterCustomEvidence $package @($output) $composite } | Should -Throw '*custom.resultInventoryMismatch*'
    $lockedCase.Id = 'CUSTOM.DEMO.EXTRA'
    $lockedCase.ScriptBlockFile = $packageCase.ScriptBlockFile
    { Get-MaesterCustomEvidence $package @($output) $composite } | Should -Throw '*custom.resultInventoryMismatch*'
  }

  It 'refuses a locked file or directory overlap before writing package files' -ForEach @(
    @{ LockedPath = 'README.md'; IsDirectory = $false; PackagePath = 'readme.md' },
    @{ LockedPath = 'nested.md'; IsDirectory = $false; PackagePath = 'nested.md/helper.ps1' },
    @{ LockedPath = 'NESTED'; IsDirectory = $true; PackagePath = 'nested/helper.ps1' },
    @{ LockedPath = 'helper.ps1'; IsDirectory = $true; PackagePath = 'helper.ps1' }
  ) {
    $null = New-Item -ItemType Directory "$composite/Custom"
    if ($IsDirectory) { $null = New-Item -ItemType Directory "$composite/Custom/$LockedPath" }
    else { '# locked' | Set-Content "$composite/Custom/$LockedPath" }
    $null = New-Item -ItemType Directory (Split-Path "$source/$PackagePath" -Parent) -Force
    '# package' | Set-Content "$source/$PackagePath"
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    { Add-MaesterCustomTests $package $composite } | Should -Throw '*custom.builtInPathCollision*'
    Test-Path "$composite/Custom/Arithmetic.Tests.ps1" | Should -BeFalse
  }

  It 'requires the exact Graph and Azure tenant and subscription' {
    $built = New-FixturePackage
    $package = Read-MaesterCustomPackage $destination $built.ManifestSha256
    $foreign = '33333333-3333-4333-8333-333333333333'
    { Assert-MaesterCustomTarget $package $tenant $tenant $subscription } | Should -Not -Throw
    { Assert-MaesterCustomTarget $package $foreign $tenant $subscription } | Should -Throw '*custom.targetMismatch*'
    { Assert-MaesterCustomTarget $package $tenant $foreign $subscription } | Should -Throw '*custom.targetMismatch*'
    { Assert-MaesterCustomTarget $package $tenant $tenant $foreign } | Should -Throw '*custom.targetMismatch*'
  }

  It 'requires complete explicit selection before installing any locked modules' {
    $builder = Join-Path $repo 'scripts/New-MaesterFunctionPackage.ps1'
    { & $builder -CustomPackageRoot $destination } | Should -Throw '*explicit -EnableCustomTests*'
    { & $builder -EnableCustomTests } | Should -Throw '*separately reviewed manifest SHA-256*'
    $null = New-FixturePackage
    { & $builder -EnableCustomTests -CustomPackageRoot $destination -CustomManifestSha256 ('b' * 64) } |
      Should -Throw '*custom.manifestHashMismatch*'
  }
}

Describe 'Mixed Maester build refusal through Function wrappers' {
  BeforeAll {
    $sourceRoot = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
    function Connect-AzAccount { $attempts.Auth++; throw 'Unexpected Azure authentication' }
    function Connect-MgGraph { $attempts.Auth++; throw 'Unexpected Graph authentication' }

    function Get-AzAccessToken {
      param([string]$ResourceUrl, [switch]$AsSecureString)
      $attempts.Token++
      [pscustomobject]@{ Token = ConvertTo-SecureString 'fixture-token' -AsPlainText -Force }
    }

    function Invoke-RestMethod {
      [CmdletBinding()]
      param($Method, $Uri, $Headers, $InFile, $ContentType)
      $attempts.Publication++
      $attempts.Uri = $Uri
      $attempts.Body = Get-Content -LiteralPath $InFile -Raw
    }

    function Set-Content {
      param($LiteralPath, [Parameter(ValueFromPipeline)]$Value, $Encoding)
      process {
        $attempts.Receipt++
        Microsoft.PowerShell.Management\Set-Content -LiteralPath $LiteralPath -Value $Value -Encoding $Encoding
      }
    }
  }

  BeforeEach {
    $app = Join-Path $TestDrive ([guid]::NewGuid())
    $null = New-Item -ItemType Directory -Path $app
    Copy-Item -LiteralPath "$sourceRoot/MaesterTimerTrigger", "$sourceRoot/MaesterValidationTrigger" -Destination $app -Recurse
    Copy-Item -LiteralPath "$sourceRoot/Maester.AssessmentHealth.psm1" -Destination $app
    $runner = "$app/MaesterTimerTrigger/Invoke-MaesterRun.ps1"
    $adapter = Join-Path (Split-Path $sourceRoot -Parent) 'scripts/Maester300Assessment.ps1'
    Copy-Item -LiteralPath $adapter -Destination "$app/MaesterTimerTrigger/Maester300Assessment.ps1"

    $settings = @{
      STORAGE_ACCOUNT_NAME = 'syntheticstorage'
      WEB_APP_NAME = 'synthetic-web'
      WEB_APP_RESOURCE_GROUP_NAME = 'synthetic-group'
      MAIL_RECIPIENT = ''
    }
    $savedSettings = @{}
    foreach ($name in $settings.Keys) {
      $savedSettings[$name] = [Environment]::GetEnvironmentVariable($name)
      [Environment]::SetEnvironmentVariable($name, $settings[$name])
    }
    $attempts = @{ Auth = 0; Token = 0; Publication = 0; Receipt = 0 }
    $request = [guid]::NewGuid().ToString('D')
    $invocation = [guid]::NewGuid().ToString('D')
  }

  AfterEach {
    foreach ($name in $savedSettings.Keys) {
      [Environment]::SetEnvironmentVariable($name, $savedSettings[$name])
    }
  }

  It 'refuses the mixed build from Maester<Trigger>Trigger before any transport or receipt' -ForEach @(
    @{ Trigger = 'Timer' }
    @{ Trigger = 'Validation' }
  ) {
    # Simulate the approved digest stamp the custom package builder writes.
    $source = Get-Content -LiteralPath $runner -Raw
    $stamp = '$approvedCustomManifestSha256 = $null'
    $source.Contains($stamp) | Should -BeTrue
    $replacement = '$approvedCustomManifestSha256 = ' + "'$('a' * 64)'"
    $source.Replace($stamp, $replacement) | Microsoft.PowerShell.Management\Set-Content -LiteralPath $runner
    $method = "Maester${Trigger}Trigger"
    $arguments = @{ TriggerMetadata = @{ FunctionName = $method; InvocationId = $invocation } }
    if ($Trigger -eq 'Timer') { $arguments.Timer = @{ IsPastDue = $false } }
    else { $arguments.ValidationRequest = $request }

    { & "$app/$method/run.ps1" @arguments } | Should -Throw -ExpectedMessage 'custom.qualificationBuildNotSupported'
    "Auth=$($attempts.Auth), Token=$($attempts.Token), Publication=$($attempts.Publication), Receipt=$($attempts.Receipt)" |
      Should -BeExactly 'Auth=0, Token=0, Publication=0, Receipt=0'
  }

  It 'writes a correlated failed receipt for worker-shaped <Dispatch> metadata with incompatible mail settings' -ForEach @(
    @{ Dispatch = 'manual'; BindingMetadata = @{} }
    @{ Dispatch = 'queue'; BindingMetadata = @{
        Id = 'cb829194-a967-4b65-8f7f-9a6308626610'
        DequeueCount = 1
        sys = [pscustomobject]@{
          MethodName = 'Functions.MaesterValidationTrigger'
          RandGuid = 'ddc1b9f6-d728-420d-a721-33a4df528651'
        }
      }
    }
  ) {
    $env:MAIL_RECIPIENT = 'fixture@example.invalid'
    $metadata = $BindingMetadata + @{
      FunctionName = 'MaesterValidationTrigger'
      FunctionDirectory = "$app/MaesterValidationTrigger"
      InvocationId = $invocation
    }

    { & "$app/MaesterValidationTrigger/run.ps1" -ValidationRequest $request -TriggerMetadata $metadata } |
      Should -Throw -ExpectedMessage 'Mail must be disabled for the Maester 3.0 qualification build.'
    "Auth=$($attempts.Auth), Token=$($attempts.Token), Publication=$($attempts.Publication), Receipt=$($attempts.Receipt)" |
      Should -BeExactly 'Auth=0, Token=1, Publication=1, Receipt=1'
    $attempts.Uri | Should -BeExactly "https://syntheticstorage.blob.core.windows.net/validation/$request.json"
    $receipt = $attempts.Body | ConvertFrom-Json
    $receipt.schemaVersion | Should -Be 1
    $receipt.validationId | Should -BeExactly $request
    $receipt.invocationId | Should -BeExactly $invocation
    $receipt.status | Should -BeExactly 'Failed'
  }

  It 'rejects <Scenario> before auth, claim, publication, or receipt' -ForEach @(
    @{ Scenario = 'missing worker metadata'; Changes = { $null } }
    @{ Scenario = 'missing function name despite a matching binding name'; Changes = {
        $metadata.Remove('FunctionName')
        $metadata.sys = @{ MethodName = 'MaesterValidationTrigger' }
        $metadata
      }
    }
    @{ Scenario = 'wrong function name despite a matching binding name'; Changes = {
        $metadata.FunctionName = 'MaesterTimerTrigger'
        $metadata.sys = @{ MethodName = 'MaesterValidationTrigger' }
        $metadata
      }
    }
    @{ Scenario = 'wrong function name casing'; Changes = { $metadata.FunctionName = 'maestervalidationtrigger'; $metadata } }
    @{ Scenario = 'missing native ID despite a valid queue ID and binding GUID'; Changes = {
        $metadata.Remove('InvocationId')
        $metadata.Id = $request
        $metadata.sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = $request }
        $metadata
      }
    }
    @{ Scenario = 'invalid native ID'; Changes = { $metadata.InvocationId = 'invalid'; $metadata } }
    @{ Scenario = 'empty native GUID'; Changes = { $metadata.InvocationId = [guid]::Empty.ToString('D'); $metadata } }
  ) {
    $metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = $invocation }
    $invalidMetadata = & $Changes

    { & "$app/MaesterValidationTrigger/run.ps1" -ValidationRequest $request -TriggerMetadata $invalidMetadata } |
      Should -Throw -ExpectedMessage 'Validation invocation metadata is missing or invalid.'
    "Auth=$($attempts.Auth), Token=$($attempts.Token), Publication=$($attempts.Publication), Receipt=$($attempts.Receipt)" |
      Should -BeExactly 'Auth=0, Token=0, Publication=0, Receipt=0'
  }
}
