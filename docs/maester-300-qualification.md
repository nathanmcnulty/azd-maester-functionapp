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
- **Immutable verified bytes, single archive decode, and digest-bound receipts:**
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
  reads back the archive via `Resolve-MaesterArchiveBytes` (performing exactly
  one gzip decode whether or not `Invoke-WebRequest` transparently decoded
  `Content-Encoding: gzip`, and rejecting double-compressed payloads),
  `latest.html`, and configured Web App `index.html`, and asserts SHA-256 parity
  with the receipt digest.
- **Private authenticated Web App and all configured destinations required before mail and success receipt:**
  `scripts/Setup-PostDeploy.ps1` configures and verifies Easy Auth
  (`authsettingsV2` with HTTPS, Entra ID authentication, and at least one
  allowed security group) **before** deploying Function App code. At runtime,
  `Publish-WebAppContent -VerifyPrivateAuth` checks `authsettingsV2` before any
  Kudu `PUT`, and `scripts/Invoke-FunctionValidation.ps1` re-verifies
  `authsettingsV2` during readback. Missing `STORAGE_ACCOUNT_NAME`, archive
  upload failure, latest upload failure, incomplete Web App configuration
  (`WEB_APP_NAME` without `WEB_APP_RESOURCE_GROUP_NAME` or vice versa), missing
  private Easy Auth on the Web App, or Web App publish failure all fail the run
  before mail or a `Succeeded` receipt can occur.
- **Separate verified mail sender, scoped `Mail.Send` review, and truthful Graph acceptance:**
  Maester 3.0.0 mail notifications require a dedicated authorized sender
  mailbox (`MAIL_SENDER`) configured separately from `MAIL_RECIPIENT`; setting
  only one or setting them equal fails closed before assessment or grants.
  `Send-Maester300Mail` builds the exact Maester 3.0.0 HTML payload with
  `Maester\Send-MtMail -UserId $Sender -Recipient $Recipient -CreateBodyOnly`,
  verifies exact single-recipient targeting with no unexpected CC/BCC, submits
  to `POST https://graph.microsoft.com/v1.0/users/{sender}/sendMail` with
  `-OutputType HttpResponseMessage`, requires HTTP `202 Accepted`, and records
  `publication.mail = "GraphAccepted"` (separating Graph API acceptance from
  asynchronous mailbox delivery). Any existing or requested `Mail.Send` grant
  fails closed unless explicit mailbox-scope review (`-ApproveMailSendGrant` /
  `APPROVE_MAIL_SEND_GRANT=true`) is supplied.
- **Azure Storage REST date headers:** All Blob `PUT`, `HEAD`, and `GET`
  requests include a fresh RFC1123 GMT `x-ms-date` header alongside
  `x-ms-version: 2021-12-02`.
- **Pre-grant `#43` consent gate, truly no-write `-PackageOnly`, exact Exchange RBAC identity, and delta check:**
  `scripts/FunctionConsentGate.psm1` evaluates the Graph grant plan before any
  RBAC, Graph, Easy Auth, or code deployment writes occur. Because the `#43`
  tenant-owned setup client is not present on this branch, any missing Graph
  grant fails closed (`consent.setupClientPrerequisiteRequired`) and
  `-ApproveGraphGrantChanges` cannot bypass `#43` onto the Azure CLI token path.
  `-PackageOnly` / `-SkipGraphGrantChanges` provides a truly no-write
  permission path for already-approved managed identities: it skips Storage
  Blob Data Reader, Graph, Exchange, Teams, Azure RBAC, and Easy Auth write
  paths (verifying existing private Easy Auth read-only) before deploying the
  Function package. Post-grant verification (`Assert-MaesterGraphGrantDelta`)
  checks the complete assignment delta against the approved plan, and Exchange
  RBAC binds `New-ManagementRoleAssignment -App $principalId` by exact object
  ID rather than display name.
- **Clean wrapper output, retained previous ZIP, and true rollback support:**
  `scripts/New-FunctionPackage.ps1` logs via `Write-Host` so
  `scripts/Deploy-FunctionCode.ps1 -PassThru` emits a single strict-mode result
  object. When `-RetainPackagePath` already exists, `Deploy-FunctionCode.ps1`
  builds into a temporary path and rotates the previous ZIP to
  `<name>.prev-<timestamp>-<sha8>.zip` (persisting `PreviousPackagePath` and
  `PreviousPackageSha256`) rather than deleting it. Rollback deploys the
  retained, SHA-256-verified ZIP via `-PackagePath` + `-ExpectedPackageSha256`
  and validates via `scripts/Invoke-FunctionValidation.ps1 -LegacyMaester220`.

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
