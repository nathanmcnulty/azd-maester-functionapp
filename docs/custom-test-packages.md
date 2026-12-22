# Custom test packages

The Function App runs its locked built-in Maester suite by default. A reviewed custom package can be included explicitly when creating the Function ZIP. App settings, report storage and loose files cannot activate a package. The timer and the on-demand validation trigger use the same packaged selection.

Custom tests run as trusted PowerShell with the Function identity's permissions. Review every included test and helper, its service calls and its permission needs before approval. The manifest records permission requirements and gaps. An unresolved gap prevents activation. The package builder and verifier grant no permissions.

## Create and approve a package

Use Linux and PowerShell 7.6 or later, a clean export of the reviewed source revision, and a private working directory. Keep the approved target tenant and subscription in the private package review record. Include literal Maester test IDs in the form `CUSTOM.EXAMPLE.1: Test name`. Include the helpers and Markdown files used by the tests.

```powershell
Import-Module ./src/Maester.CustomTests.psm1
$package = New-MaesterCustomPackage -SourcePath $reviewedExport -Destination $privatePackagePath `
  -PackageId 'EXAMPLE' -SourceRepository $repositoryHttpsUrl -SourceRevision $reviewedCommitSha `
  -TenantId $approvedTenantId -SubscriptionId $approvedSubscriptionId `
  -PermissionRequirements $reviewedRequirements -PermissionGaps $unresolvedRequirements
```

Compare the package contents to the exact reviewed commit. Approve the exact manifest SHA-256 separately from the package directory. The manifest binds the source revision, target and host, Maester and Pester pins, archive hash and length, and every approved file's name, hash, length and test IDs. It cannot independently prove where the files came from. Pass the digest from the review record rather than recalculating it from an untrusted delivery.

## Build the Function ZIP offline

Supply an existing local cache of the archives in `runtime-packages.lock.json`. The package builder verifies the module archive hashes as it installs them. Use the same plan and optional module flags as the intended Function App.

```powershell
$zip = ./scripts/New-MaesterFunctionPackage.ps1 -ModulePackageDirectory $lockedModuleCache `
  -Plan FC1 -EnableCustomTests -CustomPackageRoot $privatePackagePath `
  -CustomManifestSha256 $approvedManifestSha256
```

Record `$zip.Sha256` alongside the approved manifest digest. The ZIP at `$zip.Path` contains the approval and the exact verified package bytes. When finished with the local build, remove the temporary directory at `$zip.Workspace`. For rollback, select a known ZIP by its recorded digest, or build the built-in-only ZIP by omitting all three custom arguments. Keep protected report history and existing storage ownership intact.

On an enabled run, the runner verifies the packaged manifest and archive, checks the connected Graph and Azure tenant and the Azure subscription, and stages a private composite tree with the locked built-in suite. It checks the composite immediately before Maester discovery. It requires results for the approved custom test IDs and at least one executed custom test before passing the generated HTML to the existing report destinations. The existing validation receipt records success or failure, and the Function log records custom case outcomes and package digests. A policy assertion failure can appear in a valid assessment. A test execution error fails the run. Custom mode requires Maester mail and ambient drift input to be disabled.

For an approved custom package invoked through `MaesterValidationTrigger`, the report is created at `archive/validation/<validationId>.html.gz` in private storage. Before assessment, the invocation must create `validation/claims/<validationId>.json` in the existing private validation container. Only the invocation that confirms creation may publish the create-only terminal receipt at `validation/<validationId>.json`, and it records success only after the archive upload succeeds. Keep the claim after failure or an uncertain result and use a fresh request ID to run validation again. Ordinary runs and scheduled custom runs continue to use their existing report destinations.

For a bounded native validation, use `scripts/Invoke-FunctionValidation.ps1 -SingleAttempt` with the exact approved subscription, tenant, resource group, Function App, and storage account. The command logs the request ID before submitting one trigger POST, with redirects and HTTP retries disabled. The POST uses connection and read-idle limits. After HTTP 202 it only polls the private receipt, with the polling deadline checked between reads. Apply a separate process deadline when the approved packet limits total elapsed time. On an uncertain submission, retain the request ID and reconcile the private claim and receipt before approving any new request.

The normal azd hooks keep custom tests off and build Maester 2.2.0. The [offline Maester 3.0.0 qualification build](maester-300-qualification.md) is separate and rejects custom test activation. Hosted custom execution on Linux PowerShell 7.6 still requires approval for the exact reviewed package and permissions, plus verification of the run, report delivery and cleanup.

## Validate offline

```powershell
Import-Module Pester -RequiredVersion 6.2.0
Invoke-Pester -Path ./tests -CI
./tests/Invoke-FunctionCustomPackageCompatibility.ps1 -ModulePackageDirectory $lockedModuleCache
```

The compatibility check builds and inspects both ZIPs using the locked archives, compares the full bundled built-in suite, and runs an inert built-in and an inert custom test through the Maester 2.2.0 assessment path with transport tripwires. It also checks that a policy finding is reported and a test execution error fails, with private staging cleaned up.
