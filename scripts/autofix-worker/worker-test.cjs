'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { mkdtempSync, rmSync } = require('node:fs');
const { tmpdir } = require('node:os');
const { join } = require('node:path');
const {
  classifyFailureForAutofix,
  buildSandboxEnv,
  ControlledAutofixWorker,
} = require('./worker.cjs');

const SHA_A = 'a'.repeat(40);
const SHA_B = 'b'.repeat(40);
const SHA_C = 'c'.repeat(40);
const SHA_D = 'd'.repeat(40);
const SHA_E = 'e'.repeat(40);

const COMPILER_ANNOTATIONS = [
  {
    file: 'src/math.mbt',
    start_line: 12,
    end_line: 12,
    level: 'error',
    title: 'Error [4014]',
    message: 'Expr Type Mismatch: has type Int, wanted Int64',
  },
];

test('mechanical allowlist accepts compiler/format/mbti/single-file test failures and rejects high-risk, timeout, and acceptance reports', () => {
  assert.equal(
    classifyFailureForAutofix({ annotations: COMPILER_ANNOTATIONS }).eligible,
    true,
  );
  assert.equal(
    classifyFailureForAutofix({
      annotations: [
        { file: 'src/pkg.generated.mbti', level: 'error', title: 'mbti drift', message: 'moon info mismatch' },
      ],
    }).eligible,
    true,
  );
  assert.equal(
    classifyFailureForAutofix({
      annotations: [
        { file: 'src/math_wbtest.mbt', level: 'error', title: 'test failed', message: 'FAILED: 1 != 2' },
      ],
    }).eligible,
    true,
  );
  // Reject high-risk DB/workflow/security paths
  assert.equal(
    classifyFailureForAutofix({
      annotations: [
        { file: 'db/postgres/migrate-94-to-95.sql', level: 'error', title: 'Error [4014]', message: 'syntax' },
      ],
    }).eligible,
    false,
  );
  assert.equal(
    classifyFailureForAutofix({
      annotations: [
        { file: 'moonhub_server/identity/oauth.mbt', level: 'error', title: 'Error [4014]', message: 'type mismatch' },
      ],
    }).eligible,
    false,
  );
  // Reject timeout / infrastructure failures
  assert.equal(
    classifyFailureForAutofix({
      annotations: COMPILER_ANNOTATIONS,
      jobConclusion: 'timed_out',
    }).eligible,
    false,
  );
  // Reject RFC 0004 acceptance reports
  assert.equal(
    classifyFailureForAutofix({
      annotations: COMPILER_ANNOTATIONS,
      sourceKind: 'acceptance_report',
    }).eligible,
    false,
  );
});

test('sandbox env strips all secrets and disables cloud metadata (IMDS)', () => {
  const env = buildSandboxEnv({
    PATH: '/usr/bin',
    HOME: '/home/sandbox',
    GITHUB_TOKEN: 'ghs_secret',
    MOONHUB_TOKEN: 'mh_secret',
    AWS_SECRET_ACCESS_KEY: 'aws_secret',
    DEPLOY_KEY: 'private_key',
  });
  assert.equal(env.PATH, '/usr/bin');
  assert.equal(env.AWS_EC2_METADATA_DISABLED, 'true');
  assert.equal(env.GITHUB_TOKEN, undefined);
  assert.equal(env.MOONHUB_TOKEN, undefined);
  assert.equal(env.AWS_SECRET_ACCESS_KEY, undefined);
  assert.equal(env.DEPLOY_KEY, undefined);
});

