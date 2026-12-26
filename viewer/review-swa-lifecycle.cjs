'use strict';

const { checkViewerNode, loadSwaContract, readBounded, sha256 } = require('./prepare-swa-report.cjs');

const GUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const HASH = /^[0-9a-f]{64}$/;
const REFERENCE = /^[A-Za-z0-9_-]{1,128}$/;
const SITE = /^\/subscriptions\/[0-9a-f-]{36}\/resourceGroups\/[A-Za-z0-9._()-]{1,90}\/providers\/Microsoft\.Web\/staticSites\/[A-Za-z0-9-]{1,60}$/;
const operations = ['revoke-reader', 'reset-publisher-credential', 'restore-owned-bundle', 'cleanup-owned-site'];

function requireCondition(condition, message) {
  if (!condition) throw new Error(message);
}

function shape(value, keys, message) {
  requireCondition(value && typeof value === 'object' && !Array.isArray(value) &&
    Object.keys(value).length === keys.length && keys.every((key) => Object.hasOwn(value, key)), message);
}

function matches(pattern, value) {
  return typeof value === 'string' && pattern.test(value) && !/[\r\n]/.test(value);
}

function stable(value) {
  if (Array.isArray(value)) return value.map(stable);
  if (!value || typeof value !== 'object') return value;
  return Object.fromEntries(Object.keys(value).sort().map((key) => [key, stable(value[key])]));
}

function same(left, right) {
  return JSON.stringify(stable(left)) === JSON.stringify(stable(right));
}

function digest(value) {
  return sha256(Buffer.from(JSON.stringify(stable(value)), 'utf8'));
}

function readJson(filename, expectedDigest, maximum = 256 * 1024) {
  const bytes = readBounded(filename, maximum);
  if (expectedDigest !== undefined) {
    requireCondition(matches(HASH, expectedDigest) && sha256(bytes) === expectedDigest, 'Reviewed document digest did not match.');
  }
  return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
}

function normalizeSnapshot(snapshot, readerResourceId) {
  shape(snapshot, ['deploymentId', 'activeManifestSha256', 'ownershipMarker', 'reportReaderRole', 'readerAssignments'], 'Invalid site snapshot.');
  requireCondition(matches(REFERENCE, snapshot.deploymentId) && matches(HASH, snapshot.activeManifestSha256) &&
    (snapshot.ownershipMarker === null || matches(GUID, snapshot.ownershipMarker)), 'Invalid site snapshot identity.');
  shape(snapshot.reportReaderRole, ['id', 'value', 'isEnabled'], 'Invalid role definition.');
  requireCondition(matches(GUID, snapshot.reportReaderRole.id) && snapshot.reportReaderRole.value === 'Report.Reader' &&
    snapshot.reportReaderRole.isEnabled === true, 'The reviewed Report.Reader role definition was absent or disabled.');
  requireCondition(Array.isArray(snapshot.readerAssignments) && snapshot.readerAssignments.length <= 2000,
    'Expected a complete bounded reader assignment inventory.');
  const ids = new Set();
  for (const row of snapshot.readerAssignments) {
    shape(row, ['id', 'principalId', 'principalType', 'resourceId', 'appRoleId'], 'Invalid reader assignment.');
    requireCondition(matches(GUID, row.id) && matches(GUID, row.principalId) && matches(GUID, row.appRoleId) &&
      row.resourceId === readerResourceId && ['User', 'Group', 'ServicePrincipal'].includes(row.principalType) &&
      !ids.has(row.id), 'Invalid or duplicate reader assignment.');
    ids.add(row.id);
  }
  return { ...snapshot, readerAssignments: [...snapshot.readerAssignments].sort((a, b) => a.id.localeCompare(b.id)) };
}

function checkTarget(intent, manifest) {
  const target = manifest.target;
  requireCondition(manifest.schemaVersion === '1.0' && matches(SITE, intent.siteResourceId) &&
    matches(GUID, intent.siteResourceId.split('/')[2]) && matches(GUID, intent.tenantId) &&
    target.siteResourceId === intent.siteResourceId && target.tenantId === intent.tenantId &&
    target.environment === 'production' && matches(GUID, target.applicationClientId) &&
    matches(GUID, target.federatedIdentityClientId) && target.applicationClientId !== target.federatedIdentityClientId,
  'Verified artifact did not match the selected production site and reader application.');
}

