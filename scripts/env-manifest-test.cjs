'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const envManifest = require('./env-manifest.cjs');

const BASE_IMG = 'sha256:' + '1'.repeat(64);
const SHA_COMMIT_PASS = 'a'.repeat(40);
const SHA_COMMIT_FAIL = 'b'.repeat(40);
const SHA_COMMIT_FIX = 'c'.repeat(40);

function mkTmpDir(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeFile(filePath, content) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, content);
}

test('raw-bytes manifest ID, strict v1 validation, duplicate keys, unknown version, and path safety', () => {
  const dir = mkTmpDir('mh-env-val-');
  const tcPath = path.join(dir, 'toolchain/moonbit-linux-x86_64.tar.gz');
  const lockPath = path.join(dir, 'moon.pkg.lock');
  writeFile(tcPath, 'toolchain-release-A');
  writeFile(lockPath, 'lock-v1');

  const created = envManifest.createManifest({
    os: 'linux',
    arch: 'x86_64',
    baseImageDigest: BASE_IMG,
    channel: 'nightly',
    release: '0.1.20261231+aaa1111',
    rootDir: dir,
    objects: [
      {
        role: 'toolchain',
        name: 'moonbit-cli',
        version: '0.1.20261231+aaa1111',
        source: 'immutable_release',
        path: 'toolchain/moonbit-linux-x86_64.tar.gz',
      },
      {
        role: 'deps_lock',
        name: 'mooncakes-lock',
        version: '1',
        source: 'workspace',
        path: 'moon.pkg.lock',
      },
    ],
  });

  // Raw-bytes SHA-256 without re-serialization: adding trailing newline changes manifest ID
  const valid = envManifest.validateManifestRaw(created.bytes, {
    manifestId: created.manifestId,
    os: 'linux',
    arch: 'x86_64',
  });
  assert.equal(valid.ok, true);

  const alteredWhitespace = Buffer.concat([created.bytes, Buffer.from('\n')]);
  const mismatch = envManifest.validateManifestRaw(alteredWhitespace, {
    manifestId: created.manifestId,
  });
  assert.equal(mismatch.ok, false);
  assert.equal(mismatch.code, 'manifest_digest_mismatch');

  // Unknown future manifest version must be rejected fail-closed
  const v2 = JSON.stringify({ ...created.manifest, version: 2 });
  const resV2 = envManifest.validateManifestRaw(v2);
  assert.equal(resV2.ok, false);
  assert.equal(resV2.code, 'unsupported_version');

  // Duplicate JSON key must be rejected
  const dupRaw = '{"version":1,"version":1,"os":"linux"}';
  const resDup = envManifest.validateManifestRaw(dupRaw);
  assert.equal(resDup.ok, false);
  assert.equal(resDup.code, 'duplicate_key');

  // Path traversal and forbidden sensitive segments must be rejected
  for (const badPath of ['../etc/passwd', '/etc/shadow', '.ssh/id_rsa', 'a\\b']) {
    const bad = JSON.stringify({
      ...created.manifest,
      objects: [{ ...created.manifest.objects[0], path: badPath }],
    });
    const resBad = envManifest.validateManifestRaw(bad);
    assert.equal(resBad.ok, false);
    assert.equal(resBad.code, 'unsafe_path');
  }

  // Escaping symlink in rootDir must be rejected on createManifest
  const outsideFile = path.join(mkTmpDir('mh-env-outside-'), 'secret.txt');
  writeFile(outsideFile, 'secret');
  const linkPath = path.join(dir, 'escaped.txt');
  fs.symlinkSync(outsideFile, linkPath);
  assert.throws(() => {
    envManifest.createManifest({
      os: 'linux',
      arch: 'x86_64',
      baseImageDigest: BASE_IMG,
      channel: 'nightly',
      release: '0.1.20261231+aaa1111',
      rootDir: dir,
      objects: [
        {
          role: 'toolchain',
          name: 'moonbit-cli',
          version: '0.1.20261231+aaa1111',
          source: 'workspace',
          path: 'escaped.txt',
        },
      ],
    });
  }, /symlink/i);
});

