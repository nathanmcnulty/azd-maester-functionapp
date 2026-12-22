#Requires -Version 7.6
BeforeAll {
  $root = Split-Path $PSScriptRoot -Parent
  $template = Get-Content (Join-Path $root 'infra/main.json') -Raw | ConvertFrom-Json -AsHashtable
  $bicep = Get-Content (Join-Path $root 'infra/main.bicep') -Raw
}

Describe 'PowerShell 7.6 Function hosting contract' {
  It 'requires PowerShell 7.6 at maintained setup, packaging and worker entry points' {
    $entryPoints = @(Get-ChildItem (Join-Path $root 'scripts') -File | Where-Object Extension -In '.ps1', '.psm1') + @(Get-ChildItem (Join-Path $root 'src') -Recurse -File -Filter '*.ps1')
    foreach ($entryPoint in $entryPoints) {
      $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($entryPoint.FullName, [ref]$null, [ref]$errors)
      $errors | Should -BeNullOrEmpty
      $ast.ScriptRequirements.RequiredPSVersion | Should -Be ([version]'7.6') -Because $entryPoint.Name
    }
  }

  It 'stages the Function timer disabled while preserving on-demand validation' {
    $site = $template.resources | Where-Object { $_.type -eq 'Microsoft.Web/sites' }
    $site.properties.siteConfig | Should -Match "createObject\('name', 'AzureWebJobs\.MaesterTimerTrigger\.Disabled', 'value', 'true'\)"
    $site.properties.siteConfig | Should -Not -Match 'AzureWebJobs\.MaesterValidationTrigger\.Disabled'
  }

  It 'declares only Azure Functions input bindings and reserved worker metadata at each entry point' {
    # The PowerShell worker rejects unbound parameters when loading a function.
    $reserved = [string[]]@('TriggerMetadata', 'TraceContext', 'RetryContext')
    foreach ($metadataFile in Get-ChildItem -Path (Join-Path $root 'src') -Recurse -File -Filter 'function.json') {
      $metadata = Get-Content -LiteralPath $metadataFile.FullName -Raw | ConvertFrom-Json
      $scriptFile = if ($metadata.PSObject.Properties['scriptFile']) { $metadata.scriptFile } else { 'run.ps1' }
      $entryPoint = Join-Path $metadataFile.DirectoryName $scriptFile
      $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile($entryPoint, [ref]$null, [ref]$errors)
      $errors | Should -BeNullOrEmpty
      $required = [string[]]@($metadata.bindings | Where-Object direction -EQ 'in' | ForEach-Object name)
      $actual = [string[]]@($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
      $declared = [Collections.Generic.HashSet[string]]::new($actual, [StringComparer]::OrdinalIgnoreCase)
      $declared.ExceptWith($reserved)
      $declared.SetEquals($required) | Should -BeTrue -Because "$entryPoint declares [$($actual -join ', ')] for [$($required -join ', ')]"
    }
  }

  It 'passes validation IDs only from the dedicated validation trigger' {
    $timerPath = Join-Path $TestDrive 'MaesterTimerTrigger'
    $validationPath = Join-Path $TestDrive 'MaesterValidationTrigger'
    $null = New-Item -ItemType Directory -Path $timerPath, $validationPath
    Copy-Item -LiteralPath (Join-Path $root 'src/MaesterTimerTrigger/run.ps1') -Destination $timerPath
    Copy-Item -LiteralPath (Join-Path $root 'src/MaesterValidationTrigger/run.ps1') -Destination $validationPath
    @'
param($Timer, $TriggerMetadata, [string]$ValidationId, [switch]$ApprovedDrift)
[pscustomobject]@{
  IsPastDue = $Timer.IsPastDue
  Invocation = $TriggerMetadata
  SuppliedValidationId = $PSBoundParameters.ContainsKey('ValidationId')
  ValidationId = $ValidationId
  ApprovedDrift = [bool]$ApprovedDrift
}
'@ | Set-Content -LiteralPath (Join-Path $timerPath 'Invoke-MaesterRun.ps1')

    $timerResult = & (Join-Path $timerPath 'run.ps1') -Timer @{ IsPastDue = $true } -TriggerMetadata 'timer-metadata'
    $timerResult.SuppliedValidationId | Should -BeFalse
    $timerResult.IsPastDue | Should -BeTrue
    $timerResult.Invocation | Should -BeExactly 'timer-metadata'

    $validation = Join-Path $validationPath 'run.ps1'
    $id = [guid]::NewGuid()
    $validationResult = & $validation -ValidationRequest $id.ToString('B').ToUpperInvariant() -TriggerMetadata 'validation-metadata'
    $validationResult.SuppliedValidationId | Should -BeTrue
    $validationResult.ValidationId | Should -BeExactly $id.ToString('D')
    $validationResult.IsPastDue | Should -BeFalse
    $validationResult.Invocation | Should -BeExactly 'validation-metadata'
    $validationResult.ApprovedDrift | Should -BeFalse
    $approved = & $validation -ValidationRequest "approved-drift:$($id.ToString('D'))" -TriggerMetadata 'validation-metadata'
    $approved.ApprovedDrift | Should -BeTrue
    $approved.ValidationId | Should -BeExactly $id.ToString('D')
    $timerResult.ApprovedDrift | Should -BeFalse
    { & $validation -ValidationRequest 'invalid' } | Should -Throw '*nonempty GUID request ID*'
  }

  It 'supports exactly Flex Consumption and App Service Basic, defaulting to Flex' {
    @($template.parameters.functionAppPlan.allowedValues).Count | Should -Be 2
    @($template.parameters.functionAppPlan.allowedValues) | Should -Contain 'FC1'
    @($template.parameters.functionAppPlan.allowedValues) | Should -Contain 'B1'
    $template.parameters.functionAppPlan.defaultValue | Should -Be 'FC1'
    $template.variables.isFlexConsumption | Should -Be "[equals(parameters('functionAppPlan'), 'FC1')]"
    $template.variables.isDedicatedPlan | Should -Be "[equals(parameters('functionAppPlan'), 'B1')]"
    $plan = @($template.resources | Where-Object type -eq 'Microsoft.Web/serverfarms')[0]
    $plan.sku | Should -Be "[if(variables('isFlexConsumption'), createObject('name', 'FC1', 'tier', 'FlexConsumption'), createObject('name', parameters('functionAppPlan'), 'tier', 'Basic'))]"
    ($template | ConvertTo-Json -Depth 100) | Should -Match "'alwaysOn', variables\('isDedicatedPlan'\)"
  }

  It 'selects PowerShell 7.6 for both supported plans without an Azure Files content share' {
    $bicep | Should -Match "linuxFxVersion: 'PowerShell\|7\.6'"
    $bicep | Should -Match "name: 'powershell'\s+version: '7\.6'"
    $templateJson = $template | ConvertTo-Json -Depth 100
    $templateJson | Should -Not -Match 'WEBSITE_CONTENTAZUREFILECONNECTIONSTRING|WEBSITE_CONTENTSHARE|isConsumptionPlan|functionAppConsumptionAppSettings|PowerShell\|7\.4'
    $bicep | Should -Match 'appSettings: functionAppBaseAppSettings'
    $templateJson | Should -Match "PowerShell\|7\.6"
    $templateJson | Should -Match "'name', 'powershell', 'version', '7\.6'"
  }

  It 'accepts the same supported plans at every setup and packaging entry point' {
    foreach ($script in 'Setup-PostDeploy.ps1', 'Deploy-FunctionCode.ps1') {
      $tokens = $null; $errors = $null
      $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root "scripts/$script"), [ref]$tokens, [ref]$errors)
      $errors.Count | Should -Be 0
      $plan = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Plan' })[0]
      $allowed = @($plan.Attributes | Where-Object { $_.TypeName.FullName -eq 'ValidateSet' })[0]
      @($allowed.PositionalArguments.Value).Count | Should -Be 2
      @($allowed.PositionalArguments.Value) | Should -Contain 'FC1'
      @($allowed.PositionalArguments.Value) | Should -Contain 'B1'
    }
  }

  It 'uses the shared 30-minute host timeout without plan-specific rewriting' {
    $hostConfig = Get-Content (Join-Path $root 'src/host.json') -Raw | ConvertFrom-Json
    $hostConfig.functionTimeout | Should -Be '00:30:00'
    $hostConfig.managedDependency.enabled | Should -BeFalse
    $packager = Get-Content (Join-Path $root 'scripts/Deploy-FunctionCode.ps1') -Raw
    $packager | Should -Not -Match '\.functionTimeout\s*=|switch\s*\(\$Plan\)'
  }
}

