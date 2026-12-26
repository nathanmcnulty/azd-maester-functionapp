# Offline Maester 3.0.0 qualification for Azure Functions

The normal azd deploy path uses Maester 2.2.0 and the Linux PowerShell
7.6 settings for FC1 and B1. The offline ZIP builder additionally accepts
an explicit 3.0.0 candidate built from local archives. Both builds use the same
staging, module verification, dependency configuration, and ZIP code. The
candidate ZIP adds the 3.0 assessment adapter and two package integrity
checks. Maester is the only module that changes version. The deploy script always requests the default build.

The published [Maester 3.0.0 Gallery package](https://www.powershellgallery.com/packages/Maester/3.0.0)
is pinned to SHA-256
`56803c2bfe4091dd25f9a3e2be5b946805ddc8794d08c24c9835b096ef663c10`,
matching the reviewed [Container Apps Job pilot](https://github.com/nathanmcnulty/azd-maester-containerappjob/pull/68).
The Function App's [consent migration](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/43)
and [inspectable deployment package](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/45)
drafts are on a separate stack. Reconcile the shared packaging work with #45
and the validation changes in [#46](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/46),
[#47](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/47), and
[#48](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/48) before
using this adapter in a hosted pilot.

## Reproduce

Use Linux PowerShell 7.6 on .NET 10 and a writable scratch directory with at least 1 GiB available.
Gather the Gallery archives in `runtime-packages.lock.json` plus the candidate
above, named `<name>.<version>.nupkg`. The fixture supports running with
networking disabled and substitutes the Azure and tenant calls.

```sh
/path/to/7.6/pwsh -NoProfile -NonInteractive \
  -File tests/Invoke-Maester300Qualification.ps1 \
  -PackageDirectory /path/to/packages -ScratchDirectory /path/to/scratch
```

The fixture builds and expands two B1 ZIPs with all optional modules included.
It runs the packaged manual validation entry point, which calls the packaged
timer runner, in fresh processes. It checks loaded paths and versions for
Az.Accounts, Graph Authentication, Maester, Pester, DNS, Exchange, Teams,
PackageManagement, and PowerShellGet.

The 3.0 adapter skips packs, ambient configuration, interactive Graph
connection, version checks, telemetry and mail. The selection probe checks all
eight switch combinations and runs the pinned planner on five, including a
subscription-visible storage context. The execution fixture first checks the
full filter, then adds exclusions solely to bound synthetic execution. It
supplies local service responses to the packaged engine. The positive path
uses real native controls and real Pester discovery. It verifies readback
with both core-only and optional service fixtures. The decoder rejection
cases use small custom tests. A one-row custom result cannot satisfy the
native plan. Reordering JSON rows preserves agreement.
The fixture mutates each evidence source independently to exercise malformed
object and array shapes, scalar types, protocol strings, missing reason codes,
duplicate IDs, and assessments without executed rows. It also checks row and
metadata disagreements between the two sources. Astra found that a genuine
`Failed` row could publish with `PassedCount = 1` and `FailedCount = 0` at
`7ead49cc433d117c1b1e1ab4b86476711b59cb0f`. The candidate decoder now tallies
`Passed`, `Failed`, `Investigate`, `Skipped`, `NotRun`, and `Error`
independently for JSON and pass-through, following the pinned package's
recount of all emitted tests. It checks the pass-through `Int32` and decoded
JSON `Int64` counter values against each outcome tally and the full row
count. The fixture forges the one-row summary
in JSON, in pass-through, and in both together. It also checks missing,
wrong-type, and inconsistent counters in each source. A native exception recorded
as `Error` in schema 2.1 appears as skipped in JUnit. The fixture verifies
rejection even when the summary reports zero execution errors. Each rejected
assessment produces a correlated failed validation receipt with zero report
uploads. The fixture compares decompressed archive, latest Blob, and Web App
report bytes with generated HTML, and checks that a failed latest upload
prevents Web App publication and a success receipt.

### Counter reconciliation verification

With the original adapter from `7ead49c` substituted into the staged
candidate, all three one-row summary forgeries reached archive, latest Blob,
and Web App uploads. The repaired adapter rejected all three before any
report upload and emitted a failed receipt matching the validation and
invocation IDs.

The packaged command above passed all 96 B1 scenarios on Linux PowerShell
7.4.17 and .NET 8.0.28. Each of the 91 evidence and HTML rejections produced
a correlated failed receipt and zero report uploads. The successful
publication cases, injected latest-upload failure, and default 2.2.0
rollback also passed. Tested ZIP SHA-256 digests were
`62BB37E8FBD9D56F3413BA6694A44A2809A0074C444A6811D071730CF7B6580D`
for 3.0.0 and
`4A909C4DBA6A090A2808FE122FBF55ED14924C2A0C5CC2D11ED010EFD270DDAE`
for 2.2.0.

Repository checks used Pester 5.7.1 with `Invoke-Pester -Path ./tests -CI`
(67 passed), PowerShell parsing of all 34 tracked scripts, and
PSScriptAnalyzer 1.25.0 on the three changed scripts (zero diagnostics).
`bicep build infra/main.bicep --outfile <scratch>/main.json`,
`bicep lint infra/main.bicep`, and `git diff --check` passed with Bicep
0.46.1 for the infrastructure checks.

## Inspect a candidate without deploying it

Use an approved full commit ID, a private output parent and local pinned
archives. Keep the output separate from the normal package. Pass the same
plan, optional module switches and explicit candidate switch on both calls.

```powershell
$options = @{
  SourceRevision = $reviewedCommit
  PackageDirectory = './locked-archives'
  OutputDirectory = './review-maester300'
  Plan = 'B1'
  Maester300Candidate = $true
}
./scripts/Build-FunctionPackage.ps1 @options
./scripts/Build-FunctionPackage.ps1 @options -Verify
```

The candidate directory contains `function.zip`, `manifest.json` and the
exact `runtime-packages.candidate.lock.json` used by the installer. In the
candidate schema (2), `maester300Candidate` is true,
`baseRuntimePackageLockSha256` identifies the committed lock and
`runtimePackageLockSha256` identifies the effective lock. Only the Maester
entry changes. Check the adapter and integrity profile in the member list.
Verification regenerates all three files from Git objects and pinned archives.
Use the same platform, PowerShell, .NET and file creation modes. Omitting
the switch keeps the two-file schema (1) and Maester 2.2.0. The prepared
deployer still verifies the default only. Neither a successful build nor
verification authorizes submission, promotion or a timer change.

Run `./tests/Invoke-FunctionCandidatePackageCompatibility.ps1 -ModulePackageDirectory ./locked-archives`
offline with both Maester versions and the four other core archives. Its
previous-deployment records are synthetic.

## Verify local custody of a known-good ZIP

Keep the exact previously submitted ordinary 2.2.0 ZIP in private immutable
storage, separately from any trial ZIP. Retain its original submission
digest and a protected prior-success record with an independently recorded
SHA-256. The owner must establish which deployment was known good, including
the matching validation and private report evidence. Obtain both digests,
target and deployment ID independently of the files under test. If this
history is unavailable, stop. A build manifest, a newly generated record
or a new 2.2 build cannot establish that history. Identical bytes alone
cannot distinguish a copy from a byte-identical rebuild.

```powershell
$custody = @{
  ZipPath = $retainedZip
  RecordPath = $priorRecord
  ExpectedZipSha256 = $priorSubmissionDigest
  ExpectedRecordSha256 = $protectedRecordDigest
  ExpectedTenantId = $tenantId
  ExpectedFunctionResourceId = $fullSiteResourceId
  ExpectedPlan = $plan
  ExpectedDeploymentId = $priorDeploymentId
}
./scripts/Test-FunctionRollbackCustody.ps1 @custody
```

The record is one strict UTF-8 JSON object (no BOM, at most 16 KiB). Use
exactly these case-sensitive fields. All values are strings except the
two integers.

| Field | Required prior evidence |
| --- | --- |
| `schemaVersion`, `disposition`, `maesterVersion` | Integer `1`, `KnownGood`, `2.2.0` |
| `tenantId`, `functionResourceId` | Nonempty GUID and full `/subscriptions/<guid>/resourceGroups/<group>/providers/Microsoft.Web/sites/<app>` matching the independent inputs exactly |
| `plan`, `deploymentId` | `B1` or `FC1` and the exact prior deployment identifier (1–128 ASCII characters, alphanumeric first, then letters, digits, dot, underscore or hyphen) |
| `zipSha256`, `zipLength` | Lowercase SHA-256 of the original ZIP and integer byte count |
| `validationId`, `evidenceSha256` | Nonempty validation GUID and SHA-256 of the protected historical evidence packet covering deployment, configuration, identity, validation and private readback |

The check reads only two explicit ordinary files. Use private local paths
without links or concurrent writers. It compares the pinned record, scope,
length and exact ZIP digest, then checks the standard legacy layout without
extracting code. ZIPs over 1 GiB, custom and drift packages are outside this
contract. There is no timestamp selection, automatic capture, baseline
rotation or write. Keep the original and all prior evidence. Verify again
at any separately authorized handoff.

`LocalBytesVerified` reports a local observation. The verifier cannot
authenticate the owner, validate the underlying historical evidence,
detect superseded external pins or guarantee future file contents.
`HostedBytesVerified` stays false on both plans. A mounted B1 package would
require a fresh authorized read of the active selection and the exact ZIP
bytes on the same deployment, with drift checks. Extracted B1 files cannot
recover the original ZIP identity. FC1 has no qualified active-byte readback
here. A successful upload, deployment ID, package name, settings snapshot
or report alone cannot prove the active ZIP. Keep hosted change and rollback
blocked without independent active-byte evidence and fresh post-restore
validation. The six native decisions and all live gates remain open.
#52 stays separate and #64 remains untouched.

## Rollback

Before any hosted candidate deployment, retain the known-good ZIP and its
digest together with the host plan and worker settings, module lock,
trigger settings, selected consent and identity, and report destinations.
The offline rollback fixture builds the default 2.2.0 ZIP from the original
lock, starts a fresh PowerShell process, checks the legacy Pester discovery path, and
uses a real legacy policy finding to verify report publication and the
invocation-bound receipt. The earlier
[guarded B1 ZIP trial](https://github.com/nathanmcnulty/azd-maester-functionapp/pull/32)
covered deployment and disabled-function metadata on its own source revision.

For hosted rollback, restore the saved ZIP and settings, verify a cold
start with 2.2.0, and require a new correlated validation receipt and private
report readback before restoring the timer schedule. Confirm that latest
points to the fresh 2.2.0 report. Preserve historical archives. Review any
grant reversal separately against current use and ownership evidence.

## PowerShell 7.6 reconciliation

The package replay at `9021f9f65d0e2453852198ef2c9d29e3caf352d3` passed all 96 B1
scenarios on Linux PowerShell 7.6.6 and .NET 10.0.12, including the Maester 2.2.0
rollback. Both packages used the installed, digest-verified archives for all
nine modules. The replay exercised actual packaged entry points with local
authentication and publication fixtures. Prior PowerShell 7.4 results above
retain their original source and runtime attribution.

## Reconciliation with protected Function deployment

The opt-in candidate verifies the pinned HTML template and compares the
generated HTML with a fresh rendering of the verified assessment. Archive,
latest Blob, and optional Web App publication use the same verified bytes.
The candidate requires report storage and a complete Web App setting pair
when that destination is configured. Failed connections for enabled Exchange,
IPPS, or Teams workloads stop the candidate before assessment. Each candidate archive has a unique
name and uses a create-only Blob write.

The prepared package submission path still refuses a Maester 3.0 candidate.
The normal deployment package remains Maester 2.2.0. The existing worker
identity setting intent and readback, single ZIP submission, validation
receipt schema, and consent workflows remain in force. Hosted acceptance
must include per-run archive, latest and configured Web App digest readback
bound to the validation receipt. The historical #52 promotion commands,
default change, optional send path and alternative consent flow do not
apply to this offline candidate.

The candidate requires executed native `MT.1068` and `MT.1069` and at
least one executed, catalog-backed singleton native control per enabled
Exchange Online, Security & Compliance, Teams, or Azure workload. The catalog
is digest pinned. Pass-through and JSON must agree on result and provenance.
This checks a minimum coverage floor. A known policy finding can satisfy that
floor; an unknown, skipped, absent or conflicting control cannot.

The candidate success receipt binds the exact request and invocation to the
report SHA-256, request-bound archive name, selected storage account, optional
Web App, and coverage summaries. Use `-SingleAttempt -VerifyMaester300Report`
on a separately authorized client invocation and pass the exact
`-CandidateWebAppName` and `-ExpectedSecurityGroupId` together when a viewer
is configured. Obtain the single nonempty group object GUID from an independent
owner-approved source. The verifier has no group fallback to hosted settings or
environment variables. Omit both viewer arguments for storage-only validation.
Pass the independently reviewed set of enabled workloads via
`-CandidateWorkloads` (empty when none is enabled).

Before requesting a host key and again immediately before the single trigger
POST, the explicit candidate client reads the exact Function, private HTTPS
storage account and hosted destination settings. Its read-only app-settings
list operation uses POST and is separate from trigger submission. The client
checks storage, viewer and resource group against the selected targets. With
a viewer it also verifies the same-group site, HTTPS, effective inline Easy
Auth settings, required authentication, tenant issuer, audience and exact
group. Anonymous access, excluded routes, extra identities or providers,
external policy files, unreadable settings and unexpected targets block dispatch.
These reads depend on existing access. No roles or configuration are changed.
The checks are snapshots and cannot eliminate changes after the last read or
prove allowed and denied viewer sessions. Those live checks stay on hold.

The worker passes its verified tenant to the 3.0 adapter. Both the typed and
decoded JSON TenantId must independently match it as canonical nonempty GUID
strings (case-insensitive). Disconnected placeholders and malformed or
contradictory evidence block report publication even if both views agree.

The verifier checks private archive
(decompressing it when needed), latest and optional same-group Web App bytes
before accepting success. A missing, redirected, malformed or conflicting
readback fails validation. The 2.2 and approved-drift client paths retain
their existing receipt contract.

### Candidate evidence contract pending independent review

The candidate builds a single isolated Pester file from
`scripts/Maester300Integrity.ps1`, SHA-256
`e172d57d5c400c7fc29f83d9abdd15f17bde58bcdd3f59e6911dba0038e8680f`.
The builder verifies source and staged bytes. The adapter checks the packaged
file before discovery. Both checks must pass with the exact names, IDs and
origin in the raw NUnit3 witness and both Maester projections.

| ID | Package input | SHA-256 |
| --- | --- | --- |
| FUNCTION.3001 | Native catalog | `dc4546eecd832ca249893d7ff64211aa89ffcf7db6fef7194cb0300964aaed0a` |
| FUNCTION.3002 | HTML template | `7adac152b617dede727dd268d45a887f13aaa21e410911febe2f09c109b05f22` |

These cases attest only to package integrity. They contribute no tenant
finding or workload coverage. Missing NUnit3, a missing case, an unexpected
case or a failed integrity assertion prevents publication.

The adapter excludes drift control `MT.1060` and every control needing any
disabled service. Exchange includes Security & Compliance. It leaves
`TestId` unset and retains the engine's Preview and LongRunning defaults.
The pinned 3.0 module's invocation-local plan and family expansion functions
are observed during that same execution. Any engine upgrade needs renewed
review of those private interfaces. The adapter matches the catalog, run ID,
plan decisions, exact singleton and child IDs, parent and instance metadata,
source, file and native outcomes against both projections. An empty family
requires an observed `NoInstances` result. Disconnected Active Directory,
Azure DevOps, GitHub and SharePoint Online are outside the Function switches.
A missing license, disabled configuration or missing service for a selected
control blocks publication. The receipt still reports the minimums above.

**Unbounded native acceptance remains on hold.** The pinned implementation
of deprecated Graph control `CISA.MS.AAD.5.4` and manual control
`CISA.MS.EXO.14.4` emits explicit skips with error records, even with the
synthetic prerequisites satisfied. The packaged `EngineManual` case
demonstrates rejection by the existing health check. No exception for those
controls or policy for accepting incomplete native coverage is approved.
The bounded fixture demonstrates the evidence contract only. It cannot
authorize hosted publication or stand in for representative tenant results.

## Gates before promotion

- **Consent and workload coverage.** Complete the tenant-owned setup client
  and explicit administrator consent migration in #43. Map enabled 3.0
  controls to actual endpoints and supported application roles. The pilot's
  delegated inventory flags `AccessReview.Read.All` and
  `DeviceManagementApps.Read.All` for review. Read back approved grants and
  verify effectiveness with a fresh managed-identity token. Verify Exchange
  and IPPS, Teams, Azure, and mail separately if enabled. Candidate mail
  remains disabled pending that evidence.
- **Worker and ZIP activation.** On an approved isolated Function, verify
  cold and warm starts using the hosted PowerShell 7.6 worker, platform module
  resolution, both trigger bindings, timeout and memory headroom, ZIP
  activation, and receipt correlation. Repeat for every supported plan in
  scope. FC1 and B1 are the supported plans. The offline harness exercises
  trigger scripts directly in PowerShell and uses the B1 package shape.
- **Assessment and evidence.** Execute the authorized native baseline in a
  representative tenant. Require expected control IDs and source, check
  partial coverage, service skips, diagnostics and effective access, and
  bind the accepted report to the hosted invocation. The fixture uses two
  shipped controls for discovery and synthetic controls for execution.
  Review legacy selector mappings and explicitly approve a pack's origin,
  digest, dependencies, test inventory, and permission diff before enabling it.
- **Private publication and rollback.** Verify managed-identity writes and
  authorized and denied Blob and Web App reads, GZip/archive and latest
  readback, browser rendering, publication failure recovery, and receipt
  freshness. Exercise the retained prior ZIP and settings in an authorized
  hosted rollback. The draft qualifies the offline package and report
  boundaries.
