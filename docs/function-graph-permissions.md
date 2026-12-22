# Function Graph permission review

The Function uses the system-assigned identity provisioned by Bicep. The same principal receives Blob Data Contributor on solution storage. Azure Graph application roles and Azure Storage data-plane roles are distinct. Attaching a user-assigned identity does not select it for these operations.

Provisioning creates the Azure resources and system-assigned principal before post-provision can inspect its Graph assignments. Post-provision stops before ZIP deployment when the operation floor is missing. From the matching azd project, run:

```powershell
./scripts/Setup-PostDeploy.ps1 -SubscriptionId <subscription> -TenantId <tenant> `
  -ResourceGroupName <group> -EnvironmentName <environment> -GraphPermissionReviewOnly |
  ConvertTo-Json -Depth 5
```

Use the verified resource path, tenant, principal ID, client ID, Microsoft Graph resource principal ID, and role IDs from the private report. In interactive azd up, an authorized administrator can approve the exact displayed application roles and resume when setup verifies the grants. Declining leaves code deployment paused. An operator can also pass the exact ApprovalSha256 to Setup-PostDeploy.ps1 with -GraphPermissionApprovalSha256, or use their normal admin consent workflow on that identity and rerun azd up. Approval covers only the current request and is rechecked before the grant helper runs. Legacy Minimal and Extended profile names are retained for callers and do not select which tests the locked runner executes. The review caller can read the Graph service principal and assignments with documented read permissions. Administrative write authority is a separate operator task.

| Locked operations | Microsoft Graph application role |
| --- | --- |
| Report organization metadata | Organization.Read.All or existing Directory.Read.All |
| License discovery including MT.1033/1034 | LicenseAssignment.Read.All, Organization.Read.All or existing Directory.Read.All |
| MT.1068 and MT.1069 authorization policy | Policy.Read.All |
| MT.1024 directory recommendations | DirectoryRecommendations.Read.All |
| MT.1070, MT.1090 and MT.1091 device-registration policy | Policy.Read.DeviceConfiguration |
| MT.1059 Defender for Identity health issues | SecurityIdentitiesHealth.Read.All |
| Optional explicitly configured mail | Mail.Send |

The report establishes directory assignments for this floor. Additional locked operations depend on the tenant, service and test selection. For example, licensed entitlement-management checks MT.1106–MT.1110 use EntitlementManagement.Read.All. When both organization and license reads are needed, Organization.Read.All covers both. An existing Directory.Read.All assignment also covers both. An unreviewed profile diff should not become a consent list. Confirm the actual selected operations, tenant license and service state before consenting to any additional role.

For MDI, verify the provider enrollment and same-worker token audience separately from Graph role assignments and SKU provisioning. The maintained check calls Microsoft Graph beta healthIssues. A Defender API token is a different audience. A controlled disposable worker probe can compare the v1.0 and beta Graph routes with the same Graph app-only identity and record only status, request ID, and audience/tenant/principal/role match. Keep tokens, tenant data, and report contents private. A successful empty collection is distinct from 401, denial, and partial results.

Native qualification requires separately approved staging with schedules and post-provision validation disabled. The normal azd wizard can enable validation, and an assignment review is not authorization to dispatch.

Provisioning, including reprovisioning, stages the timer disabled during the deployment window. Post-provision can run the on-demand validation with the timer disabled. Once you have verified the exact active deployment and managed identity, correlated a successful validation, and approved scheduled operation, enable the timer explicitly for the selected Function:

```sh
az functionapp config appsettings set --subscription <subscription> --resource-group <group> --name <function> --settings AzureWebJobs.MaesterTimerTrigger.Disabled=false --output none
```

Before enabling, recheck the exact Enabled subscription and verify that the active ZIP or deployment ID and principal still match the validation evidence. A deployment or identity change requires another verification. Keep scheduling paused for disposable qualification.
