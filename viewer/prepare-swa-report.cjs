'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { createHash } = require('node:crypto');
const { isDeepStrictEqual } = require('node:util');
const lock = require('./swa-source.json');

const sha256 = (bytes) => createHash('sha256').update(bytes).digest('hex');

// Both local commands run on the publisher, independently of the managed SWA API.
function checkViewerNode() {
  if (process.versions.node.startsWith('26.') && process.release.lts === 'Lithium') return true;
  process.stderr.write('The local SWA viewer tools require Node.js 26 LTS.\n');
  process.exitCode = 1;
  return false;
}

function readBounded(filename, maximum) {
  const endpoint = fs.lstatSync(filename);
  if (!endpoint.isFile() || endpoint.size === 0 || endpoint.size > maximum) throw new Error('Invalid preparation input.');
  const file = fs.openSync(filename, fs.constants.O_RDONLY | (fs.constants.O_NOFOLLOW ?? 0));
  try {
    const current = fs.fstatSync(file);
    if (!current.isFile() || current.size === 0 || current.size > maximum ||
        current.dev !== endpoint.dev || current.ino !== endpoint.ino) throw new Error('Invalid preparation input.');
    const bytes = Buffer.alloc(current.size);
    let offset = 0;
    while (offset < bytes.length) {
      const count = fs.readSync(file, bytes, offset, bytes.length - offset);
      if (count === 0) throw new Error('Preparation input changed.');
      offset += count;
    }
    if (fs.readSync(file, Buffer.alloc(1), 0, 1) !== 0) throw new Error('Preparation input changed.');
    return bytes;
  } finally {
    fs.closeSync(file);
  }
}

function loadSwaContract() {
  const vendor = path.join(__dirname, 'vendor', 'Azd.SwaReportViewer');
  for (const [relative, expected] of Object.entries(lock.files)) {
    if (sha256(readBounded(path.join(vendor, relative), 64 * 1024)) !== expected) {
      throw new Error('Pinned Reference SWA source does not match its lock.');
    }
  }
  return require(path.join(vendor, 'prepare.cjs'));
}

function verifyRestoration(contract, [successorDir, successorDigest, currentDir, retainedDir, retainedProjectionPath]) {
  const successor = contract.verifyBundle(successorDir, successorDigest);
  const current = contract.verifyBundle(currentDir, successor.previous.artifactSha256);
  const retainedDigest = current.previous.artifactSha256;
  const retained = contract.verifyBundle(retainedDir, retainedDigest);
  const fixedFiles = (manifest) => manifest.files.filter(({ path }) => path !== 'app/index.html');
  if (!isDeepStrictEqual(current.target, successor.target) || !isDeepStrictEqual(current.target, retained.target) ||
      !isDeepStrictEqual(fixedFiles(current), fixedFiles(retained)) ||
      successor.previous.generation !== current.projection.generation ||
      current.previous.generation !== retained.projection.generation ||
      current.projection.generation !== retained.projection.generation + 1) {
    throw new Error('Restoration must preserve the target and use the exact retained predecessor.');
  }

  function reconstruct(manifest, projection) {
    const { target, sourceHashes, previous } = manifest;
    return contract.prepareBundle(projection, {
      schemaVersion: '1.0', target, sourceHashes, previous, projection: manifest.projection,
      configSha256: sha256(contract.jsonBytes(contract.configFor(target.tenantId))),
      policySha256: sha256(contract.jsonBytes({ tenantId: target.tenantId, appRole: 'Report.Reader', siteRole: 'report_reader' })),
    }).manifestSha256;
  }
  const originalBytes = readBounded(retainedProjectionPath, 256 * 1024);
  if (reconstruct(retained, originalBytes) !== retainedDigest) throw new Error('The retained projection did not match.');
  const projection = JSON.parse(originalBytes);
  projection.runId = successor.projection.runId;
  projection.generation = successor.projection.generation;
  if (reconstruct(successor, contract.jsonBytes(projection)) !== successorDigest) {
    throw new Error('The restoration changed the reviewed retained report.');
  }
  return { state: 'verified-restoration-successor', retainedManifestSha256: retainedDigest };
}

function main(args) {
  const [mode, input, approvalOrDigest, approvalDigest, destination] = args;
  if (mode === 'verify-restoration' && args.length === 6) {
    return verifyRestoration(loadSwaContract(), args.slice(1));
  }
  if (!((mode === 'prepare' && args.length === 5) || (mode === 'verify' && args.length === 3))) {
    throw new Error('Usage: prepare <projection> <approval> <approval-sha256> <new-directory> or verify <directory> <manifest-sha256>.');
  }

  const { prepareBundle, writeBundle, verifyBundle } = loadSwaContract();
  if (mode === 'verify') {
    verifyBundle(input, approvalOrDigest);
    return { state: 'verified-prepared-bundle', manifestSha256: approvalOrDigest };
  }

  const approvalBytes = readBounded(approvalOrDigest, 32 * 1024);
  if (sha256(approvalBytes) !== approvalDigest) throw new Error('Approval digest did not match.');
  const approval = JSON.parse(approvalBytes);
  const bundle = prepareBundle(readBounded(input, 256 * 1024), approval);
  const previousMask = process.umask(0o077);
  try { writeBundle(destination, bundle); }
  finally { process.umask(previousMask); }
  return { state: 'prepared-not-published', manifestSha256: bundle.manifestSha256 };
}

if (require.main === module && checkViewerNode()) {
  try {
    process.stdout.write(JSON.stringify(main(process.argv.slice(2))) + '\n');
  } catch (error) {
    // Provider data and file paths can contain tenant details.
    const message = /^Usage:/.test(error.message) ? error.message : 'SWA report bundle preparation or verification failed.';
    process.stderr.write(message + '\n');
    process.exitCode = 1;
  }
}

module.exports = { checkViewerNode, loadSwaContract, readBounded, sha256 };
