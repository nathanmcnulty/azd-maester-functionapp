# Function Graph permission review

The Function uses the system-assigned identity provisioned by Bicep. The same principal receives Blob Data Contributor on solution storage. Microsoft Graph application roles and Azure Storage data-plane roles are distinct. Attaching a user-assigned identity does not select it for these operations.

Before uploading the worker ZIP, the maintained deployment command reads the exact site and stages its system-assigned principal, tenant and subscription in the `MAESTER_WORKER_IDENTITY` app setting. In the azd flow it also checks that the live principal is the one reviewed by the consent step. The command updates only this setting and verifies the result before upload. Changing an app setting can restart an existing Function before the ZIP is submitted. Coordinate the update with any active schedule and avoid concurrent configuration writes during deployment. Raw ZIP uploads need that binding already staged. The worker opens fresh ARM and Graph managed-identity sessions, checks the ARM token principal against the staged identity, and matches Graph's effective client and tenant to the verified ARM identity. For a tenant-only ARM context, the deployment setting supplies the subscription. When ARM provides a subscription context, it must match. If the binding is missing, stale, or mismatched, the worker stops before assessment, claim or report publication. Inspect the Function worker logs for failures before identity verification, since the worker cannot yet write a validation receipt.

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

## Optional Maester 3.0 Graph checks

The broad default assessment excludes two families that require new application
roles. `CIS.M365.5.3.2` and `CIS.M365.5.3.3` use `AccessReview.Read.All`.
`MT.1238` through `MT.1251` use `DeviceManagementApps.Read.All`.
Set the Function app setting `MAESTER_ENABLE_ADDITIONAL_GRAPH_CHECKS=true` to
select these checks. An administrator can grant those roles separately to the
worker identity after review. Enabling the checks grants no permissions.

## Defender for Identity health issues

MT.1059 uses the Microsoft Graph beta health issues route. Microsoft documents `SecurityIdentitiesHealth.Read.All` as its least-privileged application role and limits health issues API availability to the Defender for Identity plan or supported Microsoft 365 E5/A5/G5/F5 Security service plans. A successful subscribed SKU read can establish the directory licensing signal. Workspace provisioning and API entitlement require separate provider evidence. See [Graph health issues permissions](https://learn.microsoft.com/en-us/graph/api/security-identitycontainer-list-healthissues?view=graph-rest-beta), [Graph security API availability](https://learn.microsoft.com/en-us/graph/api/resources/security-api-overview#health-issues), and [Microsoft Entra service plan identifiers](https://learn.microsoft.com/en-us/entra/identity/users/licensing-service-plan-reference).

1. Verify the exact Function system-assigned identity and its Graph application role using the private permission review. For an approved disposable diagnostic, verify the expected app-only Microsoft Graph audience, tenant, principal, client and role claims on the worker's token and use a known Graph read as a control. Keep the package, identity and request binding exact. Record match flags, HTTP status, Graph error code, request ID and UTC time. Keep tokens, response bodies, tenant identifiers and report content out of shared logs.
2. Ask a reader who already has Defender for Identity settings access to check **Settings > Identities > General > About** for the existing workspace, license count and region. An authorized reader can also check the deployment's sensor and health views. Open Identity settings only after confirming that the workspace is onboarded. Microsoft documents automatic onboarding for new workspaces when entering Identity settings, so leave the page unopened if onboarding is unverified. The Graph sensor list is a separate reader operation with its own permission. See [workspace details](https://learn.microsoft.com/en-us/defender-for-identity/settings-about), [Defender portal onboarding](https://learn.microsoft.com/en-us/defender-for-identity/microsoft-365-security-center-mdi), [Defender identity roles](https://learn.microsoft.com/en-us/defender-for-identity/role-groups), and [Graph sensor permissions](https://learn.microsoft.com/en-us/graph/api/security-identitycontainer-list-sensors?view=graph-rest-1.0).
3. On a failed validation, use the CLI's worker invocation ID to find the Function logs. A confirmed MT.1059 HTTP 401 emits `assessment.discoveryFailed family=MT.1059 reason=http401`. If the Graph control succeeds and the health issues route still returns 401 with the expected role, keep the assessment failed and preserve the last good report. An authorized diagnostic can compare v1.0 and beta using the same worker identity. If both reject it, retain their separate request IDs and timestamps for the tenant's Microsoft support contact to investigate workspace and backend entitlement. An authorization or incomplete-response error is separate from a successful, validated empty collection. See [Graph troubleshooting and correlation](https://learn.microsoft.com/en-us/powershell/microsoftgraph/troubleshooting) and [Microsoft Defender support](https://learn.microsoft.com/en-us/defender-for-identity/support).

## Native assessment readiness

Native qualification requires separately approved staging with schedules and post-provision validation disabled. The normal azd wizard can enable validation, and an assignment review is not authorization to dispatch.

The maintained ordinary, approved custom-package and data-only drift assessments all retain the locked built-in discovery. An unresolved MT.1059 provider error blocks successful native qualification of those paths. Keep the original custom and drift acceptance criteria, including the approved immutable inputs and private report and rollback checks. Resume in an authorized tenant where the required operations are healthy. A single Function invocation verifies only the provider operations it executes. Ordinary timer execution and App Service report access require their own runtime and audience evidence.

## Fresh and existing deployment sequence

On a fresh environment, azd provisions the Function with its timer paused, displays the new system-assigned principal and operation-specific request, and waits for an authorized administrator to approve the exact roles. After verifying the approved assignments, azd deploys the package and can validate it through the on-demand endpoint. A declined or failed consent never uploads the candidate package.

For an existing deployment, use the read-only review before running azd up when you need to keep its schedule active while reviewing permissions. A reprovision deliberately pauses the existing weekly timer and announces this before ARM provisioning. If consent is declined after ARM provisioning, the timer stays paused and the previous ZIP remains active. To resume the prior schedule, use the previously verified successful deployment only after fresh readback confirms that the exact active package, principal and effective access still match the previous evidence. If any changed, qualify the selected deployment before resuming.

### Explicit schedule resume

Provisioning, including reprovisioning, stages the timer disabled during the deployment window. Post-provision can run the on-demand validation with the timer disabled. Once you have verified the exact active deployment and managed identity, correlated a successful validation, and approved scheduled operation, enable the timer explicitly for the selected Function:

```sh
az functionapp config appsettings set --subscription <subscription> --resource-group <group> --name <function> --settings AzureWebJobs.MaesterTimerTrigger.Disabled=false --output none
```

Before enabling, recheck the exact Enabled subscription and verify that the active ZIP or deployment ID and principal still match the validation evidence. A deployment or identity change requires another verification. Keep scheduling paused for disposable qualification.
