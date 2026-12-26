targetScope = 'resourceGroup'

@description('Deployment location')
@metadata({
  azd: {
    type: 'location'
    default: 'eastus2'
  }
})
param location string = resourceGroup().location

@description('Environment name from azd')
param environmentName string = 'dev'

@description('Optional user-assigned managed identity resource id')
param userAssignedIdentityResourceId string = ''

@description('Optional mail recipient address for Maester report notifications')
param mailRecipient string = ''

@description('Deploy optional Web App hosting component')
@allowed([
  'true'
  'false'
])
@metadata({
  azd: {
    default: 'false'
  }
})
param includeWebAppOption string = 'false'

@description('Prepare the private Caddy report projection writer')
@allowed(['', 'true', 'false'])
param includeContainerWebAppOption string = 'false'

@description('Select the separate SWA publisher and exclude other viewer destinations')
@allowed(['', 'true', 'false'])
param includeStaticWebAppOption string = 'false'

@description('Enable Exchange Online connectivity and permissions for Maester')
@allowed([
  'true'
  'false'
])
@metadata({
  azd: {
    default: 'false'
  }
})
param includeExchangeOption string = 'false'

@description('Enable Microsoft Teams connectivity and permissions for Maester')
@allowed([
  'true'
  'false'
])
@metadata({
  azd: {
    default: 'false'
  }
})
param includeTeamsOption string = 'false'

@description('Enable Azure RBAC role assignments for Maester')
@allowed([
  'true'
  'false'
])
@metadata({
  azd: {
    default: 'false'
  }
})
param includeAzureOption string = 'false'

@description('Optional Web App SKU for hosting report access portal')
param webAppSkuName string = 'F1'

@description('Enable can-not-delete locks on key resources')
param enableResourceLocks bool = true

@description('Function App hosting plan SKU: FC1 (Flex Consumption), B1 (App Service Basic)')
@allowed(['FC1', 'B1'])
@metadata({
  azd: {
    default: 'FC1'
  }
})
param functionAppPlan string = 'FC1'

@description('Optional custom tags merged onto top-level resources')
param customTags object = {}


var defaultTags = {
  workload: 'maester'
  solution: 'function-app'
  environment: toLower(environmentName)
  managedBy: 'azd'
}
var resourceTags = union(defaultTags, customTags)

var resourceSuffix = toLower(uniqueString(resourceGroup().id, environmentName))
var storageAccountName = 'stmaester${resourceSuffix}'
var hostingPlanName = 'plan-${toLower(environmentName)}'
var functionAppName = 'func-maester-${substring(resourceSuffix, 0, 12)}'
var storageBlobDataContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
)
var appServicePlanName = 'asp-${toLower(environmentName)}'
var webAppName = 'app-maester-${resourceSuffix}'
var selectedViewerCount = length(filter([
  includeWebAppOption
  includeContainerWebAppOption
  includeStaticWebAppOption
], option => toLower(option) == 'true'))
var validViewerSelection = selectedViewerCount <= 1
var includeWebApp = validViewerSelection && toLower(includeWebAppOption) == 'true'
var includeContainerWebApp = validViewerSelection && toLower(includeContainerWebAppOption) == 'true'
var projectionStorageName = 'stproj${resourceSuffix}'

// ──────────────────────────────────────────────
// Storage Account (Blob for reports + Function App internal storage)
// ──────────────────────────────────────────────

resource storageAccount 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageAccountName
  location: location
  tags: resourceTags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: true // Required for AzureWebJobsStorage connection string
    defaultToOAuthAuthentication: true
    accessTier: 'Hot'
  }
}

resource projectionStorage 'Microsoft.Storage/storageAccounts@2023-05-01' = if (includeContainerWebApp) {
  name: projectionStorageName
  location: location
  tags: resourceTags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
  }
}

resource projectionBlobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  name: 'default'
  parent: projectionStorage
}

resource projectionContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (includeContainerWebApp) {
  name: 'viewer-projection'
  parent: projectionBlobService
  properties: {
    publicAccess: 'None'
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  name: 'default'
  parent: storageAccount
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: 1
      allowPermanentDelete: true
    }
    isVersioningEnabled: false
  }
}

resource containerArchive 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  name: 'archive'
  parent: blobService
  properties: {
    publicAccess: 'None'
  }
}

resource containerLatest 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  name: 'latest'
  parent: blobService
  properties: {
    publicAccess: 'None'
  }
}

