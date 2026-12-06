# Maester 3.0.0 Hosted Lab Acceptance Plan

This runbook defines the scoped hosted lab acceptance gates required before
merging or releasing the promoted Maester 3.0.0 Function App candidate. No live
Azure or tenant mutations are performed by the offline qualification build.

## Pre-flight and Baseline Preservation

Before deploying the 3.0.0 candidate to an approved isolated lab Function App:

1. **Retain the actual 2.2.0 baseline artifact and configuration.**
   - Build or export the known-good 2.2.0 ZIP from `origin/main` (`5d64da0d09bd78e320a71d436d56453273f34273`)
     or via `scripts/New-FunctionPackage.ps1 -Maester220Baseline` using locked
     `Maester.2.2.0.nupkg` (SHA-256 `8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`).
   - Record its exact SHA-256 digest, Function App hosting plan (`FC1`, `B1`, or `Y1`),
     `linuxFxVersion` / `functionAppConfig.runtime`, application settings, timer schedule,
     managed identity principal ID, and report destination resource IDs.
2. **Preserve existing deployments and releases.**
   - Target only a dedicated, pre-approved isolated lab resource group and Function App.
   - Keep `MAIL_RECIPIENT` unset during baseline acceptance unless email delivery and
     `Mail.Send` mailbox scoping are explicitly included in the lab test scope.

## Acceptance Gates

### Gate 1: Exact ZIP Activation

- Build the promoted 3.0.0 deployment ZIP with `scripts/New-FunctionPackage.ps1`
  (normal `azd` package path) using verified `Maester.3.0.0.nupkg`
  (SHA-256 `56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`).
- Record the exact ZIP SHA-256 digest before upload.
- Deploy that exact ZIP to the lab Function App via `az functionapp deployment source config-zip`.
- Verify hosted activation:
  - Active deployment package matches the uploaded ZIP digest.
  - `host.json` has `managedDependency.enabled = false` and plan-appropriate `functionTimeout`
    (`00:30:00` for FC1/B1, `00:10:00` for Y1).
  - `requirements.psd1` is `@{}`.
  - Hosted worker resolves all bundled modules from `Modules/<Name>/<Version>/` with
    `Maester` at `3.0.0` and `MaesterTimerTrigger/Maester300Assessment.ps1` present.
  - Both `MaesterTimerTrigger` and `MaesterValidationTrigger` are indexed and healthy.

### Gate 2: Cold and Warm Start on Hosted Linux PowerShell 7.4

- Confirm the Function App runtime is Linux PowerShell 7.4 (.NET 8) on the target plan
  (`FC1`, `B1`, and `Y1` if promoted to each plan).
- **Run 1 (Cold start):** Trigger `MaesterValidationTrigger` with a fresh GUID `validationId`
  after a cold restart (`az functionapp restart`). Record cold-start latency, module import
  time, total assessment duration, memory headroom, and timeout margin.
- **Run 2 (Warm start):** Without restarting the host, trigger a second `MaesterValidationTrigger`
  invocation with a distinct GUID `validationId`. Confirm clean warm-start module reuse,
  no stale state across runs, and distinct `invocationId` values in the two receipts.

### Gate 3: Delegated Permission Plan and Managed Identity

- Verify operator vs runtime identity separation:
  - The deployment operator holds delegated Graph setup scopes (`azd-permissions.json`
    and, once reconciled, the `#43` tenant-owned setup client & explicit consent plan).
  - The Function App system-assigned managed identity holds only approved runtime
    application roles and has **no** permission-management or self-grant capability.
- Read back the managed identity's exact `appRoleAssignments` from Microsoft Graph and
  verify them against the selected `Minimal` or `Extended` profile in
  `scripts/vendor/Azd.MaesterHooks/Grant-MaesterGraphPermissions.ps1`.
- Confirm a fresh managed-identity Graph token carries the expected `roles` claims.
- Review any Maester 3.0.0 control permission deltas (including `AccessReview.Read.All`
  and `DeviceManagementApps.Read.All` flagged by the pilot inventory) separately before
  expanding `azd-permissions.json` or granting new roles.
- If optional workloads (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`, or
  `MAIL_RECIPIENT`) are in lab scope, verify their respective connections and scoped
  permissions independently.

### Gate 4: Typed Error Refusal

- Exercise a controlled negative case on the lab Function App (or pre-production staged
  validation fixture) where Maester 3.0.0 emits a typed `Error` row or malformed/mismatched
  schema 2.1 evidence.
- Verify:
  - `ConvertFrom-Maester300Evidence` rejects the run before any report upload.
  - Zero new `archive/*.html.gz` blobs are uploaded.
  - `latest/latest.html` and Web App `index.html` remain unmodified.
  - No `Send-MtMail` call is attempted (even if `MAIL_RECIPIENT` is set).
  - A correlated `validation/<validationId>.json` receipt is written with
    `status: "Failed"`, matching `validationId` and `invocationId`.

### Gate 5: Private Archive, Latest, Web App, and Receipt Byte Readback

For each successful hosted validation run:

1. Read `validation/<validationId>.json` via Entra OAuth (`Storage Blob Data Reader`) and
   verify `schemaVersion == 1`, `status == "Succeeded"`, exact `validationId`, and nonempty
   `invocationId`.
2. Download the newly created `archive/maester-report-<timestamp>.html.gz` blob, verify
   `Content-Type: application/gzip`, `Content-Encoding: gzip`, and `AccessTier: Cool`,
   and decompress it locally.
3. Download `latest/latest.html` via Entra OAuth, verify `Content-Type: text/html`, and
   compute its SHA-256 digest.
4. When optional Web App mode is enabled:
   - Verify unauthenticated HTTP access to the Web App is denied (redirect to Entra sign-in /
     Easy Auth enforcement).
   - Verify an unauthorized user (outside the configured security group) is denied.
   - Read back `index.html` through an authorized path and verify its bytes match
     `latest/latest.html` and the decompressed `archive/*.html.gz` **byte-for-byte**.
5. Verify anonymous/unauthenticated Blob reads to `archive`, `latest`, and `validation`
   return HTTP 404/403 (`allowBlobPublicAccess: false`).

### Gate 6: Two Consecutive Hosted Runs

- Confirm Run 1 (cold start) and Run 2 (warm start) both succeed with:
  - Distinct `validationId` and `invocationId` receipts in `validation/`.
  - Two distinct timestamped `archive/maester-report-*.html.gz` blobs (both preserved).
  - `latest/latest.html` (and Web App `index.html` when enabled) updated to match Run 2's
    decompressed archive byte-for-byte.

### Gate 7: Hosted Rollback to Actual 2.2.0 Baseline

- Restore the retained 2.2.0 baseline ZIP (verified against its recorded SHA-256 digest)
  and any baseline settings via `az functionapp deployment source config-zip`.
- Restart the Function App to force a cold start on Maester 2.2.0.
- Invoke `MaesterValidationTrigger` with a new GUID `validationId`.
- Verify:
  - Worker loads `Maester/2.2.0` and executes the legacy Pester discovery path.
  - A fresh correlated `validation/<validationId>.json` receipt reports `status: "Succeeded"`.
  - `latest/latest.html` (and Web App `index.html` when enabled) updates to the fresh 2.2.0
    report and matches its decompressed `archive/*.html.gz` byte-for-byte.
  - Historical 3.0.0 archives in `archive/` remain intact.
  - Confirm timer trigger schedule health before returning the app to normal operation.
  - Review any permission grant changes separately against current ownership evidence before
    revoking any roles.
