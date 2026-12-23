# Offline Maester 3.0.0 qualification for Azure Functions

The normal azd deploy path uses Maester 2.2.0 and the Linux PowerShell
7.6 settings for FC1 and B1. The offline ZIP builder additionally accepts
an explicit 3.0.0 candidate built from local archives. Both builds use the same
staging, module verification, dependency configuration, and ZIP code. The
candidate ZIP adds the 3.0 assessment adapter and replaces only the Maester
package. The deploy script always requests the default build.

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

The 3.0 adapter starts with built-ins and explicitly skips packs, ambient
configuration, interactive Graph connection, version checks, telemetry, and
mail. The fixture inventories the shipped Zero Trust pack and discovers native
controls `MT.1068` and `MT.1069` offline. It swaps in small custom tests to
exercise the real engine and check report handling. A policy finding publishes
with a genuine single-row report, and reordering JSON rows preserves agreement.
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
`-CandidateWebAppName` when configured. Pass the independently reviewed set of
enabled workloads via `-CandidateWorkloads` (empty when none is enabled). The verifier checks private archive
(decompressing it when needed), latest and optional same-group Web App bytes
before accepting success. A missing, redirected, malformed or conflicting
readback fails validation. The 2.2 and approved-drift client paths retain
their existing receipt contract.

The current adapter still requires a fresh raw NUnit3 engine witness. The
locked 3.0.0 Gallery archive has no shipped Pester test files, and the empty
custom input with `SkipPack` can produce a native-only result without that
witness. That case fails closed. The locked package replay uses synthetic
provider-derived native rows and probes the real Pester engine. Hosted
qualification still needs separately reviewed native execution evidence and
private readback against the approved target. Any Pester path retains the raw
witness requirement.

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
