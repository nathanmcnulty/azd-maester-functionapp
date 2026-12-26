# Function #90 bounded integration rehearsal

**Offline review only.** No owner approval exists. Nothing in the Function package imports
these files. The adapter, worker, triggers, validation module, package builder, permissions,
deployment defaults, existing applicability profile and #64 work are unchanged.

## What the test demonstrates

Run `Test-Rehearsal.ps1` only in a disposable, network-denied PowerShell 7.6.6 process.
Use a fresh workspace and the local B1 `-Maester300Candidate` ZIP with its build-time SHA-256
and locked Maester 3.0.0 archive. The fixture requires `-SyntheticAuthority`. It cannot
load a real approver or interact with storage. The expected ZIP digest comes from the
offline build record. It provides no publisher authentication.

1. Reserve a new run ID in a single-use in-memory ledger before generating any decision.
   The ordered tuple covers the run, validation and invocation IDs, tenant, subscription,
   resource group, Function name, slot, deployment ID, exact ZIP SHA-256, workload mask and
   ordered workload list, storage and web destinations. This fixture supports only mask 1
   with Azure enabled. All other workload choices require separate plans and review.
2. The normal `Get-RehearsalPin` has no trust entries. Only the test script replaces it
   with an in-process issuer fixture. The issuer computes expected digests from intended
   bytes before writing the inputs. Its registry is separate from the applicant files and
   binds the reserved tuple, owner, decision packet, successor mapping, profile digest and
   two fixed plan digests. The ledger freezes the authority digest after validation.
   The registry and ledger share a process in this simulation. Neither is a real trust
   service. No argument or packet field can add a real approval.
3. Apply the [six-control review contract](README.md). This exercise adds strict JSON
   to every `.proof` file, binding the tuple digest, run ID, control, disposition and target
   to `manualOutcome=Met` and `successorOutcome=Passed` for a named successor or `None`
   otherwise. All six findings must be `Met`. A `Gap` remains visible in the earlier
   planning-only fixture and now blocks this rehearsal. No skipped body becomes a pass.
4. Extract the exact checked ZIP bytes. Load its PowerShell adapter, health checks, Maester
   and Pester. Run the full default and opt-in planners, then the bounded planner. Hash all
   914 decisions in ordinal ID order with provenance, instance source, exact selection,
   disposition and reason. Check the fixed post-profile and bounded pins independently.
   Keep the six controls in fixture scope until the profile excludes them. Body bounds
   exist solely to keep the provider fixtures finite. Neither plan establishes coverage.
5. Call the packaged `Invoke-Maester300Assessment` directly. Local aliases supply the bounded
   exclusions and hand the reserved run ID to the two still-unused adapter slots at the
   engine boundary. The private GUID allocated by the adapter must agree in both slots and
   the capture must be empty. Bind the authority digest in `Config.Metadata` before invoking
   the real packaged engine. No result ID is rewritten. The existing `LockedFunction300.ps1`
   fixture supplies synthetic Graph and Azure responses. Neither trigger nor worker runs.
6. Compare the actual capture with the approved bounded plan, both typed result projections
   with the reserved identity and authority, and the returned HTML with the exact rendered
   bytes. Check the in-module synthetic subscription and both reported tenant IDs. Preserve
   native family and row-health checks, the two actual Pester cases and NUnit3 witness.
   XML has no independent Maester run identity. Its digest is captured alongside the same
   invocation's JSON and HTML in a fresh output folder and included in the receipt.
7. Privately stage a gzip archive, latest HTML, web HTML and receipt. Before exposing any
   bytes, re-read the pins and evidence, recheck the package tree, plan, capture, result
   files, receipt bytes and all three destination contents. The existing #90 readback
   validator sees a temporary in-memory projection with the status and mode it expects.
   The only stored receipt has status `Simulated`, mode `OfflineApplicabilityRehearsal` and
   `coverageClaim=false`. A negative test verifies the production verifier rejects it.
   Each negative commit attempt consumes a separate test copy of the assessed ledger.
   A single successful commit exposes all four objects together in memory.

## Limits before any live proposal

The issuer, scope, contexts and disposition evidence are invented for testing. No trusted
party has attested to a tenant, deployment, workload, successor or retirement. The private
process is trusted for this exercise. Its JSON hashing uses PowerShell's compact ordered
serialization. It provides deterministic fixture comparisons within this pinned environment,
without defining a portable signing format. Only the unchanged profile data is portable.

A real design needs an independent owner decision source and protected trust anchors, verified
signer identity and authority, artifact provenance, revocation and freshness checks, durable
one-use reservation and replay protection, authenticated runtime and destination identities,
and evidence for each of the six outstanding [owner decisions](README.md). It would need a
reviewed adapter interface for passing a reservation and durable publication failure handling.
An in-memory commit cannot prove atomic multi-destination writes. Representative unbounded
execution, hosted worker validation, package integrity approval, readback, rollback, #52
promotion and reconciliation with #64 remain separate holds.

## Local command

With network denial already in effect, run from the restored checkout with absolute paths
and a fresh empty scratch folder. Use the SHA-256 recorded at package build time.

```powershell
pwsh -NoProfile -NonInteractive -File review/maester300/Test-Rehearsal.ps1 -SyntheticAuthority -ExpectedArtifactSha256 $buildHash -Zip $zip -Archive $maesterNupkg -Workspace $work
```