test('RFC 0006 P0 version pinning: channel switches A -> B mid-run without mixing conclusions', () => {
  const root = mkTmpDir('mh-env-ab-');
  const immutableDir = path.join(root, 'immutable');
  const cacheDir = path.join(root, 'cache');
  const workspaceDir = path.join(root, 'workspace');

  // Upstream hosts immutable releases A and B
  writeFile(path.join(immutableDir, 'toolchain/moonbit-A.tar.gz'), 'compiler-binary-A');
  writeFile(path.join(immutableDir, 'toolchain/moonbit-B.tar.gz'), 'compiler-binary-B');
  writeFile(path.join(workspaceDir, 'moon.pkg.lock'), 'deps-lock-content');

  // Simulate floating channel pointer starting at A
  let upstreamChannelRelease = {
    release: '0.1.20261231+A',
    tarPath: 'toolchain/moonbit-A.tar.gz',
  };

  function runPrepareJob() {
    return envManifest.createManifest({
      os: 'linux',
      arch: 'x86_64',
      baseImageDigest: BASE_IMG,
      channel: 'nightly',
      release: upstreamChannelRelease.release,
      objects: [
        {
          role: 'toolchain',
          name: 'moonbit-cli',
          version: upstreamChannelRelease.release,
          source: 'immutable_release',
          path: upstreamChannelRelease.tarPath,
          filePath: path.join(immutableDir, upstreamChannelRelease.tarPath),
        },
        {
          role: 'deps_lock',
          name: 'mooncakes-lock',
          version: '1',
          source: 'workspace',
          path: 'moon.pkg.lock',
          filePath: path.join(workspaceDir, 'moon.pkg.lock'),
        },
      ],
    });
  }

  // Run 1 prepares nightly -> pins A
  const run1Prepared = runPrepareJob();
  const job1 = envManifest.verifyAndMaterialize({
    rawManifestBytes: run1Prepared.bytes,
    expectedManifestId: run1Prepared.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'run1-job1'),
    stores: { cacheDir, immutableReleaseDir: immutableDir, workspaceDir },
  });
  assert.equal(job1.ok, true);
  assert.equal(job1.release, '0.1.20261231+A');
  assert.equal(job1.materialized[0].resolvedVia, 'immutable_release');

  // Upstream nightly switches from A -> B BETWEEN consumer job 1 and consumer job 2!
  upstreamChannelRelease = {
    release: '0.1.20261231+B',
    tarPath: 'toolchain/moonbit-B.tar.gz',
  };

  // Consumer job 2 in SAME Run 1 MUST still get A (and hits Cache v4 populated by job 1!)
  const job2 = envManifest.verifyAndMaterialize({
    rawManifestBytes: run1Prepared.bytes,
    expectedManifestId: run1Prepared.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'run1-job2'),
    stores: { cacheDir, immutableReleaseDir: immutableDir, workspaceDir },
  });
  assert.equal(job2.ok, true);
  assert.equal(job2.release, '0.1.20261231+A');
  assert.equal(job2.materialized[0].resolvedVia, 'cache_v4');
  assert.equal(
    fs.readFileSync(path.join(root, 'run1-job2', 'toolchain/moonbit-A.tar.gz'), 'utf8'),
    'compiler-binary-A'
  );

  // `rerun --failed` reusing Run 1's prepare artifact MUST still use A
  const rerunFailed = envManifest.verifyAndMaterialize({
    rawManifestBytes: run1Prepared.bytes,
    expectedManifestId: run1Prepared.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'run1-rerun-failed'),
    stores: { cacheDir, immutableReleaseDir: immutableDir, workspaceDir },
  });
  assert.equal(rerunFailed.ok, true);
  assert.equal(rerunFailed.release, '0.1.20261231+A');

  // Brand-new Run 2 runs prepare job fresh -> resolves B
  const run2Prepared = runPrepareJob();
  const run2Job = envManifest.verifyAndMaterialize({
    rawManifestBytes: run2Prepared.bytes,
    expectedManifestId: run2Prepared.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'run2-job1'),
    stores: { cacheDir, immutableReleaseDir: immutableDir, workspaceDir },
  });
  assert.equal(run2Job.ok, true);
  assert.equal(run2Job.release, '0.1.20261231+B');
  assert.equal(
    fs.readFileSync(path.join(root, 'run2-job1', 'toolchain/moonbit-B.tar.gz'), 'utf8'),
    'compiler-binary-B'
  );

  // Offline reproduction of Run 1 STILL reproduces with A (never B!)
  const repro = envManifest.offlineReproduce({
    rawManifestBytes: run1Prepared.bytes,
    expectedManifestId: run1Prepared.manifestId,
    expectedCheckoutSha: SHA_COMMIT_FAIL,
    actualCheckoutSha: SHA_COMMIT_FAIL,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'repro-run1'),
    stores: { cacheDir, immutableReleaseDir: immutableDir, workspaceDir },
    command: ['moon', 'check'],
    reproOfAttemptId: 'attempt-42',
    runner: ({ release }) => ({
      exitCode: 1,
      stdout: '',
      stderr: `error[E0001] reproduced on ${release}\n`,
    }),
  });
  assert.equal(repro.ok, true);
  assert.equal(repro.release, '0.1.20261231+A');
  assert.equal(repro.diagnosticOnly, true);
  assert.equal(repro.grantsMergeEligibility, false);
  assert.equal(repro.reproOfAttemptId, 'attempt-42');
  assert.match(repro.firstDiagnostic, /0\.1\.20261231\+A/);
});

