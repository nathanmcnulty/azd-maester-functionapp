# Maester 3.0.0 Hosted Lab Acceptance Plan

This runbook defines the scoped hosted lab acceptance gates required before
merging or releasing the promoted Maester 3.0.0 Function App candidate. No live
Azure or tenant mutations are performed by the offline qualification build.

## Pre-flight, Timer Quiescing, and Baseline Preservation

Before deploying the 3.0.0 candidate to an approved isolated lab Function App:

1. **Retain the actual previously validated 2.2.0 deployment ZIP bytes.**
   - Export or retain the **exact previously deployed and validated 2.2.0 ZIP**
     from the baseline `origin/main` (`5d64da0d09bd78e320a71d436d56453273f34273`)
     deployment on the target Function App. Do **not** rely on
     `scripts/New-FunctionPackage.ps1 -Maester220Baseline` for hosted rollback
     (that switch is an offline legacy-branch test helper only and cannot restore
     locally customized timers or exact prior deployment bytes).
   - Record the retained 2.2.0 ZIP's exact SHA-256 digest and file path. If using
     `-RetainPackagePath` to preserve it during promotion, put the verified ZIP
     at that path before promotion. Keep the generated `.baseline.json` and
     its referenced ZIP together. Promotion verifies both on retry.
2. **Capture a complete baseline configuration snapshot on the same app and identity.**
   - Record the Function App hosting plan (`FC1`, `B1`, or `Y1`),
     `functionAppConfig.runtime` / `linuxFxVersion`, `host.json` timeout,
     timer trigger schedule and enablement (`AzureWebJobs.MaesterTimerTrigger.Disabled`),
     workload/mail settings (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`,
     `MAIL_RECIPIENT`), destination settings (`STORAGE_ACCOUNT_NAME`,
     `WEB_APP_NAME`, `WEB_APP_RESOURCE_GROUP_NAME`), optional Web App Easy Auth
     (`authsettingsV2`), managed identity `principalId`, and **complete Graph
     `appRoleAssignment` IDs** (plus any Exchange/Teams/Azure assignment IDs).
3. **Quiesce the scheduled timer during the isolated upgrade and rollback window.**
   - Set `AzureWebJobs.MaesterTimerTrigger.Disabled=true` before starting the
     upgrade so scheduled runs cannot race validation readbacks. Keep the
     override in place through acceptance or rollback, then restore the
     original timer state and verify schedule health.
4. **Verify exact ZIP readback is available before promotion.**
   - For mounted `B1`, require `WEBSITE_RUN_FROM_PACKAGE=1` and verify the
     active Kudu SitePackages pointer and ZIP. For Linux `Y1`, verify the
     hosted `WEBSITE_RUN_FROM_PACKAGE` release URL in the expected storage
     account's `function-releases` container. In either case, compare the
     independently read ZIP with the retained baseline SHA-256.
   - Leave rollback acceptance open and defer lab promotion on `FC1` or
     extracted `B1` until an authoritative active ZIP readback is available.
5. **Enforce the consent and mail prerequisites.**
   - The `#43` tenant-owned setup client and explicit consent plan is a
     **prerequisite for any grant-changing lab path**. On this branch,
     `-ApproveGraphGrantChanges` does **not** bypass `#43` onto the Azure CLI
     token path; any missing Graph grant or optional workload grant fails closed
     before RBAC, Graph, Easy Auth, or code writes.
   - A package-only lab against an **already approved managed identity** MUST
     run `./scripts/Promote-FunctionPackageOnly.ps1` directly (bypassing `azd up`
     / Bicep provisioning, which `Run-AzdPreProvision.ps1` blocks when
     `PACKAGE_ONLY=true`). It performs **zero** ARM, RBAC, Graph, or Easy Auth
     writes and preserves existing cleanup ownership journals
     (`EXO_APPROLE_ASSIGNMENT_IDS`, `TEAMS_READER_ROLE_ASSIGNMENT_IDS`,
     `AZURE_ROLE_ASSIGNMENT_IDS`).
   - Mail-enabled Maester `3.0.0` promotion is **explicitly blocked before
     provisioning** (`Run-AzdPreProvision.ps1`, `Setup-PostDeploy.ps1` hosted
     app-settings check, and `FunctionConsentGate.psm1`) because effective
     Exchange mailbox scoping is not verified on this candidate. Keep
     `MAIL_SENDER` and `MAIL_RECIPIENT` unset and remove `Mail.Send` for 3.0.0
     lab runs, or remain on the retained Maester `2.2.0` baseline for
     mail-enabled deployments.

## Acceptance Gates

### Gate 1: Actual Postprovision ZIP Digest, Activation, and Entry-Point Load

- Deploy via the normal postprovision path (`scripts/Setup-PostDeploy.ps1` /
  `scripts/Deploy-FunctionCode.ps1` with `-RetainPackagePath`), capturing and
  retaining the **actual ZIP bytes and SHA-256 digest submitted to `config-zip`**
  (recorded in `DEPLOYED_FUNCTION_PACKAGE_SHA256` and `outputs/<env>-setup-summary.md`).
- Compare the recorded SHA-256 digest against active deployment readback on each
  hosting layout being accepted. The exact ZIP readback limitations in Gate 7
  also apply here. The offline FC1, B1 and Y1 package builds establish ZIP
  contents and configuration. Hosted activation for each plan remains open.
- Verify hosted activation:
  - `host.json` has `managedDependency.enabled = false` and plan-appropriate
    `functionTimeout` (`00:30:00` for FC1/B1, `00:10:00` for Y1).
  - `requirements.psd1` is `@{}`.
  - Hosted worker resolves all bundled modules from `Modules/<Name>/<Version>/`
    with `Maester` at `3.0.0`, `MaesterTimerTrigger/Invoke-MaesterRun.ps1`, and
    `MaesterTimerTrigger/Maester300Assessment.ps1` present.
  - **Both** `MaesterTimerTrigger` and `MaesterValidationTrigger` load and index
    cleanly in the Azure Functions PowerShell worker with zero parameter-binding
    errors.

### Gate 2: Cold and Warm Start on Hosted Linux PowerShell 7.4

- Confirm the Function App runtime is Linux PowerShell 7.4 (.NET 8) on the target
  plan.
- Use the matching candidate validator (`scripts/Invoke-FunctionValidation.ps1`)
  for each run and **complete all readback checks for Run 1 before triggering
  Run 2**:
  - **Run 1 (Cold start):** Restart the Function App (`az functionapp restart`),
    invoke `scripts/Invoke-FunctionValidation.ps1` with a fresh GUID
    `validationId`, record cold-start latency, module import time, total
    assessment duration, memory headroom, and timeout margin, and complete
    Gate 5 readback before proceeding.
  - **Run 2 (Warm start):** Without restarting the host, invoke
    `scripts/Invoke-FunctionValidation.ps1` with a distinct GUID `validationId`.
    Confirm clean warm-start module reuse, no stale state across runs, distinct
    `invocationId` and `archiveBlob` values, and complete Gate 5 readback.

### Gate 3: Delegated Consent Plan, Managed Identity, and Complete Grant Recording

- Verify operator vs runtime identity separation:
  - Grant-changing paths require `#43` tenant-owned setup client and explicit
    consent review (enforced by `scripts/FunctionConsentGate.psm1`).
  - The Function App system-assigned managed identity holds only approved runtime
    application roles and has no permission-management or self-grant capability.
- Record **complete `appRoleAssignment` IDs** from Microsoft Graph:
  1. **Before promotion** (baseline pre-flight snapshot)
  2. **After promotion** (verified against selected `Minimal` or `Extended`
     profile; zero unintended deltas)
  3. **Immediately after rollback** (must match baseline)
- If optional workloads (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`,
  or `MAIL_RECIPIENT`) are enabled in lab scope, verify their connections and
  confirm the receipt's `assessment.workloads` and `publication.mail` fields
  report executed shipped controls and truthful delivery.

### Gate 4: Typed Error Refusal and Destination Failure Gating

- Exercise a controlled negative case where Maester 3.0.0 emits a typed `Error`
  row, malformed/tampered HTML or JSON, or a destination publication failure.
- Verify:
  - `Get-Maester300AssessmentEvidence` rejects the run before any report upload.
  - Zero new `archive/*.html.gz` blobs are uploaded on assessment refusal; any
    archive/latest/WebApp publication failure aborts before mail and before a
    `Succeeded` receipt.
  - `latest/latest.html` and Web App `index.html` remain unmodified on refusal.
  - No Graph `sendMail` call is attempted.
  - A correlated `validation/<validationId>.json` receipt records
    `status: "Failed"` with matching `validationId` and `invocationId`.

### Gate 5: Per-Run Private Archive, Latest, Web App, and Receipt Digest Readback

For **each** successful hosted validation run (completed **before starting the
next run**):

1. Read `validation/<validationId>.json` via Entra OAuth with fresh `x-ms-date`
   and verify `schemaVersion == 1`, `status == "Succeeded"`, exact `validationId`,
   nonempty `invocationId`, `runtime.maester == "3.0.0"`, `assessment.runId`,
   `assessment.reportSha256`, `assessment.jsonSha256`, reconciled `counts` with
   `ErrorCount == 0`, shipped `coreCases` (`MT.1068`, `MT.1069`), and
   `publication.archiveBlob`.
2. Download `archive/<publication.archiveBlob>`, verify `Content-Type: application/gzip`,
   `Content-Encoding: gzip`, and `AccessTier: Cool`, decompress locally, and
   assert its SHA-256 equals `receipt.assessment.reportSha256`.
3. Download `latest/latest.html`, verify `Content-Type: text/html`, and assert
   its SHA-256 equals `receipt.assessment.reportSha256`.
4. When optional Web App mode is enabled:
   - Verify unauthenticated HTTP access is denied (Easy Auth redirect) and an
     unauthorized user outside the configured security group is denied.
   - Read back `index.html` via authorized Kudu/viewer readback and assert its
     SHA-256 equals `receipt.assessment.reportSha256`.
5. Verify anonymous/unauthenticated Blob reads to `archive`, `latest`, and
   `validation` return HTTP 404/403 (`allowBlobPublicAccess: false`).

### Gate 6: Two Consecutive Hosted Runs

- Confirm Run 1 (cold start) and Run 2 (warm start) both pass Gate 5 before the
  next run starts, with:
  - Distinct `validationId`, `invocationId`, `assessment.runId`, and
    `publication.archiveBlob` values.
  - Both timestamped+runId archive blobs preserved in `archive/`.
  - `latest/latest.html` and configured Web App `index.html` matching Run 2's
    `receipt.assessment.reportSha256` byte-for-byte.

### Gate 7: Hosted Rollback to Retained Actual 2.2.0 Baseline

- Keep `MaesterTimerTrigger` quiesced during rollback.
- **Note on baseline commit `5d64da0d09bd78e320a71d436d56453273f34273`:**
  The historical `origin/main` baseline commit's `Deploy-FunctionCode.ps1`
  deleted temporary ZIPs after deploy, its `MaesterTimerTrigger/run.ps1`
  declared an extra unbound `$ValidationId` parameter, and both its validator and
  worker omitted `x-ms-date` on Blob REST requests. The current validator fixes
  readback requests. The retained worker still has its original binding and
  publication behavior, which can block hosted rollback acceptance. The
  offline 2.2.0 compatibility build exercises the current wrappers and does
  not establish that the original retained worker can publish a fresh receipt.
  Capture the exact deployed ZIP and exported Function App settings,
  `authsettingsV2`, and assignment IDs before promotion.
- Deploy the **retained, previously validated 2.2.0 baseline ZIP bytes** to the
  **same Function App and managed identity** using:
  `scripts/Deploy-FunctionCode.ps1 -PackagePath <retained-220.zip> -ExpectedPackageSha256 <baseline-sha256> -Plan <plan>`.
- Restore the captured pre-flight application settings and compare them with
  the baseline snapshot. Keep `AzureWebJobs.MaesterTimerTrigger.Disabled=true`
  through report readback and keep the package activation setting as described
  below. Run only the dedicated validation trigger in this window.
  - Runtime (`functionAppConfig.runtime` / `linuxFxVersion`)
  - Timer schedule
  - Workload and mail settings (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`,
    `INCLUDE_AZURE`, `MAIL_SENDER`, `MAIL_RECIPIENT`)
  - Destinations (`STORAGE_ACCOUNT_NAME`, `WEB_APP_NAME`,
    `WEB_APP_RESOURCE_GROUP_NAME`)
  - Easy Auth (`authsettingsV2`)
  - Complete Graph `appRoleAssignment` IDs (recorded immediately after rollback)
- Confirm the active package location before restarting. On `Y1`, Linux
  `config-zip` sets `WEBSITE_RUN_FROM_PACKAGE` to the uploaded release blob.
  Preserve that activation setting during settings restore, or reuse the captured
  pre-flight URL only if it still resolves to the exact baseline bytes. Treat
  package URLs containing SAS tokens as secrets.
- Restart the Function App to force a cold start on Maester `2.2.0`.
- Run `scripts/Invoke-FunctionValidation.ps1 -LegacyMaester220 ...` with the
  pre-flight `-ExpectedBaselinePackageSha256`. The validator checks actual hosted
  destinations and verifies Entra-only Easy Auth against the independently
  supplied viewer group before triggering. A legacy host that sends mail also
  requires an explicit `-ExpectedLegacyMailRecipient` matching its hosted
  `MAIL_RECIPIENT`.
- Repeat the independent package readback described in pre-flight. The validator
  supports mounted `B1` and the Linux `Y1` release-blob URL. It stops before the
  trigger on `FC1` and extracted `B1`, whose exact-byte rollback gates remain
  open. The supported layouts have been tested with mocked endpoints.
- For a supported layout, confirm:
  - Worker loads `Maester/2.2.0` and both triggers load cleanly.
  - A fresh correlated `validation/<validationId>.json` receipt reports
    `status: "Succeeded"`.
  - `latest/latest.html` (and Web App `index.html` when enabled) updates to the
    fresh 2.2.0 report and matches byte-for-byte. An existing latest blob must
    return a readable pre-trigger ETag. The post-trigger report must have a new
    ETag and a Last-Modified timestamp consistent with the trigger time.
  - Historical 3.0.0 archives in `archive/` remain intact.
- After successful readback, restore the original value or absence of
  `AzureWebJobs.MaesterTimerTrigger.Disabled` and verify timer schedule health.
