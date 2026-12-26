# Function #90 offline applicability review

**Blocked for real use.** This directory is outside the Function package. No trigger, builder,
deployment command or assessment imports it. Maester 2.2.0 remains the deployment default.
The unmodified 3.0 candidate still selects these controls when prerequisites are met and
rejects their runtime skips. No owner decisions, provider access or grant changes are included.

## What travels between repositories

Copy only `profile.v1.json` as data after independent review. SHA-256 over the exact UTF-8
LF bytes is `1fb5c39464cafa2cc9a527c2cb8fb9c0eefb5da385f72d28bef3e8e67735ea79`.
The Function reader pins that value in code. Schema `maester-applicability/v1`, version
`1.0.0` binds the Maester package, catalog, module, six singleton IDs, files, functions,
lifecycles, allowed decisions and required before/after states. Each audited 3.0.0 body
unconditionally records a custom skip and returns null. Any change requires a fresh audit,
version and independent digest review. No wildcard, service-name heuristic, lifecycle rule
or runtime skip authorizes an exclusion.

A future consumer pins its own reviewed copy and defines its own baseline membership and
evidence boundary. ADO #65 and the original CAJ #95 selection reached all six with prerequisites.
CAJ #95 at `7632cb03` selected only the three deprecated Graph entries. It would need a
separately reviewed intersection and local scope. Do not widen selection to match this
fixture, share approvals or fetch another repository at runtime.

## Decisions still owed by the owner

No row below has an approval. Resolve each separately with a named independent owner,
an approval reference and a distinct, run-specific manual assessment and artifact.
For retirement, document the rationale and residual risk. For a successor, identify the
exact replacement and show equivalence and assessment results. A catalog hint alone
cannot establish either decision. A manual finding can remain a gap.

| ID | Locked body line | Required decision and evidence |
| --- | ---: | --- |
| CISA.MS.AAD.5.4 | 84979 | Retire or name a successor for group-owner application consent. Document current restrictions or the retirement basis. |
| CISA.MS.EXO.14.4 | 86977 | Approve manual review of filtering coverage. Identify the solution and substantiate spam-filter comparability or record a gap. |
| CISA.MS.EXO.16.2 | 87392 | Approve manual review of monitored mailbox or SIEM delivery. Resolve the upstream move to `MS.SECURITYSUITE.4.2v1` explicitly. The catalog has no automatic replacement. Retain the ATP_ENTERPRISE prerequisite. |
| CISA.MS.EXO.17.2 | 87489 | Retire or name a successor for Audit Premium. Account for the audit events required today. |
| CISA.MS.EXO.2.1 | 87598 | Retire or name a successor for the approved sending IP list. Account for sender restrictions. |
| CISA.MS.EXO.8.3 | 88836 | Approve manual DLP comparability review with configuration and test evidence. The upstream removed marker grants no exemption. |

These are `Maester.psm1` line numbers for the pinned version. The three deprecated tests
have no catalog successor. The three manual controls have no service tag, so disabling
Exchange does not remove them. Any different disposition needs fresh profile review.

## Review contract

1. `New-ApplicabilityReviewPlan` requires explicit `-OptIn`. The independent owner pin
   table is empty. There is no command parameter for trusting a digest, approver or ID.
   Only the isolated test process substitutes synthetic trust. This models an independently
   controlled decision registry. It does not authenticate identities or judge artifact quality.
2. Before deriving exclusions, check the profile digest and look up a separately reviewed
   packet SHA-256, expected owner and any exact successor mapping by `function90-maskN/runId`.
   The run ID is a nonzero lowercase canonical GUID. Mask bits 1, 2 and 4 select Azure,
   Exchange plus SecurityCompliance, and Teams. The test context is synthetic Linux with
   explicitly known licenses. No live tenant is represented.
3. `decisions.json` contains exactly `schema` (`owner-decisions.v1`), `profileSha256`,
   `scope`, `runId`, `owner` and `decisions`. The array has six ordered records, each with
   `id`, `state` (`Approved`), unique `approvalRef`, `disposition`, `target` and
   `evidenceSha256`. Dispositions follow the profile. Only `Successor` has a mapped
   target. All other targets are `None`.
4. Each `<id>.json` must match its evidence SHA-256 and contain `schema`
   (`manual-review.v1`), `scope`, `runId`, `id`, `disposition`, `target`, `assessor`
   (different from the owner), unique `artifactRef`, `artifactSha256` and `finding`
   (`Met` or `Gap`). Verify distinct nonempty `<id>.proof` bytes for all six. File names
   derive from trusted IDs. All record fields except the array are ASCII string tokens
   matching `[A-Za-z0-9][A-Za-z0-9._-]{0,127}`. Hashes are lowercase SHA-256 of exact
   file bytes. Reject extra, mis-cased, duplicate or missing members.
5. Use the locked native planner twice, first with unchanged Function exclusions, then
   adding the six IDs only if all six would run. Missing prerequisites remain blocking.
   Check every catalog decision, keeping Preview, LongRunning, disconnected AD, outside
   services, disabled workloads and drift rules. No `TestId`, test execution or provider
   discovery occurs in this reader.
6. Only `NotRun/ExcludedById` is acceptable for these six. Preserve each disposition and
   finding separately. Given `-Observation`, rebuild the trusted plan and compare digests,
   run, exact capture, family expansion, outcomes and both typed projections using #90's
   native checks and row health. Required singleton and workload execution still apply.
   A skip on a selected conditional test fails. Every return has `CoverageClaim = false`.

## Offline proof

Run in a fresh, network-denied PowerShell 7.6.6 process with a dedicated empty workspace,
the extracted B1 all-workload candidate from the existing offline builder and its locked
Maester 3.0.0 nupkg. From the repository root use

```powershell
pwsh -NoProfile -NonInteractive -File review/maester300/Test-Applicability.ps1 -App $app -Archive $archive -Workspace $workspace
```

The fixture exercises the real `Resolve-MtSelection` and `Resolve-MtNativePlan`. All
owner pins, records, artifacts, captures and projected results are synthetic. It includes
a manual gap and a native policy failure. It exercises the native membership boundary,
without qualifying real family providers, NUnit3, HTML, delivery or end-to-end acceptance.
Production guards remain intact. Separate decisions still include the two FUNCTION.3001
and FUNCTION.3002 package checks, actual owner trust and evidence handling, representative
hosted completeness, permissions, private readback, rollback, #52 promotion and reconciliation
with #64. This work grants no approval to deploy, publish or activate anything.
