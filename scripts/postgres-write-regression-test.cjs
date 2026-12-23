// SQL microbenchmarks. Run against a disposable cluster with the pre-upgrade
// Git revision as argv[2]. Each version uses an isolated schema and a warm pool.
const { execFileSync } = require('node:child_process');
const { readFileSync } = require('node:fs');
const { performance } = require('node:perf_hooks');
const { Pool } = require('../deploy/node_modules/pg');
const { createTestDatabase } = require('./fixtures/postgres.cjs');
const { openPostgres } = require('../deploy/postgres-client.cjs');
const assert = require('node:assert/strict');

const seed = `
INSERT INTO "user"(name_key,display_name,password_hash) VALUES ('alice','Alice','fixture');
INSERT INTO team(name_key,display_name,kind) VALUES ('alice','Alice','personal');
INSERT INTO repository(team_id,name) SELECT 1,'demo'||i FROM generate_series(1,64)i;
INSERT INTO pipeline_provider(name,token_hash) SELECT 'provider'||i,'token'||i FROM generate_series(1,64)i;
INSERT INTO pipeline_run(repository_id,number,requested_by_user_id,workflow_path,workflow_name,source_branch,
  commit_sha,source_ref,definition_version,workflow_source,definition_json)
SELECT i,1,1,'build','build','main',repeat('a',40),'refs/bench/'||i,10,'','{}' FROM generate_series(1,64)i;
INSERT INTO pipeline_job(run_id,job_key,ordinal,status) SELECT i,'base',0,'running' FROM generate_series(1,64)i;
INSERT INTO pipeline_job_attempt(job_id,number,status,provider_id,lease_until_ms)
SELECT i,1,'running',i,1 FROM generate_series(1,64)i;
INSERT INTO pipeline_artifact(repository_id,run_id,attempt_id,name,storage_key,state,created_ms,expires_ms)
SELECT i,i,i,'upload','blob'||i,'pending',0,9999999999999 FROM generate_series(1,64)i;
INSERT INTO repository_webhook(repository_id,creator_id,url,secret,events) VALUES(1,1,'https://example.org','fixture','[]');`;

async function fixture(version) {
  const config = JSON.parse(readFileSync(createTestDatabase()));
  const pool = new Pool({ ...config, max: 16, options: '-c search_path=' + config.schema,
    ssl: config.tls === false ? false : { rejectUnauthorized: true, ca: config.root_certificate && readFileSync(config.root_certificate) } });
  try {
    for (const file of ['schema.sql', 'time.sql', 'objects.sql']) {
      const path = 'db/postgres/' + file;
      const sql = version === 83 ? execFileSync('git', ['show', process.argv[2] + ':' + path], { encoding: 'utf8' }) : readFileSync(path, 'utf8');
      assert.equal(sql.includes('CREATE TABLE issue_counter'), file === 'schema.sql' && version === 84);
      await pool.query(sql);
    }
    await pool.query(seed);
    await Promise.all(Array.from({length: 16}, () => pool.query('SELECT 1')));
    return pool;
  } catch (error) {
    await pool.end();
    throw error;
  }
}

// Use a dedicated benchmark database without unrelated traffic. The observer
// runs in the same database, so exclude its two queries from statement totals.
async function callsInDatabase(observer) {
  const result = await observer.query(`SELECT coalesce(sum(calls),0) AS calls
    FROM public.pg_stat_statements WHERE dbid=(SELECT oid FROM pg_database WHERE datname=current_database())
    AND query NOT LIKE '%pg_stat_statements%' AND query NOT LIKE '%pg_stat_activity%'`);
  return Number(result.rows[0].calls);
}

