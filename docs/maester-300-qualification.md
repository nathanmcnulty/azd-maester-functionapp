# Offline Maester 3.0.0 qualification for Azure Functions

## Breaking change for administrators

The deployable default uses Maester **3.0.0** with its broad built-in
selection. Azure, Exchange Online, Security & Compliance, and Teams
coverage follows the existing connector choices. Disabled connectors are
excluded using the exact test IDs in the shipped catalog. Other disconnected
services, licensing, preview and long-running controls follow Maester's
default selection rules. Optional packs are disabled.

The report verifies MT.1068 and MT.1069 as authorization-policy sentinels and
requires other controls to execute before publication. MT.1060 stays outside
the scheduled assessment because drift requires approved baseline inputs.
Approved custom-package and drift ZIPs retain Maester 2.2.0.

The retained custom-package approvals bind Maester 2.x and a copied Pester
suite. Approved drift also pins the exact 2.x Pester file and its result
format. Maester 3.0 discovers native built-ins from its catalog and has
different report contracts. The 3.0 cutover leaves those approved paths
on the engine covered by their manifests.

Set the Bicep parameter `enableAdditionalGraphChecks` to `true` in the deployment parameters. This adds only
the licensed checks below. Review and consent to their application roles
through your existing administrator workflow before enabling them.

| Checks when selected and licensed | Graph application permission |
| --- | --- |
| Guest and privileged-role access reviews (CIS.M365.5.3.2–5.3.3) | [AccessReview.Read.All](https://learn.microsoft.com/graph/api/resources/accessreviewsv2-overview?view=graph-rest-1.0) |
| iOS and Android app protection (MT.1238–MT.1251) | [DeviceManagementApps.Read.All](https://learn.microsoft.com/en-us/graph/api/intune-shared-iosmanagedappprotection-list?view=graph-rest-beta) |

These built-in checks can run with the applicable Graph connection and
license. The pilot did not execute their real Graph requests. The top-level
catalog scope list also covers checks outside the selected run, including
license-dependent checks and optional packs such as ZTA. Evaluate grants
against the endpoints used by the tests you enable. Additional grants are
opt-in through an administrator's existing consent process. The template
does not add them automatically.

The normal azd deploy path packages Maester 3.0.0 for FC1 and B1.
The offline builder also accepts `-Maester300Candidate` for mixed-engine
qualification and `-LegacyMaester` for 2.2.0 comparison. All builds use
the same exact-package verification and ZIP code.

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
The offline rollback fixture builds the explicit 2.2.0 ZIP from the original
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
