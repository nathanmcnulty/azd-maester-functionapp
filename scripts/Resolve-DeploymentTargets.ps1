#Requires -Version 7.6
function Assert-MaesterAzdEnvironmentContext {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$EnvironmentName, [string]$SubscriptionId, [string]$ResourceGroupName)

  if ($env:AZURE_ENV_NAME -and $env:AZURE_ENV_NAME -ine $EnvironmentName) {
    throw 'The process Azure environment differs from the requested azd environment.'
  }
  $defaultValues = & azd env get-values --output json | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  if ($LASTEXITCODE -ne 0 -or $defaultValues -isnot [System.Collections.IDictionary] -or
      $defaultValues['AZURE_ENV_NAME'] -isnot [string] -or $defaultValues['AZURE_ENV_NAME'] -ine $EnvironmentName -or
      ($defaultValues.Contains('AZURE_SUBSCRIPTION_ID') -and ($defaultValues['AZURE_SUBSCRIPTION_ID'] -isnot [string] -or
        ($SubscriptionId -and $defaultValues['AZURE_SUBSCRIPTION_ID'] -ine $SubscriptionId))) -or
      ($defaultValues.Contains('AZURE_RESOURCE_GROUP') -and ($defaultValues['AZURE_RESOURCE_GROUP'] -isnot [string] -or
        ($ResourceGroupName -and $defaultValues['AZURE_RESOURCE_GROUP'] -and $defaultValues['AZURE_RESOURCE_GROUP'] -ine $ResourceGroupName)))) {
    throw 'The default azd environment differs from the requested environment.'
  }
  return $defaultValues
}

function Get-MaesterDeploymentValues {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$EnvironmentName, [Parameter(Mandatory)][string]$SubscriptionId, [Parameter(Mandatory)][string]$ResourceGroupName)

  Assert-MaesterAzdEnvironmentContext -EnvironmentName $EnvironmentName -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName | Out-Null
  $values = & azd env get-values -e $EnvironmentName --output json | ConvertFrom-Json -AsHashtable -NoEnumerate -ErrorAction Stop
  if ($LASTEXITCODE -ne 0 -or $values -isnot [System.Collections.IDictionary] -or
      $values['AZURE_ENV_NAME'] -isnot [string] -or $values['AZURE_ENV_NAME'] -ine $EnvironmentName -or
      $values['AZURE_SUBSCRIPTION_ID'] -isnot [string] -or $values['AZURE_SUBSCRIPTION_ID'] -ine $SubscriptionId -or
      ($values.Contains('AZURE_RESOURCE_GROUP') -and ($values['AZURE_RESOURCE_GROUP'] -isnot [string] -or
        ($values['AZURE_RESOURCE_GROUP'] -and $values['AZURE_RESOURCE_GROUP'] -ine $ResourceGroupName)))) {
    throw 'The requested azd environment and selected Azure subscription/resource group could not be verified.'
  }
  return $values
}

function Set-MaesterAzdEnvValue {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$EnvironmentName, [Parameter(Mandatory)][string]$Name, [AllowEmptyString()][string]$Value)

  & azd env set -e $EnvironmentName $Name $Value | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Failed to persist $Name to azd environment '$EnvironmentName'." }
}

function Set-MaesterAzdEnvJsonArray {
  [CmdletBinding()]
  param([Parameter(Mandatory)][string]$EnvironmentName, [Parameter(Mandatory)][string]$Name, [AllowEmptyCollection()][string[]]$Values = @())

  $serialized = (@($Values) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Sort-Object -Unique) -join ';'
  Set-MaesterAzdEnvValue -EnvironmentName $EnvironmentName -Name $Name -Value $serialized
}

function Test-MaesterTargetText {
  param($Value, [string]$Expected)
  return $Value -is [string] -and $Value -ieq $Expected
}

