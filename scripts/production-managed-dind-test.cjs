const assert=require('node:assert/strict');
const {test}=require('node:test');
const fs=require('node:fs');
const os=require('node:os');
const path=require('node:path');
const {spawnSync}=require('node:child_process');
const { createTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');

function initializeSchema(db) {
  for (const file of ['schema.sql', 'objects.sql']) {
    db.exec(fs.readFileSync(path.resolve(__dirname, '../db/postgres', file), 'utf8'));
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
    db.exec(`INSERT INTO pipeline_provider(id,name,token_hash,mode,config_json,config_revision,environment_protocol,repository_scope) VALUES(1,'dind','private','docker','{"runner_image":"runner:old","memory_mib":"3584"}',2,2,'all'),(2,'unrelated','private2','docker','{}',1,1,'all');
      INSERT INTO pipeline_provider_label VALUES(1,'linux');`);
    const values=[definition('debian','debian-12'),definition('ubuntu22','ubuntu-22.04'),definition('ubuntu24','ubuntu-24.04'),definition('fixed','ubuntu-24.04','f')];
    const insert=db.prepare('INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,ordinal) VALUES(1,$1,$2,$3,$4,$5)');
    values.forEach((value,index)=>insert.run(value.name,JSON.stringify(value),JSON.stringify([value.name,value.selector,value.architecture]),index===0,index));
    const policy={format:1,provider:{id:'1',name:'dind'},environments:values.slice(0,3).map(({name,selector,architecture})=>({name,selector,architecture}))};
    const journal=()=>{
      const preflight=JSON.parse(command('preflight','dind',JSON.stringify(policy)));
      const release={format:1,source_sha:'b'.repeat(40),build_arguments:{},variants:values.slice(0,3).map(value=>({selector:value.selector,architecture:'x64',image:'registry.example/runner@sha256:'+'b'.repeat(64)}))};
      fs.writeFileSync(path.join(root,'preflight'),JSON.stringify(preflight));fs.writeFileSync(path.join(root,'release'),JSON.stringify(release));
      const result=spawnSync('python3',['deploy/production-dind-release.py','journal','--preflight',path.join(root,'preflight'),'--manifest',path.join(root,'release'),'--output',path.join(root,'journal')],{encoding:'utf8'});
      assert.equal(result.status,0,result.stderr);return JSON.parse(fs.readFileSync(path.join(root,'journal'),'utf8'));
    };
    const provider=()=>db.prepare('SELECT * FROM pipeline_provider WHERE id=1').get();
    run({db,command,execute,policy,journal,provider,values});
  }finally{db.close();fs.rmSync(root,{recursive:true,force:true});}
}

test('managed preflight requires explicit provider identity and matching x64 declarations',()=>fixture(({db,command,execute,policy})=>{
  const before=db.prepare('SELECT * FROM pipeline_provider ORDER BY id').all();
  assert.notEqual(execute('preflight','dind','null').status,0);
  assert.equal(JSON.parse(command('preflight','dind',JSON.stringify({...policy,environments:[]}))).managed.length,0);
  for(const invalid of [{...policy,provider:{id:'2',name:'dind'}},{...policy,provider:{id:'1',name:'other'}},{...policy,environments:[{name:'debian',selector:'ubuntu-24.04',architecture:'x64'}]},{...policy,environments:[policy.environments[0],policy.environments[0]]}])assert.notEqual(execute('preflight','dind',JSON.stringify(invalid)).status,0);
  db.exec(`UPDATE pipeline_provider_environment SET environment_json=jsonb_set(environment_json::jsonb,'{architecture}',to_jsonb('arm64'::text))::text WHERE name='debian'`);
  assert.notEqual(execute('preflight','dind',JSON.stringify({...policy,environments:[{name:'debian',selector:'debian-12',architecture:'arm64'}]})).status,0);
  assert.deepEqual(db.prepare('SELECT * FROM pipeline_provider ORDER BY id').all(),before,'read-only policy inspection mutated provider state');
}));

test('preflight refuses an incomplete schema even with no managed images',()=>fixture(({db,execute})=>{
  db.exec('ALTER TABLE pipeline_provider_repository RENAME TO missing_repository_grants');
  assert.notEqual(execute('preflight','dind',JSON.stringify({format:1,provider:{id:'1',name:'dind'},environments:[]})).status,0);
  db.exec('ALTER TABLE missing_repository_grants RENAME TO pipeline_provider_repository');
  db.exec('ALTER TABLE pipeline_provider_environment RENAME TO missing_environments');
  assert.notEqual(execute('inventory','dind').status,0);
}));

test('one transaction updates all managed variants and preserves fixed environments, IDs and authorization',()=>fixture(({db,command,journal,provider})=>{
  const saved=journal(),unrelated=db.prepare('SELECT * FROM pipeline_provider WHERE id=2').get();
  assert.notEqual(provider().paused,true);db.exec('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');
  const fixed=db.prepare("SELECT * FROM pipeline_provider_environment WHERE name='fixed'").get();
  command('switch-release','dind',JSON.stringify(saved));
  assert.equal(provider().config_revision,3);
  assert.deepEqual(JSON.parse(provider().config_json),{runner_image:saved.after.config.runner_image,memory_mib:'3584'});
  assert.equal(db.prepare('SELECT count(*) AS n FROM pipeline_provider_environment WHERE current_environment_id IS NOT NULL').get().n,3);
  const inventory=JSON.parse(command('inventory','dind'));
  assert.deepEqual(new Set(inventory.protected_images),new Set([saved.after.config.runner_image,JSON.parse(fixed.environment_json).image]));
  assert.deepEqual(db.prepare("SELECT * FROM pipeline_provider_environment WHERE name='fixed'").get(),fixed);
  assert.deepEqual(db.prepare('SELECT * FROM pipeline_provider WHERE id=2').get(),unrelated);
  const repeated=journal();command('switch-release','dind',JSON.stringify(repeated));assert.equal(provider().config_revision,3,'identical target advanced revision');
  command('restore-release','dind',JSON.stringify(saved));assert.equal(provider().config_revision,4);
  assert.equal(db.prepare('SELECT count(*) AS n FROM pipeline_provider_environment WHERE current_environment_id IS NOT NULL').get().n,6,'rollback lost candidate versions');
  command('restore-release','dind',JSON.stringify(saved));assert.equal(provider().config_revision,4,'recovery retry advanced revision');
  assert.equal(JSON.parse(provider().config_json).runner_image,'runner:old');
  assert.throws(()=>db.exec("UPDATE pipeline_provider_environment SET name='changed' WHERE current_environment_id IS NOT NULL"),/immutable/);
}));

test('failed update rolls back every binding and history insert',()=>fixture(({db,execute,journal,provider})=>{
  const saved=journal();db.exec(`UPDATE pipeline_provider SET paused=TRUE WHERE id=1;
    ALTER TABLE pipeline_provider_environment ADD CONSTRAINT fail_second_variant
      CHECK (name <> 'ubuntu22' OR current_environment_id IS NOT NULL) NOT VALID;`);
  const before=db.prepare('SELECT * FROM pipeline_provider_environment ORDER BY id').all();
  const result=execute('switch-release','dind',JSON.stringify(saved));
  assert.notEqual(result.status,0);
  assert.match(result.stderr,/fail_second_variant/);
  assert.deepEqual(db.prepare('SELECT * FROM pipeline_provider_environment ORDER BY id').all(),before);assert.equal(provider().config_revision,2);
}));

test('concurrent configuration, identity or authorization edits prevent switch and automatic recovery',()=>fixture(({db,execute,journal})=>{
  const saved=journal();db.exec("UPDATE pipeline_provider SET paused=TRUE,config_revision=3 WHERE id=1");
  assert.notEqual(execute('switch-release','dind',JSON.stringify(saved)).status,0);
  assert.notEqual(execute('restore-release','dind',JSON.stringify(saved)).status,0);
  db.exec("UPDATE pipeline_provider SET config_revision=2;INSERT INTO pipeline_provider_label VALUES(1,'operator-added')");
  assert.notEqual(execute('switch-release','dind',JSON.stringify(saved)).status,0);
  assert.notEqual(execute('restore-release','dind',JSON.stringify(saved)).status,0);
}));

test('release verification requires every named binding and acknowledged readiness while paused',()=>fixture(({db,command,execute,journal})=>{
  const saved=journal();db.exec('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');command('switch-release','dind',JSON.stringify(saved));
  db.prepare("UPDATE pipeline_provider SET observed_revision=3,applied_revision=3,control_status='applied',controller_id='new',controller_until_ms=$1 WHERE id=1").run(Date.now()+60000);
  db.prepare("INSERT INTO pipeline_worker(provider_id,worker_key,token_hash,state,applied_revision,last_seen_ms,idle_since_ms,environment_protocol,prepared_environments_json) VALUES(1,'docker-new','worker-private','ready',3,$1,0,2,$2)").run(Date.now(),JSON.stringify(saved.after.environments.map(e=>e.id)));
  command('verify-release','dind',JSON.stringify(saved),'old');
  db.exec(`UPDATE pipeline_provider_environment SET environment_json=jsonb_set(environment_json::jsonb,'{image}',to_jsonb('stale:named'::text))::text WHERE name='ubuntu22' AND current_environment_id IS NULL`);
  assert.notEqual(execute('verify-release','dind',JSON.stringify(saved),'old').status,0,'correct default hid stale named environment');
}));

test('current profiles retain IDs and order while immutable history stays outside the cap',()=>{
  const db=new PostgresFixture(createTestDatabase());
  try {
    initializeSchema(db);
    db.exec(`INSERT INTO pipeline_provider(id,name,token_hash) VALUES(1,'retained','private');
      INSERT INTO pipeline_provider_environment(id,provider_id,name,environment_json,labels_json,is_default,ordinal)
        VALUES (21,1,'first','{"name":"first","image":"old"}','[]',TRUE,0),
               (33,1,'second','{"name":"second","image":"fixed"}','[]',FALSE,1);
      SELECT setval(pg_get_serial_sequence('pipeline_provider_environment','id'),33);`);
    assert.deepEqual(db.prepare('SELECT id,ordinal FROM pipeline_provider_environment ORDER BY ordinal').all().map(row=>({...row})),[{id:21,ordinal:0},{id:33,ordinal:1}]);
    const history=db.prepare("INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default,current_environment_id) VALUES(1,'first','{}','[]',FALSE,21)");
    for(let index=0;index<20;index++)history.run();
    for(let index=2;index<8;index++)db.prepare("INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default) VALUES(1,$1,'{}','[]',FALSE)").run('current'+index);
    assert.throws(()=>db.exec("INSERT INTO pipeline_provider_environment(provider_id,name,environment_json,labels_json,is_default) VALUES(1,'ninth','{}','[]',FALSE)"),/at most eight/);
    assert.throws(()=>db.exec("UPDATE pipeline_provider_environment SET environment_json='{}' WHERE current_environment_id=21"),/immutable/);
    db.exec('DELETE FROM pipeline_provider_environment WHERE id=21');
    assert.equal(db.prepare('SELECT count(*) AS n FROM pipeline_provider_environment WHERE current_environment_id=21').get().n,0,'deleted identity retained history execution');
    assert.equal(db.prepare('SELECT count(*) AS n FROM pipeline_provider_environment').get().n,7,
      'deleting a profile removed other current profiles');
  }finally{db.close();}
});

test('an explicit empty policy preserves every named binding and the legacy default',()=>fixture(({db,command,policy,journal,provider})=>{
  policy.environments=[];
  db.exec('UPDATE pipeline_provider SET paused=TRUE WHERE id=1');
  for(const named of [true,false]){
    if(!named)db.exec('DELETE FROM pipeline_provider_environment WHERE provider_id=1');
    const before=db.prepare('SELECT * FROM pipeline_provider_environment WHERE provider_id=1 ORDER BY id').all();
    command('switch-release','dind',JSON.stringify(journal()));
    assert.equal(provider().config_revision,2);
    assert.equal(JSON.parse(provider().config_json).runner_image,'runner:old');
    assert.deepEqual(db.prepare('SELECT * FROM pipeline_provider_environment WHERE provider_id=1 ORDER BY id').all(),before);
  }
}));
