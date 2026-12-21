# Caddy Function report projection

The component lock pins [Reference pilot 0.2.1](https://github.com/nathanmcnulty/azd-reference/commit/53057073ea25f8a0fa736eb49e03d764e8cc518a) at `53057073ea25f8a0fa736eb49e03d764e8cc518a`. The Function runtime lock selects Maester 2.2.0. The preparer uses the report template from the exact local archive in that lock and qualifies the converted bytes with the vendored content policy.

```powershell
./scripts/New-CaddyReportProjection.ps1 -ReportPath report.html -ReportSha256 REPORT_SHA256 `
  -MaesterPackagePath Maester.2.2.0.nupkg -OutputPath projection.html
```

Run in a private working directory with a reviewed report digest. The command creates a fresh file and returns the output and template hashes. The Reference projection writer and reader consume the qualified bytes under the private projection contract. Viewer provisioning, managed-identity publication, ingress, audience, and rollback remain separate steps. Use a signed digest pair built for the 2.2.0 template before native deployment. The Reference Docker build-pairing work can qualify that pairing independently.

## Opt in to scheduled projection publication

Set `INCLUDE_CONTAINER_WEB_APP=true` in the selected azd environment while
leaving `INCLUDE_WEB_APP` and `INCLUDE_STATIC_WEB_APP` disabled. The two
provisioning hooks reject conflicting choices. The template provisions a private,
key-disabled projection account and grants the Function identity contributor
access only to its `viewer-projection` container. The scheduled timer qualifies
report bytes against the locked 2.2.0 template and publishes through the canonical
conditional pointer protocol. Validation invocations skip this route.

The opt-in provisions the writer and destination. Reader application deployment
still requires the approved immutable image pair, viewer identity and staged
ingress and audience tests.

The worker build check reads the producer package lock. It keeps the Dockerfile's
2.2.0 default for this Function App and sets `MAESTER_VERSION=2.3.0` only when the
producer lock matches that qualified package. The build checks both package and
template hashes, then runs the vendored content policy against the template
inside the resulting worker with networking disabled. This verifies image
contents. Signed publication and live viewer qualification still have separate gates.
