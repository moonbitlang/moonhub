const assert=require('node:assert/strict');
const {test}=require('node:test');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawnSync}=require('node:child_process');
const { createTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');

function initializeSchema(db) {
  for (const file of ['schema.sql', 'time.sql', 'objects.sql']) {
    db.query(fs.readFileSync(path.resolve(__dirname, '../db/postgres', file), 'utf8'));
  }
}

function fixture(run) {
  const root=fs.mkdtempSync(path.join(os.tmpdir(),'moonhub-managed-dind-'));
  const config=createTestDatabase();const db=new PostgresFixture(config);
  const definition=(name,selector,digest='a')=>({name,selector,architecture:'x64',image:'registry.example/runner@sha256:'+digest.repeat(64),labels:[]});
  const execute=(...args)=>spawnSync(process.execPath,['--no-warnings','deploy/production-dind-state.cjs',...args],{env:{...process.env,MOONHUB_POSTGRES_CONFIG:config},encoding:'utf8'});
  const command=(...args)=>{const result=execute(...args);assert.equal(result.status,0,result.stderr);return result.stdout.trim();};
  try {
    initializeSchema(db);
    db.query('CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(84);');
    db.query(`INSERT INTO pipeline_provider(id,name,token_hash,mode,config_json,config_revision,environment_protocol,repository_scope) VALUES(1,'dind','private','docker','{"runner_image":"runner:old","memory_mib":"3584"}',2,2,'all'),(2,'unrelated','private2','docker','{}',1,1,'all');
      INSERT INTO pipeline_provider_label VALUES(1,'linux');`);
    const values=[definition('debian','debian-12'),definition('ubuntu22','ubuntu-22.04'),definition('ubuntu24','ubuntu-24.04'),definition('fixed','ubuntu-24.04','f')];
    const insert='INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal) VALUES(1,$1,$2,$3,$4,$5)';
    values.forEach((value,index)=>db.query(insert, [value.name,JSON.stringify(value),JSON.stringify([value.name,value.selector,value.architecture]),index===0,index]));
    const policy={format:1,provider:{id:'1',name:'dind'},environments:values.slice(0,3).map(({name,selector,architecture})=>({name,selector,architecture}))};
    const journal=()=>{
      const preflight=JSON.parse(command('preflight','dind',JSON.stringify(policy)));
      const release={format:1,source_sha:'b'.repeat(40),build_arguments:{},variants:values.slice(0,3).map(value=>({selector:value.selector,architecture:'x64',image:'registry.example/runner@sha256:'+'b'.repeat(64)}))};
      fs.writeFileSync(path.join(root,'preflight'),JSON.stringify(preflight));fs.writeFileSync(path.join(root,'release'),JSON.stringify(release));
      const result=spawnSync('python3',['deploy/production-dind-release.py','journal','--preflight',path.join(root,'preflight'),'--manifest',path.join(root,'release'),'--output',path.join(root,'journal')],{encoding:'utf8'});
      assert.equal(result.status,0,result.stderr);return JSON.parse(fs.readFileSync(path.join(root,'journal'),'utf8'));
    };
    const provider=()=>db.query('SELECT * FROM pipeline_provider WHERE id=1').rows[0];
    run({db,command,execute,policy,journal,provider,values});
  }finally{db.close();fs.rmSync(root,{recursive:true,force:true});}
}

test('managed preflight requires explicit provider identity and matching x64 declarations',()=>fixture(({db,command,execute,policy})=>{
  const before=db.query('SELECT * FROM pipeline_provider ORDER BY id').rows;
  assert.notEqual(execute('preflight','dind','null').status,0);
  assert.equal(JSON.parse(command('preflight','dind',JSON.stringify({...policy,environments:[]}))).managed.length,0);
  for(const invalid of [{...policy,provider:{id:'2',name:'dind'}},{...policy,provider:{id:'1',name:'other'}},{...policy,environments:[{name:'debian',selector:'ubuntu-24.04',architecture:'x64'}]},{...policy,environments:[policy.environments[0],policy.environments[0]]}])assert.notEqual(execute('preflight','dind',JSON.stringify(invalid)).status,0);
  db.query(`UPDATE pipeline_provider_environment SET environment_json=jsonb_set(environment_json::jsonb,'{architecture}',to_jsonb('arm64'::text))::text WHERE name='debian'`);
  assert.notEqual(execute('preflight','dind',JSON.stringify({...policy,environments:[{name:'debian',selector:'debian-12',architecture:'arm64'}]})).status,0);
  assert.deepEqual(db.query('SELECT * FROM pipeline_provider ORDER BY id').rows,before,'read-only policy inspection mutated provider state');
}));

test('format 2 authorization keeps legacy numeric IDs and preserves large group IDs',()=>fixture(({db,journal,command})=>{
  const group = '9007199254740993';
  db.query("INSERT INTO pipeline_runner_group(id,name) VALUES($1,'large')", [group]);
  db.query('INSERT INTO pipeline_runner_group_provider(group_id,provider_id) VALUES($1,1)', [group]);
  const saved = journal();
  assert.deepEqual(saved.before.authorization, [
    ['pipeline_provider_label', [{provider_id:1,label:'linux'}]],
    ['pipeline_provider_repository', []],
    ['pipeline_runner_group_provider', [{group_id:group,provider_id:1}]],
  ]);
  db.query('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');
  command('switch-release','dind',JSON.stringify(saved));
  command('restore-release','dind',JSON.stringify(saved));
}));

test('preflight refuses an incomplete schema even with no managed images',()=>fixture(({db,execute})=>{
  db.query('ALTER TABLE pipeline_provider_repository RENAME TO missing_repository_grants');
  assert.notEqual(execute('preflight','dind',JSON.stringify({format:1,provider:{id:'1',name:'dind'},environments:[]})).status,0);
  db.query('ALTER TABLE missing_repository_grants RENAME TO pipeline_provider_repository');
  db.query('ALTER TABLE pipeline_provider_environment RENAME TO missing_environments');
  assert.notEqual(execute('inventory','dind').status,0);
}));

test('one transaction updates all managed variants and preserves fixed environments, IDs and authorization',()=>fixture(({db,command,journal,provider})=>{
  const saved=journal(),unrelated=db.query('SELECT * FROM pipeline_provider WHERE id=2').rows[0];
  assert.notEqual(provider().paused,true);db.query('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');
  const fixed=db.query("SELECT * FROM pipeline_provider_environment WHERE name='fixed'").rows[0];
  command('switch-release','dind',JSON.stringify(saved));
  assert.equal(provider().config_revision,'3');
  assert.deepEqual(JSON.parse(provider().config_json),{runner_image:saved.after.config.runner_image,memory_mib:'3584'});
  assert.equal(db.query('SELECT COUNT(*)::int AS n FROM pipeline_provider_environment WHERE current_environment_id IS NOT NULL').rows[0].n,3);
  const inventory=JSON.parse(command('inventory','dind'));
  assert.deepEqual(new Set(inventory.protected_images),new Set([saved.after.config.runner_image,JSON.parse(fixed.environment_json).image]));
  assert.deepEqual(db.query("SELECT * FROM pipeline_provider_environment WHERE name='fixed'").rows[0],fixed);
  assert.deepEqual(db.query('SELECT * FROM pipeline_provider WHERE id=2').rows[0],unrelated);
  const repeated=journal();command('switch-release','dind',JSON.stringify(repeated));assert.equal(provider().config_revision,'3','identical target advanced revision');
  command('restore-release','dind',JSON.stringify(saved));assert.equal(provider().config_revision,'4');
  assert.equal(db.query('SELECT COUNT(*)::int AS n FROM pipeline_provider_environment WHERE current_environment_id IS NOT NULL').rows[0].n,6,'rollback lost candidate versions');
  command('restore-release','dind',JSON.stringify(saved));assert.equal(provider().config_revision,'4','recovery retry advanced revision');
  assert.equal(JSON.parse(provider().config_json).runner_image,'runner:old');
  assert.throws(()=>db.query("UPDATE pipeline_provider_environment SET name='changed' WHERE current_environment_id IS NOT NULL"),/immutable/);
}));

test('failed update rolls back every binding and history insert',()=>fixture(({db,execute,journal,provider})=>{
  const saved=journal();db.query(`UPDATE pipeline_provider SET paused=TRUE WHERE id=1;
    ALTER TABLE pipeline_provider_environment ADD CONSTRAINT fail_second_variant
      CHECK (name <> 'ubuntu22' OR current_environment_id IS NOT NULL) NOT VALID;`);
  const before=db.query('SELECT * FROM pipeline_provider_environment ORDER BY id').rows;
  const result=execute('switch-release','dind',JSON.stringify(saved));
  assert.notEqual(result.status,0);
  assert.match(result.stderr,/fail_second_variant/);
  assert.deepEqual(db.query('SELECT * FROM pipeline_provider_environment ORDER BY id').rows,before);assert.equal(provider().config_revision,'2');
}));

test('concurrent configuration, identity or authorization edits prevent switch and automatic recovery',()=>fixture(({db,execute,journal})=>{
  const saved=journal();db.query("UPDATE pipeline_provider SET paused=TRUE,config_revision=3 WHERE id=1");
  assert.notEqual(execute('switch-release','dind',JSON.stringify(saved)).status,0);
  assert.notEqual(execute('restore-release','dind',JSON.stringify(saved)).status,0);
  db.query("UPDATE pipeline_provider SET config_revision=2;INSERT INTO pipeline_provider_label VALUES(1,'operator-added')");
  assert.notEqual(execute('switch-release','dind',JSON.stringify(saved)).status,0);
  assert.notEqual(execute('restore-release','dind',JSON.stringify(saved)).status,0);
}));

test('release verification requires every named binding and acknowledged readiness while paused',()=>fixture(({db,command,execute,journal})=>{
  const saved=journal();db.query('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');command('switch-release','dind',JSON.stringify(saved));
  db.query("UPDATE pipeline_provider SET observed_revision=3,applied_revision=3,control_status='applied',controller_id='new',controller_until_ms=$1 WHERE id=1", [Date.now()+60000]);
  db.query("INSERT INTO pipeline_worker(provider_id,worker_key,token_hash,state,applied_revision,last_seen_ms,idle_since_ms,environment_protocol,prepared_environments_json) VALUES(1,'docker-new','worker-private','ready',3,$1,0,2,$2)", [Date.now(),JSON.stringify(saved.after.environments.map(e=>e.id))]);
  command('verify-release','dind',JSON.stringify(saved),'old');
  db.query(`UPDATE pipeline_provider_environment SET environment_json=jsonb_set(environment_json::jsonb,'{image}',to_jsonb('stale:named'::text))::text WHERE name='ubuntu22' AND current_environment_id IS NULL`);
  assert.notEqual(execute('verify-release','dind',JSON.stringify(saved),'old').status,0,'correct default hid stale named environment');
}));

test('current profiles retain IDs and order while immutable history stays outside the cap',()=>{
  const db=new PostgresFixture(createTestDatabase());
  try {
    initializeSchema(db);
    db.query('CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(84);');
    db.query(`INSERT INTO pipeline_provider(id,name,token_hash) VALUES(1,'retained','private');
      INSERT INTO pipeline_provider_environment(id,provider_id,name,environment_json,labels_json,is_default,ordinal)
        VALUES (21,1,'first','{"name":"first","image":"old"}','[]',TRUE,0),
               (33,1,'second','{"name":"second","image":"fixed"}','[]',FALSE,1);
      SELECT setval(pg_get_serial_sequence('pipeline_provider_environment','id'),33);`);
    assert.deepEqual(db.query('SELECT id,ordinal FROM pipeline_provider_environment ORDER BY ordinal').rows.map(row=>({...row})),[{id:'21',ordinal:'0'},{id:'33',ordinal:'1'}]);
    const history="INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,current_environment_id) VALUES(1,'first','{}','[]',FALSE,21)";
    for(let index=0;index<20;index++)db.query(history);
    for(let index=2;index<8;index++)db.query("INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default) VALUES(1,$1,'{}','[]',FALSE)", ['current'+index]);
    assert.throws(()=>db.query("INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default) VALUES(1,'ninth','{}','[]',FALSE)"),/at most eight/);
    assert.throws(()=>db.query("UPDATE pipeline_provider_environment SET environment_json='{}' WHERE current_environment_id=21"),/immutable/);
    db.query('DELETE FROM pipeline_provider_environment WHERE id=21');
    assert.equal(db.query('SELECT COUNT(*)::int AS n FROM pipeline_provider_environment WHERE current_environment_id=21').rows[0].n,0,'deleted identity retained history execution');
    assert.equal(db.query('SELECT COUNT(*)::int AS n FROM pipeline_provider_environment').rows[0].n,7,
      'deleting a profile removed other current profiles');
  }finally{db.close();}
});

test('an explicit empty policy preserves every named binding and the legacy default',()=>fixture(({db,command,policy,journal,provider})=>{
  policy.environments=[];
  db.query('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');
  for(const named of [true,false]){
    if(!named)db.query('DELETE FROM pipeline_provider_environment WHERE provider_id=1');
    const before=db.query('SELECT * FROM pipeline_provider_environment WHERE provider_id=1 ORDER BY id').rows;
    command('switch-release','dind',JSON.stringify(journal()));
    assert.equal(provider().config_revision,'2');
    assert.equal(JSON.parse(provider().config_json).runner_image,'runner:old');
    assert.deepEqual(db.query('SELECT * FROM pipeline_provider_environment WHERE provider_id=1 ORDER BY id').rows,before);
  }
}));

test('pause-all waits for an in-flight claim and checks attempts after locking providers', async () => {
  const { spawn } = require('node:child_process');
  const { once } = require('node:events');
  const { setTimeout: delay } = require('node:timers/promises');
  const config = createTestDatabase();
  const db = new PostgresFixture(config);
  const env = { ...process.env, MOONHUB_POSTGRES_CONFIG: config };
  const script = 'deploy/production-provider-state.cjs';
  try {
    db.query(`CREATE TABLE moonhub_schema(version bigint PRIMARY KEY);
      INSERT INTO moonhub_schema VALUES(84);
      CREATE TABLE pipeline_provider(id bigint PRIMARY KEY, name text, paused boolean, revoked boolean, repository_scope text);
      INSERT INTO pipeline_provider VALUES(1,'linux',false,false,'all');
      CREATE TABLE pipeline_job_attempt(status text);`);
    db.query('BEGIN; SELECT id FROM pipeline_provider WHERE id=1 FOR UPDATE');
    const child = spawn(process.execPath, [script, 'pause-all', 'linux'], { env, timeout: 20000 });
    const closed = once(child, 'close');
    let journal = '', diagnostic = '';
    child.stdout.on('data', chunk => { journal += chunk; });
    child.stderr.on('data', chunk => { diagnostic += chunk; });
    const deadline = Date.now() + 15000;
    while (!db.query(`SELECT 1 FROM pg_locks
        WHERE NOT granted AND pg_backend_pid()=ANY(pg_blocking_pids(pid))`).rowCount) {
      assert.equal(child.exitCode, null, 'pause finished before the claim committed');
      assert.ok(Date.now() < deadline, 'pause never waited on the provider row');
      await delay(20);
    }
    db.query("INSERT INTO pipeline_job_attempt VALUES('leased'); COMMIT");
    assert.notEqual((await closed)[0], 0);
    assert.match(diagnostic, /active attempts/);
    assert.equal(journal, '');
    assert.equal(db.query('SELECT paused FROM pipeline_provider').rows[0].paused, false);

    db.query('DELETE FROM pipeline_job_attempt');
    db.query('BEGIN; SELECT pg_advisory_xact_lock(6430126808)');
    const pause = spawnSync(process.execPath, [script, 'pause-all', 'linux'], {env, timeout: 10000, encoding: 'utf8'});
    assert.equal(pause.status, 0, pause.stderr);
    assert.equal(JSON.parse(pause.stdout).providers.length, 1);
    db.query('ROLLBACK');
    db.query('UPDATE moonhub_schema SET version=82');
    const rejected = spawnSync(process.execPath, [script, 'pause-all', 'linux'], {env, encoding: 'utf8'});
    assert.notEqual(rejected.status, 0);
    assert.equal(rejected.stdout, '');
  } finally {
    db.close();
  }
});