function Resolve-MaesterDeploymentTargets {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName,
    [Parameter(Mandatory)][scriptblock]$GetResource
  )

  $storageName = $EnvironmentValues['STORAGE_ACCOUNT_NAME']
  if ($storageName -isnot [string] -or $storageName -cnotmatch '^[a-z0-9]{3,24}$') {
    throw 'Deployment output STORAGE_ACCOUNT_NAME is missing or invalid.'
  }
  $includeWebApp = $EnvironmentValues['WEB_APP_ENABLED']
  if ($includeWebApp -isnot [string] -or $includeWebApp -notin @('true', 'false')) {
    throw 'Deployment output WEB_APP_ENABLED must be true or false.'
  }

  $scope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
  $storageId = "$scope/providers/Microsoft.Storage/storageAccounts/$storageName"
  $storage = & $GetResource "${storageId}?api-version=2023-05-01"
  if (-not $storage -or -not (Test-MaesterTargetText $storage.id $storageId) -or -not (Test-MaesterTargetText $storage.name $storageName) -or -not (Test-MaesterTargetText $storage.type 'Microsoft.Storage/storageAccounts') -or
      -not $storage.tags -or -not (Test-MaesterTargetText $storage.tags.workload 'maester') -or -not (Test-MaesterTargetText $storage.tags.solution $SolutionName) -or
      -not (Test-MaesterTargetText $storage.tags.environment $EnvironmentName) -or -not (Test-MaesterTargetText $storage.tags.managedBy 'azd')) {
    throw "The deployed storage account '$storageName' was not found at its exact subscription and resource-group scope."
  }

  $webApp = $null
  if ($includeWebApp -eq 'true') {
    $webAppName = $EnvironmentValues['WEB_APP_NAME']
    if ($webAppName -isnot [string] -or $webAppName -notmatch '^[a-zA-Z0-9][a-zA-Z0-9-]{0,58}[a-zA-Z0-9]$') {
      throw 'Deployment output WEB_APP_NAME is missing or invalid for WEB_APP_ENABLED=true.'
    }
    $webAppId = "$scope/providers/Microsoft.Web/sites/$webAppName"
    $webApp = & $GetResource "${webAppId}?api-version=2023-12-01"
    if (-not $webApp -or -not (Test-MaesterTargetText $webApp.id $webAppId) -or -not (Test-MaesterTargetText $webApp.name $webAppName) -or -not (Test-MaesterTargetText $webApp.type 'Microsoft.Web/sites') -or
        -not $webApp.tags -or -not (Test-MaesterTargetText $webApp.tags.workload 'maester') -or -not (Test-MaesterTargetText $webApp.tags.solution $SolutionName) -or
        -not (Test-MaesterTargetText $webApp.tags.environment $EnvironmentName) -or -not (Test-MaesterTargetText $webApp.tags.managedBy 'azd') -or $webApp.kind -isnot [string] -or $webApp.kind -like '*functionapp*') {
      throw "The deployed Web App '$webAppName' was not found at its exact subscription and resource-group scope."
    }
    if ($webApp.properties.defaultHostName -isnot [string] -or [string]::IsNullOrWhiteSpace($webApp.properties.defaultHostName)) {
      throw "The deployed Web App '$webAppName' has no default host name."
    }
  }

  return [pscustomobject]@{ StorageAccount = $storage; WebApp = $webApp }
}

function Resolve-MaesterMainDeploymentTarget {
  [CmdletBinding()]
  param(
    [Parameter(Mandatory)][System.Collections.IDictionary]$EnvironmentValues,
    [Parameter(Mandatory)][string]$NameOutput,
    [Parameter(Mandatory)][string]$PrincipalOutput,
    [Parameter(Mandatory)][string]$ProviderType,
    [Parameter(Mandatory)][string]$ApiVersion,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$EnvironmentName,
    [Parameter(Mandatory)][string]$SolutionName,
    [ValidateSet('Any', 'FunctionApp')][string]$Kind = 'Any',
    [Parameter(Mandatory)][scriptblock]$GetResource
  )

  $name = $EnvironmentValues[$NameOutput]
  $principal = $EnvironmentValues[$PrincipalOutput]
  $parsedPrincipal = [guid]::Empty
  if ($name -isnot [string] -or $name -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,78}[A-Za-z0-9]$' -or
      $principal -isnot [string] -or -not [guid]::TryParse($principal, [ref]$parsedPrincipal) -or $parsedPrincipal -eq [guid]::Empty) {
    throw "Deployment outputs $NameOutput and $PrincipalOutput must identify the main runtime resource."
  }
  $id = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/$ProviderType/$name"
  $resource = & $GetResource "${id}?api-version=$ApiVersion"
  if (-not $resource -or -not (Test-MaesterTargetText $resource.id $id) -or -not (Test-MaesterTargetText $resource.name $name) -or
      -not (Test-MaesterTargetText $resource.type $ProviderType) -or -not $resource.tags -or
      -not (Test-MaesterTargetText $resource.tags.workload 'maester') -or -not (Test-MaesterTargetText $resource.tags.solution $SolutionName) -or
      -not (Test-MaesterTargetText $resource.tags.environment $EnvironmentName) -or -not (Test-MaesterTargetText $resource.tags.managedBy 'azd') -or
      -not (Test-MaesterTargetText $resource.identity.principalId $principal) -or
      $resource.identity.type -isnot [string] -or $resource.identity.type -notmatch '(^|,\s*)SystemAssigned($|\s*,)') {
    throw "The deployed $ProviderType resource '$name' does not match its exact output, scope, tags, and managed identity."
  }
  if ($Kind -eq 'FunctionApp' -and ($resource.kind -isnot [string] -or $resource.kind -notmatch '(^|,)functionapp(,|$)')) {
    throw "The deployed resource '$name' is not a Function App."
  }
  return $resource
}

function Resolve-MaesterHostingPlan {
  [CmdletBinding()]
  param(
    $Site,
    [Parameter(Mandatory)][string]$Label,
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][scriptblock]$GetResource
  )

  if (-not $Site) { return $null }
  $scope = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName"
  $planId = $Site.properties.serverFarmId
  if ($planId -isnot [string] -or $planId -notmatch "^$([regex]::Escape($scope))/providers/Microsoft\.Web/serverfarms/[A-Za-z0-9-]+$") {
    throw "The $Label hosting plan is outside the selected scope or missing."
  }
  $plan = & $GetResource "${planId}?api-version=2024-04-01"
  if (-not $plan -or -not (Test-MaesterTargetText $plan.id $planId) -or -not (Test-MaesterTargetText $plan.type 'Microsoft.Web/serverfarms')) {
    throw "The $Label hosting plan does not match its exact scope."
  }
  return $plan
}