test('RFC 0001 budget regression: Human A -> Bot B -> Bot C exhausts K=2 across duplicates, reruns, and worker restarts; Human D gets fresh budget and stale bot patch is discarded', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'moonhub-autofix-'));
  const statePath = join(dir, 'state.json');
  try {
    let headSha = SHA_A;
    let pushCount = 0;
    let summaryCount = 0;
    const pushedCommits = [SHA_B, SHA_C, SHA_E];

    const makeWorker = (customGenerate) =>
      new ControlledAutofixWorker({
        statePath,
        maxAttempts: 2,
        attemptTimeoutMs: 500,
        parentEnv: { PATH: '/usr/bin', GITHUB_TOKEN: 'must-not-leak' },
        generatePatch:
          customGenerate ||
          (async ({ sandboxEnv }) => {
            assert.equal(sandboxEnv.GITHUB_TOKEN, undefined);
            assert.equal(sandboxEnv.AWS_EC2_METADATA_DISABLED, 'true');
            return { diff: '--- a/src/math.mbt\n+++ b/src/math.mbt\n' };
          }),
        readCurrentHeadSha: async () => headSha,
        pushPatchWithCas: async ({ expectedHeadSha }) => {
          if (expectedHeadSha !== headSha) return { pushed: false };
          const nextSha = pushedCommits[pushCount++];
          headSha = nextSha;
          return { pushed: true, newHeadSha: nextSha };
        },
        postHandoffSummary: async () => {
          summaryCount += 1;
        },
      });

    const worker1 = makeWorker();

    // 1. Concurrent duplicate deliveries for Human A -> only ONE attempt runs and pushes Bot B.
    const [r1a, r1b] = await Promise.all([
      worker1.handleFailureEvent({
        repositoryId: 42,
        mrNumber: 7,
        runId: 101,
        attemptId: 1,
        jobId: 10,
        sourceSha: SHA_A,
        failureFingerprint: 'err-4014',
        annotations: COMPILER_ANNOTATIONS,
      }),
      worker1.handleFailureEvent({
        repositoryId: 42,
        mrNumber: 7,
        runId: 101,
        attemptId: 1,
        jobId: 10,
        sourceSha: SHA_A,
        failureFingerprint: 'err-4014',
        annotations: COMPILER_ANNOTATIONS,
      }),
    ]);
    assert.deepEqual([r1a.action, r1b.action].sort(), ['deduplicated', 'pushed_fix']);
    assert.equal(headSha, SHA_B);

    // 2. Restart worker (reload persistent state from disk). Bot B fails -> 2nd attempt pushes Bot C.
    const worker2 = makeWorker();
    const r2 = await worker2.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 102,
      attemptId: 2,
      jobId: 11,
      sourceSha: SHA_B,
      failureFingerprint: 'err-4014-2',
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(r2.action, 'pushed_fix');
    assert.equal(r2.botCommitSha, SHA_C);
    assert.equal(r2.rootHumanSha, SHA_A);
    assert.equal(r2.attemptNumber, 2);

    // 3. Bot C fails + rerun + duplicate delivery -> budget exhausted, exactly 1 summary posted!
    const r3 = await worker2.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 103,
      attemptId: 3,
      jobId: 12,
      sourceSha: SHA_C,
      failureFingerprint: 'err-4014-3',
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(r3.action, 'budget_exhausted');
    assert.equal(r3.postedSummary, true);

    const r3Rerun = await worker2.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 104,
      attemptId: 4,
      jobId: 13,
      sourceSha: SHA_C,
      failureFingerprint: 'err-4014-rerun',
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(r3Rerun.action, 'budget_exhausted');
    assert.equal(r3Rerun.postedSummary, false);
    assert.equal(summaryCount, 1);
    assert.equal(pushCount, 2);

    // 4. Human D pushes concurrently while bot is generating a patch -> stale patch discarded!
    const worker3 = makeWorker(async () => {
      // Simulate human pushing D while sandbox runs on D's predecessor (or another SHA).
      headSha = SHA_D;
      return { diff: 'stale patch' };
    });
    // Start a fresh SHA (or unknown commit provenance rejected first).
    const unknown = await worker3.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 105,
      attemptId: 5,
      jobId: 14,
      sourceSha: 'f'.repeat(40),
      provenanceKnown: false,
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(unknown.action, 'handoff_human');

    headSha = '9'.repeat(40);
    const stale = await worker3.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 106,
      attemptId: 6,
      jobId: 15,
      sourceSha: '9'.repeat(40),
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(stale.action, 'discarded_stale_head');
    assert.equal(headSha, SHA_D); // Human D was NOT overwritten!

    // 5. Human D gets its own independent fresh K=2 budget!
    const worker4 = makeWorker();
    const rD = await worker4.handleFailureEvent({
      repositoryId: 42,
      mrNumber: 7,
      runId: 107,
      attemptId: 7,
      jobId: 16,
      sourceSha: SHA_D,
      failureFingerprint: 'err-d',
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(rD.action, 'pushed_fix');
    assert.equal(rD.rootHumanSha, SHA_D);
    assert.equal(rD.attemptNumber, 1);
    assert.equal(rD.botCommitSha, SHA_E);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('sandbox timeout consumes pre-reserved budget slot without refund', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'moonhub-autofix-timeout-'));
  const statePath = join(dir, 'state.json');
  try {
    const worker = new ControlledAutofixWorker({
      statePath,
      maxAttempts: 1,
      attemptTimeoutMs: 30,
      generatePatch: () => new Promise(() => {}), // hangs past timeout
      readCurrentHeadSha: async () => SHA_A,
      pushPatchWithCas: async () => ({ pushed: true, newHeadSha: SHA_B }),
    });
    const r1 = await worker.handleFailureEvent({
      repositoryId: 1,
      mrNumber: 1,
      runId: 1,
      attemptId: 1,
      jobId: 1,
      sourceSha: SHA_A,
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(r1.action, 'attempt_failed');
    assert.match(r1.reason, /timeout/);

    // Second event on same SHA sees budget already exhausted (slot was NOT refunded).
    const r2 = await worker.handleFailureEvent({
      repositoryId: 1,
      mrNumber: 1,
      runId: 2,
      attemptId: 2,
      jobId: 2,
      sourceSha: SHA_A,
      annotations: COMPILER_ANNOTATIONS,
    });
    assert.equal(r2.action, 'budget_exhausted');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
