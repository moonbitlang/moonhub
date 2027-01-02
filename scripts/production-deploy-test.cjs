const assert = require('node:assert/strict');
const { commandIndex } = require('./fixtures/command-index.cjs');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawnSync} = require('node:child_process');
const {
  BOOTSTRAP_SCHEMA_FILES,
  SHA_SCHEMA_FILES,
  bootstrapCurrentSchema,
  createTestDatabase,
  PostgresFixture,
} = require('./fixtures/postgres.cjs');
const postgresFixture = JSON.stringify(require.resolve('./fixtures/postgres.cjs'));
const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-production-test-'));
try {
  const config = createTestDatabase();
  const db = new PostgresFixture(config);
  const probe = file => spawnSync(process.execPath, ['--no-warnings', '-'], {
    env: { ...process.env, MOONHUB_POSTGRES_CONFIG: file }, encoding: 'utf8',
    input: fs.readFileSync('deploy/upgrade-identity.cjs'),
  });
  const otherConfig = createTestDatabase();
  const other = new PostgresFixture(otherConfig);
  const site = `CREATE TABLE moonhub_schema(version bigint PRIMARY KEY);
    CREATE TABLE "user"(id bigint);
    CREATE TABLE repository(id bigint);
    INSERT INTO "user" VALUES(10);
    INSERT INTO repository VALUES(20);`;
  assert.notEqual(probe(config).status, 0, 'empty schema passed upgrade preflight');
  assert.equal(db.query("SELECT to_regclass('moonhub_schema') AS table_name").rows[0].table_name, null);
  db.query(site);
  assert.notEqual(probe(config).status, 0, 'missing version passed upgrade preflight');
  db.query('INSERT INTO moonhub_schema VALUES (80)');
  assert.notEqual(probe(config).status, 0, 'previous schema passed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=85');
  const baseline = probe(config);
  assert.equal(baseline.status, 0, baseline.stderr);
  assert.match(baseline.stdout, /^[a-f0-9]{64}\n$/);
  assert.equal(probe(config).stdout, baseline.stdout);
  other.query(site + 'INSERT INTO moonhub_schema VALUES (85)');
  const different = probe(otherConfig);
  assert.equal(different.status, 0, different.stderr);
  assert.notEqual(different.stdout, baseline.stdout, 'different schema matched');
  other.close();
  for (const sql of ['UPDATE "user" SET id=11', 'UPDATE repository SET id=21']) {
    db.query(sql);
    const changed = probe(config);
    assert.equal(changed.status, 0, changed.stderr);
    assert.notEqual(changed.stdout, baseline.stdout, sql);
    db.query('UPDATE "user" SET id=10; UPDATE repository SET id=20');
  }
  db.query('INSERT INTO moonhub_schema VALUES (77)');
  assert.notEqual(probe(config).status, 0, 'ambiguous version passed upgrade preflight');
  db.query('DELETE FROM moonhub_schema WHERE version=77; UPDATE moonhub_schema SET version=84');
  assert.equal(probe(config).status, 0, 'schema 84 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=86');
  assert.equal(probe(config).status, 0, 'schema 86 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=87');
  assert.equal(probe(config).status, 0, 'schema 87 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=88');
  assert.equal(probe(config).status, 0, 'schema 88 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=89');
  assert.equal(probe(config).status, 0, 'schema 89 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=90');
  assert.equal(probe(config).status, 0, 'schema 90 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=91');
  assert.equal(probe(config).status, 0, 'schema 91 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=92');
  assert.equal(probe(config).status, 0, 'schema 92 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=93');
  assert.equal(probe(config).status, 0, 'schema 93 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=94');
  assert.equal(probe(config).status, 0, 'schema 94 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=95');
  assert.equal(probe(config).status, 0, 'schema 95 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=96');
  assert.equal(probe(config).status, 0, 'schema 96 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=97');
  assert.equal(probe(config).status, 0, 'schema 97 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=98');
  assert.equal(probe(config).status, 0, 'schema 98 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=99');
  assert.equal(probe(config).status, 0, 'schema 99 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=100');
  assert.equal(probe(config).status, 0, 'schema 100 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=101');
  assert.equal(probe(config).status, 0, 'schema 101 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=102');
  assert.equal(probe(config).status, 0, 'schema 102 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=103');
  assert.equal(probe(config).status, 0, 'schema 103 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=104');
  assert.equal(probe(config).status, 0, 'schema 104 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=105');
  assert.equal(probe(config).status, 0, 'schema 105 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=106');
  assert.equal(probe(config).status, 0, 'schema 106 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=107');
  assert.equal(probe(config).status, 0, 'schema 107 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=108');
  assert.equal(probe(config).status, 0, 'schema 108 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=109');
  assert.notEqual(probe(config).status, 0, 'unsupported version passed upgrade preflight');
  db.query(`UPDATE moonhub_schema SET version=84; CREATE TABLE pipeline_job_attempt(status TEXT);
    CREATE TABLE pipeline_worker(state TEXT, provider_id BIGINT, applied_revision BIGINT NOT NULL DEFAULT 1);
    CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY, name TEXT, repository_scope TEXT, revoked BOOLEAN, paused BOOLEAN, mode TEXT, config_revision BIGINT, applied_revision BIGINT);`);
  const check = (provider, idle = false) => spawnSync(process.execPath, ['--no-warnings', 'deploy/production-readiness.cjs', ...(provider ? [provider] : []), ...(idle ? ['--allow-idle-workers'] : [])], {env:{...process.env,MOONHUB_POSTGRES_CONFIG:config},encoding:'utf8'});
  const providerState = (operation, argument) => spawnSync(process.execPath, ['--no-warnings', 'deploy/production-provider-state.cjs', operation, argument], {env:{...process.env,MOONHUB_POSTGRES_CONFIG:config},encoding:'utf8'});
  const initial = check();
  assert.equal(initial.status,0,initial.stderr);
  db.query("INSERT INTO pipeline_job_attempt VALUES('running')");
  assert.notEqual(check().status,0,'upgrade allowed an active task');
  db.query("UPDATE pipeline_job_attempt SET status='completed'; INSERT INTO pipeline_worker VALUES('ready',1)");
  assert.notEqual(check().status,0,'upgrade allowed a worker to claim during backup');
  db.query("UPDATE pipeline_worker SET state='drained'");
  const drained = check();
  assert.equal(drained.status,0,drained.stderr);
  db.query("INSERT INTO pipeline_provider VALUES(1,'asg','selected',false,false,'asg',1,1)");
  assert.notEqual(check('asg').status,0,'upgrade allowed restricted production scope');
  assert.notEqual(providerState('pause','asg').status,0);
  db.query("UPDATE pipeline_provider SET repository_scope='all'; UPDATE pipeline_worker SET state='ready'");
  assert.notEqual(check('asg',true).status,0,'unpaused worker can claim');
  let pause=providerState('pause','asg');
  assert.equal(pause.status,0,pause.stderr);
  const journal=pause.stdout.trim();
  assert.deepEqual(JSON.parse(journal),{id:'1',name:'asg',paused:0});
  assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused,true);
  for (const state of ['starting','ready','drained','failed']) {
    db.query('UPDATE pipeline_worker SET state=$1', [state]);
    const ready=check('asg',true);assert.equal(ready.status,0,ready.stderr);
  }
  db.query("UPDATE pipeline_worker SET state='busy'");
  assert.notEqual(check('asg',true).status,0,'cleanup in progress bypassed readiness');
  db.query("UPDATE pipeline_worker SET state='ready'; UPDATE pipeline_provider SET config_revision=2");
  assert.notEqual(check('asg',true).status,0,'pending execution settings bypassed drain');
  db.query("UPDATE pipeline_provider SET applied_revision=2");
  assert.notEqual(check('asg',true).status,0,'stale worker applied_revision bypassed readiness');
  db.query("UPDATE pipeline_worker SET applied_revision=2 WHERE provider_id=1; INSERT INTO pipeline_provider VALUES(2,'secondary','all',false,false,'vm',1,1); INSERT INTO pipeline_worker VALUES('ready',2,1)");
  assert.notEqual(check('asg',true).status,0,'another provider can claim');
  const allPaused = providerState('pause-all','asg');
  assert.equal(allPaused.status,0,allPaused.stderr);
  const allJournal = JSON.parse(allPaused.stdout);
  db.query('UPDATE moonhub_schema SET version=86');
  assert.deepEqual(allJournal.providers,[{id:'1',name:'asg',paused:1},{id:'2',name:'secondary',paused:0}]);
  assert.equal(check('asg',true).status,0,'paused idle Docker worker blocked the Web switch');
  for (const state of ['busy','starting']) {
    db.query('UPDATE pipeline_worker SET state=$1 WHERE provider_id=2', [state]);
    assert.notEqual(check('asg',true).status,0,'unsafe Docker worker bypassed readiness');
  }
  db.query("UPDATE pipeline_worker SET state='ready'; UPDATE pipeline_provider SET config_revision=2 WHERE id=2");
  assert.notEqual(check('asg',true).status,0,'unapplied secondary configuration bypassed readiness');
  db.query("UPDATE pipeline_provider SET config_revision=1 WHERE id=2; UPDATE pipeline_provider SET name='replacement' WHERE id=2");
  assert.notEqual(providerState('restore',allPaused.stdout).status,0,'changed secondary identity was restored');
  assert.deepEqual(db.query('SELECT paused FROM pipeline_provider ORDER BY id').rows.map(p=>p.paused),[true,true],'partial restore escaped rollback');
  db.query("UPDATE pipeline_provider SET name='secondary' WHERE id=2");
  assert.equal(providerState('restore',allPaused.stdout).status,0);
  assert.equal(providerState('restore',allPaused.stdout).status,0);
  assert.deepEqual(db.query('SELECT paused FROM pipeline_provider ORDER BY id').rows.map(p=>p.paused),[true,false]);
  db.query("INSERT INTO pipeline_job_attempt VALUES('running')");
  assert.notEqual(providerState('pause-all','asg').status,0,'all-provider pause allowed active work');
  assert.equal(db.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false,'failed pause changed another provider');
  db.query("DELETE FROM pipeline_job_attempt WHERE status='running'; DELETE FROM pipeline_worker WHERE provider_id=2; DELETE FROM pipeline_provider WHERE id=2");
  assert.equal(providerState('restore',journal).status,0);
  assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused,false);
  db.query('UPDATE pipeline_provider SET paused=true');
  pause=providerState('pause','asg');
  assert.equal(providerState('restore',pause.stdout.trim()).status,0);
  assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused,true);
  db.query("UPDATE pipeline_provider SET paused=false; INSERT INTO pipeline_job_attempt VALUES('leased')");
  assert.notEqual(providerState('pause','asg').status,0,'pause did not reject active work');
  assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused,false);
  db.query("DELETE FROM pipeline_job_attempt WHERE status='leased'; UPDATE pipeline_provider SET revoked=true");
  assert.notEqual(providerState('restore',journal).status,0,'restored revoked provider');
  db.query("UPDATE pipeline_provider SET revoked=false,name='replacement'");
  assert.notEqual(providerState('restore',journal).status,0,'restored replacement identity');
  pause=providerState('pause','missing');
  assert.equal(pause.status,0,pause.stderr);
  assert.equal(providerState('restore',pause.stdout.trim()).status,0);
  // Host scripts are streamed over stdin into the running Web image.
  const largeId = '9007199254740993';
  db.query('UPDATE pipeline_provider SET id=$1', [largeId]);
  const stream = (file, ...args) => spawnSync(process.execPath, ['-', ...args], {
    env: { ...process.env, MOONHUB_POSTGRES_CONFIG: config }, encoding: 'utf8',
    input: fs.readFileSync('deploy/' + file + '.cjs'),
  });
  const attempts = stream('active-attempts');
  assert.equal(attempts.status, 0, attempts.stderr);
  assert.equal(attempts.stdout.trim(), '0');
  const saved = stream('production-provider-state', 'pause-all', 'replacement');
  assert.equal(saved.status, 0, saved.stderr);
  assert.deepEqual(JSON.parse(saved.stdout), {providers:[{id:largeId, name:'replacement', paused:0}]});
  assert.equal(db.query('SELECT paused FROM pipeline_provider WHERE id=$1', [largeId]).rows[0].paused, true);
  const restored = stream('production-provider-state', 'restore', saved.stdout);
  assert.equal(restored.status, 0, restored.stderr);
  assert.deepEqual(db.query('SELECT id, paused FROM pipeline_provider').rows, [{id:largeId, paused:false}]);
  db.query('UPDATE moonhub_schema SET version=109');
  assert.notEqual(stream('active-attempts').status, 0, 'active-attempts accepted unsupported schema 109');
  assert.notEqual(check('replacement', true).status, 0, 'production-readiness accepted unsupported schema 109');
  db.query('UPDATE moonhub_schema SET version=84');
  assert.equal(stream('active-attempts').status, 0, 'active-attempts rejected supported schema 84');
  const { SUPPORTED_SCHEMA_VERSIONS } = require('../deploy/postgres-client.cjs');
  const schemaMbt = fs.readFileSync('moonhub_server/database/schema.mbt', 'utf8');
  const currentSchema = Number(schemaMbt.match(/database_schema_version\s*:\s*Int64\s*=\s*(\d+)L/)[1]);
  assert.equal(SUPPORTED_SCHEMA_VERSIONS.at(-1), String(currentSchema));
  for (const file of ['upgrade-identity.cjs', 'pr-sha-inventory.cjs', 'production-provider-state.cjs', 'production-runner-state.cjs', 'production-readiness.cjs', 'active-attempts.cjs']) {
    const source = fs.readFileSync(path.join('deploy', file), 'utf8');
    assert.match(source, /SUPPORTED_SCHEMA_VERSIONS/, `${file} must share SUPPORTED_SCHEMA_VERSIONS`);
    assert.ok(source.includes(SUPPORTED_SCHEMA_VERSIONS.map(v => `'${v}'`).join(', ')), `${file} fallback schema list drifted from postgres-client.cjs`);
  }
  // Keep bootstrapCurrentSchema file order and workflow definition_version aligned with server sources.
  const postgresMbt = fs.readFileSync('moonhub_server/database/postgres.mbt', 'utf8');
  for (const file of BOOTSTRAP_SCHEMA_FILES) {
    assert.ok(postgresMbt.includes(`"db/postgres/${file}"`), `postgres.mbt drifted from bootstrap file ${file}`);
  }
  for (const file of SHA_SCHEMA_FILES) {
    assert.ok(postgresMbt.includes(`"${file}"`), `postgres.mbt drifted from SHA schema file ${file}`);
  }
  const workflowTypesMbt = fs.readFileSync('moonhub_server/pipeline/workflow/types.mbt', 'utf8');
  const formatVersion = Number(workflowTypesMbt.match(/pub let format_version\s*:\s*Int32\s*=\s*(\d+)/)[1]);
  const objectsSql = fs.readFileSync('db/postgres/objects.sql', 'utf8');
  const objectVersions = [...objectsSql.matchAll(/definition_version\s*=\s*(\d+)/g)].map(m => Number(m[1]));
  assert.ok(objectVersions.length >= 2, 'expected definition_version views in db/postgres/objects.sql');
  for (const version of objectVersions) {
    assert.equal(version, formatVersion, `objects.sql definition_version=${version} drifted from workflow format_version=${formatVersion}`);
  }
  // Exercise all 6 deploy/*.cjs scripts against the real bootstrapped schema (real tables, BIGINT IDs, constraints and views).
  {
    const realConfig = createTestDatabase();
    const realDb = new PostgresFixture(realConfig);
    try {
      const bootstrappedVersion = bootstrapCurrentSchema(realDb);
      assert.equal(bootstrappedVersion, currentSchema);
      const bigProviderId = '9007199254740993';
      const secondaryProviderId = '9007199254740994';
      const commitSha = 'a'.repeat(40);
      const nowMs = Date.now();
      realDb.query(`
        INSERT INTO "user"(id, name_key, display_name, password_hash) VALUES (10, 'alice', 'Alice', 'hash');
        INSERT INTO organization(id, name_key, display_name) VALUES (1, 'ops', 'Ops');
        INSERT INTO namespace(id, name_key, kind, organization_id) VALUES (1, 'ops', 'organization', 1);
        INSERT INTO repository(id, namespace_id, name, ready) VALUES (20, 1, 'checkout', true);
        INSERT INTO pipeline_provider(id, name, token_hash, paused, revoked, repository_scope, mode, config_json, config_revision, observed_revision, applied_revision, control_status, controller_until_ms)
        VALUES
          (${bigProviderId}, 'asg', 'tok-asg', false, false, 'all', 'asg', '{"execution_mode":"linux-ci"}', 2, 2, 2, 'applied', ${nowMs + 60000}),
          (${secondaryProviderId}, 'secondary', 'tok-sec', false, false, 'all', 'vm', '{}', 1, 1, 1, 'applied', ${nowMs + 60000});
        INSERT INTO pipeline_worker(id, provider_id, worker_key, token_hash, state, applied_revision, last_seen_ms, idle_since_ms)
        VALUES
          (100, ${bigProviderId}, 'i-aaaaaaaaaaaaaaaaa', 'wtok-1', 'ready', 2, ${nowMs}, ${nowMs}),
          (101, ${secondaryProviderId}, 'vm-1', 'wtok-2', 'ready', 1, ${nowMs}, ${nowMs});
        INSERT INTO pipeline_runner_group(id, name) VALUES (1, 'linux');
        INSERT INTO pipeline_runner_group_repository(group_id, repository_id) VALUES (1, 20);
        INSERT INTO pipeline_runner_group_provider(group_id, provider_id) VALUES (1, ${bigProviderId});
        INSERT INTO pipeline_run(id, repository_id, number, requested_by_user_id, workflow_path, workflow_name, source_branch, commit_sha, source_ref, definition_version, workflow_source, definition_json, status)
        VALUES (1, 20, 10, 10, '.moonhub/workflows/ci.yml', 'CI', 'main', '${commitSha}', 'refs/moonhub/runs/1', ${formatVersion}, '', '{}', 'running');
        INSERT INTO pipeline_job(id, run_id, job_key, ordinal, status) VALUES (1, 1, 'linux', 0, 'running');
        INSERT INTO pipeline_job_attempt(id, job_id, number, status, provider_id, worker_id) VALUES (1, 1, 1, 'running', ${bigProviderId}, 100);
        INSERT INTO pipeline_step(attempt_id, step_id, ordinal, state) VALUES (1, 'checkout', 0, 'success'), (1, 'verify-head', 1, 'success');
      `);
      const realStream = (file, ...args) => spawnSync(process.execPath, ['--no-warnings', '-', ...args], {
        env: { ...process.env, MOONHUB_POSTGRES_CONFIG: realConfig }, encoding: 'utf8',
        input: fs.readFileSync('deploy/' + file + '.cjs'),
      });
      // 1. upgrade-identity.cjs
      const realIdentity = realStream('upgrade-identity');
      assert.equal(realIdentity.status, 0, realIdentity.stderr);
      assert.match(realIdentity.stdout, /^[a-f0-9]{64}\n$/);
      // 2. pr-sha-inventory.cjs (schema 88 fast path + schema 84 pre-migration preflight)
      const inv88 = spawnSync(process.execPath, ['--no-warnings', 'deploy/pr-sha-inventory.cjs', '30'], {
        env: { ...process.env, MOONHUB_POSTGRES_CONFIG: realConfig }, encoding: 'utf8',
      });
      assert.equal(inv88.status, 0, inv88.stderr);
      assert.equal(JSON.parse(inv88.stdout.trim()).version, String(currentSchema));
      {
        const pre88Config = createTestDatabase();
        const pre88Db = new PostgresFixture(pre88Config);
        try {
          pre88Db.query('BEGIN');
          pre88Db.query('CREATE TABLE moonhub_schema (version bigint PRIMARY KEY)');
          for (const file of BOOTSTRAP_SCHEMA_FILES) {
            pre88Db.query(fs.readFileSync(path.join('db/postgres', file), 'utf8'));
          }
          pre88Db.query('INSERT INTO moonhub_schema VALUES (84)');
          pre88Db.query('COMMIT');
          const inv84 = spawnSync(process.execPath, ['--no-warnings', 'deploy/pr-sha-inventory.cjs', '30'], {
            env: { ...process.env, MOONHUB_POSTGRES_CONFIG: pre88Config }, encoding: 'utf8',
          });
          assert.equal(inv84.status, 0, inv84.stderr);
          assert.equal(JSON.parse(inv84.stdout.trim().split('\n')[0]).version, '84');
        } finally {
          pre88Db.close();
        }
      }
      // 3. active-attempts.cjs (global & per-provider)
      const realActive = realStream('active-attempts');
      assert.equal(realActive.status, 0, realActive.stderr);
      assert.equal(realActive.stdout.trim(), '1');
      const realActiveProvider = realStream('active-attempts', 'asg');
      assert.equal(realActiveProvider.status, 0, realActiveProvider.stderr);
      assert.equal(realActiveProvider.stdout.trim(), '1');
      // 4. production-provider-state.cjs rejects while attempt active, succeeds once completed
      assert.notEqual(realStream('production-provider-state', 'pause-all', 'asg').status, 0);
      realDb.query("UPDATE pipeline_job_attempt SET status='completed', conclusion='success', finished_at='2026-01-01 00:00:00' WHERE id=1");
      assert.equal(realStream('active-attempts').stdout.trim(), '0');
      const realPaused = realStream('production-provider-state', 'pause-all', 'asg');
      assert.equal(realPaused.status, 0, realPaused.stderr);
      assert.deepEqual(JSON.parse(realPaused.stdout), {
        providers: [
          { id: bigProviderId, name: 'asg', paused: 0 },
          { id: secondaryProviderId, name: 'secondary', paused: 0 },
        ],
      });
      // 5. production-readiness.cjs
      const realReady = realStream('production-readiness', 'asg', '--allow-idle-workers');
      assert.equal(realReady.status, 0, realReady.stderr);
      realDb.query('UPDATE pipeline_provider SET config_revision=3 WHERE id=$1', [bigProviderId]);
      assert.notEqual(realStream('production-readiness', 'asg', '--allow-idle-workers').status, 0);
      realDb.query('UPDATE pipeline_provider SET config_revision=2 WHERE id=$1', [bigProviderId]);
      assert.equal(realStream('production-provider-state', 'restore', realPaused.stdout).status, 0);
      // 6. production-runner-state.cjs (state, release-targets, attempt, pause/resume across schema 84 and current)
      const runnerState = request => realStream('production-runner-state', JSON.stringify(request));
      const stateRes = runnerState({ operation: 'state', providers: [{ id: bigProviderId }] });
      assert.equal(stateRes.status, 0, stateRes.stderr);
      const [snapshot] = JSON.parse(stateRes.stdout);
      assert.equal(snapshot.id, bigProviderId);
      assert.equal(snapshot.applied, true);
      assert.equal(snapshot.active, 0);
      const targetsRes = runnerState({
        operation: 'release-targets', owner: 'ops', repo: 'checkout',
        providers: [{ id: bigProviderId }], targets: [{ id: bigProviderId, group: 'linux' }],
      });
      assert.equal(targetsRes.status, 0, targetsRes.stderr);
      const attemptRes = runnerState({
        operation: 'attempt', owner: 'ops', repo: 'checkout', number: '10', job: 'linux', commit: commitSha,
      });
      assert.equal(attemptRes.status, 0, attemptRes.stderr);
      assert.deepEqual(JSON.parse(attemptRes.stdout), {
        provider: bigProviderId, worker: 'i-aaaaaaaaaaaaaaaaa', actual: 'success', checked_out: true,
      });
      realDb.query('UPDATE moonhub_schema SET version=84');
      assert.equal(runnerState({ operation: 'state', providers: [{ id: bigProviderId }] }).status, 0, 'production-runner-state rejected schema 84');
    } finally {
      realDb.close();
    }
  }
  db.close();
  const unit = spawnSync('python3', ['-c', `
import importlib.util
s = importlib.util.spec_from_file_location('unit', 'deploy/controller-unit.py')
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
assert m.unit_quote('a %b $c') == '"a %%b $$c"'
try: m.unit_quote('bad' + chr(10) + 'ExecStart=evil')
except ValueError: pass
else: raise AssertionError('newline injection')
e = dict(MOONHUB_SERVER='https://example.invalid', MOONHUB_REGISTRATION_TOKEN_FILE='/private/token', MOONHUB_CONTROLLER_STATE_DIR='/private/state', MOONHUB_AWS_REGION='us-west-2', MOONHUB_ASG='on', MOONHUB_LAUNCH_TEMPLATE='lt-test', MOONHUB_INSTANCE_TYPES='m6a.large', MOONHUB_PARAMETER_PREFIX='/moonhub-runner/test')
u = m.render(e)
assert 'RestartSec=65' in u and 'ReadWritePaths="/private/state"' in u
assert '"--linux-vm"' in u and '"--runner-image"' not in u
assert '--spot-asg' not in u
assert m.equivalent(u, u)
assert not m.equivalent(u, u.replace('lt-test','lt-other'))
assert not m.equivalent(u, u.replace('MemoryMax=256M','MemoryMax=512M'))
assert m.equivalent('unrecognized', 'unrecognized')
e['MOONHUB_SPOT_ASG']='spot'; assert '--spot-asg' in m.render(e)
`], {encoding:'utf8'});
  assert.equal(unit.status,0,unit.stderr);
  const syntax = spawnSync('bash',['-n','deploy/production.sh'],{encoding:'utf8'});
  assert.equal(syntax.status,0,syntax.stderr);
  const fixture = path.join(root, 'checkout');
  fs.mkdirSync(path.join(fixture, 'deploy'), {recursive:true});
  fs.mkdirSync(path.join(root, 'bin'));
  const installed = path.join(root,'installed');
  fs.mkdirSync(installed);
  const installedBinary=path.join(installed,'moonhub-runner');
  const installedUnit=path.join(installed,'moonhub-runner-controller.service');
  fs.writeFileSync(path.join(fixture,'deploy/production.sh'), fs.readFileSync('deploy/production.sh','utf8')
    .replaceAll('/etc/systemd/system/',installed+'/')
    .replaceAll('/usr/local/bin/moonhub-runner',installedBinary));
  for (const name of ['build-production-images.sh','production-image-release.py','postgres-client.cjs','production-provider-state.cjs','production-readiness.cjs','controller-unit.py']) {
    fs.writeFileSync(path.join(fixture,'deploy',name),fs.readFileSync('deploy/'+name,'utf8').replaceAll('/etc/systemd/system/',installed+'/'));
  }
  fs.mkdirSync(path.join(fixture,'scripts'),{recursive:true});
  // The policy helper is exercised against a stateful Docker fixture separately.
  // Keep this integration fixture focused on upgrade ordering and failure recovery.
  fs.writeFileSync(path.join(fixture,'deploy/deploy.sh'),`#!${process.execPath}
const fs=require('node:fs'),{PostgresFixture}=require(${postgresFixture});
if(process.argv[2]==='status')process.exit(0);
if(process.argv[2]==='upgrade-web'){
 fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['web-blue-green'])+String.fromCharCode(10));
 process.exit(0);
}
if(process.argv[2]==='check-upgrade'){
 fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['upgrade-preflight'])+String.fromCharCode(10));
 process.exit(process.env.TEST_PREFLIGHT_FAIL==='1'?9:0);
}
fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['web-upgrade'])+String.fromCharCode(10));
const db=new PostgresFixture(process.env.MOONHUB_POSTGRES_CONFIG);
require('node:assert/strict').equal(db.query('SELECT COUNT(*)::int AS count FROM pipeline_provider WHERE revoked=false AND paused=false').rows[0].count,0);
db.close();
if(process.env.TEST_UNKNOWN==='1'){
 fs.writeFileSync(process.env.MOONHUB_SWITCH_MARKER,'');
 process.exit(9);
}
if(process.env.TEST_WEB_FAIL==='1')process.exit(9);
`,{mode:0o755});
  fs.writeFileSync(path.join(fixture, '.gitignore'), `deploy/production.env
private-secret
`);
  const git = args => {const r=spawnSync('git',args,{cwd:fixture,encoding:'utf8'});assert.equal(r.status,0,r.stderr);return r.stdout.trim();};
  git(['init','-q']);git(['add','.']);git(['-c','user.name=Test','-c','user.email=test@example.invalid','-c','core.hooksPath=/dev/null','commit','-qm','fixture']);
  const revision=git(['rev-parse','HEAD']);
  fs.writeFileSync(path.join(fixture,'deploy/production.env'),`MOONHUB_COMPOSE_PROJECT_NAME=fixture
MOONHUB_AWS_REGION=us-west-2
MOONHUB_SERVER=https://example.invalid
MOONHUB_PROVIDER_NAME=asg
MOONHUB_AWS_CLI=${path.join(root,'bin/aws')}
MOONHUB_ASG=on
MOONHUB_SPOT_ASG=spot
MOONHUB_LAUNCH_TEMPLATE=lt-test
MOONHUB_INSTANCE_TYPES=m6a.large
MOONHUB_PARAMETER_PREFIX=/moonhub-runner/test
MOONHUB_CONTROLLER_STATE_DIR=${path.join(root,'controller-state')}
MOONHUB_REGISTRATION_TOKEN_FILE=${path.join(root,'registration')}
`);
  fs.writeFileSync(path.join(fixture,'private-secret'),'must not enter build');
  const log=path.join(root,'commands.jsonl'), marker=path.join(root,'built');
  fs.writeFileSync(path.join(root,'bin/docker'),`#!${process.execPath}
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict'),{spawnSync}=require('node:child_process');
let a=process.argv.slice(2);fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(a)+String.fromCharCode(10));
const fingerprint=require('node:crypto').createHash('sha256').update(JSON.stringify({MOONBIT_VERSION:'1.0.0-rc3+59b6157b9',MOONHUB_USE_CN_MIRRORS:'0'}).replaceAll(':',': ').replaceAll(',',', ')).digest('hex');
const image=ref=>({Id:'sha256:'+'d'.repeat(64),Architecture:'amd64',Os:'linux',RepoTags:[ref],RepoDigests:['123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release/controller@sha256:'+'e'.repeat(64)],Config:{Labels:{'org.opencontainers.image.revision':process.env.TEST_REVISION,'io.moonhub.build.arguments':fingerprint,'io.moonhub.build.arguments.json':JSON.stringify({MOONBIT_VERSION:'1.0.0-rc3+59b6157b9',MOONHUB_USE_CN_MIRRORS:'0'})}}});
const checksums=()=>console.log(require('node:crypto').createHash('sha256').update(process.env.TEST_IMAGE_CONTROLLER||process.env.TEST_CONTROLLER||'controller').digest('hex')+'  /usr/local/bin/moonhub-runner'+String.fromCharCode(10)+'f'.repeat(64)+'  /usr/local/bin/moonhub-runner-step');
const pulledFile=process.env.TEST_BUILT+'-pulled';
const pulled=()=>fs.existsSync(pulledFile)?JSON.parse(fs.readFileSync(pulledFile)):[];
if(a.includes('pull')){
 if(a.at(-1).includes('/web@') && process.env.TEST_PULL_FAIL==='1')process.exit(1);
 if(a.at(-1).includes('/web@') && process.env.TEST_RELEASE_MISMATCH==='1'){
   fs.writeFileSync(pulledFile,JSON.stringify([...pulled(),a.at(-1)]));process.exit(0);
 }
 fs.writeFileSync(pulledFile,JSON.stringify([...pulled(),a.at(-1)]));process.exit(0);
}
if(a[0]==='image'){
 const ref=a.at(-1);
 if(ref.includes('@sha256:') && !pulled().includes(ref))process.exit(1);
 if(!ref.includes('@sha256:') && !fs.existsSync(process.env.TEST_BUILT))process.exit(1);
 const data=image(ref);
 if(ref.includes('/moonhub-release/web@') && process.env.TEST_RELEASE_MISMATCH==='1')data.Config.Labels['org.opencontainers.image.revision']='wrong-revision';
 if(a.includes('-f'))console.log(a.some(value=>value.includes('io.moonhub.build.arguments'))?fingerprint:process.env.TEST_REVISION);
 else console.log(JSON.stringify([data]));
}
else if(a[0]==='run' && a.includes('sha256sum'))checksums();
else if(a[0]==='info')console.log('linux/x86_64');
else if(a[0]==='inspect')process.exit(1);
else if(a[0]==='create')console.log('controller-extract');
else if(a[0]==='cp'){fs.writeFileSync(a[2],process.env.TEST_CONTROLLER || 'controller');}
else if(a[0]==='push') {}
else if(a[0]==='exec' && a.includes('node')){
 const at=a.indexOf('node');
 if(a.includes('restore') && process.env.TEST_RESTORE_FAIL==='1')process.exit(8);
 const r=spawnSync(process.execPath,a.slice(at+1),{input:fs.readFileSync(0)});
 process.stdout.write(r.stdout);process.stderr.write(r.stderr);process.exit(r.status ?? 1);
}
else if(a[0]==='buildx' && a[1]==='bake'){
 const bakeFile=a[a.indexOf('--file')+1];
 const b=JSON.parse(fs.readFileSync(bakeFile));
 assert.ok(a.includes('--allow=fs.read='+b.target.web.context));
 const expectedTargets = ['web','controller'];
 assert.deepEqual(b.group.default.targets,expectedTargets);
 assert.equal(b.target.web.labels['org.opencontainers.image.revision'],process.env.TEST_REVISION);
 assert.equal(b.target.web.tags[0],'moonhub:'+process.env.TEST_REVISION.slice(0,12));
 assert.notEqual(path.dirname(bakeFile),b.target.web.context);
 assert.ok(!fs.existsSync(path.join(b.target.web.context,'private-secret')));
 assert.ok(!fs.existsSync(path.join(b.target.web.context,'deploy/production.env')));
 if(process.env.TEST_BUILD_FAIL==='1')process.exit(7);
 fs.writeFileSync(process.env.TEST_BUILT,'yes');
}
`,{mode:0o755});
  fs.writeFileSync(path.join(root,'bin/df'),`#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\nfixture 90000000 0 90000000 0%% /\n'
`,{mode:0o755});
  const productionLock = path.join(root, 'lock');
  const heldLock = path.join(root, 'lock-held');
  fs.writeFileSync(path.join(root,'bin/flock'),`#!/bin/sh
if [ "\${1:-}" = -n ]; then
  [ ! -f "$TEST_LOCK_HELD" ]
  exit $?
fi
shift
: > "$TEST_LOCK_HELD"
"$@"
result=$?
rm -f "$TEST_LOCK_HELD"
exit "$result"
`,{mode:0o755});
  const buildOptions = {cwd:fixture,encoding:'utf8',env:{...process.env,PATH:path.join(root,'bin')+':'+process.env.PATH,TEST_LOG:log,TEST_BUILT:marker,TEST_REVISION:revision,TEST_LOCK_HELD:heldLock,MOONHUB_PRODUCTION_LOCK_DIR:productionLock}};
  const lockedBuild = spawnSync('flock', [productionLock, 'bash', 'deploy/production.sh', 'build'], buildOptions);
  assert.notEqual(lockedBuild.status, 0);
  assert.match(lockedBuild.stderr, /Another production operation is running/);
  assert.equal(fs.existsSync(log), false, 'locked build invoked Docker');
  const runBuild = fail => spawnSync('bash', ['deploy/production.sh', 'build'], {...buildOptions, env:{...buildOptions.env,TEST_BUILD_FAIL:fail?'1':'0'}});
  let built=runBuild(true);assert.notEqual(built.status,0,built.stdout);
  let calls=fs.readFileSync(log,'utf8').trim().split(String.fromCharCode(10)).map(JSON.parse);
  assert.ok(calls.some(a=>a[0]==='stop'),'failed build left builder running');
  assert.ok(!calls.some(a=>a[0]==='compose'),'build touched application services');
  const create=calls.find(a=>a[0]==='run');assert.ok(create.includes('--cpus') && create.includes('4g') && create.includes('512'));
  built=runBuild(false);assert.equal(built.status,0,built.stderr);
  const upgradeConfig=createTestDatabase();
  const upgradeDb=new PostgresFixture(upgradeConfig);
  upgradeDb.query(`CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(84); CREATE TABLE pipeline_job_attempt(status TEXT);
    CREATE TABLE pipeline_worker(state TEXT,provider_id BIGINT,applied_revision BIGINT NOT NULL DEFAULT 1);
    CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY,name TEXT,repository_scope TEXT,revoked BOOLEAN,paused BOOLEAN,mode TEXT,config_revision BIGINT,applied_revision BIGINT);
    INSERT INTO pipeline_provider VALUES(1,'asg','all',false,false,'asg',1,1),(2,'secondary','all',false,false,'vm',1,1);
    INSERT INTO pipeline_worker VALUES('ready',1,1),('ready',2,1);`);
  const serviceState=path.join(root,'service-active');
  const controllerState=path.join(root,'controller-state');
  fs.mkdirSync(controllerState);
  fs.writeFileSync(path.join(controllerState,'registered.json'),'{}');
  fs.writeFileSync(installedBinary,'controller');
  const upgradeEnv={...process.env,PATH:path.join(root,'bin')+':'+process.env.PATH,
    NODE_PATH:path.resolve(__dirname,'../deploy/node_modules'),
    MOONHUB_POSTGRES_CONFIG:upgradeConfig,TEST_LOG:log,TEST_BUILT:marker,TEST_REVISION:revision,TEST_SERVICE_STATE:serviceState,
    MOONHUB_PRODUCTION_LOCK_DIR:path.join(root,'lock'),MOONHUB_BACKUP_DIR:path.join(root,'backups'),
    MOONHUB_AWS_CLI:path.join(root,'bin/aws'),MOONHUB_CONTROLLER_STATE_DIR:controllerState,
    MOONHUB_REGISTRATION_TOKEN_FILE:path.join(root,'registration'),MOONHUB_SERVER:'https://example.invalid',
    MOONHUB_AWS_REGION:'us-west-2',MOONHUB_PROVIDER_NAME:'asg',MOONHUB_ASG:'on',MOONHUB_SPOT_ASG:'spot',
    MOONHUB_LAUNCH_TEMPLATE:'lt-test',MOONHUB_INSTANCE_TYPES:'m6a.large',MOONHUB_PARAMETER_PREFIX:'/moonhub-runner/test',
    MOONHUB_PRODUCTION_DRAIN_TIMEOUT:'0'};
  const rendered=spawnSync('python3',['deploy/controller-unit.py'],{env:upgradeEnv,encoding:'utf8'});
  assert.equal(rendered.status,0,rendered.stderr);fs.writeFileSync(installedUnit,rendered.stdout);
  fs.writeFileSync(path.join(root,'bin/systemctl'),`#!${process.execPath}
const fs=require('node:fs'),a=process.argv.slice(2);
fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['systemctl',...a])+String.fromCharCode(10));
if(a.includes('DropInPaths'))process.exit(0);
if(a[0]==='show')console.log(fs.existsSync(process.env.TEST_SERVICE_STATE)?fs.readFileSync(process.env.TEST_SERVICE_STATE,'utf8'):'inactive');
if(a[0]==='is-active')process.exit(fs.existsSync(process.env.TEST_SERVICE_STATE)&&fs.readFileSync(process.env.TEST_SERVICE_STATE,'utf8')==='active'?0:3);
if(a[0]==='stop')fs.rmSync(process.env.TEST_SERVICE_STATE,{force:true});
if(a[0]==='start'||a[0]==='restart')fs.writeFileSync(process.env.TEST_SERVICE_STATE,'active');
`,{mode:0o755});
  fs.writeFileSync(path.join(root,'bin/aws'),`#!${process.execPath}
const fs=require('node:fs'),a=process.argv.slice(2);
fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['aws',...a])+String.fromCharCode(10));
if(a[0]==='ecr' && a[1]==='describe-images'){
 const role=a[a.indexOf('--repository-name')+1].split('/')[1];
 const tag=a[a.indexOf('--image-ids')+1];
 if(tag.endsWith('-999-1'))process.exit(254);
 if(tag.includes('ubuntu-') && process.env.TEST_MISSING_VARIANT==='1')process.exit(254);
 if(tag.endsWith('-ubuntu-24.04')){console.log('sha256:'+'4'.repeat(64));process.exit(0);}
const digests=tag.endsWith('-345-1')?{web:'d',controller:'f'}:{web:'a',controller:'c'};
 console.log('sha256:'+digests[role].repeat(64));
}
else if(a[0]==='ecr')console.log('fake-registry-password');
else if(a[0]==='autoscaling'){
 console.log(JSON.stringify({AutoScalingGroups:['on','spot'].map(name=>({AutoScalingGroupName:name,DesiredCapacity:process.env.TEST_ASG_BUSY==='1'?1:0,Instances:process.env.TEST_ASG_BUSY==='1'?[{InstanceId:'idle'}]:[]}))}));
}
`,{mode:0o755});
  function runUpgrade(extra={}, args=[], command='upgrade') {
    fs.writeFileSync(log,'');
    fs.rmSync(marker+'-pulled',{force:true});
    if(extra.TEST_SERVICE_INACTIVE==='1')fs.rmSync(serviceState,{force:true});
    else fs.writeFileSync(serviceState,extra.TEST_SERVICE_ACTIVATING==='1'?'activating':'active');
    const result=spawnSync('bash',['deploy/production.sh',command,...args],{cwd:fixture,env:{...upgradeEnv,...extra},encoding:'utf8',timeout:30000});
    return {...result,calls:fs.readFileSync(log,'utf8').trim().split(String.fromCharCode(10)).filter(Boolean).map(JSON.parse)};
  }
  const paused=()=>upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=1').rows[0].paused;
  for (const pending of ['moonhub-web-preflight-checkout', 'moonhub-web-rollout']) {
    const journal = path.join(fixture, '.git', pending);
    fs.writeFileSync(journal, 'interrupted release\n');
    const blocked = runUpgrade();
    assert.notEqual(blocked.status, 0);
    assert.match(blocked.stderr, /Recover the interrupted blue-green Web deployment/);
    assert.deepEqual(blocked.calls, []);
    fs.unlinkSync(journal);
  }
  upgradeDb.query("INSERT INTO pipeline_job_attempt VALUES('running')");
  const blueGreen=runUpgrade({TEST_ASG_BUSY:'1'}, [], 'upgrade-web');
  assert.equal(blueGreen.status,0,blueGreen.stdout+blueGreen.stderr);
  assert.ok(blueGreen.calls.some(a=>a[0]==='web-blue-green'));
  assert.ok(!blueGreen.calls.some(a=>a.includes('pause-all')||a[0]==='aws'||(a[0]==='systemctl'&&a[1]==='stop')));
  assert.equal(paused(),false);
  assert.notEqual(runUpgrade({TEST_CONTROLLER:'changed'}, [], 'upgrade-web').status,0);
  assert.notEqual(runUpgrade({TEST_SERVICE_INACTIVE:'1'}, [], 'upgrade-web').status,0);
  upgradeDb.query('DELETE FROM pipeline_job_attempt');
  let upgraded=runUpgrade({TEST_ASG_BUSY:'1'});
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(paused(),false,'successful upgrade left provider paused');
  assert.ok(upgraded.calls.some(a=>a[0]==='web-upgrade'), upgraded.stdout + upgraded.stderr);
  const preflightIndex=commandIndex(upgraded.calls, a=>a[0]==='upgrade-preflight');
  const pauseIndex=commandIndex(upgraded.calls, a=>a.includes('pause-all'));
  assert.ok(preflightIndex < pauseIndex);
  const rejectedUpgrade=runUpgrade({TEST_PREFLIGHT_FAIL:'1'});
  assert.notEqual(rejectedUpgrade.status,0);
  assert.ok(!rejectedUpgrade.calls.some(a=>a.includes('pause-all')||a[0]==='web-upgrade'||(a[0]==='systemctl'&&a[1]==='stop')),
    'failed upgrade preflight interrupted production');
  assert.ok(!upgraded.calls.some(a=>a[0]==='aws'&&a[1]==='autoscaling'),'unchanged controller required zero ASGs');
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false,'secondary provider left paused');
  assert.ok(pauseIndex>commandIndex(upgraded.calls, a=>a[0]==='systemctl'&&a[1]==='stop'),'temporary pause retired idle workers');
  assert.ok(commandIndex(upgraded.calls, a=>a.includes('restore'))<commandIndex(upgraded.calls, a=>a[0]==='systemctl'&&a[1]==='start'));
  const releaseEnv = {MOONHUB_RELEASE_ECR_PREFIX:'123456789012.dkr.ecr.us-west-2.amazonaws.com/moonhub-release'};
  const receipt = path.join(controllerState,'release-images',revision+'-123-2.json');
  const short = revision.slice(0,12);
  for (const failure of [{TEST_PULL_FAIL:'1'}, {TEST_RELEASE_MISMATCH:'1'}]) {
    const rejected = runUpgrade({...releaseEnv,...failure}, ['123-2']);
    assert.notEqual(rejected.status,0);
    assert.ok(!rejected.calls.some(a=>a.includes('pause-all') || a[0]==='web-upgrade' || a[0]==='tag'));
    assert.ok(!fs.existsSync(receipt));
  }
  const pulled = runUpgrade({...releaseEnv, MOONHUB_USE_CN_MIRRORS: '1'}, ['123-2']);
  assert.equal(pulled.status,0,pulled.stderr);
  const lookups = pulled.calls.filter(a=>a.includes('describe-images'));
  assert.equal(lookups.length,2);
  assert.ok(lookups.every(a=>a.includes('imageTag='+revision+'-123-2')));
  assert.equal(pulled.calls.filter(a=>a.includes('pull')).length,2);
  assert.ok(pulled.calls.every((a,i)=>!a.includes('pull') || (a.at(-1).includes('@sha256:') && i<commandIndex(pulled.calls, a=>a.includes('pause-all')))));
  assert.ok(!pulled.calls.some(a=>a[0]==='buildx'||a[0]==='push'));
  assert.deepEqual(pulled.calls.filter(a=>a[0]==='tag').map(a=>a.at(-1)),
    ['moonhub','moonhub-controller'].map(repo=>repo+':'+short+'-ci-123-2'));
  const pinned = JSON.parse(fs.readFileSync(receipt,'utf8'));
  for(const invalid of [{...pinned,tag:revision+'-different-batch'},{...pinned,prefix:'123456789012.dkr.ecr.us-west-2.amazonaws.com/other'}]){
    fs.writeFileSync(receipt,JSON.stringify(invalid));
    const rejected=runUpgrade(releaseEnv,['123-2']);
    assert.notEqual(rejected.status,0,'inconsistent receipt was accepted');
    assert.ok(!rejected.calls.some(a=>a.includes('pause-all')||a.includes('pull')));
  }
  fs.writeFileSync(receipt,JSON.stringify(pinned));
  assert.equal(pinned.tag,revision+'-123-2');
  const retry = runUpgrade(releaseEnv, ['123-2']);
  assert.equal(retry.status,0,retry.stderr);
  assert.ok(!retry.calls.some(a=>a.includes('describe-images')));
  assert.deepEqual(retry.calls.filter(a=>a.includes('pull')).map(a=>a.at(-1).split('@')[1]),['web','controller'].map(name=>pinned.digests[name]));
  const missingBatch = runUpgrade(releaseEnv, ['999-1']);
  assert.notEqual(missingBatch.status,0);
  assert.ok(!missingBatch.calls.some(a=>a.includes('pause-all') || a[0]==='tag'));
  const newBatch = runUpgrade(releaseEnv, ['345-1']);
  assert.equal(newBatch.status,0,newBatch.stderr);
  assert.equal(newBatch.calls.filter(a=>a.includes('describe-images')&&a.includes('imageTag='+revision+'-345-1')).length,2);
  assert.deepEqual(newBatch.calls.filter(a=>a.includes('pull')).map(a=>a.at(-1).split('@')[1]),
    ['d','f'].map(digit=>'sha256:'+digit.repeat(64)));
  assert.deepEqual(JSON.parse(fs.readFileSync(receipt,'utf8')),pinned);
  const fallback = runUpgrade(releaseEnv);
  assert.equal(fallback.status,0,fallback.stderr);
  assert.equal(fallback.calls.filter(a=>a[0]==='tag').length,0,'a committed local build was retagged unexpectedly');
  assert.ok(fs.existsSync(serviceState));
  upgradeDb.query("UPDATE pipeline_provider SET revoked=true WHERE id=1; UPDATE pipeline_worker SET state='drained' WHERE provider_id=1");
  const applicationRelease = runUpgrade(releaseEnv, ['123-2']);
  assert.equal(applicationRelease.status,0,applicationRelease.stderr);
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='tag'&&a.at(-1).includes('/runner:')),
    'application release tagged a task runner image for ECR');
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='aws'&&a[1]==='ecr'&&a[2]==='describe-images'&&a.includes('--repository-name')&&a[a.indexOf('--repository-name')+1].endsWith('/runner')),
    'application release resolved a task runner image release digest');
  assert.deepEqual(applicationRelease.calls.filter(a=>a[0]==='tag').map(a=>a.at(-1)), ['moonhub:'+short+'-ci-123-2','moonhub-controller:'+short+'-ci-123-2']);
  assert.ok(applicationRelease.calls.some(a=>a[0]==='systemctl'&&a[1]==='start'&&a[2]==='moonhub-runner-controller.service'),
    'application release did not restart the installed runner controller');
  assert.equal(fs.readFileSync(installedBinary,'utf8'),'controller','application release changed the controller binary');
  upgradeDb.query("UPDATE pipeline_provider SET revoked=false WHERE id=1");
  upgraded=runUpgrade({TEST_SERVICE_INACTIVE:'1'});
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.ok(fs.existsSync(serviceState),'successful upgrade left controller stopped');
  upgradeDb.query('UPDATE pipeline_provider SET paused=true');
  upgraded=runUpgrade();assert.equal(upgraded.status,0,upgraded.stderr);assert.equal(paused(),true,'upgrade resumed an operator-paused provider');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false');
  upgraded=runUpgrade({TEST_WEB_FAIL:'1'});
  assert.notEqual(upgraded.status,0);assert.equal(paused(),false,'Web switch failure left provider paused');
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false,'failed switch changed the secondary VM provider');
  assert.ok(fs.existsSync(serviceState),'failure did not restart controller');
  upgradeDb.query("INSERT INTO pipeline_job_attempt VALUES('running')");
  upgraded=runUpgrade({TEST_SERVICE_ACTIVATING:'1'});assert.notEqual(upgraded.status,0);assert.equal(paused(),false);
  assert.equal(fs.readFileSync(serviceState,'utf8'),'active','failed upgrade cancelled the controller restart timer');
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'));
  upgradeDb.query("DELETE FROM pipeline_job_attempt; UPDATE pipeline_worker SET state='busy' WHERE provider_id=1");
  upgraded=runUpgrade();assert.notEqual(upgraded.status,0);assert.equal(paused(),false);
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'),'switched while ASG worker cleanup was busy');
  fs.writeFileSync(path.join(root,'bin/sleep'),`#!${process.execPath}
const fs=require('node:fs'),{PostgresFixture}=require(${postgresFixture});
fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['wait-cleanup'])+String.fromCharCode(10));
const db=new PostgresFixture(process.env.MOONHUB_POSTGRES_CONFIG);db.query("UPDATE pipeline_worker SET state='ready'");db.close();
`,{mode:0o755});
  upgraded=runUpgrade({MOONHUB_PRODUCTION_DRAIN_TIMEOUT:'5'});
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.ok(commandIndex(upgraded.calls, a=>a[0]==='wait-cleanup') < commandIndex(upgraded.calls, a=>a[0]==='web-upgrade'));
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false);
  upgradeDb.query("UPDATE pipeline_worker SET state='ready'");
  upgraded=runUpgrade({TEST_CONTROLLER:'changed'});
  assert.notEqual(upgraded.status,0,'updated controller bypassed undrained workers');assert.equal(paused(),false);
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'));
  upgradeDb.query("UPDATE pipeline_worker SET state='drained' WHERE provider_id=1");
  upgraded=runUpgrade({TEST_CONTROLLER:'changed',TEST_ASG_BUSY:'1'});
  assert.notEqual(upgraded.status,0,'updated controller bypassed nonzero ASGs');assert.equal(paused(),false);
  upgraded=runUpgrade({TEST_CONTROLLER:'changed'});
  assert.equal(upgraded.status,0,upgraded.stderr);assert.equal(paused(),false);
  assert.ok(upgraded.calls.some(a=>a[0]==='systemctl'&&a[1]==='restart'));
  upgraded=runUpgrade({TEST_RESTORE_FAIL:'1'});
  assert.notEqual(upgraded.status,0,'reported success when restoring pause failed');
  assert.match(upgraded.stderr,/recovery journal:/);assert.equal(paused(),true);
  const journals=fs.readdirSync(upgradeEnv.MOONHUB_BACKUP_DIR).filter(n=>n.startsWith('controller-'));
  assert.ok(journals.some(n=>fs.existsSync(path.join(upgradeEnv.MOONHUB_BACKUP_DIR,n,'provider-state.json'))));
  const asgReleases = path.join(root, 'runner-releases');
  fs.mkdirSync(asgReleases);
  fs.writeFileSync(path.join(asgReleases, 'pending.json'), JSON.stringify({before:[{id:'1'}]}));
  const handoffEnv = {...releaseEnv, MOONHUB_RUNNER_RELEASE_PREPARED:'1', MOONHUB_RUNNER_RELEASE_STATE:asgReleases};
  upgradeDb.query('UPDATE pipeline_provider SET paused=false WHERE id=1');
  upgraded=runUpgrade({...handoffEnv,TEST_WEB_FAIL:'1'},['123-2']);
  assert.notEqual(upgraded.status,0);
  assert.equal(paused(),false,'failed Web cutover did not restore the release-managed ASG');
  upgraded=runUpgrade(handoffEnv,['123-2']);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(paused(),true,'successful Web cutover resumed ASG claims ahead of runner rollout');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false');
  upgraded=runUpgrade({...handoffEnv,TEST_UNKNOWN:'1'},['123-2']);
  assert.notEqual(upgraded.status,0);
  assert.match(upgraded.stderr,/Web switch incomplete/);
  assert.equal(paused(),true);
  assert.ok(!upgraded.calls.some(a=>a[0]==='systemctl' && a[1]==='start'));
  assert.ok(fs.existsSync(path.join(asgReleases,'pending.json')));
  upgradeDb.close();
  console.log('Production deployment: atomic pause/restore, idle-worker switch, strict controller drain, failure recovery, safe unit and builds passed.');
} finally { fs.rmSync(root,{recursive:true,force:true}); }
