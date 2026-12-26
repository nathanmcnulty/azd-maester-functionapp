# Caddy Function report projection

The component lock pins [Reference pilot 0.2.2](https://github.com/nathanmcnulty/azd-reference/commit/8d6fb9dc08b19f4184eea77cf4b53cc840d83328) at `8d6fb9dc08b19f4184eea77cf4b53cc840d83328`. The Function runtime lock selects Maester 2.2.0. The preparer uses the report template from the exact local archive in that lock and qualifies the converted bytes with the vendored content policy.

```powershell
./scripts/New-CaddyReportProjection.ps1 -ReportPath report.html -ReportSha256 REPORT_SHA256 `
  -MaesterPackagePath Maester.2.2.0.nupkg -OutputPath projection.html
```

Run in a private working directory with a reviewed report digest. The command creates a fresh file and returns the output and template hashes. The Reference projection writer and reader consume the qualified bytes under the private projection contract. Viewer provisioning, managed-identity publication, ingress, audience, and rollback remain separate steps. Use a signed digest pair built for the 2.2.0 template before native deployment. The Reference Docker build-pairing work can qualify that pairing independently.

## Opt in to scheduled projection publication

The source supports `INCLUDE_CONTAINER_WEB_APP=true` with
`INCLUDE_WEB_APP` and `INCLUDE_STATIC_WEB_APP` disabled. Keep the
opt-in off pending the approved signed image pair and an authorized
deployment. The provisioning hooks reject conflicts and preserve the separate
trusted SWA publisher. Both hooks check the active azd environment and the
process flags before running the shared hooks. When Caddy is selected,
answer **No** to **Include Web App?**. Choosing **Yes** stops the wizard
before it saves any settings. The other interactive choices remain available.

On an explicitly enabled deployment, the Function identity receives
contributor access scoped to the dedicated, key-disabled
`viewer-projection` container. A normal scheduled invocation checks
the target against its verified worker tenant, environment, and provisioned
Function and assessment storage names. It qualifies
the report against the locked 2.2.0 template, and uses the canonical conditional
pointer protocol with the verified Azure profile. The storage callback checks
the secure token audience, tenant, principal and client before Blob operations
and rechecks the local binding before returning a publication receipt. These
checks use the worker configuration and token without an ARM settings read.
On-demand validation and
approved custom and drift packages skip this publication route.

The viewer still requires its own read-only identity, immutable image pair,
approved audience and ingress, and native rollback and cleanup evidence.

The worker build check reads the producer package lock. It keeps the Dockerfile's
2.2.0 default for this Function App and sets `MAESTER_VERSION=2.3.0` only when the
producer lock matches that qualified package. The build checks both package and
template hashes, then runs the vendored content policy against the template
inside the resulting worker with networking disabled. This verifies image
contents. Signed publication and live viewer qualification still have separate gates.
