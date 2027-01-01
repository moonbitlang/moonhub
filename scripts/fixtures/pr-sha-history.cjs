// Run against disposable schema 88 databases. Exercise the shipping statements
// and assert scan bounds and results independently of machine speed.
'use strict';
const { execFileSync } = require('node:child_process');
const assert = require('node:assert/strict');
const path = require('node:path');
const { createTestDatabase, PostgresFixture } = require('./postgres.cjs');
const { storeSql, listQuery } = require('./pr-sha-benchmark.cjs');

const root = path.resolve(__dirname, '../..');
const before = process.env.MOONHUB_INTERMEDIATE_ROOT;
const server = '_build/native/debug/build/hackwaly/moonhub_server/moonhub_server.exe';
const sha = 'a'.repeat(40), base = 'b'.repeat(40), missing = 'f'.repeat(40);

function run(tree) {
  const fixed = tree === root;
  const config = createTestDatabase();
  execFileSync(path.join(tree, server), ['migrate','--db',config], { cwd: tree });
  const db = new PostgresFixture(config);
  const sql = (name, file) => storeSql(tree, 'fn ' + name + '(', file);
  const report = { label: fixed ? 'after' : 'intermediate' };
  function measure(query, args, relation) {
    const result = db.query('EXPLAIN (ANALYZE, TIMING OFF, BUFFERS, WAL, FORMAT JSON) ' + query, args).rows[0]['QUERY PLAN'][0];
    let visits = 0;
    const indexes = new Set();
    function count(node) {
      if (node['Relation Name'] === relation) {
        visits += node['Actual Loops'] * (node['Actual Rows'] + (node['Rows Removed by Filter'] || 0));
      }
      if (node['Index Name']) indexes.add(node['Index Name']);
      for (const child of node.Plans || []) count(child);
    }
    count(result.Plan);
    return { ms: result['Execution Time'], rows: result.Plan['Actual Rows'], visits,
      wal: result.Plan['WAL Bytes'], indexes: [...indexes] };
  }
  function samples(name, query, args, table, expected, bound) {
    const results = Array.from({ length: 6 }, () => measure(query, args, table)).slice(1);
    for (const r of results) {
      assert.equal(r.rows, expected, name);
      if (fixed) assert.ok(r.visits <= bound, name + ' visited ' + r.visits);
    }
    report[name] = { ...results[0], ms: results.map(r => r.ms) };
  }
  try {
    db.query(`
      INSERT INTO "user"(name_key,display_name,password_hash,is_site_admin)
        VALUES ('admin','Admin','fixture',true),('member','Member','fixture',false);
      INSERT INTO organization(name_key,display_name) VALUES('team','Team');
      INSERT INTO namespace(name_key,kind,organization_id) VALUES('team','organization',1);
      INSERT INTO repository(namespace_id,name) SELECT 1,'r'||n FROM generate_series(1,8) n;
      INSERT INTO merge_request(repository_id,number,author_id,title,source_branch,target_branch,
                                head_sha,target_sha,merge_base_sha,range_activity_id)
        SELECT r.id,n,1,'test','topic-'||n,'master',repeat('a',40),repeat('b',40),repeat('b',40),1
        FROM repository r CROSS JOIN generate_series(1,500) n ORDER BY r.id,n;`);
    // Exercise the benchmark's list bindings and nested SQL before loading long histories.
    const list = listQuery(tree, 1);
    const page = db.query(list.sql, list.params).rows;
    assert.deepEqual(page.map(row => Number(row.number)), Array.from({ length: 51 }, (_, i) => 500 - i));
    const meta = db.query(sql('merge_meta'), [1, page.map(row => row.id)]).rows;
    assert.equal(meta.length, page.length);
    assert.ok(meta.every(row => row.updated_at && Number(row.approvals) === 0));
    for (let batch = 0; batch < 8; batch++) db.query(`
      INSERT INTO merge_review(merge_request_id,user_id,commit_sha,merge_base_sha,target_branch,decision)
        SELECT m.id,1,m.head_sha,m.merge_base_sha,'master','approved'
        FROM merge_request m CROSS JOIN generate_series(1,25)`);
    db.query(`
      INSERT INTO repository_ref_event(repository_id,actor_id,source_key,reference,old_sha,new_sha,state)
        SELECT 1,1,'push-'||n,CASE WHEN n<=60 THEN 'refs/heads/old' ELSE 'refs/heads/busy' END,
          repeat('b',40),repeat(CASE WHEN n%2=0 THEN 'a' ELSE 'b' END,40),'processed'
        FROM generate_series(1,200000) n;
      UPDATE merge_request SET status='closed' WHERE id=13;
      DO $$ BEGIN
        FOR i IN 1..50 LOOP
          UPDATE merge_request SET check_generation=i WHERE id=13;
          INSERT INTO merge_check(merge_request_id,generation,workflow_path,state)
            SELECT 13,i,'workflow-'||n,'completed' FROM generate_series(1,20) n;
        END LOOP;
      END $$;
      INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,
        source_branch,commit_sha,source_ref,definition_version,workflow_source,definition_json)
        VALUES(1,1,1,'workflow','Test','topic-14',repeat('a',40),'refs/runs/1',10,'build','{}');
      INSERT INTO merge_check(merge_request_id,generation,workflow_path,state,head_run_id,active)
        SELECT 14,1,'linked-'||n,'queued',1,false FROM generate_series(1,500) n;
      INSERT INTO merge_activity(merge_request_id,actor_id,kind,version,head_sha,target_sha,merge_base_sha,target_branch)
        SELECT m.id,1,'updated',n,repeat('a',40),repeat('b',40),repeat('b',40),'master'
        FROM merge_request m CROSS JOIN generate_series(1,30) n WHERE m.repository_id=1;
      ANALYZE merge_review; ANALYZE merge_request; ANALYZE merge_activity; ANALYZE merge_check;
      ANALYZE repository_ref_event; ANALYZE pipeline_run;`);
    // Include a post-load miss before VACUUM drains the GIN pending lists.
    const membership = sql('find_pull_request_commit','../repository/content.mbt');
    samples('postLoadContent',membership,[1,missing],'merge_review',0,0);
    for (const table of ['merge_activity','merge_review','merge_check','repository_ref_event']) {
      db.query('VACUUM (ANALYZE) ' + table);
    }
    const push = sql('record_latest_push','../repository/comparison_refs.mbt');
    const pushArgs = (topic, key) => [1, 'topic-' + topic, key, 1, base, sha, ...(fixed ? [null] : [])];
    const ref = sql('ref_actor','merge_checks.mbt');
    const args = [1,1,fixed ? 'old' : 'refs/heads/old',sha];
    db.query('BEGIN');
    report.burst = Array.from({length:12}, (_, i) =>
      measure(push, pushArgs(i + 1, 'burst-' + i), 'merge_review'));
    assert.equal(db.query("SELECT count(*)::int AS n FROM merge_review WHERE decision='dismissed'").rows[0].n,12);
    db.query('ROLLBACK');
    if (fixed) for (const sample of report.burst) {
      assert.ok(sample.visits <= 200);
      assert.ok(sample.indexes.some(i => ['merge_review_latest', 'merge_review_range'].includes(i)), JSON.stringify(sample));
    }
    samples('ref',ref,args,'repository_ref_event',1,1);
    if (fixed) assert.ok(report.ref.indexes.includes('repository_ref_latest'));
    db.query(`INSERT INTO repository_ref_event(repository_id,actor_id,source_key,reference,old_sha,new_sha,state)
      VALUES(1,2,'ordinary','refs/heads/old',repeat('b',40),repeat('a',40),'ready')`);
    assert.equal(db.query(ref,args).rows.length,0);
    samples('obsolete',sql('obsolete_checks','../pipeline/merge_checks.mbt'),[14],'merge_check',fixed ? 0 : 500,0);
    samples('details',sql('details','merge_check_details.mbt'),[13,sha,base,'master',base,false],'merge_check',20,3000);
    samples('summary',sql('merge_checks','merge_checks.mbt'),[13,sha,'master',base],'merge_check',20,3000);
    samples('content',membership,[1,missing],'merge_review',0,0);
    if (fixed) {
      for (const sample of [report.postLoadContent,report.content]) {
        assert.ok(sample.indexes.includes('merge_review_readable'));
      }
    }
    // Exercise a full timeline including the extra pagination row. Compare
    // the batch with the single-entry resolver on the same activity IDs.
    db.query(`INSERT INTO merge_activity(merge_request_id,actor_id,kind,version,head_sha,target_sha,merge_base_sha,target_branch)
      SELECT 1,1,'updated',n,repeat('a',40),repeat('b',40),repeat('b',40),'master'
      FROM generate_series(31,51) n`);
    const ids = db.query("SELECT id FROM merge_activity WHERE merge_request_id=1 AND kind='updated' ORDER BY id").rows.map(r => r.id);
    assert.equal(ids.length,51);
    const single = sql('revision','merge_store.mbt');
    const batch = fixed && sql('activity_ranges','merge_store.mbt');
    const expected = ids.flatMap(id => db.query(single,[1,id]).rows);
    if (fixed) assert.deepEqual(db.query(batch,[1,[...ids,ids[0],-1]]).rows,expected);
    const timeline = Array.from({length:6}, () => {
      const start = performance.now();
      const result = fixed ? db.query(batch,[1,ids]).rows : ids.flatMap(id => db.query(single,[1,id]).rows);
      const ms = performance.now()-start;
      assert.deepEqual(result,expected);
      return Number(ms.toFixed(3));
    });
    report.timeline = { queries: fixed ? 1 : ids.length, ms: timeline.slice(1) };
    // Non-decisions do not hide a previous approval. A subsequent request
    // for changes or withdrawal must not expose that earlier approval.
    db.query('BEGIN');
    db.query(`INSERT INTO merge_review(merge_request_id,user_id,commit_sha,merge_base_sha,target_branch,decision,dismissal_reason)
      SELECT n,1,repeat('a',40),repeat('b',40),'master',decision,reason
      FROM (VALUES (1,'pending',NULL),(2,'commented',NULL),(3,'changes_requested',NULL),(4,'dismissed','withdrawn')) AS d(n,decision,reason)`);
    for (let i=1; i<=4; i++) db.query(push, pushArgs(i, 'again-' + i));
    const decisions = db.query(`SELECT merge_request_id,decision FROM merge_latest_decision
      WHERE merge_request_id<=4 ORDER BY merge_request_id`).rows;
    assert.deepEqual(decisions.map(r => r.decision),['dismissed','dismissed','changes_requested','dismissed']);
    db.query('ROLLBACK');
    report.eventWrite = measure(`INSERT INTO repository_ref_event(repository_id,actor_id,source_key,reference,old_sha,new_sha,state)
      SELECT 1,1,'new-'||n,'refs/heads/busy',repeat('b',40),repeat('a',40),'ready' FROM generate_series(1,1000) n`,[]);
    report.reviewWrite = measure(`INSERT INTO merge_review(merge_request_id,user_id,commit_sha,merge_base_sha,target_branch,decision)
      SELECT 1,1,repeat('a',40),repeat('b',40),'master','approved' FROM generate_series(1,1000)`,[]);
    if (fixed) {
      const indexes = db.query(`SELECT indexname,indexdef,pg_relation_size(indexname::regclass)::int AS bytes
        FROM pg_indexes WHERE schemaname=current_schema() AND
        (indexname LIKE 'merge_%_readable' OR indexname IN ('merge_request_target_sha','merge_request_merge_base_sha',
          'repository_ref_latest','merge_discussion_original','merge_discussion_display','merge_remap_due','merge_check_owned_pending'))`).rows;
      assert.equal(indexes.length,12);
      report.indexBytes = Object.fromEntries(indexes.map(i => [i.indexname,i.bytes]));
      // Isolate the extra DDL cost on the populated tables in this private schema.
      db.query('BEGIN');
      for (const i of indexes) db.query('DROP INDEX ' + i.indexname);
      const start = performance.now();
      for (const i of indexes) db.query(i.indexdef);
      report.indexBuildMs = Math.round(performance.now()-start);
      db.query('ROLLBACK');
    }
    console.log(JSON.stringify(report));
  } finally { db.close(); }
}
if (before) run(before);
run(root);