async function measure(observer,pool, version, workload, clients) {
  const current = version === 84;
  const count = 128;
  const samples = [];
  let calls = 0, waiting = 0, held = 0, transactions = 0, checkout = 0;
  let timeouts = 0, deadlocks = 0;
  if (workload === 'webhook') {
    await pool.query(`WITH events AS (
      INSERT INTO webhook_event(repository_id,event_key,kind,payload)
      SELECT 1,'event-'||gen_random_uuid(),'ping','{}' FROM generate_series(1,${count}) RETURNING id)
      INSERT INTO webhook_delivery(webhook_id,event_id) SELECT 1,id FROM events`);
  }
  const beforeCalls = await callsInDatabase(observer);
  let polls = 0, waiters = 0, advisory = 0, done = false;
  const sampler = (async () => {
    while (!done) {
      const {rows} = await observer.query(`SELECT wait_event FROM pg_stat_activity
        WHERE datname=current_database() AND wait_event_type='Lock'`);
      polls++;
      waiters += rows.length;
      advisory += rows.filter(row => row.wait_event === 'advisory').length;
      await new Promise(resolve => setTimeout(resolve, 10));
    }
  })();
  const start = performance.now();
  let seconds;
  try {
    await Promise.all(Array.from({length: clients}, async (_, index) => {
      for (let i = index; i < count; i += clients) {
        const repo = workload === 'same' || workload === 'mixed' ? 1 : index + 1;
        const begin = performance.now();
        const client = await pool.connect();
        const acquired = performance.now();
        checkout += acquired - begin;
        const query = async (sql, values) => {
          calls++;
          return (await client.query(sql, values)).rows[0];
        };
        let locked;
        async function lock(sql, values) {
          const before = performance.now();
          const result = await query(sql, values);
          const after = performance.now();
          waiting += after - before;
          locked ??= after;
          return result;
        }
        try {
          await query('BEGIN ISOLATION LEVEL READ COMMITTED');
          if (current) await query("SET LOCAL lock_timeout='5s'");
          else await lock('SELECT pg_advisory_xact_lock(6430126808)');
          if (workload === 'mixed' && i % 8 === 0) {
            if (current) await lock("SELECT pg_advisory_xact_lock(hashtextextended(current_schema()||':schedule:1',0))");
            await query(`INSERT INTO pipeline_job(run_id,job_key,ordinal,status)
              SELECT 1,'matrix-'||gen_random_uuid(),$1::integer+n,'waiting' FROM generate_series(1,128)n`, [clients*100000+i*128]);
          } else if (workload === 'claim') {
            if (current) await lock('SELECT id FROM pipeline_provider WHERE id=$1 FOR UPDATE', [repo]);
            const job = await query("INSERT INTO pipeline_job(run_id,job_key,ordinal,status) VALUES($1,gen_random_uuid()::text,$2,'queued') RETURNING id", [repo,10000000+clients*1000+i]);
            if (current) await query('SELECT id FROM pipeline_run WHERE id=$1 FOR UPDATE', [repo]);
            await query("UPDATE pipeline_job SET status='leased' WHERE id=$1 AND status='queued'", [job.id]);
            const {n} = await query(current ?
              'INSERT INTO job_attempt_counter VALUES($1,1) ON CONFLICT(scope_id) DO UPDATE SET last_number=job_attempt_counter.last_number+1 RETURNING last_number AS n' :
              'SELECT coalesce(max(number),0)+1 AS n FROM pipeline_job_attempt WHERE job_id=$1', [job.id]);
            await query("INSERT INTO pipeline_job_attempt(job_id,number,status,provider_id) VALUES($1,$2,'leased',$3)", [job.id,n,repo]);
          } else if (workload === 'heartbeat') {
            if (current) await lock('SELECT id FROM pipeline_job_attempt WHERE id=$1 FOR UPDATE', [repo]);
            await query("UPDATE pipeline_job_attempt SET lease_until_ms=lease_until_ms+1 WHERE id=$1 AND status='running'", [repo]);
          } else if (workload === 'webhook') {
            const {id} = await (current ? lock : query)("SELECT id FROM webhook_delivery WHERE status='pending' ORDER BY next_attempt_at,id LIMIT 1" + (current ? ' FOR UPDATE SKIP LOCKED' : ''));
            await query("UPDATE webhook_delivery SET status='sending',attempts=1,lease=gen_random_uuid()::text WHERE id=$1", [id]);
            await query('INSERT INTO webhook_attempt(delivery_id,attempt) VALUES($1,1)', [id]);
          } else if (workload === 'block') {
            if (current) await lock("SELECT pg_advisory_xact_lock(hashtextextended(current_schema()||':quota:'||$1::text,0))", [repo]);
            await query('SELECT sum(size) FROM pipeline_artifact_block WHERE artifact_id=$1', [repo]);
            await query("INSERT INTO pipeline_artifact_block VALUES($1,gen_random_uuid()::text,'file',4096,'digest')", [repo]);
          } else {
            const {n} = await (current ? lock : query)(current ?
              'INSERT INTO issue_counter VALUES($1,1) ON CONFLICT(scope_id) DO UPDATE SET last_number=issue_counter.last_number+1 RETURNING last_number AS n' :
              'SELECT coalesce(max(number),0)+1 AS n FROM issue WHERE repository_id=$1', [repo]);
            await query("INSERT INTO issue(repository_id,number,author_id,title) VALUES($1,$2,1,'Issue')", [repo,n]);
          }
          await query('COMMIT');
        } catch (error) {
          await query('ROLLBACK');
          if (error.code === '55P03') timeouts++;
          else if (error.code === '40P01') deadlocks++;
          else throw error;
        } finally {
          const end = performance.now();
          if (locked) held += end - locked;
          transactions += end - acquired;
          samples.push(end - begin);
          client.release();
        }
      }
    }));
  } finally {
    seconds = (performance.now() - start) / 1000;
    done = true;
    await sampler;
  }
  const databaseCalls = await callsInDatabase(observer) - beforeCalls;
  samples.sort((a,b) => a-b);
  const percentile = p => samples[Math.ceil(count*p)-1].toFixed(3);
  console.log([version,workload,clients,Math.round((count-timeouts-deadlocks)/seconds),
    percentile(.5),percentile(.95),percentile(.99),...[checkout,waiting,held,transactions].map(n => (n/count).toFixed(3)),
    calls,timeouts,deadlocks,0,databaseCalls,polls,waiters,advisory].join(','));
}

async function main() {
  assert.match(process.argv[2] || '', /^[0-9a-f]{40}$/);
  const observer = await openPostgres(process.env.MOONHUB_TEST_POSTGRES_CONFIG);
  const pools = new Map();
  try {
    for (const version of [83,84]) pools.set(version,await fixture(version));
    console.log('schema,workload,clients,tps,p50_ms,p95_ms,p99_ms,pool_ms,lock_statement_ms,hold_ms,tx_ms,calls,timeouts,deadlocks,retries,db_calls,polls,waiter_samples,advisory_samples');
    for (const workload of ['same','cross','mixed','claim','heartbeat','webhook','block']) {
      for (const clients of [1,2,4,8,16,32,64]) {
        for (const [version,pool] of pools) await measure(observer,pool,version,workload,clients);
      }
    }
  } finally {
    await observer.end();
    for (const pool of pools.values()) await pool.end();
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
