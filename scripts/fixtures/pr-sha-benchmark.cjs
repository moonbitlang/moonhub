// Benchmark-only reads of schema 87 are confined to this fixture.
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const prefix = '/root/demo/merge-requests';

function currentSql(schema) {
  return schema === 87 ?
    `SELECT v.source_sha AS sha, v.target_sha AS target FROM merge_request m
     JOIN merge_revision v ON v.merge_request_id=m.id AND v.version=m.current_version
     WHERE m.number=1` :
    'SELECT head_sha AS sha, target_sha AS target FROM merge_request WHERE number=1';
}

function storage(schema, db, run, gitDir) {
  const rows = db(c => c.query(`SELECT
    (SELECT count(*)::int FROM merge_request) AS requests,
    (SELECT count(*)::int FROM merge_activity) AS activities,
    (SELECT count(*)::int FROM ${schema === 87 ? 'merge_revision' : 'merge_legacy_range'}) AS revisions`).rows[0]);
  const refs = run('git', ['--git-dir=' + gitDir, 'for-each-ref', '--format=%(refname)']).split('\n');
  const count = prefix => refs.filter(name => name.startsWith(prefix)).length;
  return { rows, permanent: count('refs/moonhub/mr/') + count('refs/moonhub/archive/'),
    live: count('refs/moonhub/current/') + count('refs/pull/') };
}

