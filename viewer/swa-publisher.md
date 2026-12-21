# SWA Standard report bundle preparation

The offline publisher command uses the exact six source files from [Reference #165](https://github.com/nathanmcnulty/azd-reference/pull/165) at `d64d4d66143e1b71866fd312bdd916f6786e4958`. It verifies them against [the source lock](swa-source.json) before use. Run it on the separate trusted publisher, with a Node 22 runtime and a publisher-owned output parent.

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
Preserve the prior bundle until rollback and revocation are qualified. An
uncertain submission requires site reconciliation before any retry.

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
| `restore-owned-bundle` | `retainedManifestSha256` and `ownershipReceiptSha256` | The exact previous bundle is active under a new deployment ID. The target, executable and authorization files, reader assignments, and ownership marker are preserved. |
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