test('two-tier survival after Artifact 7-day expiry, private input expiry, platform mismatch, and corruption', () => {
  const root = mkTmpDir('mh-env-fail-');
  const immutableDir = path.join(root, 'immutable');
  const artifactDir = path.join(root, 'artifact');
  writeFile(path.join(immutableDir, 'toolchain/moonbit-1.0.tar.gz'), 'public-toolchain-1.0');
  writeFile(path.join(artifactDir, 'fixtures/private-corpus.bin'), 'private-test-fixture');

  const publicOnly = envManifest.createManifest({
    os: 'linux',
    arch: 'x86_64',
    baseImageDigest: BASE_IMG,
    channel: 'latest',
    release: '0.1.20261230+stable',
    objects: [
      {
        role: 'toolchain',
        name: 'moonbit-cli',
        version: '0.1.20261230+stable',
        source: 'immutable_release',
        path: 'toolchain/moonbit-1.0.tar.gz',
        filePath: path.join(immutableDir, 'toolchain/moonbit-1.0.tar.gz'),
      },
    ],
  });

  const withPrivate = envManifest.createManifest({
    os: 'linux',
    arch: 'x86_64',
    baseImageDigest: BASE_IMG,
    channel: 'latest',
    release: '0.1.20261230+stable',
    privateInputExpiresAt: '2027-01-31T00:00:00Z',
    objects: [
      {
        role: 'toolchain',
        name: 'moonbit-cli',
        version: '0.1.20261230+stable',
        source: 'immutable_release',
        path: 'toolchain/moonbit-1.0.tar.gz',
        filePath: path.join(immutableDir, 'toolchain/moonbit-1.0.tar.gz'),
      },
      {
        role: 'test_data',
        name: 'private-corpus',
        version: '1',
        source: 'artifact_v4',
        path: 'fixtures/private-corpus.bin',
        filePath: path.join(artifactDir, 'fixtures/private-corpus.bin'),
      },
    ],
  });

  // Simulate Artifact v4 7-day expiry by removing artifactDir
  fs.rmSync(artifactDir, { recursive: true, force: true });

  // Public-only manifest STILL reconstructs cleanly from immutable release store!
  const survived = envManifest.verifyAndMaterialize({
    rawManifestBytes: publicOnly.bytes,
    expectedManifestId: publicOnly.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'rebuilt-after-expiry'),
    stores: { immutableReleaseDir: immutableDir, artifactDir },
  });
  assert.equal(survived.ok, true);

  // Manifest requiring expired private Artifact v4 MUST fail closed with input_expired
  const expired = envManifest.verifyAndMaterialize({
    rawManifestBytes: withPrivate.bytes,
    expectedManifestId: withPrivate.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'expired-private'),
    stores: { immutableReleaseDir: immutableDir, artifactDir },
  });
  assert.equal(expired.ok, false);
  assert.equal(expired.code, 'input_expired');

  // Cross-platform mismatch (e.g., Windows trying to consume Linux manifest) fails closed
  const wrongOs = envManifest.verifyAndMaterialize({
    rawManifestBytes: publicOnly.bytes,
    expectedManifestId: publicOnly.manifestId,
    targetOs: 'windows',
    targetArch: 'x86_64',
    destDir: path.join(root, 'wrong-os'),
    stores: { immutableReleaseDir: immutableDir },
  });
  assert.equal(wrongOs.ok, false);
  assert.equal(wrongOs.code, 'platform_mismatch');

  // Corrupted immutable object triggers checksum_mismatch and never installs tampered bytes
  writeFile(path.join(immutableDir, 'toolchain/moonbit-1.0.tar.gz'), 'TAMPERED-BYTES-99999');
  const corruptedDest = path.join(root, 'corrupted');
  const corrupted = envManifest.verifyAndMaterialize({
    rawManifestBytes: publicOnly.bytes,
    expectedManifestId: publicOnly.manifestId,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: corruptedDest,
    stores: { immutableReleaseDir: immutableDir },
  });
  assert.equal(corrupted.ok, false);
  assert.equal(corrupted.code, 'checksum_mismatch');
  assert.equal(
    fs.existsSync(path.join(corruptedDest, 'toolchain/moonbit-1.0.tar.gz')),
    false
  );
});

