# Maester 3.0.0 Promotion and Offline Qualification for Azure Functions

The normal `azd` deploy path (`scripts/Deploy-FunctionCode.ps1` via
`scripts/New-FunctionPackage.ps1`) now builds Maester `3.0.0` directly from
`runtime-packages.lock.json` while preserving the existing Linux PowerShell 7.4
worker settings for `FC1`, `B1`, and `Y1`. Both the promoted `3.0.0` package and
the explicit `-Maester220Baseline` rollback package share the same staging,
SHA-256 module verification, `managedDependency = false` configuration, and
atomic ZIP builder.

The published [Maester 3.0.0 Gallery package](https://www.powershellgallery.com/packages/Maester/3.0.0)
is pinned in `runtime-packages.lock.json` to SHA-256
`56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`,
matching the reviewed [Container Apps Job pilot](https://github.com/nathanmcnulty/azd-maester-containerappjob/pull/68)
and the independently Astra-reviewed offline qualification draft
[#51](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/51)
(`f4902d6d4ee8295503f8176cb2a40b7c3cb11837`).

## Open Dependency Analysis (`#43`–`#48`)

The Function App's open drafts `#43`–`#48` sit on an unmerged prerequisite stack
(`#29` → `#31` → `#32` → `#43` → `#44` / `#45` → `#46` → `#47` → `#48`) that
switches Functions to PowerShell 7.6 and removes Linux Consumption (`Y1`). That
stack is intentionally **not** merged here so this candidate remains independently
lab-deployable on `origin/main`'s Linux PowerShell 7.4 worker:

- **#43 (`feat: adopt Maester 2.3 and explicit setup consent`):** Depends on
  `#32` → `#31` → `#29`. Upgrades vendored hooks from `0.1.7` to `2.1.0` and adds
  a tenant-owned setup public client with interactive consent planning. `origin/main`
  already enforces tenant-bound Graph grants with readback verification
  (`Grant-MaesterGraphPermissions.ps1` 0.1.7) and separate runtime managed identity,
  so `#43` is not a build/runtime blocker for isolated lab acceptance, but
  reconciling `#43`'s explicit consent workflow remains a pre-production gate.
- **#44 (`Track deployment ownership and verify azd down cleanup`):** Depends on
  `#43`; independent lifecycle cleanup work, not a runtime blocker.
- **#45 (`Build inspectable Function packages before deployment`):** Depends on
  `#43`. `scripts/New-FunctionPackage.ps1` (reused from `#51`) already separates
  inspectable SHA-verified ZIP creation from deployment; reconcile shared package
  manifest metadata when `#45` lands.
- **#46 / #47 (`Prevent duplicate Function validation executions` / `Fix native
  Function validation admission and separate access maintenance`):** Depend on
  `#45` → `#43`. `origin/main` continues to use `src/MaesterValidationTrigger`
  with correlated `validation/<validationId>.json` receipts (`validationId` +
  `invocationId`). Reconcile queue-based admission and `-AccessOnly` when that
  stack lands.
- **#48 (`Fix scalar-user discovery in Function assessments`):** Patches a
  Maester `2.3.0` Pester `WhatIfDiscovery.ps1` scalar-hashtable bug that does not
  apply to Maester `3.0.0`'s native engine.

## Feature Compatibility (`2.2.0` → `3.0.0`)

Supported `origin/main` features and permissions are preserved without silent
removal:

| Capability | Status in 3.0.0 Candidate | Notes |
| --- | --- | --- |
| Hosting plans (`FC1`, `B1`, `Y1`) | Preserved | Linux PowerShell 7.4 (.NET 8); `functionTimeout` set to `00:30:00` (FC1/B1) or `00:10:00` (Y1); `managedDependency.enabled = false`. |
| Locked modules (`runtime-packages.lock.json`) | Updated (`Maester 3.0.0`) | Only `Maester` changes (`2.2.0` → `3.0.0`); all other 8 locked modules remain unchanged. |
| Assessment engine & evidence | Hardened | `src/MaesterTimerTrigger/Maester300Assessment.ps1` validates schema `2.1` pass-through and JSON, reconciles all outcome counters, and rejects typed `Error` rows before any publication. |
| Built-in packs, telemetry, version checks | Controlled | Runs built-in controls with `-SkipPack`, `-Config @{}`, `-SkipGraphConnect`, `-SkipVersionCheck`, `-DisableTelemetry`, `-NonInteractive`, `-PassThru`. |
| Optional workloads (`INCLUDE_EXCHANGE`, `INCLUDE_TEAMS`, `INCLUDE_AZURE`) | Preserved | Existing managed-identity connections (EXO, IPPS, Teams, Az) and module bundling remain unchanged. |
| Email notifications (`MAIL_RECIPIENT`) | Preserved | Sent via `Send-MtMail` **only after** strict evidence validation, storage upload, and optional Web App publication succeed. Suppressed on assessment error or upload failure; disabled by default when `MAIL_RECIPIENT` is unset. |
| Report storage & Web App (`archive`, `latest`, `index.html`) | Preserved | Same GZip Cool-tier archive, `latest/latest.html`, Kudu Web App publish, and correlated `validation/<validationId>.json` receipt. |
| Audit & consent privileges (`azd-permissions.json`, hooks `0.1.7`) | Preserved | No silent permission expansion; pilot-flagged roles (`AccessReview.Read.All`, `DeviceManagementApps.Read.All`) and optional `Mail.Send` require separate review before enabling. |

## Reproduce Offline Qualification

Use Linux PowerShell 7.4 and a writable scratch directory with at least 1 GiB
available. The tested engine is the official [PowerShell 7.4.17 Linux x64 release](https://github.com/PowerShell/PowerShell/releases/tag/v7.4.17)
on .NET 8.0.28 (archive SHA-256
`dcfe6060fc86abcb859ce1f8f80843ce50bab0585396de56380ed9f25176ac6d`).
Gather the Gallery archives in `runtime-packages.lock.json` plus
`Maester.2.2.0.nupkg` for rollback, named `<name>.<version>.nupkg`.

```sh
/path/to/7.4/pwsh -NoProfile -NonInteractive \
  -File tests/Invoke-Maester300Qualification.ps1 \
  -PackageDirectory /path/to/packages -ScratchDirectory /path/to/scratch
```

The fixture builds and inspects default `FC1` and `Y1` ZIPs plus full-module
`B1` ZIPs (`3.0.0` via the normal default path and `2.2.0` via
`-Maester220Baseline`), runs the packaged `MaesterValidationTrigger` in fresh
PowerShell 7.4 processes, and verifies:

- Loaded module paths and versions for all nine locked modules.
- Offline discovery of the shipped Zero Trust pack and native controls `MT.1068`
  and `MT.1069`.
- Genuine policy finding publication, reordered JSON agreement, and optional
  `MAIL_RECIPIENT` delivery via `Send-MtMail` after report publication.
- Strict rejection of malformed shapes, scalar/array types, protocol strings,
  missing reason codes, duplicate IDs, zero executed rows, cross-source
  mismatches, forged summary counters, and native runtime `Error` rows (which
  JUnit maps to `skipped`), each producing zero report uploads, zero mail calls,
  and a correlated `Failed` validation receipt.
- Suppression of Web App publish and `Send-MtMail` on `latest.html` upload
  failure.
- Byte-for-byte parity between generated HTML, decompressed GZip archive,
  `latest/latest.html`, and Web App `index.html`.
- Rollback to `Maester 2.2.0` with legacy Pester discovery, report publication,
  and correlated validation receipt.

### Observed Verification

- **PowerShell 7.4.17 (.NET 8.0.28) exact-package qualification:** All **99**
  packaged B1 scenarios passed (98 Maester `3.0.0` scenarios including 3 mail
  preservation/suppression checks and 91 evidence/HTML rejections, plus `2.2.0`
  rollback), along with default `FC1` and `Y1` ZIP layout checks:
  - `3.0.0` FC1 default ZIP SHA-256: `2B4E17EDBE22476313676D84D11A0A9732ADC772A034CD818066871EA3B3CB6F`
  - `3.0.0` Y1 default ZIP SHA-256: `9C02F039B2467EEA79CDFA187831DC727E3E7E2E3BE85514B3F346940A8DE4D9`
  - `3.0.0` B1 full-module ZIP SHA-256: `7DDC45EB8A14BF08D072F8565EA0AD859EA3D3CC8836313E878A218BB5711E5A`
  - `2.2.0` B1 rollback ZIP SHA-256: `C2C9DF5A1F37B557E6B65937840E51042C14F7FCB307DC24C349D1FD4831A965`
- **Repository checks:** Pester 5.7.1 `Invoke-Pester -Path ./tests -CI` (**72**
  passed, 0 failed), PowerShell AST parsing across all **35** tracked scripts
  (0 errors), PSScriptAnalyzer 1.25.0 on all new/updated scripts (0 diagnostics),
  Bicep 0.46.1 `build` and `lint` on `infra/main.bicep`, and `git diff --check`.

## Rollback and Hosted Lab Acceptance

Rollback to the actual `2.2.0` baseline (`origin/main` `5d64da0` / locked
`Maester.2.2.0.nupkg` SHA-256
`8c8a9757771177bd89785262e6b38385cf5e5c19bb799e4399e77f6439ad699c`) is verified
offline against both `-Maester220Baseline` and an unmodified `origin/main`
archive.

Before merging or releasing, execute the scoped hosted lab acceptance runbook in
[docs/maester-300-lab-acceptance.md](maester-300-lab-acceptance.md), covering:

- Exact ZIP activation on the hosted Linux PowerShell 7.4 worker
- Cold and warm start latency, memory, and timeout headroom
- Delegated permission plan and managed identity verification (and `#43` consent
  reconciliation)
- Typed error refusal with zero report uploads and failed correlated receipt
- Private `archive`, `latest`, Web App, and receipt byte-for-byte readback
- Two consecutive hosted runs
- Hosted rollback to the retained `2.2.0` baseline ZIP and settings