function checkOwnership(intent, before, ownershipPath) {
  const ownership = readJson(ownershipPath, intent.change.ownershipReceiptSha256);
  shape(ownership, ['schemaVersion', 'ownership', 'siteResourceId', 'tenantId', 'creationReference', 'marker'],
    'Invalid site ownership receipt.');
  requireCondition(ownership.schemaVersion === '1.0' && ownership.ownership === 'created' &&
    ownership.siteResourceId === intent.siteResourceId && ownership.tenantId === intent.tenantId &&
    matches(REFERENCE, ownership.creationReference) && matches(GUID, ownership.marker) &&
    ownership.marker === before.ownershipMarker, 'The retained ownership receipt does not cover the observed site.');
}

function planLifecycle(intent, currentPath, retainedPath, ownershipPath, contract) {
  shape(intent, ['schemaVersion', 'operation', 'siteResourceId', 'tenantId', 'readerResourceId', 'currentManifestSha256',
    'before', 'change'], 'Invalid lifecycle intent.');
  requireCondition(intent.schemaVersion === '1.0' && operations.includes(intent.operation) &&
    matches(GUID, intent.readerResourceId) && matches(HASH, intent.currentManifestSha256), 'Invalid lifecycle intent identity.');
  const current = contract.verifyBundle(currentPath, intent.currentManifestSha256);
  checkTarget(intent, current);
  requireCondition(same(current.sourceHashes, contract.sourceHashes()), 'The current bundle does not use the pinned SWA source.');
  const before = normalizeSnapshot(intent.before, intent.readerResourceId);
  requireCondition(before.activeManifestSha256 === intent.currentManifestSha256, 'The reviewed site snapshot is stale.');

  let afterSha256 = intent.currentManifestSha256;
  let afterAssignments = before.readerAssignments;
  if (intent.operation === 'revoke-reader') {
    shape(intent.change, ['assignmentId', 'reportReaderAppRoleId'], 'Invalid role-revocation intent.');
    requireCondition(matches(GUID, intent.change.assignmentId) && matches(GUID, intent.change.reportReaderAppRoleId),
      'Invalid reader assignment identity.');
    const selected = before.readerAssignments.find((row) => row.id === intent.change.assignmentId);
    requireCondition(selected && selected.appRoleId === intent.change.reportReaderAppRoleId &&
      selected.appRoleId === before.reportReaderRole.id &&
      ['User', 'Group'].includes(selected.principalType), 'The selected reader assignment was absent or did not match Report.Reader.');
    afterAssignments = before.readerAssignments.filter((row) => row.id !== selected.id);
  } else if (intent.operation === 'reset-publisher-credential') {
    shape(intent.change, ['publisherClientId'], 'Invalid credential-reset intent.');
    requireCondition(matches(GUID, intent.change.publisherClientId) &&
      ![current.target.applicationClientId, current.target.federatedIdentityClientId].includes(intent.change.publisherClientId),
    'Publisher authority must be separate from the reader application and federated identity.');
  } else if (intent.operation === 'restore-owned-bundle') {
    shape(intent.change, ['retainedManifestSha256', 'ownershipReceiptSha256'], 'Invalid owned rollback intent.');
    requireCondition(matches(HASH, intent.change.retainedManifestSha256) &&
      intent.change.retainedManifestSha256 === current.previous.artifactSha256 &&
      Number.isSafeInteger(current.previous.generation) && current.previous.generation >= 1 &&
      current.previous.generation + 1 === current.projection.generation, 'The retained bundle is not the exact previous generation.');
    const retained = contract.verifyBundle(retainedPath, intent.change.retainedManifestSha256);
    const codeAndAuth = (bundle) => bundle.files.filter((entry) => entry.path !== 'app/index.html');
    requireCondition(same(current.target, retained.target) && same(current.sourceHashes, retained.sourceHashes) &&
      same(codeAndAuth(current), codeAndAuth(retained)) && retained.projection.generation === current.previous.generation,
    'Rollback would change the approved target, authorization or executable files.');
    checkOwnership(intent, before, ownershipPath);
    afterSha256 = intent.change.retainedManifestSha256;
  } else {
    shape(intent.change, ['ownershipReceiptSha256'], 'Invalid owned cleanup intent.');
    checkOwnership(intent, before, ownershipPath);
    afterSha256 = null;
  }

  const binding = { ...intent, before, afterManifestSha256: afterSha256, afterReaderAssignments: afterAssignments };
  return { binding, planSha256: digest(binding) };
}

