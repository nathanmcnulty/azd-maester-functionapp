# SWA Standard report bundle preparation

The offline publisher command uses the exact six source files from [Reference #165](https://github.com/nathanmcnulty/azd-reference/pull/165) at `d64d4d66143e1b71866fd312bdd916f6786e4958`. It verifies them against [the source lock](swa-source.json) before use. Run it on the separate trusted publisher with a publisher-owned output parent.

Use **Node.js 26 LTS** for preparation, verification, lifecycle review and
the Linux publisher. From the repository root, `nvm install` and `nvm use`
select the 26.x line in [`.nvmrc`](../.nvmrc). With other version managers,
put the latest 26.x LTS patch on `PATH` before starting PowerShell. Check
`node --version` in that shell. These local commands use built-in modules
and require no npm install.

The [managed SWA API runtime catalog](https://learn.microsoft.com/azure/static-web-apps/languages-runtimes#api)
lists `node:22` as its newest Node target. The locked role callback and the
publisher's `--api-version 22` select that managed target. The optional
App Service viewer has its own pinned `NODE|22-lts` component. Both hosted
targets require separate platform and component qualification before a change.

```sh
node viewer/prepare-swa-report.cjs prepare projection.json approval.json APPROVAL_SHA256 new-bundle
node viewer/prepare-swa-report.cjs verify new-bundle MANIFEST_SHA256
```

Use the Reference contract for the preselected bounded projection, target, exact source/config hashes and previous generation. Obtain the approval digest and rollback bundle through the publisher's trusted approval channel. The callback maps only the exact `Report.Reader` application role in the selected tenant. The deployment artifact keeps the fixed issuer, callback and wildcard authorization bound to the reviewed configuration.

The command stops at a verified local bundle. Live publisher credential isolation, token reset, Azure readback, rollback and owned cleanup require the qualified site and publisher. Keep the role callback within the SWA platform boundary and keep its deployment credential out of Function App settings.

## Explicit production submission

On the isolated Linux publisher, run the PowerShell command with the reviewed
manifest digest, exact tenant and site ARM resource ID. Supply the previously
approved bundle when the manifest advances an existing generation. Start with
`-WhatIf` to verify the target and bundle without retrieving deployment credentials.

```powershell
./viewer/Publish-SwaReportBundle.ps1 -IncludeStaticWebApp -BundlePath new-bundle `
  -ManifestSha256 MANIFEST_SHA256 -SiteResourceId SITE_RESOURCE_ID -TenantId TENANT_ID `
  -PreviousBundlePath retained-bundle -WhatIf
```

The command checks the Standard site, attached reader identity and exact app
settings before submission. It retrieves the site-specific token into the child
deployment process environment and submits the fixed app and API files using SWA
CLI. A submission receipt requires separate native access and content readback.
Preserve the prior bundle until rollback and revocation are qualified.

### Durable submission and reconciliation

Give every invocation for this site the same absolute path to its authoritative
`-StateDirectory`.
Provision it as a private directory with mode `0700` on a durable local Linux
filesystem with process file locking and `sync -f` support. Use a separately
reviewed authority file and digest. The authority file has `schemaVersion` (`"1.0"`),
the exact `stateDirectory` and `target`, an opaque `observationReference`, and
Boolean `empty` and `settled` (both `true`). Approve exactly one authority for
each site after independently establishing that the site has no deployment or
outstanding submission. Initialize it through the offline resolver with
`-InitializeState -StateDirectory ... -AuthorityPath ... -AuthoritySha256 ...`
before the first generation. Supply that same path and authority to every
publisher and resolver invocation. A missing or malformed initialized journal
requires recovery of the authoritative record. Keep `publication.lock` and
`publication.json` together and preserve both across restarts.

An exclusive lock covers admission, submission and state updates. The stored
target binds the site, tenant, environment, reader application and federated
identity. Before reading the site deployment credential, the publisher flushes an
attempt with a fresh ID, exact manifest digest, generation and report run ID.
The attempt remains pending after the command returns `Submitted` or exits
unexpectedly. Reopening the directory blocks every new submission until explicit
reconciliation. `-WhatIf` does target readback without acquiring the publication
lock or creating state.

The trusted operator must independently establish that the attempt reached a
terminal outcome and that no delayed activation remains possible. Store the
observation in private reviewed evidence and obtain its exact digest separately.
The resolver reads the evidence and journal locally and performs no Azure calls.

```powershell
./viewer/Resolve-SwaPublication.ps1 -StateDirectory PRIVATE_STATE_DIRECTORY `
  -AuthorityPath authority.json -AuthoritySha256 AUTHORITY_SHA256 `
  -EvidencePath reconciliation.json -EvidenceSha256 REVIEWED_SHA256
```

The evidence has `schemaVersion` (`"1.0"`), exact `target`, `attemptId`,
`manifestSha256`, integer `generation`, `retainedManifestSha256` (null for an
ordinary submission), `outcome`, an opaque
`observationReference`, Boolean `settled` (`true`), and `active`. For `applied`,
`active` must contain the exact `generation`, `manifestSha256`, and a new unique
`deploymentId`. The next submission must be the reviewed successor of this
generation. For `notApplied`, supply the exact unchanged active record, or `null`
when there was no deployment. This permits retrying only the exact attempted
manifest with a fresh attempt ID. The resolver rejects `default` as deployment
identity. Retain the reviewed evidence separately from the journal.

All publishers and operators must share this one approved authority and serialize
through it. A separately approved conflicting authority, copying the locked
directory to another machine, and direct provider writes fall outside this control.
The process-termination fixture qualifies a shared local filesystem. Other mounts,
power-loss durability, authoritative deployment identity and content readback
remain outside the offline qualification. A provider response with only `default`
or an unresolved operation leaves reconciliation pending under Function #40.

### Restore a retained report through a new generation

Prepare a new successor bundle with the trusted preparer and a separately reviewed
approval that names the current active bundle as its predecessor. Use the retained
report projection with only its run ID and generation changed, serialized using
the pinned contract's `jsonBytes`. Publish with `-PreviousBundlePath` pointing at
the current bundle, `-RetainedBundlePath` pointing at its exact predecessor, and
`-RetainedProjectionPath` pointing at that predecessor's retained projection.
The publisher reconstructs and verifies both bundles against the pinned contract
before Azure reads. The new attempt binds the retained manifest digest and requires
the same explicit reconciliation as any other submission. The older deployment
artifact is ineligible for direct resubmission through this journal.

## Review offline lifecycle evidence

Use the separate publisher's private workspace. Review the intent and obtain its
SHA-256 through the trusted approval channel before using the verifier.

```sh
node viewer/review-swa-lifecycle.cjs plan intent.json INTENT_SHA256 current-bundle
node viewer/review-swa-lifecycle.cjs verify intent.json INTENT_SHA256 current-bundle observation.json
```

For owned rollback, append `retained-bundle ownership-receipt.json` to either
command. For owned cleanup, append only `ownership-receipt.json`. The review command reads only local files and does not authorize or
perform the operation. A successful result means the supplied evidence matches
the approved offline contract.

The intent has schema `1.0` and contains `operation`, `siteResourceId`, `tenantId`,
`readerResourceId` (the reader application's service principal ID),
`currentManifestSha256`, `before`, and `change`. The before snapshot contains the
`deploymentId`, `activeManifestSha256`, `ownershipMarker` (or null),
`reportReaderRole` with `id`, `value`, and `isEnabled`, and the complete
`readerAssignments` inventory scoped to the reader service principal. Each
inventory item has `id`, `principalId`, `principalType`, `resourceId`, and
`appRoleId`. Use lowercase GUIDs. Capture all pages before preparing the snapshot.

| Operation | Reviewed change | Required readback |
| --- | --- | --- |
| `revoke-reader` | `assignmentId` and `reportReaderAppRoleId` from the inspected role and assignment inventory | The exact assignment is absent. The role definition, unrelated assignments, deployed report bundle, and ownership marker match the before-state. |
| `reset-publisher-credential` | `publisherClientId` distinct from the reader app and its federated identity | The old deployment credential is rejected and the replacement is accepted by the selected provider. The deployment, reader roles, and ownership match the before-state. Keep both credential values out of the evidence. |
| `restore-owned-bundle` | `retainedManifestSha256` and `ownershipReceiptSha256` | The local lifecycle evidence reviewer can check a provider's direct restoration of the exact previous bundle under a new deployment ID with unchanged authority and ownership. The durable publisher uses the successor path above. |
| `cleanup-owned-site` | `ownershipReceiptSha256` | A separate readback returns HTTP 404 for the exact created site in the approved tenant. The existing reader role and its complete assignment inventory remain intact. |

An observation uses schema `1.0` and contains the returned `planSha256`, the exact
`siteResourceId` and `tenantId`, the `before` and `after` snapshots, and `result`.
The result carries an opaque, sanitized `operationReference`. For owned cleanup, the after-state contains the exact `siteResourceId`, `tenantId`,
numeric `httpStatus`, `reportReaderRole` and `readerAssignments`. Its result
includes a separate `absenceCheckReference`. The cleanup evidence covers the
site recorded in the ownership receipt. For credential reset, the result also records the approved `publisherClientId`, `previousCredential`
as `rejected`, and `replacementCredential` as `accepted`. Use authoritative
readback and preserve pending or uncertain provider results for reconciliation.

The rollback ownership receipt uses schema `1.0` with `ownership` set to
`created`, the exact `siteResourceId` and `tenantId`, an opaque
`creationReference`, and the existing ownership `marker`. The verifier binds
this existing receipt to the approved digest and current site. Preserve adopted
sites and keep any Azure deletion or resource cleanup separately approved and
verified.

[Native Function App #40](https://github.com/nathanmcnulty/azd-maester-functionapp/issues/40)
still requires provider role-source isolation, actual report access and denial,
the measured revocation window for fresh and existing sessions, and live
credential reset, rollback, and cleanup.
