# Approved drift validation on the Function App

The scheduled Function excludes the upstream MT1060 drift suite. Neither an app setting nor a process value can enable it. Approved drift requires an explicitly prepared Function ZIP and a dedicated validation request with the same one-use ID. The approved ZIP uses locked Maester 2.2.0. The separate Maester 3.0.0 qualification build excludes MT.1060 and rejects approved drift requests or packaged drift inputs.

## Prepare the package offline

Use PowerShell 7.6 or later. Place the archives listed in `runtime-packages.lock.json` for the selected plan and profiles in a local directory. The package builder checks those archives against the lock.

Have the reviewer approve the exact UTF-8 `approval.json` bytes and communicate their lowercase SHA-256 independently. The record has these required fields.

| Field | Expected value |
| --- | --- |
| `schemaVersion` | String `1.0` |
| `tenantId`, `runId` | Canonical lowercase GUIDs for the expected tenant and one validation request |
| `environment`, `functionAppName` | Exact azd environment and lowercase Function App name |
| `baselineManifestSha256`, `currentManifestSha256` | Lowercase SHA-256 of each approved manifest |
| `producerId`, `producerRevision` | Approved capture producer and its exact 40-character lowercase Git revision |
| `maxAgeMinutes` | Integer from 1 through 60. The current capture must still be fresh at execution. |

Prepare a new ZIP using the existing package command. Set the variables to the reviewed inputs before invoking it.

```powershell
./scripts/Deploy-FunctionCode.ps1 -SubscriptionId $subscriptionId `
  -ResourceGroupName $resourceGroupName -FunctionAppName $functionAppName `
  -ApprovedDriftApprovalPath $approvalPath -ApprovedDriftApprovalSha256 $approvalSha256 `
  -ApprovedDriftInputRoot $inputRoot -ApprovedDriftModulePackageDirectory $packageDirectory `
  -ApprovedDriftOutputPath $outputZip
```

This invocation creates a ZIP and returns its path and SHA-256. It uses the already acquired module archives and does not contact Azure. The ZIP contains the approved inputs, so store and transfer it as private assessment data. Retain the exact ZIP digest and approved scope with the native qualification record.

## Qualification and output

The Function template configures PowerShell 7.6 on Flex Consumption (FC1) and App Service Basic (B1). Live qualification requires verifying the selected worker and the exact ZIP, target and approval digest. It also requires authorization for deployment, native assessment, private report access, retention, rollback and cleanup. An offline build or passing CI establishes source behavior only.

After those gates are met, the authorized operator uses the maintained validation command with `-ApprovedDriftRunId` set to the reviewed run ID and `-TenantId` set explicitly. It checks the live ARM subscription and expected tenant, sends one trigger request with the explicit approved mode, and rejects any ordinary validation receipt. Resolve an uncertain POST using the existing receipt and archive evidence before taking another action. If a fresh request is needed, use a newly reviewed approval and package.

The operator's signed-in Azure identity needs existing Blob data read access to the private validation receipts. Azure Resource Manager access to the Function App alone does not provide this access. The validation command checks for an unused receipt before requesting the host key and stops on HTTP 403. Verification of the private report also requires read access to the archive container.

The worker checks the app and azd environment, then the connected ARM and Graph tenants. It reserves the request once in the private validation container before assessment. Concurrent or repeated deliveries cannot replace that claim or complete another invocation. It verifies and stages both manifests and the case data, runs the locked upstream suite and checks the expected comparison counts. It restores process state, rejects comparison errors, and removes input staging before publication. Output goes to the existing private archive as `maester-approved-drift-<runId>.html.gz`, with a create-only write. A successful validation receipt follows only after the report upload and owned scratch cleanup. The shared dashboard and mail routing are bypassed for this assessment.
