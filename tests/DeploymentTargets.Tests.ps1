BeforeAll {
  . (Join-Path $PSScriptRoot '../scripts/Resolve-DeploymentTargets.ps1')
  $script:subscriptionId = '11111111-1111-4111-8111-111111111111'
  $script:resourceGroupName = 'rg-maester-test'
  $script:environmentName = 'maester-test'
  $script:solutionName = 'function-app'
  $script:scope = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName"
  $script:storageId = "$scope/providers/Microsoft.Storage/storageAccounts/stmaester123"
  $script:webAppId = "$scope/providers/Microsoft.Web/sites/app-maester-123"
  $script:functionId = "$scope/providers/Microsoft.Web/sites/func-maester-123"
  $script:principalId = '22222222-2222-4222-8222-222222222222'

  function Invoke-TargetResolution {
    param([hashtable]$Values, [hashtable]$Resources)
    Resolve-MaesterDeploymentTargets -EnvironmentValues $Values -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -EnvironmentName $environmentName -SolutionName $solutionName -GetResource {
      param($path)
      $id = ($path -split '\?')[0]
      $Resources[$id]
    }
  }

  function New-Resources {
    $tags = [pscustomobject]@{ workload = 'maester'; solution = $solutionName; environment = $environmentName; managedBy = 'azd' }
    @{
      $storageId = [pscustomobject]@{ id = $storageId; name = 'stmaester123'; type = 'Microsoft.Storage/storageAccounts'; tags = $tags }
      $webAppId = [pscustomobject]@{ id = $webAppId; name = 'app-maester-123'; type = 'Microsoft.Web/sites'; kind = 'app'; tags = $tags; properties = @{ defaultHostName = 'app-maester-123.azurewebsites.net' } }
      $functionId = [pscustomobject]@{ id = $functionId; name = 'func-maester-123'; type = 'Microsoft.Web/sites'; kind = 'functionapp,linux'; tags = $tags; identity = @{ type = 'SystemAssigned'; principalId = $principalId } }
      "$scope/providers/Microsoft.Web/sites/unrelated" = [pscustomobject]@{ id = "$scope/providers/Microsoft.Web/sites/unrelated"; name = 'unrelated'; type = 'Microsoft.Web/sites'; kind = 'app'; tags = @{ solution = 'other' }; properties = @{ defaultHostName = 'unrelated.azurewebsites.net' } }
    }
  }
}

