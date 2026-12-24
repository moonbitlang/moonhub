const assert = require('node:assert/strict');
const {test} = require('node:test');
const {spawnSync} = require('node:child_process');
const { createTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');

test('DinD image retention survives repeated releases, retries and bounded storage', () => {
  const result=spawnSync('python3',['scripts/production-dind-images-test.py'],{encoding:'utf8'});
  assert.equal(result.status,0,result.stdout+result.stderr);
});

function fixture(run) {
  const config = createTestDatabase();
  const db = new PostgresFixture(config);
  try {
    db.query(`CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(85);
            CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY,name TEXT,mode TEXT,revoked BOOLEAN,paused BOOLEAN,config_json TEXT,config_revision BIGINT,observed_revision BIGINT,applied_revision BIGINT,control_status TEXT,controller_id TEXT,controller_until_ms BIGINT);
      CREATE TABLE pipeline_worker(provider_id BIGINT,state TEXT,draining BOOLEAN,worker_key TEXT,applied_revision BIGINT,last_seen_ms BIGINT);
      CREATE TABLE pipeline_job_attempt(provider_id BIGINT,status TEXT);
      INSERT INTO pipeline_provider VALUES(1,'dind','docker',false,true,'{"runner_image":"runner:old","cpus":"2","memory_mib":"3584"}',2,2,2,'applied','old',0);
      INSERT INTO pipeline_worker VALUES(1,'ready',false,'docker-old',2,0);`);
    const command = (...args) => spawnSync(process.execPath,['--no-warnings','deploy/production-dind-state.cjs',...args],{encoding:'utf8',env:{...process.env,MOONHUB_POSTGRES_CONFIG:config}});
    const provider = () => db.query('SELECT * FROM pipeline_provider').rows[0];
    run({db,command,provider});
  } finally {db.close();}
}

test('stopped worker retirement requires paused claims and no active attempt', () => fixture(({db,command}) => {
  db.query('UPDATE pipeline_provider SET paused=false');
  assert.notEqual(command('retire','dind','1').status,0);
  db.query("UPDATE pipeline_provider SET paused=true;INSERT INTO pipeline_job_attempt VALUES(1,'running')");
  assert.notEqual(command('retire','dind','1').status,0);
  assert.equal(db.query('SELECT state FROM pipeline_worker').rows[0].state,'ready');
  db.query('UPDATE moonhub_schema SET version=86; DELETE FROM pipeline_job_attempt');
  const result=command('retire','dind','1');assert.equal(result.status,0,result.stderr);
  assert.equal(result.stdout.trim(),'old');
  assert.deepEqual({...db.query('SELECT state,draining FROM pipeline_worker').rows[0]},{state:'drained',draining:true});
}));

test('saved current image is read without pausing claims or changing configuration', () => fixture(({db,command,provider}) => {
  db.query('UPDATE pipeline_provider SET paused=false');
  const before=provider();
  const result=command('current-image','dind');
  assert.equal(result.status,0,result.stderr);
  assert.equal(result.stdout.trim(),'runner:old');
  assert.deepEqual(provider(),before);
}));

test('image upgrade and recovery preserve settings and monotonically advance revision', () => fixture(({db,command,provider}) => {
  const result=command('image','dind','runner:new');assert.equal(result.status,0,result.stderr);
  const journal=result.stdout.trim();
  assert.deepEqual(JSON.parse(journal),{id:'1',name:'dind',previous_image:'runner:old',installed_image:'runner:new'});
  assert.deepEqual(JSON.parse(provider().config_json),{runner_image:'runner:new',cpus:'2',memory_mib:'3584'});
  assert.equal(provider().config_revision,'3');assert.equal(provider().control_status,'pending');
  assert.equal(command('image','dind','runner:new').status,0);assert.equal(provider().config_revision,'3');
  db.query(`UPDATE pipeline_provider SET config_json=jsonb_set(config_json::jsonb,'{memory_mib}',to_jsonb('4096'::text))::text`);
  assert.equal(command('restore-image','dind',journal).status,0);
  assert.deepEqual(JSON.parse(provider().config_json),{runner_image:'runner:old',cpus:'2',memory_mib:'4096'});
  assert.equal(provider().config_revision,'4');
  assert.equal(command('restore-image','dind',journal).status,0);assert.equal(provider().config_revision,'4');
  db.query(`UPDATE pipeline_provider SET config_json=jsonb_set(config_json::jsonb,'{runner_image}',to_jsonb('operator:changed'::text))::text`);
  assert.notEqual(command('restore-image','dind',journal).status,0,'overwrote an operator image edit');
}));

test('verification requires a new live controller and a worker on the applied image', () => fixture(({db,command}) => {
  const verify=()=>command('verify','dind','runner:old','old');
  assert.notEqual(verify().status,0);
  db.query('UPDATE pipeline_provider SET controller_until_ms=$1', [Date.now()+60000]);
  assert.notEqual(verify().status,0,'accepted the previous controller');
  db.query("UPDATE pipeline_provider SET controller_id='new'");
  assert.equal(verify().status,0,'paused provider needs observation, without resuming claims');
  db.query('UPDATE pipeline_provider SET paused=false');
  assert.notEqual(verify().status,0,'accepted an obsolete worker');
  db.query("UPDATE pipeline_worker SET worker_key='docker-new',last_seen_ms=$1", [Date.now()]);
  assert.equal(verify().status,0);
  db.query('UPDATE pipeline_provider SET applied_revision=1');
  assert.notEqual(verify().status,0,'accepted unapplied image settings');
  db.query('UPDATE pipeline_provider SET applied_revision=2;UPDATE pipeline_worker SET applied_revision=1');
  assert.notEqual(verify().status,0,'accepted a worker using the previous image');
  assert.equal(command('pause','dind','1').status,0);
  assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused,true);
}));

test('unit migration preserves hardening and rejects dynamic or ambiguous startup commands', () => {
  const result=spawnSync('python3',['-c',`
import importlib.util
s=importlib.util.spec_from_file_location('unit','deploy/controller-unit.py')
m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
u='[Service]\\nExecStart=/private/bin/moonhub-runner run --server https://example.invalid --name dind --mode docker --state-dir /private/state --workspace-root /private/workspace --docker-host unix:///private/docker.sock --runner-image runner:old\\nMemoryMax=256M\\nCPUQuota=25%\\n'
v=m.render_docker(u,'runner:new')
assert m.docker_controller(v)[0]['runner_image']=='runner:new'
assert v.endswith('MemoryMax=256M\\nCPUQuota=25%\\n')
for bad in [u.replace('--mode docker','--mode asg'),u.replace('/private/state','$STATE'),u+'ExecStart=/bin/sh\\n',u.replace('--name dind','--name dind --name other')]:
 try: m.docker_controller(bad)
 except ValueError: pass
 else: raise AssertionError('accepted ambiguous or dynamic unit')
try: m.render_docker(u,'bad'+chr(10)+'ExecStart=/bin/sh')
except ValueError: pass
else: raise AssertionError('accepted a multiline image')
`],{encoding:'utf8'});
  assert.equal(result.status,0,result.stderr);
});

test('managed release manifests verify every variant, provenance and partial-publication recovery',()=>{
  const result=spawnSync('python3',['scripts/production-dind-release-test.py'],{encoding:'utf8'});
  assert.equal(result.status,0,result.stdout+result.stderr);
});
