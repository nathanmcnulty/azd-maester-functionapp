# azd-maester-functionapp

Deploys a production-style Maester automation solution on Azure with:

- Azure Function App (PowerShell 7.6, Flex Consumption FC1 by default, timer-triggered)
- Managed identity + Graph permissions
- Storage-backed report history (`archive`) and latest pointer (`latest/latest.html`)
- Optional App Service + Easy Auth portal in WebApp mode

The deployed assessment uses Maester **3.0.0** with the broad built-in assessment and the configured connectors. See the [coverage and permission changes](docs/maester-300-qualification.md).

## Quickstart (recommended)

Requires PowerShell 7.6 or later. Offline repository tests use Pester 6.2 or later.

From the repository root in PowerShell 7.6+, install and explicitly select the
same test dependency as CI:

```powershell
Install-Module Pester -RequiredVersion 6.3.0 -Scope CurrentUser -Force
Import-Module Pester -RequiredVersion 6.3.0 -Force
Invoke-Pester -Path ./tests -CI
```

After `azd init -t nathanmcnulty/azd-maester-functionapp`, run from the template root:

Follow the [administrator sign-in steps](docs/operator-authentication.md), then run `azd up`.

## Versioning and shared components

This template uses the stable Maester module `3.0.0`. Shared azd hooks,
permission setup, and the optional report web app are vendored from
`nathanmcnulty/azd-reference` and recorded in `azd-components.lock.json`.