resource containerValidation 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  name: 'validation'
  parent: blobService
  properties: {
    publicAccess: 'None'
  }
}

resource containerDeploymentPackage 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = if (isFlexConsumption) {
  name: 'deploymentpackage'
  parent: blobService
  properties: {
    publicAccess: 'None'
  }
}

resource storageManagementPolicy 'Microsoft.Storage/storageAccounts/managementPolicies@2023-05-01' = {
  name: 'default'
  parent: storageAccount
  properties: {
    policy: {
      rules: [
        {
          name: 'archiveTieringPolicy'
          enabled: true
          type: 'Lifecycle'
          definition: {
            filters: {
              blobTypes: [
                'blockBlob'
              ]
              prefixMatch: [
                'archive/'
              ]
            }
            actions: {
              baseBlob: {
                tierToCold: {
                  daysAfterModificationGreaterThan: 180
                }
                delete: {
                  daysAfterModificationGreaterThan: 365
                }
              }
            }
          }
        }
      ]
    }
  }
}

// ──────────────────────────────────────────────
// Function App (Linux, PowerShell 7.6)
// Plan varies by functionAppPlan parameter:
//   B1 = App Service Basic (Dedicated, configured 30-minute timeout)
//   FC1 = Flex Consumption (Serverless, configured 30-minute timeout, no managed deps)
// ──────────────────────────────────────────────

var isFlexConsumption = functionAppPlan == 'FC1'
var isDedicatedPlan = functionAppPlan == 'B1'

resource hostingPlan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: hostingPlanName
  location: location
  tags: resourceTags
  sku: isFlexConsumption
    ? {
        name: 'FC1'
        tier: 'FlexConsumption'
      }
    : {
        name: functionAppPlan
        tier: 'Basic'
      }
  kind: 'functionapp'
  properties: {
    reserved: true
  }
}

// FC1 manages runtime/extension version via functionAppConfig, not app settings
var functionAppFlexOnlySettings = isFlexConsumption
  ? []
  : [
      {
        name: 'FUNCTIONS_EXTENSION_VERSION'
        value: '~4'
      }
      {
        name: 'FUNCTIONS_WORKER_RUNTIME'
        value: 'powershell'
      }
    ]

var functionAppBaseAppSettings = union(functionAppFlexOnlySettings, [
  {
    name: 'AzureWebJobsStorage'
    value: 'DefaultEndpointsProtocol=https;AccountName=${storageAccount.name};EndpointSuffix=${environment().suffixes.storage};AccountKey=${storageAccount.listKeys().keys[0].value}'
  }
  {
    name: 'STORAGE_ACCOUNT_NAME'
    value: storageAccount.name
  }
  {
    name: 'AzureWebJobs.MaesterTimerTrigger.Disabled'
    value: 'true'
  }
  {
    name: 'MAESTER_ENVIRONMENT_NAME'
    value: environmentName
  }
  {
    name: 'CADDY_PROJECTION_ACCOUNT'
    value: validViewerSelection ? (includeContainerWebApp ? projectionStorageName : '') : fail('Select at most one report viewer.')
  }
  {
    name: 'CADDY_PROJECTION_ENVIRONMENT'
    value: includeContainerWebApp ? environmentName : ''
  }
  {
    name: 'CADDY_PROJECTION_TENANT_ID'
    value: includeContainerWebApp ? toLower(subscription().tenantId) : ''
  }
  {
    name: 'INCLUDE_EXCHANGE'
    value: includeExchangeOption
  }
  {
    name: 'INCLUDE_TEAMS'
    value: includeTeamsOption
  }
  {
    name: 'INCLUDE_AZURE'
    value: includeAzureOption
  }
  {
    name: 'MAIL_RECIPIENT'
    value: mailRecipient
  }
  {
    name: 'WEB_APP_NAME'
    value: includeWebApp ? webAppName : ''
  }
  {
    name: 'WEB_APP_RESOURCE_GROUP_NAME'
    value: includeWebApp ? resourceGroup().name : ''
  }
])

// siteConfig for non-Flex plans includes linuxFxVersion; FC1 sets runtime via functionAppConfig
var functionAppSiteConfigBase = {
  ftpsState: 'Disabled'
  alwaysOn: isDedicatedPlan
  appSettings: functionAppBaseAppSettings
}
var functionAppSiteConfig = isFlexConsumption
  ? functionAppSiteConfigBase
  : union(functionAppSiteConfigBase, { linuxFxVersion: 'PowerShell|7.6' })

