# Caddy Function report projection

The component lock pins [Reference pilot 0.2.0](https://github.com/nathanmcnulty/azd-reference/pull/189) at `551bacfbf5a198f21f4e15bd77c5ebe277cc3bee`. The Function runtime lock selects Maester 2.2.0. The preparer uses the report template from the exact local archive in that lock and qualifies the converted bytes with the vendored content policy.

```powershell
./scripts/New-CaddyReportProjection.ps1 -ReportPath report.html -ReportSha256 REPORT_SHA256 `
  -MaesterPackagePath Maester.2.2.0.nupkg -OutputPath projection.html
```

Run in a private working directory with a reviewed report digest. The command creates a fresh file and returns the output and template hashes. The Reference projection writer and reader consume the qualified bytes under the private projection contract. Viewer provisioning, managed-identity publication, ingress, audience, and rollback remain separate steps. Use a signed digest pair built for the 2.2.0 template before native deployment. The Reference Docker build-pairing work can qualify that pairing independently.