test('offline repro rejects moon update, rejects checkout SHA mismatch, and replays pass/fail/fix samples', () => {
  const root = mkTmpDir('mh-env-repro-');
  const immutableDir = path.join(root, 'immutable');
  writeFile(path.join(immutableDir, 'toolchain/moonbit.tar.gz'), 'tc-bytes');

  const manifest = envManifest.createManifest({
    os: 'linux',
    arch: 'x86_64',
    baseImageDigest: BASE_IMG,
    channel: 'latest',
    release: '0.1.20261231+stable',
    objects: [
      {
        role: 'toolchain',
        name: 'moonbit-cli',
        version: '0.1.20261231+stable',
        source: 'immutable_release',
        path: 'toolchain/moonbit.tar.gz',
        filePath: path.join(immutableDir, 'toolchain/moonbit.tar.gz'),
      },
    ],
  });

  // `moon update` is explicitly prohibited in consumer/repro jobs
  const blockedUpdate = envManifest.offlineReproduce({
    rawManifestBytes: manifest.bytes,
    expectedManifestId: manifest.manifestId,
    expectedCheckoutSha: SHA_COMMIT_PASS,
    actualCheckoutSha: SHA_COMMIT_PASS,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'blocked'),
    stores: { immutableReleaseDir: immutableDir },
    command: ['moon', 'update'],
  });
  assert.equal(blockedUpdate.ok, false);
  assert.equal(blockedUpdate.code, 'disallowed_command');

  // Checkout SHA mismatch is rejected before execution
  const wrongSha = envManifest.offlineReproduce({
    rawManifestBytes: manifest.bytes,
    expectedManifestId: manifest.manifestId,
    expectedCheckoutSha: SHA_COMMIT_PASS,
    actualCheckoutSha: SHA_COMMIT_FAIL,
    targetOs: 'linux',
    targetArch: 'x86_64',
    destDir: path.join(root, 'wrong-sha'),
    stores: { immutableReleaseDir: immutableDir },
    command: ['moon', 'test'],
  });
  assert.equal(wrongSha.ok, false);
  assert.equal(wrongSha.code, 'checkout_sha_mismatch');

  // Replay pass, deterministic compile failure, and fixed commit samples
  const samples = [
    { sha: SHA_COMMIT_PASS, exitCode: 0, stderr: '', stdout: 'Total tests: 12, passed: 12, failed: 0' },
    { sha: SHA_COMMIT_FAIL, exitCode: 1, stderr: 'Error: [4014] Expr Type Mismatch', stdout: '' },
    { sha: SHA_COMMIT_FIX, exitCode: 0, stderr: '', stdout: 'Total tests: 12, passed: 12, failed: 0' },
  ];
  for (const sample of samples) {
    const res = envManifest.offlineReproduce({
      rawManifestBytes: manifest.bytes,
      expectedManifestId: manifest.manifestId,
      expectedCheckoutSha: sample.sha,
      actualCheckoutSha: sample.sha,
      targetOs: 'linux',
      targetArch: 'x86_64',
      destDir: path.join(root, 'replay-' + sample.sha.slice(0, 6)),
      stores: { immutableReleaseDir: immutableDir },
      command: ['moon', 'test'],
      runner: () => ({
        exitCode: sample.exitCode,
        stdout: sample.stdout,
        stderr: sample.stderr,
      }),
    });
    assert.equal(res.ok, true);
    assert.equal(res.checkoutSha, sample.sha);
    assert.equal(res.exitCode, sample.exitCode);
    assert.equal(res.diagnosticOnly, true);
    assert.equal(res.grantsMergeEligibility, false);
    if (sample.exitCode !== 0) {
      assert.match(res.firstDiagnostic, /Expr Type Mismatch/);
    }
  }

  // Summary formatter includes release, manifest SHA-256, and platform
  const summary = envManifest.formatRunSummary(manifest.bytes);
  assert.match(summary, /0\.1\.20261231\+stable/);
  assert.match(summary, new RegExp(manifest.manifestId));
  assert.match(summary, /linux\/x86_64/);
});
