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
