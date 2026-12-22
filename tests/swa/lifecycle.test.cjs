'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const test = require('node:test');
const { loadSwaContract, sha256 } = require('../../viewer/prepare-swa-report.cjs');

const contract = loadSwaContract();
const { configFor, jsonBytes, prepareBundle, sourceHashes, writeBundle } = contract;
const { reviewLifecycle } = require('../../viewer/review-swa-lifecycle.cjs');
const guid = (n) => `${String(n).padStart(8, '0')}-1111-4111-8111-111111111111`;
const target = {
  tenantId: guid(1),
  siteResourceId: `/subscriptions/${guid(2)}/resourceGroups/fixture/providers/Microsoft.Web/staticSites/fixture`,
  environment: 'production',
  solutionEnvironmentId: 'fixture',
  applicationClientId: guid(3),
  federatedIdentityClientId: guid(4),
};
const role = { id: guid(5), value: 'Report.Reader', isEnabled: true };
const readerResourceId = guid(6);
const rolePolicy = { tenantId: target.tenantId, appRole: role.value, siteRole: 'report_reader' };

function bundle(directory, generation, previousDigest = null, site = target) {
  const runId = `fixture-${generation}`;
  const bytes = jsonBytes({
    schemaVersion: '1.0', tenantId: site.tenantId, environmentId: site.solutionEnvironmentId, runId, generation,
    title: 'Synthetic report', sections: [{ heading: 'Results', rows: ['Pass'] }],
  });
  const approval = {
    schemaVersion: '1.0', target: site, sourceHashes: sourceHashes(),
    configSha256: sha256(jsonBytes(configFor(site.tenantId))), policySha256: sha256(jsonBytes(rolePolicy)),
    projection: { byteLength: bytes.length, sha256: sha256(bytes), runId, generation },
    previous: { generation: generation - 1, artifactSha256: previousDigest },
  };
  const candidate = prepareBundle(bytes, approval);
  writeBundle(directory, candidate);
  return candidate.manifestSha256;
}

function fixture(t, operation) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'swa-lifecycle-'));
  t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const currentPath = path.join(directory, 'current');
  const retainedPath = path.join(directory, 'retained');
  const ownershipPath = path.join(directory, 'owner.json');
  const intentPath = path.join(directory, 'intent.json');
  const receiptPath = path.join(directory, 'receipt.json');
  const retainedDigest = bundle(retainedPath, 1);
  const currentDigest = bundle(currentPath, 2, retainedDigest);
  const ownership = {
    schemaVersion: '1.0', ownership: 'created', siteResourceId: target.siteResourceId, tenantId: target.tenantId,
    creationReference: 'site-create-fixture', marker: guid(7),
  };
  fs.writeFileSync(ownershipPath, jsonBytes(ownership));
  const assignment = (id) => ({ id: guid(id), principalId: guid(id + 10), principalType: 'User',
    resourceId: readerResourceId, appRoleId: role.id });
  const before = {
    deploymentId: 'prod-before', activeManifestSha256: currentDigest,
    ownershipMarker: ownership.marker, reportReaderRole: role, readerAssignments: [assignment(9), assignment(8)],
  };
  const change = {
    'revoke-reader': { assignmentId: guid(8), reportReaderAppRoleId: role.id },
    'reset-publisher-credential': { publisherClientId: guid(10) },
    'restore-owned-bundle': { retainedManifestSha256: retainedDigest, ownershipReceiptSha256: sha256(jsonBytes(ownership)) },
    'cleanup-owned-site': { ownershipReceiptSha256: sha256(jsonBytes(ownership)) },
  }[operation];
  const intent = {
    schemaVersion: '1.0', operation, siteResourceId: target.siteResourceId, tenantId: target.tenantId,
    readerResourceId, currentManifestSha256: currentDigest, before, change,
  };
  function run(mode, receipt, suppliedDigest) {
    const intentBytes = jsonBytes(intent);
    fs.writeFileSync(intentPath, intentBytes);
    const args = [mode, intentPath, suppliedDigest ?? sha256(intentBytes), currentPath];
    if (mode === 'verify') {
      fs.writeFileSync(receiptPath, jsonBytes(receipt));
      args.push(receiptPath);
    }
    if (operation === 'restore-owned-bundle') args.push(retainedPath, ownershipPath);
    if (operation === 'cleanup-owned-site') args.push(ownershipPath);
    return reviewLifecycle(args);
  }
  function observation() {
    const plan = run('plan');
    assert.equal(plan.state, 'reviewed-offline-plan');
    let after = structuredClone(before);
    if (operation === 'revoke-reader') after.readerAssignments.pop();
    if (operation === 'restore-owned-bundle') {
      after.deploymentId = 'prod-after';
      after.activeManifestSha256 = retainedDigest;
    }
    const evidence = { operationReference: 'synthetic-provider-readback' };
    if (operation === 'cleanup-owned-site') {
      after = { siteResourceId: target.siteResourceId, tenantId: target.tenantId, httpStatus: 404,
        reportReaderRole: after.reportReaderRole, readerAssignments: after.readerAssignments };
      evidence.absenceCheckReference = 'synthetic-exact-site-get';
    }
    if (operation === 'reset-publisher-credential') Object.assign(evidence, {
      publisherClientId: guid(10), previousCredential: 'rejected', replacementCredential: 'accepted',
    });
    return {
      schemaVersion: '1.0', planSha256: plan.planSha256, siteResourceId: target.siteResourceId,
      tenantId: target.tenantId, before: structuredClone(before), after, result: evidence,
    };
  }
  return { run, observation, intent, ownershipPath, ownership, retainedPath };
}

