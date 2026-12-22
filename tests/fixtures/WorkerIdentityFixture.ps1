function New-FixtureWorkerIdentity {
  param(
    [string]$FunctionAppName = 'offlinefixture',
    [string]$TenantId = '00000000-0000-4000-8000-000000000001',
    [string]$SubscriptionId = '00000000-0000-4000-8000-000000000002'
  )
  @{
    functionAppName = $FunctionAppName
    tenantId = $TenantId
    subscriptionId = $SubscriptionId
    principalId = '00000000-0000-4000-8000-000000000003'
  }
}

function New-FixtureWorkerArmProfile {
  param($Identity, [switch]$TenantOnly)
  @{
    Context = @{
      Account = @{ Type = 'ManagedService' }
      Tenant = @{ Id = $Identity.tenantId }
      Subscription = if (-not $TenantOnly) { @{ Id = $Identity.subscriptionId } }
    }
  }
}

function New-FixtureWorkerArmToken {
  param($Identity, [hashtable]$Override = @{})
  $claims = @{
    tid = $Identity.tenantId
    oid = $Identity.principalId
    appid = '00000000-0000-4000-8000-000000000004'
    aud = 'https://management.azure.com/'
  }
  foreach ($field in $Override.Keys) { $claims[$field] = $Override[$field] }
  $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($claims | ConvertTo-Json -Compress)))
  $payload = $payload.TrimEnd('=').Replace('+', '-').Replace('/', '_')
  @{ Token = ConvertTo-SecureString "offline.$payload.fixture" -AsPlainText -Force }
}

function New-FixtureWorkerGraphContext {
  param($Identity, [hashtable]$Override = @{})
  $context = @{
    Environment = 'Global'
    TenantId = $Identity.tenantId
    ClientId = '00000000-0000-4000-8000-000000000004'
    AuthType = 'ManagedIdentity'
    TokenCredentialType = 'ManagedIdentity'
    ContextScope = 'Process'
  }
  foreach ($field in $Override.Keys) { $context[$field] = $Override[$field] }
  [pscustomobject]$context
}


function ConvertTo-FixtureWorkerBinding {
  param($Identity)
  @($Identity.functionAppName, $Identity.subscriptionId, $Identity.tenantId, $Identity.principalId) -join ':'
}
