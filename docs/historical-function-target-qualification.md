# Historical Function target qualification

On October 18, 2026, the [Function target guard candidate][guard] underwent
tenant-guard, B1 ZIP deployment, and read-only Exchange connection trials at
revision `dbb5dca703ec378a8aaa66d68aac14459bb718f6`.
These results apply to that revision and the disposable lab configuration in
the [original qualification record][evidence].

## Guarded ZIP deployment

The pre-up hook and direct ZIP deployer rejected a mismatched expected tenant
after a scoped ARM read and before any downstream write. Omitting the expected
tenant stopped both entry points before ARM access. The operator's default CLI
context was unchanged.

In a separate trial, a fresh B1 Function App received a single guarded ZIP
upload. Azure reported the deployment complete and active. The host reported
both maintained triggers disabled. An authenticated read returned HTTP 200 for
each trigger, and an anonymous read returned HTTP 401. Cleanup verified the
resource group absent and the storage role and managed identity returning
HTTP 404. The trial verified the locked packages during packaging. It retained
no exact ZIP digest and did not run either trigger or publish reports.

## Exchange connection readiness

A read-only trial used ExchangeOnlineManagement 3.10.1 and the vendored helper
from the same revision. The tenant-scoped connection reported the expected
tenant, active token status and exactly one connected session. The helper
disconnected and the operator context remained unchanged. The trial made no
Exchange configuration or permission changes and did not exercise managed
identity access.

A current migration still requires fresh evidence on the exact candidate and
selected host. Verify deployment and rollback bytes, assessment and private
report readback, and the optional viewer audience or managed identity Exchange
paths where enabled.

[guard]: https://github.com/nathanmcnulty/azd-maester-functionapp/pull/31
[evidence]: https://github.com/nathanmcnulty/azd-maester-functionapp/blob/9e65d43bec1d271211e5af8fd7947e6d48e34902/docs/fresh-target-validation.md
