# Maester 3.0.0 Promotion and Offline Qualification for Azure Functions

The normal `azd` deploy path (`scripts/Deploy-FunctionCode.ps1` via
`scripts/New-FunctionPackage.ps1`) builds Maester `3.0.0` directly from
`runtime-packages.lock.json` while preserving the existing Linux PowerShell 7.4
worker settings for `FC1`, `B1`, and `Y1`. Both the promoted `3.0.0` package and
the offline `-Maester220Baseline` legacy-branch compatibility helper share the
same staging, SHA-256 module verification, `managedDependency = false`
configuration, and atomic ZIP builder.

The published [Maester 3.0.0 Gallery package](https://www.powershellgallery.com/packages/Maester/3.0.0)
is pinned in `runtime-packages.lock.json` to SHA-256
`56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`,
matching the reviewed Container Apps Job evidence-gate and promotion patterns
(`#69`/`#70`) and the offline qualification draft `#51`.

## Security and Reliability Hardening

- **Worker parameter-binding parity:** `src/MaesterTimerTrigger/run.ps1`
  declares only `($Timer, $TriggerMetadata)` matching `function.json` (`Timer`),
  and `src/MaesterValidationTrigger/run.ps1` declares only
  `([string]$ValidationRequest, $TriggerMetadata)` matching `function.json`
  (`ValidationRequest`). Both delegate to the shared runner
  `src/MaesterTimerTrigger/Invoke-MaesterRun.ps1`, preventing Azure Functions
  PowerShell worker load failures across `FC1`, `B1`, and `Y1`.
- **Shipped core controls, enabled workload evidence, and `MT.1060` exclusion:**
  `src/MaesterTimerTrigger/Maester300Assessment.ps1` follows the reviewed
  Container `#69`/`#70` evidence contract: it validates `SchemaVersion = 2.1`,
  `CatalogVersion = 3.0.0`, `EndOfJson = 'EndOfJson'`, `RunMetadata.RunId`,
  `TenantId`, all seven outcome counters, zero `Error` rows, shipped native core
  controls `MT.1068` (`tests/maester/entra/Test.MT.1068.ps1`) and `MT.1069`
  (`tests/maester/entra/Test.MT.1069.ps1`), and executed shipped controls for
  every enabled workload (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`).
  `scripts/FunctionValidation.Core.psm1` (`Assert-MaesterValidationReceipt`) and
  `scripts/Invoke-FunctionValidation.ps1` require `assessment.workloads` and
  assert executed shipped controls for every expected optional workload.
  Failed Exchange Online or Teams connections fail the run rather than warning
  and continuing, and `INCLUDE_AZURE=false` clears any warm-start Az context
  before `Invoke-Maester`.
  **Intentional coverage exclusion (`MT.1060`):** `Invoke-Maester300Assessment`
  explicitly excludes `MT.1060` (*"Drift folders should match their baseline."*,
  `Test-MtDriftFolder`) via `ExcludeTestId = @('MT.1060')` because the stateless
  Azure Function runs against an empty temporary test folder (`no-custom-tests`)
  with no mounted repository or local drift-baseline folder; there is no
  compatibility path for local drift-folder comparison in this Function App
  deployment.
- **Immutable verified bytes, raw stored single-gzip readback, and digest-bound receipts:**
  `Get-Maester300AssessmentEvidence` verifies `assessment.json` SHA-256 against
  the typed result, verifies the pinned `assets/ReportTemplate.html` SHA-256
  (`7ADAC152B617DEDE727DD268D45A887F13AAA21E410911FEBE2F09C109B05F22`), and
  verifies `assessment.html` bytes against `Maester\Get-MtHtmlReport -RedactUserIdentity None`.
  Publication compresses and uploads those verified in-memory bytes directly
  without reopening `assessment.html` from disk. Each archive blob is uniquely
  named (`maester-report-<timestamp>-<runId>.html.gz`), and
  `validation/<validationId>.json` records runtime versions, `runId`,
  `reportSha256`, `jsonSha256`, `counts`, `coreCases`, `workloads`, and exact
  `publication` state including `archiveBlob`. `scripts/Invoke-FunctionValidation.ps1`
  reads back the archive via `Invoke-RawHttpGet` (`AutomaticDecompression = None`)
  and `Resolve-MaesterArchiveBytes -RequireGzipStored` (rejecting both
  uncompressed and double-gzipped blobs), `latest.html`, and configured Web App
  `index.html`, and asserts SHA-256 parity with the receipt digest.
- **Private authenticated Web App verified before triggering, before storage writes, and at publication:**
  `scripts/Setup-PostDeploy.ps1` configures and verifies Easy Auth
  (`authsettingsV2` with HTTPS, Entra ID as the sole enabled provider, strict
  unauthenticated denial, empty `excludedPaths`, no unexpected `identities`, and exact expected
  security group) **before** deploying Function App code. `scripts/Invoke-FunctionValidation.ps1`
  checks the worker's hosted destinations and verifies `authsettingsV2` against
  the expected group **before** triggering validation and rechecks at readback.
  The ordinary azd flow passes the wizard's `SECURITY_GROUP_OBJECT_ID` into the
  Function App settings through Bicep. Existing private Easy Auth remains a
  prerequisite until the setup client lands.
  At runtime, `Invoke-MaesterRun.ps1` verifies `authsettingsV2` **before**
  running assessment or writing `archive`/`latest`, and rechecks inside
  `Publish-WebAppContent -VerifyPrivateAuth` before any Kudu `PUT`.
- **Mail-enabled 3.0.0 promotion blocked before provisioning until mailbox scope is verified (2.2.0 retained):**
  Because effective Exchange mailbox scoping (RBAC for Applications /
  ApplicationAccessPolicy) and hosted `MAIL_SENDER` wiring are not verified on
  this candidate, `scripts/Run-AzdPreProvision.ps1`, `scripts/Setup-PostDeploy.ps1`
  (checking both operator environment and hosted Function App `appsettings/list`),
  and `scripts/FunctionConsentGate.psm1` block mail-enabled 3.0.0 promotion
  before provisioning or deployment. The standalone validator also blocks
  mail-enabled 3.0.0 before triggering. The preprovision hook uses the current azd
  scope and evaluates the same name expression as the deployment template with
  Azure CLI's Bicep `build-params`, even if `FUNCTION_APP_NAME` is stale.
  Mail-enabled deployments should remain on
  the retained Maester `2.2.0` baseline until effective mailbox scope
  verification lands. (The runtime `Send-Maester300Mail` path retains strict
  sender/recipient separation, exact single-recipient validation, and HTTP 202
  `GraphAccepted` verification.)
- **Azure Storage REST date headers:** All Blob `PUT`, `HEAD`, and `GET`
  requests include a fresh RFC1123 GMT `x-ms-date` header alongside
  `x-ms-version: 2021-12-02`.
- **Unambiguous no-write package-only promotion, `#43` consent gate, and preserved cleanup journals:**
  `scripts/Run-AzdPreProvision.ps1` blocks `PACKAGE_ONLY=true` /
  `SKIP_GRAPH_GRANT_CHANGES=true` through `azd up` so Bicep provisioning cannot
  evaluate ARM role assignments. Already-approved identities promote via
  `scripts/Promote-FunctionPackageOnly.ps1` (bypassing Bicep provisioning,
  performing zero ARM/RBAC/Graph/Exchange/Teams/Azure/EasyAuth writes, and
  preserving existing `EXO_APPROLE_ASSIGNMENT_IDS`, `TEAMS_READER_ROLE_ASSIGNMENT_IDS`,
  and `AZURE_ROLE_ASSIGNMENT_IDS` cleanup journals). Post-grant verification
  (`Assert-MaesterGraphGrantDelta`) checks complete assignment identities
  (`id|principalId|resourceId|appRoleId`) across all resources.
- **Clean wrapper output, post-success ZIP rotation, and verified rollback:**
  `scripts/New-FunctionPackage.ps1` logs via `Write-Host` so
  `scripts/Deploy-FunctionCode.ps1 -PassThru` emits a single strict-mode result
  object. `Deploy-FunctionCode.ps1` submits the newly built temporary ZIP to
  `config-zip` and rotates the previous retained ZIP to
  `<name>.prev-<timestamp>-<sha8>.zip` **only after** `config-zip` succeeds, so
  a failed promotion never overwrites the last known-good retained package.
  Rollback validation (`scripts/Invoke-FunctionValidation.ps1 -LegacyMaester220`)
  rehashes the independently read active ZIP on mounted B1 and Linux Y1
  remote-package layouts. It rejects 3.0.0 receipts and requires a fresh
  `latest/latest.html` with a new ETag and current Last-Modified header.
  The local baseline ZIP and hash journal are preserved before activation and
  checked again on retry. Offline tests cover these readbacks and recovery from
  a failed metadata write. Exact-byte validation on FC1 and extracted B1
  remains open as described in the hosted lab runbook.

## Open Dependency Analysis (`#43`–`#48`)

The Function App's open drafts `#43`–`#48` sit on an unmerged prerequisite stack
(`#29` → `#31` → `#32` → `#43` → `#44` / `#45` → `#46` → `#47` → `#48`) that
switches Functions to PowerShell 7.6 and removes Linux Consumption (`Y1`). That
stack is intentionally **not** merged here so this candidate remains independently
lab-deployable on `origin/main`'s Linux PowerShell 7.4 worker:

- **#43 (`feat: adopt Maester 2.3 and explicit setup consent`):** Depends on
  `#32` → `#31` → `#29`. Upgrades vendored hooks from `0.1.7` to `2.1.0` and adds
  a tenant-owned setup public client with interactive consent planning. **`#43`
  is a prerequisite for any grant-changing lab or production path.** A
  package-only lab against an already approved managed identity (zero Graph
  grant changes, enforced by `scripts/FunctionConsentGate.psm1`) is a narrower
  exercise that does not mutate tenant grants.
- **#44 (`Track deployment ownership and verify azd down cleanup`):** Depends on
  `#43`; independent lifecycle cleanup work, not a runtime blocker.
- **#45 (`Build inspectable Function packages before deployment`):** Depends on
  `#43`. `scripts/New-FunctionPackage.ps1` and `scripts/Deploy-FunctionCode.ps1`
  already separate inspectable SHA-verified ZIP creation and retain the actual
  submitted ZIP digest; reconcile shared package manifest metadata when `#45`
  lands.
- **#46 / #47 (`Prevent duplicate Function validation executions` / `Fix native
  Function validation admission and separate access maintenance`):** Depend on
  `#45` → `#43`. `origin/main` continues to use `src/MaesterValidationTrigger`
  with correlated, digest-bound `validation/<validationId>.json` receipts.
- **#48 (`Fix scalar-user discovery in Function assessments`):** Patches a
  Maester `2.3.0` Pester `WhatIfDiscovery.ps1` scalar-hashtable bug that does not
  apply to Maester `3.0.0`'s native engine.

## Feature Compatibility (`2.2.0` → `3.0.0`)

| Capability | Status in 3.0.0 Candidate | Notes |
| --- | --- | --- |
| Hosting plans (`FC1`, `B1`, `Y1`) | Preserved | Linux PowerShell 7.4 (.NET 8); `functionTimeout` `00:30:00` (FC1/B1) or `00:10:00` (Y1); `managedDependency.enabled = false`. Both trigger entry points match their `function.json` bindings. |
| Locked modules (`runtime-packages.lock.json`) | Updated (`Maester 3.0.0`) | Only `Maester` changes (`2.2.0` → `3.0.0`); all other 8 locked modules remain unchanged. |
| Assessment engine & evidence | Hardened (`MT.1060` excluded) | `Maester300Assessment.ps1` validates schema `2.1`, shipped core controls `MT.1068`/`MT.1069`, enabled workload outcomes, exact JSON/HTML SHA-256, and in-memory verified bytes. `MT.1060` (local drift-folder baseline) is intentionally excluded because the stateless Function App has no local drift-baseline folder. |
| Optional workloads (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`) | Hardened | Connection failures for enabled Exchange/Teams fail the run; `INCLUDE_AZURE=false` clears Az context during assessment; enabled workloads require executed shipped controls in both runner and external validator. |
| Email notifications (`MAIL_SENDER` + `MAIL_RECIPIENT`) | Hardened | Requires a dedicated `MAIL_SENDER` separate from `MAIL_RECIPIENT`; uses `Send-MtMail -CreateBodyOnly` + direct Graph `POST /v1.0/users/{sender}/sendMail` only after archive, latest, and private Web App succeed; verifies HTTP `202` and records `GraphAccepted` separately from delivery. |
| Report storage & Web App (`archive`, `latest`, `index.html`) | Hardened | Unique archive blob names, fresh `x-ms-date` headers, verified in-memory bytes, private Easy Auth configured/verified before code deploy and before Kudu PUT, single archive decode on readback, and validator digest parity across archive, latest, and Web App. |
| Audit & consent privileges (`azd-permissions.json`, hooks `0.1.7`) | Gated | Zero silent grant expansion; `#43` setup client required for any Graph grant change (no CLI bypass); truly no-write `-PackageOnly` path for already-approved identities; existing or requested `Mail.Send` requires explicit scope review; complete post-grant delta verified. |

## Reproduce Offline Qualification

Use Linux PowerShell 7.4 and a writable scratch directory with at least 1 GiB
available. The tested engine is the official [PowerShell 7.4.17 Linux x64 release](https://github.com/PowerShell/PowerShell/releases/tag/v7.4.17)
on .NET 8.0.28. Gather the Gallery archives in `runtime-packages.lock.json` plus
`Maester.2.2.0.nupkg` for the legacy-branch compatibility test, named
`<name>.<version>.nupkg`.

```sh
/path/to/7.4/pwsh -NoProfile -NonInteractive \
  -File tests/Invoke-Maester300Qualification.ps1 \
  -PackageDirectory /path/to/packages -ScratchDirectory /path/to/scratch
```

## Rollback and Hosted Lab Acceptance

`-Maester220Baseline` in `scripts/New-FunctionPackage.ps1` is an **offline
legacy-branch compatibility test helper only**. Real hosted rollback MUST
deploy the **retained, previously validated 2.2.0 deployment ZIP bytes** on the
same Function App and managed identity, restore and compare runtime, timer
schedule/enablement, workload/mail settings, destinations, Easy Auth, and
complete Graph assignment IDs, and validate using the matching `origin/main`
baseline checkout.

Before merging or releasing, execute the scoped hosted lab acceptance runbook in
[docs/maester-300-lab-acceptance.md](maester-300-lab-acceptance.md).