for (const operation of ['revoke-reader', 'reset-publisher-credential', 'restore-owned-bundle', 'cleanup-owned-site']) {
  test(`${operation} verifies exact offline after-state`, (t) => {
    const scenario = fixture(t, operation);
    const observation = scenario.observation();
    observation.before.readerAssignments.reverse();
    assert.equal(scenario.run('verify', observation).state, 'offline-contract-matched');
  });
}

test('revocation preserves all other assignments and the fixed role definition', (t) => {
  const scenario = fixture(t, 'revoke-reader');
  const observation = scenario.observation();
  observation.after.readerAssignments = [];
  assert.throws(() => scenario.run('verify', observation));
  observation.after.readerAssignments = [observation.before.readerAssignments[0]];
  observation.after.reportReaderRole.value = 'Other.Reader';
  assert.throws(() => scenario.run('verify', observation));
});

test('revocation refuses a selected role outside the exact Report.Reader definition', (t) => {
  const scenario = fixture(t, 'revoke-reader');
  scenario.intent.before.readerAssignments[1].appRoleId = guid(20);
  scenario.intent.change.reportReaderAppRoleId = guid(20);
  assert.throws(() => scenario.run('plan'));
});

test('credential reset refuses ambiguous or credential-bearing evidence', (t) => {
  const scenario = fixture(t, 'reset-publisher-credential');
  const observation = scenario.observation();
  observation.result.previousCredential = 'unknown';
  assert.throws(() => scenario.run('verify', observation));
  observation.result.previousCredential = 'rejected';
  observation.result.publisherClientId = guid(11);
  assert.throws(() => scenario.run('verify', observation));
  observation.result.publisherClientId = guid(10);
  observation.result.deploymentToken = 'synthetic-value';
  assert.throws(() => scenario.run('verify', observation), /Invalid reset observation/);
});

test('credential reset requires a publisher distinct from both reader identities', (t) => {
  const scenario = fixture(t, 'reset-publisher-credential');
  for (const clientId of [target.applicationClientId, target.federatedIdentityClientId]) {
    scenario.intent.change.publisherClientId = clientId;
    assert.throws(() => scenario.run('plan'));
  }
});

