'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { classifyChanges } = require('./progressive-ci-classify.cjs');

const BASE = 'a'.repeat(40);
const HEAD = 'b'.repeat(40);

test('RFC 0001 gate regression: docs-only PR classifies as L1_DOCS_ONLY with explicit skip reason', () => {
  const res = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: ['docs/progressive-ci.md', 'README.md'],
  });
  assert.equal(res.tier, 'L1_DOCS_ONLY');
  assert.equal(res.docsSkipped, true);
  assert.match(res.reason, /docs allowlist/);
});

test('RFC 0001 gate regression: ordinary code PR classifies as L1_AFFECTED with deduplicated packages', () => {
  const res = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: ['src/parser/expr.mbt', 'src/parser/expr_test.mbt', 'lib/util/str.mbt'],
  });
  assert.equal(res.tier, 'L1_AFFECTED');
  assert.equal(res.docsSkipped, false);
  assert.deepEqual(res.affectedPackages, ['lib/util', 'src/parser']);
});

test('RFC 0001 gate regression: high-risk path forces L2_FULL on PR', () => {
  const res = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: ['docs/api.md', 'db/postgres/migrate-94-to-95.sql'],
  });
  assert.equal(res.tier, 'L2_FULL');
  assert.deepEqual(res.highRiskFiles, ['db/postgres/migrate-94-to-95.sql']);
});

test('RFC 0001 gate regression: missing diff, unclassified path, or invalid rules fail closed to L2_FULL', () => {
  const missingDiff = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: null,
    diffError: 'git diff exited 128',
  });
  assert.equal(missingDiff.tier, 'L2_FULL');
  assert.match(missingDiff.reason, /failing closed/);

  const unclassified = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: ['unknown-top-level/config.toml'],
  });
  assert.equal(unclassified.tier, 'L2_FULL');
  assert.deepEqual(unclassified.unclassifiedFiles, ['unknown-top-level/config.toml']);

  const badRules = classifyChanges({
    eventName: 'pull_request',
    baseSha: BASE,
    headSha: HEAD,
    files: ['README.md'],
    rules: { version: 99 },
  });
  assert.equal(badRules.tier, 'L2_FULL');
  assert.match(badRules.reason, /rule validation failed/);
});

test('RFC 0001 gate regression: merge_group candidate always runs L2_FULL', () => {
  const res = classifyChanges({
    eventName: 'merge_group',
    baseSha: BASE,
    headSha: HEAD,
    files: ['README.md'],
  });
  assert.equal(res.tier, 'L2_FULL');
  assert.equal(res.baseSha, BASE);
  assert.equal(res.headSha, HEAD);
});