var functionAppConfig = isFlexConsumption
  ? {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${storageAccount.properties.primaryEndpoints.blob}deploymentpackage'
          authentication: {
            type: 'SystemAssignedIdentity'
          }
        }
      }
      scaleAndConcurrency: {
        maximumInstanceCount: 40
        instanceMemoryMB: 2048
      }
      runtime: {
        name: 'powershell'
        version: '7.6'
      }
    }
  : null

resource functionApp 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  tags: resourceTags
  kind: 'functionapp,linux'
  identity: empty(userAssignedIdentityResourceId)
    ? {
        type: 'SystemAssigned'
      }
    : {
        type: 'SystemAssigned, UserAssigned'
        userAssignedIdentities: {
          '${userAssignedIdentityResourceId}': {}
        }
      }
  properties: {
    serverFarmId: hostingPlan.id
    httpsOnly: true
    siteConfig: functionAppSiteConfig
    functionAppConfig: functionAppConfig
  }
}

resource functionAppScmBasicAuth 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  name: 'scm'
  parent: functionApp
  properties: {
    allow: false
  }
}

resource functionAppFtpBasicAuth 'Microsoft.Web/sites/basicPublishingCredentialsPolicies@2024-04-01' = {
  name: 'ftp'
  parent: functionApp
  properties: {
    allow: false
  }
}

// ──────────────────────────────────────────────
// Role Assignments
// ──────────────────────────────────────────────

resource funcStorageBlobContributor 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(storageAccount.id, functionApp.id, 'StorageBlobDataContributor')
  scope: storageAccount
  properties: {
    roleDefinitionId: storageBlobDataContributorRoleId
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

resource functionProjectionWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (includeContainerWebApp) {
  name: guid(projectionContainer.id, functionApp.id, 'ReportProjectionWriter')
  scope: projectionContainer
  properties: {
    roleDefinitionId: storageBlobDataContributorRoleId
    principalId: functionApp.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// ──────────────────────────────────────────────
// Optional Web App
// ──────────────────────────────────────────────

module maesterWebApp './vendor/Azd.MaesterReportWebApp/maester-report-webapp.bicep' = if (includeWebApp) {
  name: 'maester-report-webapp'
  params: {
    location: location
    environmentName: environmentName
    solutionName: 'function-app'
    appServicePlanName: appServicePlanName
    webAppName: webAppName
    storageAccountName: storageAccount.name
    webAppSkuName: webAppSkuName
    customTags: resourceTags
    enableResourceLocks: enableResourceLocks
    systemAssignedIdentity: true
    publisherPrincipalId: functionApp.identity.principalId
    publisherResourceId: functionApp.id
  }
}

// ──────────────────────────────────────────────
// Resource Locks
// ──────────────────────────────────────────────

resource storageDeleteLock 'Microsoft.Authorization/locks@2020-05-01' = if (enableResourceLocks) {
  name: 'lock-cannot-delete-storage'
  scope: storageAccount
  properties: {
    level: 'CanNotDelete'
    notes: 'Prevents accidental deletion of Maester storage resources.'
  }
}

resource functionAppDeleteLock 'Microsoft.Authorization/locks@2020-05-01' = if (enableResourceLocks) {
  name: 'lock-cannot-delete-functionapp'
  scope: functionApp
  properties: {
    level: 'CanNotDelete'
    notes: 'Prevents accidental deletion of Maester function app.'
  }
}

// ──────────────────────────────────────────────
// Outputs
// ──────────────────────────────────────────────

output functionAppName string = functionApp.name
output functionAppPrincipalId string = functionApp.identity.principalId
output storageAccountName string = storageAccount.name
output webAppName string = includeWebApp ? maesterWebApp!.outputs.webAppName : ''
output STORAGE_ACCOUNT_NAME string = storageAccount.name
output WEB_APP_NAME string = includeWebApp ? maesterWebApp!.outputs.webAppName : ''
output WEB_APP_ENABLED string = includeWebApp ? 'true' : 'false'
output webAppDefaultHostName string = includeWebApp ? maesterWebApp!.outputs.webAppDefaultHostName : ''

output CADDY_PROJECTION_ACCOUNT string = includeContainerWebApp ? projectionStorageName : ''
output SWA_PUBLISHER_SELECTED bool = validViewerSelection && toLower(includeStaticWebAppOption) == 'true'