Describe 'Validation receipt with worker-supplied invocation identity' {
  BeforeAll {
    $fixture = (New-Item -ItemType Directory -Path (Join-Path $TestDrive 'worker-identity')).FullName
    Copy-Item -LiteralPath (Join-Path $root 'src/Maester.AssessmentHealth.psm1') -Destination $fixture
    foreach ($trigger in 'MaesterTimerTrigger', 'MaesterValidationTrigger') {
      Copy-Item -LiteralPath (Join-Path $root "src/$trigger") -Destination (Join-Path $fixture $trigger) -Recurse
    }
    $entrypoint = Join-Path $fixture 'MaesterValidationTrigger/run.ps1'
  }

  It 'uses the actual worker invocation ID in a Failed receipt for <Transport>' -ForEach @(
    @{ Transport = 'manual invocation without sys metadata'; IncludeSys = $false }
    @{ Transport = 'queue invocation with a distinct sys random GUID'; IncludeSys = $true }
  ) {
    $requestId = [guid]::NewGuid().ToString('D')
    $invocationId = [guid]::NewGuid().ToString('D')
    $metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = $invocationId }
    if ($IncludeSys) {
      $metadata.sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = [guid]::NewGuid().ToString('D') }
    }
    $capturedReceiptPath = Join-Path $TestDrive "$requestId.json"
    function Get-AzAccessToken {
      param([string]$ResourceUrl, [switch]$AsSecureString)
      if ($ResourceUrl -cne 'https://storage.azure.com/' -or -not $AsSecureString) { throw 'Unexpected fixture token request.' }
      @{ Token = ConvertTo-SecureString 'offline' -AsPlainText -Force }
    }
    function Invoke-RestMethod {
      [CmdletBinding()]
      param([string]$Method, [uri]$Uri, $Headers, [string]$InFile, [string]$ContentType)
      if ($Method -cne 'Put' -or $Uri.AbsoluteUri -cne "https://offlinefixture.blob.core.windows.net/validation/$requestId.json" -or
        $Headers.Authorization -cne 'Bearer offline' -or $ContentType -cne 'application/json') {
        throw 'Unexpected fixture network request.'
      }
      Copy-Item -LiteralPath $InFile -Destination $capturedReceiptPath
    }
    $originalStorage = $env:STORAGE_ACCOUNT_NAME
    try {
      $env:STORAGE_ACCOUNT_NAME = 'offlinefixture'
      { & $entrypoint $requestId $metadata } | Should -Throw '*Required locked module*'
    }
    finally { $env:STORAGE_ACCOUNT_NAME = $originalStorage }
    $receipt = Get-Content -LiteralPath $capturedReceiptPath -Raw | ConvertFrom-Json
    $receipt.validationId | Should -BeExactly $requestId
    $receipt.invocationId | Should -BeExactly $invocationId
    $receipt.status | Should -BeExactly 'Failed'
  }

  It 'rejects <Case> before the assessment runner imports dependencies' -ForEach @(
    @{ Case = 'missing worker metadata'; Metadata = $null }
    @{ Case = 'sys-only metadata'; Metadata = @{ sys = @{ MethodName = 'MaesterValidationTrigger'; RandGuid = '11111111-1111-4111-8111-111111111111' } } }
    @{ Case = 'the scheduled function name'; Metadata = @{ FunctionName = 'MaesterTimerTrigger'; InvocationId = '11111111-1111-4111-8111-111111111111' } }
    @{ Case = 'an array invocation ID'; Metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = @('11111111-1111-4111-8111-111111111111') } }
    @{ Case = 'an empty invocation ID'; Metadata = @{ FunctionName = 'MaesterValidationTrigger'; InvocationId = '00000000-0000-0000-0000-000000000000' } }
  ) {
    { & $entrypoint ([guid]::NewGuid().ToString('D')) $Metadata } | Should -Throw '*Validation invocation metadata is missing or invalid*'
  }
}