The original multi-variant catalog remains available at
[`nathanmcnulty/azd-maester`](https://github.com/nathanmcnulty/azd-maester) while
the migration is being completed.

During interactive `azd up`, the preprovision wizard prompts for:

- Include Web App / Exchange / Teams / Azure
- Security group object ID (required when Web App is enabled)
- Azure RBAC scopes (when Azure is enabled)
- Optional mail recipient

For non-interactive runs (`azd up --no-prompt`), if `AZURE_RESOURCE_GROUP` is set, `preup` creates it automatically when missing.

## Advanced options (optional)

You can optionally enable additional data collection/connectivity for Maester by enabling one or more include options in the `azd up` wizard.

- `IncludeExchange`
  - Bundles the SHA-256 verified `ExchangeOnlineManagement` module in the deployment package.
  - Grants the Function App managed identity the Exchange app permission required for app-only Exchange Online access.
  - Creates/links an Exchange service principal for the managed identity and assigns the Exchange RBAC role `View-Only Configuration` (best-effort).
- `IncludeTeams`
  - Bundles the SHA-256 verified `MicrosoftTeams` module in the deployment package.
  - Assigns the Entra directory role `Teams Reader` to the Function App managed identity.
- `IncludeAzure`
  - Grants Azure RBAC `Reader` to the Function App managed identity at one or more scopes.
  - Scopes can be management groups and/or subscriptions.

### Permission behavior

- Azure RBAC, Entra directory roles, Exchange assignments, and Microsoft Graph app-role assignments are separate authorities.
- Some environments already have the required Microsoft Graph permissions consented and assigned. If Graph consent has not been completed previously, the deployment may require a **Global Administrator or Privileged Role Administrator**. See the selected profile and permission sections for solution-specific details.
- If a step fails due to missing privileges, the scripts will:
  - Prompt you to **Stop** or **Skip** in interactive runs.
  - Default to **Skip + continue** in non-interactive runs (CI).
- Toggling an option from `Yes` to `No` in a later `azd up` run is additive only and does **not** revoke prior assignments.
- Revocation/best-effort cleanup runs on `azd down` (predown hook).

What this does:

- runs preprovision checks/auth + interactive wizard
- provisions infra and runs postprovision setup + validation hooks

## Modes

- **Quick**: Function App + Storage
- **WebApp**: Quick + Web App (Entra auth restricted by security group)

For a manual postprovision retry after a successful provision, run
`./scripts/Setup-PostDeploy.ps1 -EnvironmentName <selected-environment> -SubscriptionId <selected-subscription> -TenantId <expected-tenant> -ResourceGroupName <deployed-resource-group>`.
Setup reads that environment's exact `functionAppName`, `functionAppPrincipalId`, `STORAGE_ACCOUNT_NAME` and optional
`WEB_APP_NAME` and `WEB_APP_ENABLED` deployment outputs; a false enablement output skips Easy Auth even
when other Web Apps exist in the resource group. Missing or mismatched targets
stop setup before role assignments or Easy Auth changes. The postprovision
summary uses the Function App and optional Web App's exact hosting plan IDs.

Setup, direct ZIP deployment, and direct validation require the expected tenant
via `-TenantId` or `AZURE_TENANT_ID`. They check fresh ARM subscription metadata
for the exact selected subscription, tenant, and `Enabled` state; cached CLI
account state is insufficient. ZIP deployment rechecks after packaging. See
[fresh target guards and migration](docs/fresh-target-validation.md).

Defaults:

- `PERMISSION_PROFILE=Extended`
- `WEB_APP_SKU=F1`
- resource group pattern: `rg-<environment>-<location>` (override with `AZURE_RESOURCE_GROUP`)

## Operations

- Remove environment + Azure resources (includes predown cleanup):
  `azd down -e <env> --force --purge`
- Optionally remove local azd env:
  `azd env remove <env> --force`

### Cleanup details

`azd down` runs `scripts/Run-AzdPreDown.ps1`, which performs best-effort cleanup for tenant/scope-level assignments created by advanced options, including:

- Teams directory role assignments (`Teams Reader`) created by this environment
- Azure RBAC role assignments created by this environment (at selected scopes)
- Exchange Online permissions/assignments created by this environment (best-effort)

The generated setup summary in `outputs/<env>-setup-summary.md` includes tracked assignment IDs used for cleanup.

Use the exact environment selected for teardown. The legacy hook stops if it
cannot verify that selection or finds a managed ownership receipt, journal,
sidecar, or output for the selected environment. Preserve those records and
use the reviewed ownership workflow for that environment. Legacy cleanup uses
the same verified environment values that the guard checked.

If a tracked role deletion fails, predown finishes the remaining best-effort
attempts, then returns an error so `azd down` stops. Use the warning and setup
summary to verify the exact assignment in Azure or Entra and resolve any
remaining assignment before continuing teardown. A failed deletion provides no proof of absence.
See [predown recovery](docs/predown-recovery.md) for reconciling verified-absent
IDs in the same azd environment after partial cleanup.

## Architecture

```
┌──────────────────────────────────────────────────────────────────┐
│ Azure Functions (Flex Consumption FC1 by default)                │
│   ┌────────────────────────────────────────────────────────┐     │
│   │ Function App (PowerShell 7.6, Linux)                   │     │
│   │ Timer trigger: Sunday midnight UTC                     │     │
│   │ MI: System-Assigned                                    │     │
│   └──────┬─────────────────────────────────────────────────┘     │
│          │                                                       │
└──────────┼───────────────────────────────────────────────────────┘
           │
    ┌──────┼──────────────────────────────────────────────┐
    │      ▼                                              │
    │  ┌──────────┐  ┌──────────┐  ┌──────────┐           │
    │  │ Graph    │  │ Storage  │  │ Web App  │ optional  │
    │  │ + EXO    │  │ archive/ │  │ Easy Auth│           │
    │  │ + Teams  │  │ latest/  │  │ portal   │           │
    │  └──────────┘  └──────────┘  └──────────┘           │
    └─────────────────────────────────────────────────────┘
```

## Script map

- azd hooks: `scripts/Run-AzdPreUp.ps1`, `scripts/Run-AzdPreProvision.ps1`, `scripts/Run-AzdPostProvision.ps1`, `scripts/Run-AzdPreDown.ps1`
- Internal setup/validation: `scripts/Setup-PostDeploy.ps1`, `scripts/Invoke-FunctionValidation.ps1`
- [Historical B1 deployment and Exchange connection evidence](docs/historical-function-target-qualification.md)
- Function deployment: `scripts/Deploy-FunctionCode.ps1`

## Runtime behavior

- Weekly schedule (Sunday midnight UTC). To run at a different time or frequency, edit the `schedule` value in `src/MaesterTimerTrigger/function.json` (e.g. `"0 30 6 * * 1"` for Monday 6:30 UTC), then re-deploy the function code.
- Default plan: FC1 (Flex Consumption) — serverless, pay-per-execution, 30-minute timeout. Alternatively set `FUNCTION_APP_PLAN` to `B1` (App Service Basic). Both supported plans use a 30-minute function timeout.
- Existing Linux Consumption (Y1) apps need a separate migration to Flex Consumption before moving to PowerShell 7.6. Follow the [Azure Functions migration guide](https://learn.microsoft.com/azure/azure-functions/migration/migrate-plan-consumption-to-flex) and validate the new app before retiring the original.
- All plans bundle exact modules from `runtime-packages.lock.json`; `scripts/Deploy-FunctionCode.ps1` verifies package SHA-256 before zip deployment. Managed dependencies are disabled. Update the lock only after reviewing and testing the exact new packages.
- The Azure Functions extension bundle is constrained to the available 4.32.0 release; the Functions host obtains this platform bundle from Microsoft's CDN.
- Runner script: `src/MaesterTimerTrigger/Invoke-MaesterRun.ps1`
- Custom tests are off by default. See [Custom test packages](docs/custom-test-packages.md) for offline package approval, build and validation.
- On-demand validation invokes `src/MaesterValidationTrigger` with a new request ID and waits for its private `validation/<request ID>.json` completion receipt. A timeout, failed invocation, or missing receipt fails validation; a scheduled run or a fresh `latest.html` cannot satisfy it.
- [Approved drift validation](docs/approved-drift-validation.md) uses an independently approved offline ZIP and a dedicated validation request.
- Outputs:
  - `archive/maester-report-<timestamp>.html.gz`
  - `latest/latest.html`
- In WebApp mode, latest report is published to Web App `index.html`
- The Function uses its system-assigned managed identity for Microsoft Graph. [Review the operation-specific Graph application roles](docs/function-graph-permissions.md) with an authorized tenant administrator before deploying the worker.
- Signed-in deployment user is granted `Storage Blob Data Reader` on the solution storage account
- Blob soft delete is enabled for 1 day, with blob versioning disabled
- Archive uploads are gzip compressed and written directly to Cool tier
- Lifecycle policy moves `archive` blobs to Cold tier after 180 days and deletes after 365 days
- Key resources are tagged and protected with `CanNotDelete` locks by default
- Function App identity uses `Website Contributor` (least privilege for web content publish) on the optional Web App

## Security recommendations

This solution is reasonably secure, but there are additional controls you may choose to implement based on your organization requirements:

- **Storage private networking:** Use Private Endpoint + storage firewall rules to restrict data plane access to approved networks only.
- **Function App networking:** Use VNet integration and private endpoints for network isolation.
- **Web App private networking:** Use App Service Private Endpoint and access restrictions if your organization requires private-only ingress.
- **Centralized logging:** Send resource logs/metrics to a central Log Analytics workspace (or SIEM) for audit and incident response.
- **Conditional Access:** Apply tenant-wide baseline Conditional Access policies for user sign-in controls (MFA, device/risk posture).

## Reference docs

- Azure Developer CLI overview: https://learn.microsoft.com/azure/developer/azure-developer-cli/
- azd templates: https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-templates
- azd hooks/extensibility: https://learn.microsoft.com/azure/developer/azure-developer-cli/azd-extensibility
- Manage azd environment variables: https://learn.microsoft.com/azure/developer/azure-developer-cli/manage-environment-variables
- Azure Functions hosting options: https://learn.microsoft.com/azure/azure-functions/functions-scale
- Azure Functions PowerShell guide: https://learn.microsoft.com/azure/azure-functions/functions-reference-powershell
- Azure Functions module bundling: https://learn.microsoft.com/azure/azure-functions/functions-reference-powershell#dependency-management
- App Service custom domain: https://learn.microsoft.com/azure/app-service/app-service-web-tutorial-custom-domain

Configuration drift is disabled by default. The runner isolates inherited drift input
from the ordinary assessment. See [drift isolation and remaining gates](docs/drift-isolation.md)
(MFUNC-009 and MFUNC-010).


### Build and verify an offline Function package

Use a checkout at the approved commit, a private output parent, and local
PowerShell Gallery archives matching `runtime-packages.lock.json`. Choose the
same plan and optional module switches when building and verifying.

```powershell
$revision = git rev-parse HEAD
./scripts/Build-FunctionPackage.ps1 -Plan FC1 -SourceRevision $revision `
  -PackageDirectory ./locked-archives -OutputDirectory ./review-package

./scripts/Build-FunctionPackage.ps1 -Verify -Plan FC1 -SourceRevision $revision `
  -PackageDirectory ./locked-archives -OutputDirectory ./review-package
```

The output directory contains `function.zip` and `manifest.json`. The manifest
records the source commit, lock digests, build options, runtime versions, and
each ZIP member's SHA-256 and attributes. Verification rebuilds from the
approved Git commit and checksum-pinned archives, then compares both files.
Use the same platform, PowerShell and .NET versions, and file creation modes
for byte-for-byte comparison. The offline command has no deployment step.

#### Submit an approved offline package

For a separately authorized deployment, use the explicit prepared-package
inputs. Set the digest and revision from the operator's approval record.
Use the approved plan and module switches from the offline build, plus the
expected tenant, subscription, Function app and system-assigned principal.

```powershell
./scripts/Deploy-FunctionCode.ps1 -SubscriptionId $subscriptionId -TenantId $tenantId `
  -ResourceGroupName $resourceGroup -FunctionAppName $functionApp `
  -ExpectedPrincipalId $principalId -Plan FC1 `
  -PreparedPackageDirectory ./review-package -PreparedPackageSha256 $approvedSha256 `
  -PreparedSourceRevision $approvedRevision -PreparedModulePackageDirectory ./locked-archives
```

The script verifies a private snapshot by independently rebuilding the ZIP
and manifest. It checks the Linux Function identity and attached Linux plan before
submission, then hashes the exact transport ZIP and records submission intent.
The caller's original ZIP and manifest remain in place. A confirmed CLI result
removes the temporary snapshot. An unconfirmed submission retains its private
ZIP and intent for reconciliation before another attempt. The intent records
what was prepared for submission. Verify the remote result separately.

This opt-in accepts the standard locked package. Approved custom and drift
packages use their own arguments and cannot be combined with these inputs.

## Local template upgrades

From the initialized project's root, run the helper from a separate trusted
Git checkout of the reviewed target release. Both version tags must be
available in that checkout. Use versions that match the installed source and
the approved target. An installation without a verified source tag needs manual
review.

```powershell
../upstream/scripts/Update-Solution.ps1 -Source ../upstream -From v0.1.0 -To v0.1.1
```

Review the proposed changes and release notes before repeating with `-Apply`.
The helper changes local source files and preserves azd environments and their
ownership records under `.azure/`, reports, and GitHub workflows. Review [Predown recovery](docs/predown-recovery.md)
before running any deployment or recovery operation.

To prepare release metadata, use a full checkout of the exact approved tag
and confirm that the version in `azure.yaml` matches the tag. Set `NOTES`
to the release and migration guidance. Select `routine`, `permissions`,
`configuration`, `both`, or `review` when uncertain. Review host-specific
settings when selecting the impact, including settings outside the main Bicep
files. Generate the asset for the existing release process.

```powershell
$env:NOTES = '<release and migration guidance>'
python3 scripts/solution_release.py 0.1.1 (git rev-parse HEAD) review > azd-solution-update.json
```

Attach the asset to the approved release for that same tag. The generator
describes only the previous stable tag, when one exists. It does not publish a
release or grant approval for deployment.