// Read the actual query from each checkout. Fail if its interpolation or
// filtering contract changes instead of timing a stale copy of the SQL.
function storeSql(sourceRoot, marker, file = 'merge_store.mbt') {
  const target = path.join(sourceRoot, 'moonhub_server/database/collaboration', file);
  const pkgDir = path.dirname(target);
  const primary = fs.readFileSync(target, 'utf8');
  const siblings = fs.readdirSync(pkgDir)
    .filter(name =>
      name.endsWith('.mbt')
      && !name.endsWith('_test.mbt')
      && !name.endsWith('_wbtest.mbt')
      && path.join(pkgDir, name) !== target)
    .sort()
    .map(name => fs.readFileSync(path.join(pkgDir, name), 'utf8'));
  function findDeclaration(key) {
    const primaryParts = primary.split(key);
    if (primaryParts.length > 1) {
      assert.equal(primaryParts.length, 2, file + ': expected one declaration for ' + key);
      return primaryParts[1];
    }
    const matches = siblings.flatMap(source => {
      const parts = source.split(key);
      return parts.length > 1 ? parts.slice(1) : [];
    });
    assert.equal(matches.length, 1, file + ': expected one declaration for ' + key);
    return matches[0];
  }
  // Older checkouts inline these queries. Newer ones pass a package let
  // directly to query_all and interpolate other SQL constants or helpers inside it.
  function resolve(key, parents = [], bindings = {}) {
    assert.ok(!parents.includes(key), file + ': circular SQL reference ' + key);
    const block = findDeclaration(key).split('///|')[0];
    const lines = block.split('\n').filter(s => /^ +[#$]\|/.test(s));
    const constant = name => (Object.prototype.hasOwnProperty.call(bindings, name)
      ? bindings[name]
      : resolve('let ' + name + ' :', [...parents, key]));
    const helper = (name, rawArgs) => {
      const args = [...rawArgs.matchAll(/"([^"]*)"/g)].map(m => m[1]);
      const fnKey = 'fn ' + name + '(';
      const signature = findDeclaration(fnKey).split(')')[0];
      const params = [...signature.matchAll(/(\w+)\s*:/g)].map(m => m[1]);
      assert.equal(params.length, args.length, file + ': argument count mismatch for ' + fnKey);
      return resolve(fnKey, [...parents, key], Object.fromEntries(params.map((p, i) => [p, args[i]])));
    };
    if (!lines.length) {
      const call = block.match(/\.query_all\(\s*(\w+),\s*params=/);
      assert.ok(call, file + ': missing SQL for ' + key);
      return constant(call[1]);
    }
    const sql = lines.map(s => s.replace(/^ +[#$]\|/, '')).join('\n')
      .replace(/\\\{(\w+)\(((?:\s*"[^"]*"\s*,)*\s*"[^"]*"\s*)\)\}/g, (_, name, rawArgs) => helper(name, rawArgs))
      .replace(/\\\{(\w+)\}/g, (_, name) => constant(name));
    assert.ok(sql.trim() && !sql.includes('\\{'), file + ': empty or unresolved SQL for ' + key);
    return sql;
  }
  return resolve(marker);
}

function listQuery(sourceRoot, repository) {
  const sql = storeSql(sourceRoot, 'fn list_merges(');
  if (/OFFSET \$6$/.test(sql)) {
    assert.match(sql, /^SELECT[\s\S]*m\.status = \$5\s+ORDER BY m\.number DESC\s+LIMIT 51\s+OFFSET \$6$/);
    if (/\$8\b/.test(sql)) {
      return { sql, params: [repository, '', 0, 0, 'open', 0, '', 0] };
    }
    if (/\$7\b/.test(sql)) {
      return { sql, params: [repository, '', 0, 0, 'open', 0, ''] };
    }
    return { sql, params: [repository, '', 0, 0, 'open', 0] };
  }
  assert.match(sql, /^SELECT[\s\S]*m\.status = \$2[\s\S]*LIMIT 51\s+OFFSET \$8$/);
  return { sql, params: [repository, 'open', '', 0, 0, 0, 0, 0] };
}

async function measure({ sourceRoot, schema, storage: counts, db, run, gitDir, git, checkout,
  change, request, csrf, lastReceipt, current, until, samples }) {
  counts.push(storage(schema, db, run, gitDir));
  const targetComparisonMs = [];
  git('switch', 'master');
  for (let i = 0; i < samples; i++) {
    fs.writeFileSync(path.join(checkout, 'target.txt'), String(i));
    git('add', '.');
    git('commit', '-qm', 'advance target ' + i);
    const target = git('rev-parse', 'HEAD');
    git('push', 'origin', 'master');
    await until(() => current().target === target, 'target comparison');
    targetComparisonMs.push(Number((Date.now() - lastReceipt()).toFixed(3)));
  }
  counts.push(storage(schema, db, run, gitDir));
  if (schema >= 88) assert.deepEqual(counts[2], counts[3]);

  async function post(route, fields) {
    const response = await request(route, { csrf_token: csrf, ...fields });
    assert.equal(response.status, 303, response.body.slice(-1000));
  }
  async function read(route, expected) {
    const response = await request(route);
    assert.equal(response.status, 200);
    assert.ok(response.body.includes(expected), expected);
    return response.body;
  }

  // Isolate pull_request checks from push workflows and queue work.
  git('push', 'origin', 'master:checks');
  git('switch', '-c', 'checked');
  const heads = [];
  const runs = () => db(c => c.query(`
    SELECT ${schema === 87 ? 'v.source_sha' : 'c.head_sha'} AS sha
    FROM pipeline_run p JOIN merge_check c ON c.id=p.merge_check_id
    ${schema === 87 ? 'JOIN merge_revision v ON v.merge_request_id=c.merge_request_id AND v.version=c.version' : ''}
    JOIN merge_request m ON m.id=c.merge_request_id
    WHERE m.number=2 ORDER BY p.number`).rows.map(r => r.sha));
  for (let i = 0; i < 5; i++) {
    heads.push(change('checks ' + i));
    git('push', 'origin', 'checked');
    if (!i) await post(prefix, { title: 'Checked input', source: 'checked', target: 'checks' });
    await until(() => runs().length >= heads.length, 'pull_request workflow did not run');
    await read(prefix + '/2', 'Checked input');
    await read(prefix + '/2', 'Checked input');
  }

  const settings = '/root/demo/settings/branches';
  const rules = await read(settings, 'csrf_token');
  await post(settings, {
    csrf_token: rules.match(/name="csrf_token" value="([^"]+)"/)[1],
    branch: 'master', approvals: '0', merge_queue: 'on', queue_only_passing: 'on',
  });
  const branches = Array.from({ length: 10 }, (_, i) => 'batch-' + i);
  for (const branch of branches) {
    git('switch', '-c', branch, 'master');
    fs.writeFileSync(path.join(checkout, branch), branch);
    git('add', '.');
    git('commit', '-qm', branch);
  }
  git('push', 'origin', ...branches);
  const admissions = [];
  for (const [index, branch] of branches.entries()) {
    await post(prefix, { title: 'Queue ' + branch, source: branch, target: 'master' });
    const detail = prefix + '/' + (index + 3);
    const body = await read(detail, 'Add to merge queue');
    const form = body.match(/<form [^>]*action="[^"]+\/merge"[^>]*>(.*?)<\/form>/s)[1];
    const fields = Object.fromEntries(Array.from(form.matchAll(/name="([^"]+)" value="([^"]+)"/g), m => [m[1], m[2]]));
    admissions.push(() => post(detail + '/merge', fields));
  }

  const listHttpMs = [], listSqlMs = [];
  const repository = db(c => c.query('SELECT id FROM repository').rows[0].id);
  const list = listQuery(sourceRoot, repository);
  const sql = 'EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) ' + list.sql;
  for (let i = -3; i < 50; i++) {
    const start = performance.now();
    await read(prefix, 'Fixture comparison');
    const http = performance.now() - start;
    const plan = db(c => c.query(sql, list.params).rows[0]['QUERY PLAN'][0]);
    assert.equal(plan.Plan['Actual Rows'], branches.length + 2);
    if (i >= 0) {
      listHttpMs.push(Number(http.toFixed(3)));
      listSqlMs.push(plan['Execution Time']);
    }
  }

  const detailHttpMs = [];
  for (let i = -3; i < 20; i++) {
    const start = performance.now();
    await read(prefix + '/1', 'Fixture comparison');
    if (i >= 0) detailHttpMs.push(Number((performance.now() - start).toFixed(3)));
  }
  const start = performance.now();
  await Promise.all(admissions.map(admit => admit()));
  const merged = () => db(c => c.query(`SELECT m.source_branch,g.head_sha FROM merge_request m
    JOIN merge_queue_entry e ON e.merge_request_id=m.id
    JOIN merge_queue_group g ON g.entry_id=e.id AND g.head_sha=m.merged_sha
    WHERE m.status='merged' AND g.state='merged' AND NOT e.active`).rows);
  await until(() => merged().length === branches.length, 'queue did not drain', 90000);
  const queueMs = Number((performance.now() - start).toFixed(3));
  const bare = (...args) => run('git', ['--git-dir=' + gitDir, ...args]);
  for (const { source_branch, head_sha } of merged()) {
    bare('merge-base', '--is-ancestor', head_sha, 'master');
    assert.equal(bare('show', 'master:' + source_branch), source_branch);
  }
  const checked = runs();
  assert.deepEqual(checked, heads);
  return { schema, counts, targetComparisonMs, checkInputs: heads.length, checkRuns: checked.length,
    duplicateChecks: checked.length - new Set(checked).size, listHttpMs, detailHttpMs, listSqlMs, queueMs, published: branches.length };
}

function seedReviewHistory(db, repository, history) {
  if (history === 'long') {
    db.query(`INSERT INTO repository (namespace_id, name)
      SELECT namespace_id, 'history-' || n FROM repository CROSS JOIN generate_series(1,7) n`);
  }
  if (history !== 'empty') {
    db.seedNumberedRows(() => {
      db.query(`INSERT INTO merge_request
        (repository_id, number, author_id, title, source_branch, target_branch, status,
         head_sha, target_sha, merge_base_sha, comparison_poll_after, checks_poll_after)
        SELECT r.id, n, u.id, 'Review sample ' || n, 'topic-' || n, 'master', 'closed',
               repeat('a',40), repeat('b',40), repeat('b',40), 4102444800, 4102444800
        FROM repository r CROSS JOIN "user" u CROSS JOIN generate_series(1,$1::int) n
        WHERE u.name_key='root' ON CONFLICT (repository_id, number) DO NOTHING`,
      [history === 'ordinary' ? 51 : 500]);
      // The first 51 PRs already have one decision when we extend the history.
      // Insert the newest approval last so it supersedes all blocking reviews.
      db.query(`INSERT INTO merge_review
        (merge_request_id, user_id, commit_sha, merge_base_sha, target_branch, decision)
        SELECT m.id, u.id, m.head_sha, m.merge_base_sha, m.target_branch,
               CASE WHEN n % 2 = 0 THEN 'changes_requested' ELSE 'approved' END
        FROM merge_request m CROSS JOIN "user" u
        CROSS JOIN generate_series(1, $1::int - CASE
          WHEN $1::int > 1 AND m.repository_id=$2 AND m.number <= 51 THEN 1 ELSE 0 END) n
        WHERE u.name_key='reviewer' ORDER BY n DESC`, [history === 'ordinary' ? 1 : 32, repository]);
    });
  }
  db.query('ANALYZE repository; ANALYZE "user"; ANALYZE merge_review');
  return db.query('SELECT count(*)::int AS n FROM merge_review').rows[0].n;
}

// Isolate the list and approval queries from the push fixture. Keep synthetic
// branches out of the comparison and CI queues while the Web server runs.
async function measureReviews({ sourceRoot, config, request }) {
  const { PostgresFixture } = require('./postgres.cjs');
  const meta = storeSql(sourceRoot, 'fn merge_meta(');
  const decisions = storeSql(sourceRoot, 'fn decisions(', 'merge_requests.mbt');
  const explain = 'EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) ';
  const results = [];
  const db = new PostgresFixture(config);
  try {
    const repository = db.query("SELECT id FROM repository WHERE name='demo'").rows[0].id;
    const list = listQuery(sourceRoot, repository);
    db.query(`INSERT INTO "user" (name_key, display_name, password_hash, is_site_admin)
      VALUES ('reviewer', 'Reviewer', 'fixture', true)`);
    for (const history of ['empty', 'ordinary', 'long']) {
      const reviews = seedReviewHistory(db, repository, history);
      assert.equal(reviews, { empty: 0, ordinary: 51, long: 128000 }[history]);
      for (const size of [12, 51]) {
        db.query(`UPDATE merge_request SET status=CASE WHEN number <= $2 THEN 'open' ELSE 'closed' END
          WHERE repository_id=$1`, [repository, size]);
        db.query('ANALYZE merge_request');
        const rows = db.query(list.sql, list.params).rows;
        assert.equal(rows.length, history === 'empty' ? 0 : size);
        const ids = rows.length ? rows.map(row => row.id) : Array.from({ length: size }, (_, i) => i + 1);
        const args = [repository, ids];
        const metadata = db.query(meta, args).rows;
        assert.equal(metadata.length, rows.length);
        for (const row of metadata) {
          const detail = db.query(decisions, [repository, row.id]).rows;
          assert.equal(Number(row.approvals), 1);
          assert.deepEqual(detail, [{ decision: 'approved' }]);
        }
        db.query('PREPARE metadata(bigint, bigint[]) AS ' + meta);
        const execute = `EXECUTE metadata(${Number(repository)}, ARRAY[${ids.map(Number).join(',')}]::bigint[])`;
        const measurements = { planningMs: [], executionMs: [], preparedPlanningMs: [],
          preparedExecutionMs: [], detailPlanningMs: [], detailExecutionMs: [], httpMs: [] };
        for (let i = -8; i < 50; i++) {
          const start = performance.now();
          const page = await request(prefix);
          const elapsed = performance.now() - start;
          assert.equal(page.status, 200);
          assert.equal(page.body.includes('Review sample ' + size), rows.length > 0);
          const plan = db.query(explain + meta, args).rows[0]['QUERY PLAN'][0];
          const cached = db.query(explain + execute).rows[0]['QUERY PLAN'][0];
          const detail = db.query(explain + decisions, [repository, ids[0]]).rows[0]['QUERY PLAN'][0];
          assert.equal(plan.Plan['Actual Rows'], rows.length);
          assert.equal(cached.Plan['Actual Rows'], rows.length);
          assert.equal(detail.Plan['Actual Rows'], rows.length ? 1 : 0);
          if (i >= 0) {
            measurements.planningMs.push(plan['Planning Time']);
            measurements.executionMs.push(plan['Execution Time']);
            measurements.preparedPlanningMs.push(cached['Planning Time']);
            measurements.preparedExecutionMs.push(cached['Execution Time']);
            measurements.detailPlanningMs.push(detail['Planning Time']);
            measurements.detailExecutionMs.push(detail['Execution Time']);
            measurements.httpMs.push(Number(elapsed.toFixed(3)));
          }
        }
        const plans = db.query(`SELECT generic_plans::int, custom_plans::int
          FROM pg_prepared_statements WHERE name='metadata'`).rows[0];
        db.query('DEALLOCATE metadata');
        results.push({ history, reviews, size, plans, ...measurements });
      }
    }
    return results;
  } finally {
    db.close();
  }
}

module.exports = { storeSql, listQuery, currentSql, storage, measure, measureReviews };

// Optional diagnostic for the cost of planning the second query in the
// list route. Use empty schemas so no row count differences can influence it.
if (require.main === module) {
  const { execFileSync } = require('node:child_process');
  const { createTestDatabase, PostgresFixture } = require('./postgres.cjs');
  for (const before of [true, false]) {
    const root = before ? process.env.MOONHUB_BASELINE_ROOT : path.resolve(__dirname, '../..');
    const binary = before ? process.env.MOONHUB_BASELINE_BINARY : process.env.MOONHUB_BINARY;
    const config = createTestDatabase();
    execFileSync(binary, ['migrate', '--db', config], { cwd: root });
    const db = new PostgresFixture(config);
    try {
      const schema = Number(db.query('SELECT version FROM moonhub_schema').rows[0].version);
      assert.ok(schema >= 88 || (before && schema === 87), 'unexpected schema ' + schema);
      const sql = 'EXPLAIN (ANALYZE, TIMING OFF, FORMAT JSON) ' + storeSql(root, 'fn merge_meta(');
      const ids = Array.from({ length: 12 }, (_, i) => i + 1);
      const planningMs = [];
      for (let i = -3; i < 50; i++) {
        const plan = db.query(sql, [1, ids]).rows[0]['QUERY PLAN'][0];
        assert.equal(plan.Plan['Actual Rows'], 0);
        if (i >= 0) planningMs.push(plan['Planning Time']);
      }
      console.log(JSON.stringify({ label: before ? 'before' : 'after', schema, planningMs }));
    } finally {
      db.close();
    }
  }
}
