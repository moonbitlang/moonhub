const assert = require('node:assert/strict');
const { test } = require('node:test');
const { resolveReleaseCandidate } = require('./production-release-candidate.cjs');

const productionTree = 'tree-production';
const latestCandidate = 'a'.repeat(40);
const earlierCandidate = 'b'.repeat(40);
const unrelatedCandidate = 'c'.repeat(40);
const runs = [
  { head_sha: unrelatedCandidate, head_branch: 'codex/release/unrelated' },
  { head_sha: latestCandidate, head_branch: 'codex/release/current' },
  { head_sha: earlierCandidate, head_branch: 'codex/release/old' },
  { head_sha: 'd'.repeat(40), head_branch: 'feature/not-a-release' },
];

test('a production merge SHA resolves to the tested release commit with the same source tree', () => {
  const candidate = resolveReleaseCandidate(productionTree, runs, {
    getTree: sha => sha === unrelatedCandidate ? 'tree-unrelated' : productionTree,
    isOnDevelopment: sha => sha === latestCandidate || sha === earlierCandidate,
    hasSuccessfulGate: () => true,
  });
  assert.equal(candidate, latestCandidate);
});

test('release candidates need matching production contents, development ancestry and the required gate', () => {
  assert.throws(() => resolveReleaseCandidate(productionTree, runs, {
    getTree: () => 'different-tree',
    isOnDevelopment: () => true,
    hasSuccessfulGate: () => true,
  }), /No successful release CI candidate/);
  assert.throws(() => resolveReleaseCandidate(productionTree, runs, {
    getTree: () => productionTree,
    isOnDevelopment: sha => sha !== latestCandidate && sha !== earlierCandidate && sha !== unrelatedCandidate,
    hasSuccessfulGate: () => true,
  }), /No successful release CI candidate/);
  assert.throws(() => resolveReleaseCandidate(productionTree, runs, {
    getTree: () => productionTree,
    isOnDevelopment: () => true,
    hasSuccessfulGate: () => false,
  }), /No successful release CI candidate/);
});

test('only codex release branches qualify as source CI candidates', () => {
  assert.throws(() => resolveReleaseCandidate(productionTree, [{
    head_sha: unrelatedCandidate, head_branch: 'feature/release',
  }], {
    getTree: () => productionTree,
    isOnDevelopment: () => true,
    hasSuccessfulGate: () => true,
  }), /No successful release CI candidate/);
});