test('rollback requires exact previous bundle bytes and created-resource evidence', (t) => {
  const scenario = fixture(t, 'restore-owned-bundle');
  scenario.ownership.ownership = 'adopted';
  fs.writeFileSync(scenario.ownershipPath, jsonBytes(scenario.ownership));
  scenario.intent.change.ownershipReceiptSha256 = sha256(jsonBytes(scenario.ownership));
  assert.throws(() => scenario.run('plan'));
  scenario.ownership.ownership = 'created';
  fs.writeFileSync(scenario.ownershipPath, jsonBytes(scenario.ownership));
  scenario.intent.change.ownershipReceiptSha256 = sha256(jsonBytes(scenario.ownership));
  fs.appendFileSync(path.join(scenario.retainedPath, 'api', 'roles.cjs'), '\n// changed\n');
  assert.throws(() => scenario.run('plan'));
});

test('rollback rejects changed ownership marker or unchanged deployment identity', (t) => {
  const scenario = fixture(t, 'restore-owned-bundle');
  const observation = scenario.observation();
  observation.after.ownershipMarker = guid(30);
  assert.throws(() => scenario.run('verify', observation));
  observation.after.ownershipMarker = observation.before.ownershipMarker;
  observation.after.deploymentId = observation.before.deploymentId;
  assert.throws(() => scenario.run('verify', observation));
});

test('lifecycle verification rejects stale or foreign observations and unreviewed intent bytes', (t) => {
  const scenario = fixture(t, 'restore-owned-bundle');
  const observation = scenario.observation();
  observation.before.deploymentId = 'different-deployment';
  assert.throws(() => scenario.run('verify', observation));
  observation.before.deploymentId = scenario.intent.before.deploymentId;
  observation.tenantId = guid(30);
  assert.throws(() => scenario.run('verify', observation));
  assert.throws(() => scenario.run('plan', null, '0'.repeat(64)));
});

test('the pinned role callback denies a fresh claim set after the Report.Reader role is removed', () => {
  const { getRoles } = require('../../viewer/vendor/Azd.SwaReportViewer/api/roles.cjs');
  const body = {
    identityProvider: 'aad',
    userId: 'fixture-reader',
    claims: [
      { typ: 'tid', val: target.tenantId },
      { typ: 'oid', val: guid(20) },
      { typ: 'roles', val: 'Report.Reader' },
    ],
  };
  assert.deepEqual(getRoles(body, rolePolicy), { roles: ['report_reader'] });
  body.claims.pop();
  assert.deepEqual(getRoles(body, rolePolicy), { roles: [] });
});

test('verification accepts both copies of a large inventory admitted at planning', (t) => {
  const scenario = fixture(t, 'reset-publisher-credential');
  for (let n = 100; n < 850; n++) {
    scenario.intent.before.readerAssignments.push({
      id: guid(n), principalId: guid(n + 1000), principalType: 'Group', resourceId: readerResourceId, appRoleId: role.id,
    });
  }
  assert.ok(jsonBytes(scenario.intent).length < 256 * 1024);
  const observation = scenario.observation();
  assert.ok(jsonBytes(observation).length > 256 * 1024);
  assert.equal(scenario.run('verify', observation).state, 'offline-contract-matched');
});

test('cleanup refuses an adopted site or a foreign site absence receipt', (t) => {
  const scenario = fixture(t, 'cleanup-owned-site');
  const observation = scenario.observation();
  observation.after.siteResourceId = target.siteResourceId.replace('/fixture/', '/foreign/');
  assert.throws(() => scenario.run('verify', observation));
  scenario.ownership.ownership = 'adopted';
  fs.writeFileSync(scenario.ownershipPath, jsonBytes(scenario.ownership));
  scenario.intent.change.ownershipReceiptSha256 = sha256(jsonBytes(scenario.ownership));
  assert.throws(() => scenario.run('plan'));
});

test('cleanup requires exact absence and unchanged directory authority', (t) => {
  const scenario = fixture(t, 'cleanup-owned-site');
  const observation = scenario.observation();
  observation.after.httpStatus = 403;
  assert.throws(() => scenario.run('verify', observation));
  observation.after.httpStatus = 404;
  observation.after.readerAssignments.pop();
  assert.throws(() => scenario.run('verify', observation));
  observation.after.readerAssignments = observation.before.readerAssignments;
  observation.result.absenceCheckReference = observation.result.operationReference;
  assert.throws(() => scenario.run('verify', observation));
});
