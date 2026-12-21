# SWA Standard report bundle preparation

The offline publisher command uses the exact six source files from [Reference #165](https://github.com/nathanmcnulty/azd-reference/pull/165) at `d64d4d66143e1b71866fd312bdd916f6786e4958`. It verifies them against [the source lock](swa-source.json) before use. Run it on the separate trusted publisher, with a Node 22 runtime and a publisher-owned output parent.

```sh
node viewer/prepare-swa-report.cjs prepare projection.json approval.json APPROVAL_SHA256 new-bundle
node viewer/prepare-swa-report.cjs verify new-bundle MANIFEST_SHA256
```

Use the Reference contract for the preselected bounded projection, target, exact source/config hashes and previous generation. Obtain the approval digest and rollback bundle through the publisher's trusted approval channel. The callback maps only the exact `Report.Reader` application role in the selected tenant. The deployment artifact keeps the fixed issuer, callback and wildcard authorization bound to the reviewed configuration.

The command stops at a verified local bundle. Live publisher credential isolation, token reset, Azure readback, rollback and owned cleanup require the qualified site and publisher. Keep the role callback within the SWA platform boundary and keep its deployment credential out of Function App settings.