Describe 'Main Function App preflight' {
  It 'binds the named deployed Function App and managed identity' {
    $resources = New-Resources
    $result = Resolve-MaesterMainDeploymentTarget -EnvironmentValues @{ functionAppName = 'func-maester-123'; functionAppPrincipalId = $principalId } -NameOutput 'functionAppName' -PrincipalOutput 'functionAppPrincipalId' -ProviderType 'Microsoft.Web/sites' -ApiVersion '2023-12-01' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -EnvironmentName $environmentName -SolutionName $solutionName -Kind FunctionApp -GetResource { param($path) $resources[($path -split '\?')[0]] }
    $result.id | Should -Be $functionId
  }

  It 'fails closed on absent, mismatched, wrong-kind, or wrong-scope function' {
    $resources = New-Resources
    $resolver = { param($values) Resolve-MaesterMainDeploymentTarget -EnvironmentValues $values -NameOutput 'functionAppName' -PrincipalOutput 'functionAppPrincipalId' -ProviderType 'Microsoft.Web/sites' -ApiVersion '2023-12-01' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -EnvironmentName $environmentName -SolutionName $solutionName -Kind FunctionApp -GetResource { param($path) $resources[($path -split '\?')[0]] } }
    { & $resolver @{ functionAppPrincipalId = $principalId } } | Should -Throw '*functionAppName*'
    { & $resolver @{ functionAppName = 'func-maester-123'; functionAppPrincipalId = '33333333-3333-4333-8333-333333333333' } } | Should -Throw '*managed identity*'
    $resources[$functionId].kind = 'app'
    { & $resolver @{ functionAppName = 'func-maester-123'; functionAppPrincipalId = $principalId } } | Should -Throw '*not a Function App*'
    $resources[$functionId].kind = 'functionapp'
    $resources[$functionId].id = '/subscriptions/other/resourceGroups/other/providers/Microsoft.Web/sites/func-maester-123'
    { & $resolver @{ functionAppName = 'func-maester-123'; functionAppPrincipalId = $principalId } } | Should -Throw '*exact output*'
  }

  It 'refuses matching singleton ARM resource and identity values' -ForEach @(
    @{ Field = 'id' }
    @{ Field = 'kind' }
    @{ Field = 'principalId' }
    @{ Field = 'workload' }
  ) {
    $resources = New-Resources
    $function = $resources[$functionId]
    switch ($Field) {
      'principalId' { $function.identity.principalId = @($principalId) }
      'workload' { $function.tags.workload = @('maester') }
      default { $function.$Field = @($function.$Field) }
    }
    {
      Resolve-MaesterMainDeploymentTarget -EnvironmentValues @{ functionAppName = 'func-maester-123'; functionAppPrincipalId = $principalId } `
        -NameOutput 'functionAppName' -PrincipalOutput 'functionAppPrincipalId' -ProviderType 'Microsoft.Web/sites' -ApiVersion '2023-12-01' `
        -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -EnvironmentName $environmentName -SolutionName $solutionName `
        -Kind FunctionApp -GetResource { param($path) $resources[($path -split '\?')[0]] }
    } | Should -Throw
  }

  It 'preflights the function before storage role and environment receipt writes' {
    $setup = Get-Content (Join-Path $PSScriptRoot '../scripts/Setup-PostDeploy.ps1') -Raw
    $setup.IndexOf('Resolve-MaesterMainDeploymentTarget') | Should -BeLessThan $setup.IndexOf('Storage Blob Data Reader for signed-in user')
    $setup.IndexOf('Resolve-MaesterMainDeploymentTarget') | Should -BeLessThan $setup.IndexOf("Set-MaesterAzdEnvValue -EnvironmentName `$EnvironmentName -Name 'STORAGE_ACCOUNT_NAME'")
  }
}

Describe 'Exact hosting plan summary' {
  It 'resolves the Function plan from its bound serverFarmId and skips a disabled Web App plan' {
    $planId = "$scope/providers/Microsoft.Web/serverfarms/plan-maester"
    $site = [pscustomobject]@{ properties = @{ serverFarmId = $planId } }
    $plan = [pscustomobject]@{ id = $planId; name = 'plan-maester'; type = 'Microsoft.Web/serverfarms' }
    $script:requested = @()
    $result = Resolve-MaesterHostingPlan -Site $site -Label 'Function App' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -GetResource { param($path) $script:requested += $path; $plan }
    $result.id | Should -Be $planId
    $script:requested[0] | Should -Be "$planId`?api-version=2024-04-01"
    Resolve-MaesterHostingPlan -Site $null -Label 'Web App' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -GetResource { throw 'Unrelated plan queried' } | Should -BeNullOrEmpty
  }

  It 'rejects a plan outside the selected scope or mismatched ARM response' {
    $site = [pscustomobject]@{ properties = @{ serverFarmId = '/subscriptions/other/resourceGroups/other/providers/Microsoft.Web/serverfarms/plan-maester' } }
    { Resolve-MaesterHostingPlan -Site $site -Label 'Function App' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -GetResource { throw 'Should not query' } } | Should -Throw '*outside the selected scope*'
    $site.properties.serverFarmId = "$scope/providers/Microsoft.Web/serverfarms/plan-maester"
    { Resolve-MaesterHostingPlan -Site $site -Label 'Function App' -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -GetResource { [pscustomobject]@{ id = '/wrong'; type = 'Microsoft.Web/serverfarms' } } } | Should -Throw '*does not match*'
  }
}

Describe 'Exact deployed resource binding' {
  It 'binds the named storage and Web App, ignoring unrelated sites' {
    $result = Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true'; INCLUDE_WEB_APP = 'false'; WEB_APP_NAME = 'app-maester-123' } -Resources (New-Resources)
    $result.StorageAccount.id | Should -Be $storageId
    $result.WebApp.id | Should -Be $webAppId
  }

  It 'skips the optional Web App even when unrelated sites exist' {
    $result = Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'false'; INCLUDE_WEB_APP = 'true'; WEB_APP_NAME = 'unrelated' } -Resources (New-Resources)
    $result.WebApp | Should -BeNullOrEmpty
  }

  It 'rejects an absent expected Web App rather than using another site' {
    $resources = New-Resources
    $resources.Remove($webAppId)
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true'; WEB_APP_NAME = 'app-maester-123' } -Resources $resources } | Should -Throw '*deployed Web App*'
  }

  It 'rejects missing deployment outputs only when the optional Web App is requested' {
    { Invoke-TargetResolution -Values @{ WEB_APP_ENABLED = 'false' } -Resources (New-Resources) } | Should -Throw '*STORAGE_ACCOUNT_NAME*'
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true' } -Resources (New-Resources) } | Should -Throw '*WEB_APP_NAME*'
  }

  It 'rejects absent authoritative enablement output despite a stale optional name' {
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_NAME = 'unrelated' } -Resources (New-Resources) } | Should -Throw '*WEB_APP_ENABLED*'
  }

  It 'rejects storage absent from its exact scope instead of another account' {
    $resources = New-Resources
    $resources.Remove($storageId)
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'false' } -Resources $resources } | Should -Throw '*deployed storage account*'
  }

  It 'rejects wrong-scope and wrong-type ARM responses' {
    $resources = New-Resources
    $resources[$storageId].id = '/subscriptions/22222222-2222-4222-8222-222222222222/resourceGroups/other/providers/Microsoft.Storage/storageAccounts/stmaester123'
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'false' } -Resources $resources } | Should -Throw '*deployed storage account*'
    $resources = New-Resources
    $resources[$webAppId].type = 'Microsoft.Web/sites/slots'
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true'; WEB_APP_NAME = 'app-maester-123' } -Resources $resources } | Should -Throw '*deployed Web App*'
  }

  It 'rejects a Function App or missing Web App host name' {
    $resources = New-Resources
    $resources[$webAppId].kind = 'functionapp'
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true'; WEB_APP_NAME = 'app-maester-123' } -Resources $resources } | Should -Throw '*deployed Web App*'
    $resources = New-Resources
    $resources[$webAppId].properties.defaultHostName = ''
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'true'; WEB_APP_NAME = 'app-maester-123' } -Resources $resources } | Should -Throw '*default host name*'
  }

  It 'rejects a different environment tag before selecting storage or Web App' {
    $resources = New-Resources
    $resources[$storageId].tags.environment = 'another-environment'
    { Invoke-TargetResolution -Values @{ STORAGE_ACCOUNT_NAME = 'stmaester123'; WEB_APP_ENABLED = 'false' } -Resources $resources } | Should -Throw '*deployed storage account*'
  }
}