function verifyLifecycle(plan, receipt) {
  shape(receipt, ['schemaVersion', 'planSha256', 'siteResourceId', 'tenantId', 'before', 'after', 'result'],
    'Invalid lifecycle observation.');
  const intent = plan.binding;
  requireCondition(receipt.schemaVersion === '1.0' && receipt.planSha256 === plan.planSha256 &&
    receipt.siteResourceId === intent.siteResourceId && receipt.tenantId === intent.tenantId,
  'Lifecycle observation did not match the reviewed plan and target.');
  const before = normalizeSnapshot(receipt.before, intent.readerResourceId);
  requireCondition(same(before, intent.before), 'Observed before-state changed after review.');
  if (intent.operation === 'cleanup-owned-site') {
    shape(receipt.after, ['siteResourceId', 'tenantId', 'httpStatus', 'reportReaderRole', 'readerAssignments'],
      'Invalid owned cleanup observation.');
    const remaining = normalizeSnapshot({
      ...before, reportReaderRole: receipt.after.reportReaderRole, readerAssignments: receipt.after.readerAssignments,
    }, intent.readerResourceId);
    requireCondition(receipt.after.siteResourceId === intent.siteResourceId &&
      receipt.after.tenantId === intent.tenantId && receipt.after.httpStatus === 404 && same(before, remaining),
    'Cleanup must verify absence of the exact owned site and preserve reader authority.');
    shape(receipt.result, ['operationReference', 'absenceCheckReference'], 'Invalid cleanup evidence reference.');
    requireCondition(matches(REFERENCE, receipt.result.operationReference) &&
      matches(REFERENCE, receipt.result.absenceCheckReference) &&
      receipt.result.operationReference !== receipt.result.absenceCheckReference,
    'Cleanup requires a separate sanitized absence readback.');
    return { state: 'offline-contract-matched', operation: intent.operation, planSha256: plan.planSha256 };
  }
  const after = normalizeSnapshot(receipt.after, intent.readerResourceId);
  requireCondition(after.activeManifestSha256 === intent.afterManifestSha256 &&
    after.ownershipMarker === before.ownershipMarker && same(after.reportReaderRole, before.reportReaderRole) &&
    same(after.readerAssignments, intent.afterReaderAssignments),
  'Observed after-state drifted from the approved authorization, ownership or bundle.');
  if (intent.operation === 'reset-publisher-credential') {
    shape(receipt.result, ['operationReference', 'publisherClientId', 'previousCredential', 'replacementCredential'], 'Invalid reset observation.');
    requireCondition(receipt.result.publisherClientId === intent.change.publisherClientId &&
      receipt.result.previousCredential === 'rejected' && receipt.result.replacementCredential === 'accepted',
      'Reset evidence must distinguish old credential denial and replacement access.');
  } else {
    shape(receipt.result, ['operationReference'], 'Invalid lifecycle operation observation.');
  }
  requireCondition(matches(REFERENCE, receipt.result.operationReference), 'A sanitized provider evidence reference is required.');
  requireCondition((after.deploymentId !== before.deploymentId) === (intent.operation === 'restore-owned-bundle'),
    'The deployment identity did not change exactly where the plan expected.');
  return { state: 'offline-contract-matched', operation: intent.operation, planSha256: plan.planSha256 };
}

function main(args) {
  const [mode, intentPath, intentSha256, currentPath, ...evidencePaths] = args;
  requireCondition(['plan', 'verify'].includes(mode) && currentPath, 'Invalid lifecycle command arguments.');
  const intent = readJson(intentPath, intentSha256);
  const isRollback = intent.operation === 'restore-owned-bundle';
  const receiptPath = mode === 'verify' ? evidencePaths.shift() : undefined;
  const isCleanup = intent.operation === 'cleanup-owned-site';
  const expectedEvidenceCount = isRollback ? 2 : Number(isCleanup);
  requireCondition((mode === 'plan' || receiptPath) && evidencePaths.length === expectedEvidenceCount,
    'Owned operations require their exact retained evidence.');
  const retainedPath = isRollback ? evidencePaths[0] : undefined;
  const ownershipPath = isRollback ? evidencePaths[1] : evidencePaths[0];
  const plan = planLifecycle(intent, currentPath, retainedPath, ownershipPath, loadSwaContract());
  // Verification compares two inventories of the size admitted by the intent.
  if (mode === 'verify') return verifyLifecycle(plan, readJson(receiptPath, undefined, 1024 * 1024));
  return {
    state: 'reviewed-offline-plan',
    operation: intent.operation,
    planSha256: plan.planSha256,
    expectedManifestSha256: plan.binding.afterManifestSha256,
  };
}

if (require.main === module && checkViewerNode()) {
  try {
    process.stdout.write(JSON.stringify(main(process.argv.slice(2))) + '\n');
  } catch {
    // Never include paths, provider receipts or identity data in error output.
    process.stderr.write('SWA lifecycle evidence did not match its offline contract.\n');
    process.exitCode = 1;
  }
}

module.exports = { reviewLifecycle: main };