Describe 'Named azd environment access' {
  It 'reads and writes only the explicitly named environment' {
    $script:azdCalls = [System.Collections.Generic.List[string]]::new()
    function azd {
      $script:azdCalls.Add(($args -join ' '))
      $global:LASTEXITCODE = 0
      if ($args[1] -eq 'get-values') {
        return '{"AZURE_ENV_NAME":"maester-test","AZURE_SUBSCRIPTION_ID":"11111111-1111-4111-8111-111111111111","AZURE_RESOURCE_GROUP":"rg-maester-test","STORAGE_ACCOUNT_NAME":"stmaester123","WEB_APP_ENABLED":"false"}'
      }
    }
    try {
      $values = Get-MaesterDeploymentValues -EnvironmentName $environmentName -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName
      $values['STORAGE_ACCOUNT_NAME'] | Should -Be 'stmaester123'
      Set-MaesterAzdEnvValue -EnvironmentName $environmentName -Name 'RECEIPT' -Value 'recorded'
      Set-MaesterAzdEnvJsonArray -EnvironmentName $environmentName -Name 'ROLES' -Values @('b', 'a', 'a')
      $script:azdCalls[0] | Should -Be 'env get-values --output json'
      $script:azdCalls[1] | Should -Be 'env get-values -e maester-test --output json'
      $script:azdCalls[2] | Should -Be 'env set -e maester-test RECEIPT recorded'
      $script:azdCalls[3] | Should -Be 'env set -e maester-test ROLES a;b'
    }
    finally { Remove-Item Function:\azd -ErrorAction SilentlyContinue }
  }

  It 'rejects default environment A before reading named environment B or writing receipts' {
    $script:azdCalls = [System.Collections.Generic.List[string]]::new()
    function azd {
      $script:azdCalls.Add(($args -join ' '))
      $global:LASTEXITCODE = 0
      if ($args -contains '-e') {
        return '{"AZURE_ENV_NAME":"maester-test","AZURE_SUBSCRIPTION_ID":"11111111-1111-4111-8111-111111111111","AZURE_RESOURCE_GROUP":"rg-maester-test"}'
      }
      return '{"AZURE_ENV_NAME":"other","AZURE_SUBSCRIPTION_ID":"11111111-1111-4111-8111-111111111111","AZURE_RESOURCE_GROUP":"rg-maester-test"}'
    }
    try {
      { Get-MaesterDeploymentValues -EnvironmentName $environmentName -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName } | Should -Throw '*default azd environment*'
      $script:azdCalls.Count | Should -Be 1
      $script:azdCalls[0] | Should -Be 'env get-values --output json'
    }
    finally { Remove-Item Function:\azd -ErrorAction SilentlyContinue }
  }

  It 'rejects a mismatched process environment before calling azd' {
    $original = $env:AZURE_ENV_NAME
    $env:AZURE_ENV_NAME = 'other'
    try {
      { Assert-MaesterAzdEnvironmentContext -EnvironmentName $environmentName } | Should -Throw '*process Azure environment*'
    }
    finally { $env:AZURE_ENV_NAME = $original }
  }

  It 'rejects <Shape> <Field> in the <Read> azd response before a receipt write' -ForEach @(
    foreach ($read in 'default','selected') {
      foreach ($field in 'AZURE_ENV_NAME','AZURE_SUBSCRIPTION_ID','AZURE_RESOURCE_GROUP') {
        foreach ($shape in 'empty array','matching singleton','mixed array','null','boolean') {
          @{ Read = $read; Field = $field; Shape = $shape }
        }
      }
    }
  ) {
    $raw = @{ AZURE_ENV_NAME = $environmentName; AZURE_SUBSCRIPTION_ID = $subscriptionId; AZURE_RESOURCE_GROUP = $resourceGroupName }
    $malformed = $raw.Clone()
    $expected = $raw[$Field]
    switch ($Shape) {
      'empty array' { $malformed[$Field] = @() }
      'matching singleton' { $malformed[$Field] = @($expected) }
      'mixed array' { $malformed[$Field] = @($expected, 'foreign') }
      'null' { $malformed[$Field] = $null }
      'boolean' { $malformed[$Field] = $false }
    }
    $defaultReply = if ($Read -eq 'default') { $malformed } else { $raw }
    $selectedReply = if ($Read -eq 'selected') { $malformed } else { $raw }
    $calls = [Collections.Generic.List[string]]::new()
    function azd {
      $calls.Add(($args -join ' '))
      $global:LASTEXITCODE = 0
      if ($args -contains '-e') { return ($selectedReply | ConvertTo-Json -Compress) }
      return ($defaultReply | ConvertTo-Json -Compress)
    }
    try {
      {
        $null = Get-MaesterDeploymentValues -EnvironmentName $environmentName -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName
        Set-MaesterAzdEnvValue -EnvironmentName $environmentName -Name 'RECEIPT' -Value 'must not be written'
      } | Should -Throw
      $calls.Count | Should -Be $(if ($Read -eq 'default') { 1 } else { 2 })
      @($calls | Where-Object { $_ -like 'env set *' }).Count | Should -Be 0
    }
    finally { Remove-Item Function:\azd -ErrorAction SilentlyContinue }
  }

}
