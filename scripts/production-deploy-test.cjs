const assert = require('node:assert/strict');
const { commandIndex } = require('./fixtures/command-index.cjs');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const {spawnSync} = require('node:child_process');
const { createTestDatabase, PostgresFixture } = require('./fixtures/postgres.cjs');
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
  assert.notEqual(probe(config).status, 0, 'schema 84 passed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=86');
  assert.equal(probe(config).status, 0, 'schema 86 failed upgrade preflight');
  db.query('UPDATE moonhub_schema SET version=87');
  assert.notEqual(probe(config).status, 0, 'unsupported version passed upgrade preflight');
  db.query(`UPDATE moonhub_schema SET version=85; CREATE TABLE pipeline_job_attempt(status TEXT);
    CREATE TABLE pipeline_worker(state TEXT, provider_id BIGINT);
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
  db.query("UPDATE pipeline_provider SET applied_revision=2; INSERT INTO pipeline_provider VALUES(2,'dind','all',false,false,'docker',1,1); INSERT INTO pipeline_worker VALUES('ready',2)");
  assert.notEqual(check('asg',true).status,0,'another provider can claim');
  const allPaused = providerState('pause-all','asg');
  assert.equal(allPaused.status,0,allPaused.stderr);
  const allJournal = JSON.parse(allPaused.stdout);
  db.query('UPDATE moonhub_schema SET version=86');
  assert.deepEqual(allJournal.providers,[{id:'1',name:'asg',paused:1},{id:'2',name:'dind',paused:0}]);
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
  db.query("UPDATE pipeline_provider SET name='dind' WHERE id=2");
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
  db.close();
  const unit = spawnSync('python3', ['-c', `
import importlib.util
s = importlib.util.spec_from_file_location('unit', 'deploy/controller-unit.py')
m = importlib.util.module_from_spec(s); s.loader.exec_module(m)
assert m.unit_quote('a %b $c') == '"a %%b $$c"'
try: m.unit_quote('bad' + chr(10) + 'ExecStart=evil')
except ValueError: pass
else: raise AssertionError('newline injection')
e = dict(MOONHUB_SERVER='https://example.invalid', MOONHUB_REGISTRATION_TOKEN_FILE='/private/token', MOONHUB_CONTROLLER_STATE_DIR='/private/state', MOONHUB_AWS_REGION='us-west-2', MOONHUB_ASG='on', MOONHUB_LAUNCH_TEMPLATE='lt-test', MOONHUB_INSTANCE_TYPES='m6a.large', MOONHUB_PARAMETER_PREFIX='/moonhub-runner/test', MOONHUB_ASG_RUNNER_IMAGE='ci-runner:commit')
u = m.render(e)
assert 'RestartSec=65' in u and 'ReadWritePaths="/private/state"' in u
assert '"--linux-ci"' in u and '"--runner-image" "ci-runner:commit"' in u
assert '--spot-asg' not in u
assert m.equivalent(u, u.replace('ci-runner:commit','ci-runner:new-commit'))
assert not m.equivalent(u, u.replace('lt-test','lt-other'))
assert not m.equivalent(u, u.replace('MemoryMax=256M','MemoryMax=512M'))
assert not m.equivalent('unrecognized', 'unrecognized')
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
  for (const name of ['build-production-images.sh','postgres-client.cjs','production-provider-state.cjs','production-readiness.cjs','controller-unit.py','production-dind-state.cjs','production-dind.sh','production-dind-release.py']) {
    fs.writeFileSync(path.join(fixture,'deploy',name),fs.readFileSync('deploy/'+name,'utf8').replaceAll('/etc/systemd/system/',installed+'/'));
  }
  fs.mkdirSync(path.join(fixture,'scripts'),{recursive:true});
  fs.writeFileSync(path.join(fixture,'scripts/managed-image-acceptance.py'),"import os,json,sys\nwith open(os.environ['TEST_LOG'],'a') as output: output.write(json.dumps(['image-acceptance',*sys.argv[1:]])+'\\n')\n");
  // The policy helper is exercised against a stateful Docker fixture separately.
  // Keep this integration fixture focused on upgrade ordering and failure recovery.
  fs.writeFileSync(path.join(fixture,'deploy/production-dind-images.py'),`import os, sys, json
from pathlib import Path
with open(os.environ['TEST_LOG'], 'a') as output:
    output.write(json.dumps(['dind-images', *sys.argv[1:]]) + '\\n')
if os.environ.get('TEST_DIND_SPACE_FAIL') == '1' and sys.argv[1] == 'prepare':
    sys.exit('Insufficient DinD import/task headroom')
if sys.argv[1] == 'prune':
    state = Path(sys.argv[sys.argv.index('--current-release')+1]).parent
    assert not (state / 'pending-release.json').exists(), 'pruned before completing recovery transaction'
    assert (state / 'current-release.json').exists(), 'pruned before recording verified release'
    assert sys.argv[sys.argv.index('--startup')+1] == json.loads((state / 'current-release.json').read_text())['after']['config']['runner_image']
`);
  fs.writeFileSync(path.join(fixture,'deploy/deploy.sh'),`#!${process.execPath}
const fs=require('node:fs'),{PostgresFixture}=require(${postgresFixture});
if(process.argv[2]==='status')process.exit(0);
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
MOONHUB_ECR_REPOSITORY=123456789012.dkr.ecr.us-west-2.amazonaws.com/runner
`);
  fs.writeFileSync(path.join(fixture,'private-secret'),'must not enter build');
  const log=path.join(root,'commands.jsonl'), marker=path.join(root,'built');
  fs.writeFileSync(path.join(root,'bin/docker'),`#!${process.execPath}
const fs=require('node:fs'),path=require('node:path'),assert=require('node:assert/strict'),{spawnSync}=require('node:child_process');
let a=process.argv.slice(2);fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(a)+String.fromCharCode(10));
const fingerprint=require('node:crypto').createHash('sha256').update(JSON.stringify({MOONBIT_VERSION:'1.0.0-rc3+c5cfbd2c0',MOONHUB_USE_CN_MIRRORS:'0'}).replaceAll(':',': ').replaceAll(',',', ')).digest('hex');
const image=ref=>({Id:'sha256:'+'d'.repeat(64),Architecture:'amd64',Os:'linux',RepoTags:[ref],RepoDigests:['123456789012.dkr.ecr.us-west-2.amazonaws.com/runner@sha256:'+(process.env.TEST_DIND_DIGEST||'e').repeat(64)],Config:{Labels:{'org.opencontainers.image.revision':process.env.TEST_REVISION,'io.moonhub.build.arguments':fingerprint,'io.moonhub.build.arguments.json':JSON.stringify({MOONBIT_VERSION:'1.0.0-rc3+c5cfbd2c0',MOONHUB_USE_CN_MIRRORS:'0'}),'io.moonhub.runner.environment':ref.includes('ubuntu-22.04')||ref.endsWith('2'.repeat(64))?'ubuntu-22.04':ref.includes('ubuntu-24.04')||ref.endsWith('4'.repeat(64))?'ubuntu-24.04':'debian-12'}}});
const checksums=()=>console.log(require('node:crypto').createHash('sha256').update(process.env.TEST_IMAGE_CONTROLLER||process.env.TEST_CONTROLLER||'controller').digest('hex')+'  /usr/local/bin/moonhub-runner'+String.fromCharCode(10)+'f'.repeat(64)+'  /usr/local/bin/moonhub-runner-step');
const pulledFile=process.env.TEST_BUILT+'-pulled';
const pulled=()=>fs.existsSync(pulledFile)?JSON.parse(fs.readFileSync(pulledFile)):[];
if(a[0]==='--config'){
 if(a[2]==='login'){fs.readFileSync(0);process.exit(0);}
 a=a.slice(2);
}
if(a.includes('pull')){
 if(a.at(-1).includes('/web@') && process.env.TEST_PULL_FAIL==='1')process.exit(1);
 fs.writeFileSync(pulledFile,JSON.stringify([...pulled(),a.at(-1)]));process.exit(0);
}
if(a[0]==='-H'){
 a=a.slice(2);
 if(a[0]==='load')fs.readFileSync(0);
 else if(a[0]==='image'){
  const ref=a.at(-1);
  if(process.env.TEST_DIND_NO_CACHE==='1' && !pulled().includes(ref))process.exit(1);
  const data=image(ref);
  if(ref.includes('@sha256:'))data.RepoDigests=[ref];
  if(process.env.TEST_DIND_IMAGE_MISMATCH==='1')data.Config.Labels['org.opencontainers.image.revision']='old-release';
  console.log(JSON.stringify([data]));
 }
 else if(a[0]==='run')checksums();
 else if(a[0]==='ps' && process.env.TEST_DIND_BUSY==='1')console.log('task-container');
 process.exit(0);
}
if(a[0]==='image'){
 const ref=a.at(-1);
 if(ref.includes('@sha256:') && !pulled().includes(ref) && process.env.TEST_HOST_CACHED!=='1')process.exit(1);
 if(!ref.includes('@sha256:') && !fs.existsSync(process.env.TEST_BUILT))process.exit(1);
 const data=image(ref);
 if(ref.includes('/moonhub-release/') && process.env.TEST_RELEASE_MISMATCH==='1')data.Config.Labels['org.opencontainers.image.revision']='wrong-revision';
 if(ref.includes('/moonhub-release/web@') && process.env.TEST_ARGS_MISMATCH==='1')data.Config.Labels['io.moonhub.build.arguments']='invalid';
 if(a.includes('-f'))console.log(a.some(value=>value.includes('io.moonhub.build.arguments'))?fingerprint:process.env.TEST_REVISION);
 else console.log(JSON.stringify([data]));
}
else if(a[0]==='run' && a.includes('sha256sum'))checksums();
else if(a[0]==='info')console.log('linux/x86_64');
else if(a[0]==='inspect')process.exit(1);
else if(a[0]==='create')console.log('controller-extract');
else if(a[0]==='cp'){fs.writeFileSync(a[2],process.env.TEST_CONTROLLER || 'controller');}
else if(a[0]==='login'){fs.readFileSync(0);}
else if(a[0]==='push') {
 if(process.env.TEST_DIND_UNIT_EDIT==='1')fs.appendFileSync(process.env.TEST_DIND_UNIT,'# operator changed unit'+String.fromCharCode(10));
 if(process.env.TEST_DIND_BINARY_EDIT==='1')fs.appendFileSync(process.env.TEST_DIND_BINARY,'operator changed binary');
}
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
 const expectedTargets = process.env.MOONHUB_BUILD_RUNNER_IMAGE === '0' ? ['web'] : ['web','controller','runner'];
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
  upgradeDb.query(`CREATE TABLE moonhub_schema(version bigint PRIMARY KEY); INSERT INTO moonhub_schema VALUES(85); CREATE TABLE pipeline_job_attempt(status TEXT);
    CREATE TABLE pipeline_worker(state TEXT,provider_id BIGINT);
    CREATE TABLE pipeline_provider(id BIGINT PRIMARY KEY,name TEXT,repository_scope TEXT,revoked BOOLEAN,paused BOOLEAN,mode TEXT,config_revision BIGINT,applied_revision BIGINT);
    INSERT INTO pipeline_provider VALUES(1,'asg','all',false,false,'asg',1,1),(2,'dind','all',false,false,'docker',1,1);
    INSERT INTO pipeline_worker VALUES('ready',1),('ready',2);`);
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
    MOONHUB_AWS_REGION:'us-west-2',MOONHUB_ASG:'on',MOONHUB_SPOT_ASG:'spot',
    MOONHUB_LAUNCH_TEMPLATE:'lt-test',MOONHUB_INSTANCE_TYPES:'m6a.large',MOONHUB_PARAMETER_PREFIX:'/moonhub-runner/test',
    MOONHUB_ASG_RUNNER_IMAGE:'ci-runner:commit',MOONHUB_PRODUCTION_DRAIN_TIMEOUT:'0'};
  const rendered=spawnSync('python3',['deploy/controller-unit.py'],{env:upgradeEnv,encoding:'utf8'});
  assert.equal(rendered.status,0,rendered.stderr);fs.writeFileSync(installedUnit,rendered.stdout);
  fs.writeFileSync(path.join(root,'bin/systemctl'),`#!${process.execPath}
const fs=require('node:fs'),{PostgresFixture}=require(${postgresFixture}),a=process.argv.slice(2);
fs.appendFileSync(process.env.TEST_LOG,JSON.stringify(['systemctl',...a])+String.fromCharCode(10));
if(a[0]==='cat' && a[1]==='moonhub-dind-controller.service')process.exit(fs.existsSync(process.env.TEST_DIND_UNIT||'/absent-unit')?0:1);
if(a.includes('DropInPaths'))process.exit(0);
if(a.includes('moonhub-dind-controller.service')){
 if(a[0]==='start'){
  if(process.env.TEST_DIND_INTERRUPT==='1'){process.kill(process.ppid,'SIGKILL');process.exit(0);}
  const db=new PostgresFixture(process.env.MOONHUB_POSTGRES_CONFIG);
  if(process.env.TEST_DIND_NOT_READY!=='1'){
   const p=db.query("SELECT * FROM pipeline_provider WHERE name='dind'").rows[0];
   const owner='controller-'+process.pid;
   db.query("UPDATE pipeline_provider SET observed_revision=config_revision,applied_revision=config_revision,control_status='applied',controller_id=$1,controller_until_ms=$2 WHERE id=$3", [owner,Date.now()+60000,p.id]);
   db.query("INSERT INTO pipeline_worker(state,provider_id,worker_key,applied_revision,draining,last_seen_ms) VALUES($1,$2,$3,$4,false,$5)", ['ready',p.id,'docker-'+owner,p.config_revision,Date.now()]);
   const ids=db.query('SELECT id FROM pipeline_provider_environment WHERE provider_id=$1 AND current_environment_id IS NULL ORDER BY ordinal', [p.id]).rows.map(row=>String(row.id));
   db.query('UPDATE pipeline_worker SET prepared_environments_json=$1 WHERE worker_key=$2', [JSON.stringify(ids),'docker-'+owner]);
  }
  db.close();
 }
 process.exit(0);
}
if(a[0]==='show')console.log(fs.existsSync(process.env.TEST_SERVICE_STATE)?fs.readFileSync(process.env.TEST_SERVICE_STATE,'utf8'):'inactive');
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
 if(tag.endsWith('-ubuntu-22.04')){console.log('sha256:'+'2'.repeat(64));process.exit(0);}
 if(tag.endsWith('-ubuntu-24.04')){console.log('sha256:'+'4'.repeat(64));process.exit(0);}
 const digests=tag.endsWith('-345-1')?{web:'d',runner:'e',controller:'f'}:{web:'a',runner:'b',controller:'c'};
 console.log('sha256:'+digests[role].repeat(64));
}
else if(a[0]==='ecr')console.log('fake-registry-password');
else if(a[0]==='autoscaling'){
 console.log(JSON.stringify({AutoScalingGroups:['on','spot'].map(name=>({AutoScalingGroupName:name,DesiredCapacity:process.env.TEST_ASG_BUSY==='1'?1:0,Instances:process.env.TEST_ASG_BUSY==='1'?[{InstanceId:'idle'}]:[]}))}));
}
`,{mode:0o755});
  function runUpgrade(extra={}, args=[]) {
    fs.writeFileSync(log,'');
    fs.rmSync(marker+'-pulled',{force:true});
    if(extra.TEST_SERVICE_INACTIVE==='1')fs.rmSync(serviceState,{force:true});
    else fs.writeFileSync(serviceState,extra.TEST_SERVICE_ACTIVATING==='1'?'activating':'active');
    const result=spawnSync('bash',['deploy/production.sh','upgrade',...args],{cwd:fixture,env:{...upgradeEnv,...extra},encoding:'utf8',timeout:30000});
    return {...result,calls:fs.readFileSync(log,'utf8').trim().split(String.fromCharCode(10)).filter(Boolean).map(JSON.parse)};
  }
  const paused=()=>upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=1').rows[0].paused;
  let upgraded=runUpgrade({TEST_ASG_BUSY:'1'});
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(paused(),false,'successful upgrade left provider paused');
  assert.ok(upgraded.calls.some(a=>a[0]==='web-upgrade'));
  const preflightIndex=commandIndex(upgraded.calls, a=>a[0]==='upgrade-preflight');
  const pauseIndex=commandIndex(upgraded.calls, a=>a.includes('pause-all'));
  assert.ok(preflightIndex < pauseIndex);
  const rejectedUpgrade=runUpgrade({TEST_PREFLIGHT_FAIL:'1'});
  assert.notEqual(rejectedUpgrade.status,0);
  assert.ok(!rejectedUpgrade.calls.some(a=>a.includes('pause-all')||a[0]==='web-upgrade'||(a[0]==='systemctl'&&a[1]==='stop')),
    'failed upgrade preflight interrupted production');
  assert.ok(!upgraded.calls.some(a=>a[0]==='aws'&&a[1]==='autoscaling'),'unchanged controller required zero ASGs');
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false,'secondary provider left paused');
  assert.ok(pauseIndex>commandIndex(upgraded.calls, a=>a[0]==='push'),'paused claims during image publication');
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
  const pulled = runUpgrade(releaseEnv, ['123-2']);
  assert.equal(pulled.status,0,pulled.stderr);
  const lookups = pulled.calls.filter(a=>a.includes('describe-images'));
  assert.equal(lookups.length,3);
  assert.ok(lookups.every(a=>a.includes('imageTag='+revision+'-123-2')));
  assert.equal(pulled.calls.filter(a=>a.includes('pull')).length,3);
  assert.ok(pulled.calls.every((a,i)=>!a.includes('pull') || (a.at(-1).includes('@sha256:') && i<commandIndex(pulled.calls, a=>a.includes('pause-all')))));
  assert.ok(!pulled.calls.some(a=>a[0]==='buildx'||a[0]==='push'));
  assert.deepEqual(pulled.calls.filter(a=>a[0]==='tag').map(a=>a.at(-1)),
    ['moonhub','moonhub-runner','moonhub-controller'].map(repo=>repo+':'+short+'-ci-123-2'));
  const pinned = JSON.parse(fs.readFileSync(receipt,'utf8'));
  for(const invalid of [{...pinned,tag:revision+'-different-batch'},{...pinned,environment_digests:{'debian-12':'sha256:'+'f'.repeat(64)}}]){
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
  assert.deepEqual(retry.calls.filter(a=>a.includes('pull')).map(a=>a.at(-1).split('@')[1]),['web','runner','controller'].map(name=>pinned.digests[name]));
  const missingBatch = runUpgrade(releaseEnv, ['999-1']);
  assert.notEqual(missingBatch.status,0);
  assert.ok(!missingBatch.calls.some(a=>a.includes('pause-all') || a[0]==='tag'));
  const newBatch = runUpgrade(releaseEnv, ['345-1']);
  assert.equal(newBatch.status,0,newBatch.stderr);
  assert.equal(newBatch.calls.filter(a=>a.includes('describe-images')&&a.includes('imageTag='+revision+'-345-1')).length,3);
  assert.deepEqual(newBatch.calls.filter(a=>a.includes('pull')).map(a=>a.at(-1).split('@')[1]),
    ['d','e','f'].map(digit=>'sha256:'+digit.repeat(64)));
  assert.deepEqual(JSON.parse(fs.readFileSync(receipt,'utf8')),pinned);
  const fallback = runUpgrade(releaseEnv);
  assert.equal(fallback.status,0,fallback.stderr);
  assert.ok(fallback.calls.some(a=>a[0]==='tag'&&a[1]==='moonhub-runner:'+short&&a[2].endsWith('/runner:'+short)));
  assert.ok(fs.existsSync(serviceState));
  upgradeDb.query("UPDATE pipeline_provider SET revoked=true WHERE id=1");
  const applicationRelease = runUpgrade({ ...releaseEnv, MOONHUB_SKIP_DIND_UPDATE: '1' }, ['123-2']);
  assert.equal(applicationRelease.status,0,applicationRelease.stderr);
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='tag'&&a.at(-1).includes('/runner:')),
    'application release tagged a runner image for ECR');
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='aws'&&a[1]==='ecr'&&a[2]==='describe-images'&&a.includes('--repository-name')&&a[a.indexOf('--repository-name')+1].endsWith('/runner')),
    'application release resolved a runner image release digest');
  assert.deepEqual(applicationRelease.calls.filter(a=>a[0]==='tag').map(a=>a.at(-1)), ['moonhub:'+short+'-ci-123-2']);
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='create'||a[0]==='cp'||a[0]==='systemctl'&&['stop','restart'].includes(a[1])&&a[2]==='moonhub-runner-controller.service'),
    'application release replaced the installed runner controller');
  assert.equal(fs.readFileSync(installedBinary,'utf8'),'controller','application release changed the controller binary');
  assert.ok(!applicationRelease.calls.some(a=>a[0]==='dind-images'&&['prepare','prune'].includes(a[1])||
    a[0]==='systemctl'&&['stop','start','restart'].includes(a[1])&&a[2]==='moonhub-dind-controller.service'),
    'application release switched the production DinD controller');
  upgradeDb.query("UPDATE pipeline_provider SET revoked=false WHERE id=1");
  upgraded=runUpgrade({TEST_SERVICE_INACTIVE:'1'});
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.ok(fs.existsSync(serviceState),'successful upgrade left controller stopped');
  upgradeDb.query('UPDATE pipeline_provider SET paused=true');
  upgraded=runUpgrade();assert.equal(upgraded.status,0,upgraded.stderr);assert.equal(paused(),true,'upgrade resumed an operator-paused provider');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false');
  upgraded=runUpgrade({TEST_WEB_FAIL:'1'});
  assert.notEqual(upgraded.status,0);assert.equal(paused(),false,'Web switch failure left provider paused');
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused,false,'failed switch left Docker paused');
  assert.ok(fs.existsSync(serviceState),'failure did not restart controller');
  upgradeDb.query("INSERT INTO pipeline_job_attempt VALUES('running')");
  upgraded=runUpgrade({TEST_SERVICE_ACTIVATING:'1'});assert.notEqual(upgraded.status,0);assert.equal(paused(),false);
  assert.equal(fs.readFileSync(serviceState,'utf8'),'active','failed upgrade cancelled the controller restart timer');
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'));
  upgradeDb.query("DELETE FROM pipeline_job_attempt; UPDATE pipeline_worker SET state='busy' WHERE provider_id=2");
  upgraded=runUpgrade();assert.notEqual(upgraded.status,0);assert.equal(paused(),false);
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'),'switched while Docker cleanup was busy');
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
  // Reproduce the production layout: an independently installed Docker controller
  // and an enrolled provider whose saved image overrides startup defaults.
  upgradeDb.query(`ALTER TABLE pipeline_job_attempt ADD COLUMN provider_id BIGINT;
    ALTER TABLE pipeline_provider ADD COLUMN config_json TEXT;
    ALTER TABLE pipeline_provider ADD COLUMN observed_revision BIGINT DEFAULT 1;
    ALTER TABLE pipeline_provider ADD COLUMN controller_id TEXT DEFAULT 'previous-controller';
    ALTER TABLE pipeline_provider ADD COLUMN controller_until_ms BIGINT DEFAULT 0;
    ALTER TABLE pipeline_provider ADD COLUMN control_status TEXT DEFAULT 'applied';
    ALTER TABLE pipeline_worker ADD COLUMN worker_key TEXT;
    ALTER TABLE pipeline_worker ADD COLUMN applied_revision BIGINT DEFAULT 1;
    ALTER TABLE pipeline_worker ADD COLUMN draining BOOLEAN DEFAULT false;
    ALTER TABLE pipeline_worker ADD COLUMN last_seen_ms BIGINT DEFAULT 0;
    ALTER TABLE pipeline_worker ADD COLUMN environment_protocol BIGINT DEFAULT 2;
    ALTER TABLE pipeline_worker ADD COLUMN prepared_environments_json TEXT DEFAULT '[]';
    ALTER TABLE pipeline_provider ADD COLUMN environment_protocol BIGINT DEFAULT 2;
    CREATE TABLE pipeline_provider_label(provider_id BIGINT,label TEXT);
    CREATE TABLE pipeline_provider_repository(provider_id BIGINT,repository_id BIGINT);
    CREATE TABLE pipeline_runner_group_provider(group_id BIGINT,provider_id BIGINT);
    CREATE TABLE pipeline_provider_environment(id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,provider_id BIGINT,name TEXT,environment_json TEXT,labels_json TEXT,is_default BOOLEAN,ordinal BIGINT,current_environment_id BIGINT,release_json TEXT);
    UPDATE pipeline_provider SET config_json='{"runner_image":"moonhub-runner:old","cpus":"2","memory_mib":"3584"}',paused=false;
    UPDATE pipeline_worker SET state='ready' WHERE provider_id=2;`);
  const dindDirectory=path.join(root,'dind');fs.mkdirSync(dindDirectory);
  const dindBinary=path.join(dindDirectory,'moonhub-runner');
  const dindState=path.join(dindDirectory,'state');fs.mkdirSync(dindState);
  fs.writeFileSync(path.join(dindState,'provider-token'),'preserved-private-state');
  const dindUnit=path.join(installed,'moonhub-dind-controller.service');
  const originalDindUnit=`[Service]\nExecStart=${dindBinary} run --server https://example.invalid --name dind --mode docker --state-dir ${dindState} --workspace-root ${dindDirectory}/workspace --docker-host unix:///dedicated/docker.sock --runner-image moonhub-runner:old\nMemoryMax=256M\nCPUQuota=25%\n`;
  fs.writeFileSync(dindUnit,originalDindUnit);fs.writeFileSync(dindBinary,'stale-controller');
  const dindEnv={TEST_DIND_UNIT:dindUnit,MOONHUB_DIND_START_TIMEOUT:'0',TEST_CONTROLLER:'changed'};
  const dindPaused=()=>upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=2').rows[0].paused;
  upgraded=runUpgrade({...dindEnv,TEST_DIND_SPACE_FAIL:'1'});
  assert.notEqual(upgraded.status,0,'insufficient DinD headroom reached the switch');
  assert.ok(!upgraded.calls.some(a=>a.includes('load') || a.includes('pause-all') || a[0]==='web-upgrade'));
  assert.equal(dindPaused(),false);
  upgraded=runUpgrade({...dindEnv,TEST_DIND_IMAGE_MISMATCH:'1'});
  assert.notEqual(upgraded.status,0,'loaded an image from another release');
  assert.ok(!upgraded.calls.some(a=>a.includes('pause-all')),'bad image paused production');
  assert.equal(dindPaused(),false);
  upgraded=runUpgrade({...dindEnv,TEST_DIND_UNIT_EDIT:'1'});
  assert.notEqual(upgraded.status,0,'overwrote a controller unit changed during publication');
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'));
  assert.equal(dindPaused(),true,'bootstrap conflict resumed DinD claims');
  fs.writeFileSync(dindUnit,originalDindUnit);
  upgradeDb.query('UPDATE pipeline_provider SET paused=false WHERE id=2');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_BUSY:'1'});
  assert.notEqual(upgraded.status,0,'retired a worker with a remaining task container');
  assert.ok(!upgraded.calls.some(a=>a[0]==='web-upgrade'));
  assert.equal(dindPaused(),true,'failed replacement left the old controller able to claim');
  assert.equal(paused(),false,'Docker failure changed ASG pause state');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false WHERE id=2');
  upgraded=runUpgrade(dindEnv);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.deepEqual(upgraded.calls.find(a=>a.includes('pause-all')).slice(-2), ['dind','2']);
  assert.equal(fs.readFileSync(dindBinary,'utf8'),'changed','independent controller was skipped');
  assert.match(fs.readFileSync(dindUnit,'utf8'),/@sha256:/);
  assert.ok(fs.readFileSync(dindUnit,'utf8').includes('MemoryMax=256M\nCPUQuota=25%'));
  assert.equal(fs.readFileSync(path.join(dindState,'provider-token'),'utf8'),'preserved-private-state');
  const dindConfig=JSON.parse(upgradeDb.query('SELECT config_json FROM pipeline_provider WHERE id=2').rows[0].config_json);
  assert.deepEqual(dindConfig,{runner_image:'123456789012.dkr.ecr.us-west-2.amazonaws.com/runner@sha256:'+'e'.repeat(64),cpus:'2',memory_mib:'3584'});
  assert.equal(dindPaused(),false);
  assert.ok(commandIndex(upgraded.calls, a=>a[0]==='dind-images' && a[1]==='prepare')<commandIndex(upgraded.calls, a=>a.includes('pause-all')));
  assert.ok(!upgraded.calls.some(a=>a.includes('load')),'reimported the already verified target image');
  assert.ok(fs.existsSync(path.join(dindState,'current-release.json')));
  assert.ok(!fs.existsSync(path.join(dindState,'pending-release.json')));
  assert.ok(commandIndex(upgraded.calls, a=>a[0]==='systemctl'&&a[1]==='stop'&&a[2]==='moonhub-dind-controller.service')<commandIndex(upgraded.calls, a=>a.includes('retire')));
  assert.ok(commandIndex(upgraded.calls, a=>a.includes('restore'))>commandIndex(upgraded.calls, a=>a[0]==='systemctl'&&a[1]==='start'&&a[2]==='moonhub-dind-controller.service'));
  assert.ok(commandIndex(upgraded.calls, a=>a[0]==='dind-images' && a[1]==='prune')>commandIndex(upgraded.calls, a=>a.includes('restore')));
  assert.doesNotMatch(upgraded.stderr,/DinD old-image pruning failed/);
  const dindJournals=fs.readdirSync(upgradeEnv.MOONHUB_BACKUP_DIR).map(n=>path.join(upgradeEnv.MOONHUB_BACKUP_DIR,n,'dind','journal.json')).filter(p=>fs.existsSync(p));
  assert.equal(JSON.parse(fs.readFileSync(dindJournals[0],'utf8')).before.config.runner_image,'moonhub-runner:old');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_NOT_READY:'1'});
  assert.notEqual(upgraded.status,0,'reported success before the replacement controller acknowledged its release');
  assert.ok(!upgraded.calls.some(a=>a[0]==='dind-images' && a[1]==='prune'),'failed verification advanced image retention');
  assert.equal(dindPaused(),true);
  assert.match(upgraded.stderr,/recovery backup:/);
  // A retry must use the interrupted release's identity even during EXIT cleanup.
  const pending = path.join(dindState,'pending-release.json');
  const pointer = fs.readFileSync(pending,'utf8');
  upgradeDb.query(`UPDATE pipeline_provider SET revoked=true WHERE id=2;
    INSERT INTO pipeline_provider(id,name,repository_scope,revoked,paused,mode,config_json)
      VALUES(9007199254740993,'dind','all',false,false,'docker','{}')`);
  upgraded=runUpgrade(dindEnv);
  assert.notEqual(upgraded.status,0);
  assert.match(upgraded.stderr,/refusing pause-recovery/);
  assert.match(upgraded.stderr,/refusing pause$/m);
  assert.equal(upgradeDb.query('SELECT paused FROM pipeline_provider WHERE id=9007199254740993').rows[0].paused,false);
  assert.equal(fs.readFileSync(pending,'utf8'),pointer);
  upgradeDb.query('DELETE FROM pipeline_provider WHERE id=9007199254740993; UPDATE pipeline_provider SET revoked=false WHERE id=2');
  upgraded=runUpgrade(dindEnv);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(dindPaused(),false,'retry did not recover the provider original pause state');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_INTERRUPT:'1',TEST_CONTROLLER:'interrupted-candidate',TEST_DIND_DIGEST:'c'});
  assert.equal(upgraded.signal,'SIGKILL','did not interrupt the installed candidate before verification');
  assert.ok(!upgraded.calls.some(a=>a[0]==='dind-images' && a[1]==='prune'),'failed verification advanced image retention');
  assert.equal(dindPaused(),true);
  assert.equal(fs.readFileSync(dindBinary,'utf8'),'interrupted-candidate');
  assert.ok(fs.readFileSync(dindUnit,'utf8').includes('@sha256:'+'c'.repeat(64)));
  upgraded=runUpgrade(dindEnv);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.match(upgraded.stdout,/Recovered DinD bindings and controller/);
  assert.equal(dindPaused(),false,'recovery retry did not finish the new deployment');
  assert.ok(!fs.existsSync(path.join(dindState,'pending-release.json')));
  const recoveredPrepare=upgraded.calls.find(a=>a[0]==='dind-images' && a[1]==='prepare');
  assert.ok(recoveredPrepare.includes('--current-release'),'release preflight did not protect the recovered batch');
  assert.equal(recoveredPrepare[recoveredPrepare.indexOf('--startup')+1],dindConfig.runner_image,'preparation used the interrupted startup image');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_INTERRUPT:'1',TEST_CONTROLLER:'interrupted-candidate',TEST_DIND_DIGEST:'c'});
  assert.equal(upgraded.signal,'SIGKILL');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_UNIT_EDIT:'1'});
  assert.notEqual(upgraded.status,0,'recovery hid a subsequent operator unit edit');
  assert.match(upgraded.stdout,/Recovered DinD bindings and controller/);
  assert.match(upgraded.stderr,/Controller unit or binary changed after preflight/);
  assert.equal(fs.readFileSync(dindBinary,'utf8'),'changed','did not restore the previous controller');
  assert.equal(dindPaused(),true);
  fs.writeFileSync(dindUnit,fs.readFileSync(dindUnit,'utf8').replace('# operator changed unit\n',''));
  upgradeDb.query('UPDATE pipeline_provider SET paused=false WHERE id=2');
  upgraded=runUpgrade({...dindEnv,TEST_DIND_BINARY_EDIT:'1',TEST_DIND_BINARY:dindBinary});
  assert.notEqual(upgraded.status,0,'overwrote a binary edited after recovery');
  assert.match(upgraded.stderr,/Controller unit or binary changed after preflight/);
  fs.writeFileSync(dindBinary,'changed');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false WHERE id=2');
  upgraded=runUpgrade(dindEnv);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(dindPaused(),false,'retry did not recover the provider original pause state');
  upgradeDb.query('UPDATE pipeline_provider SET paused=true WHERE id=2');
  upgraded=runUpgrade(dindEnv);assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(dindPaused(),true,'resumed an operator-paused Docker provider');
  const status=()=>spawnSync('bash',['deploy/production.sh','status'],{cwd:fixture,env:{...upgradeEnv,...dindEnv},encoding:'utf8'});
  assert.equal(status().status,0,'matching paused controller failed status verification');
  fs.writeFileSync(dindBinary,'stale-controller');
  assert.notEqual(status().status,0,'status missed an independent controller left on the old release');
  fs.writeFileSync(dindBinary,'changed');
  upgradeDb.query("UPDATE pipeline_provider SET config_json=jsonb_set(config_json::jsonb,'{runner_image}',to_jsonb('runner:obsolete'::text))::text WHERE id=2");
  assert.notEqual(status().status,0,'status missed an obsolete saved provider image');
  // CI batches must run the same independent-DinD switch, including named
  // variants, fixed bindings, recovery, and acknowledgements from the new worker.
  upgradeDb.query('UPDATE pipeline_provider SET config_json=$1,paused=false WHERE id=2', [JSON.stringify(dindConfig)]);
  upgradeDb.query("INSERT INTO pipeline_provider_label VALUES(2,'linux')");
  const named=['debian-12','ubuntu-22.04','ubuntu-24.04','ubuntu-24.04'].map((selector,index)=>({
    id:String(101+index),name:index===3?'fixed':selector,selector,architecture:'x64',labels:[],image:'registry.example/runner@sha256:'+String(index+5).repeat(64),
  }));
  for(const [index,value] of named.entries())upgradeDb.query('INSERT INTO pipeline_provider_environment(id,provider_id,name,environment_json,labels_json,is_default,ordinal) VALUES($1,2,$2,$3,$4,$5,$6)', [value.id,value.name,JSON.stringify(value),'[]',index===0,index]);
  const policy=path.join(dindDirectory,'policy.json');
  fs.writeFileSync(policy,JSON.stringify({format:1,provider:{id:'2',name:'dind'},environments:named.slice(0,3).map(({name,selector,architecture})=>({name,selector,architecture}))}),{mode:0o600});
  const ciEnv={...dindEnv,...releaseEnv,MOONHUB_DIND_ENVIRONMENTS_FILE:policy,MOONBIT_VERSION:'host-setting-differs',MOONHUB_USE_CN_MIRRORS:'1'};
  const oldReceipt=JSON.parse(fs.readFileSync(receipt));delete oldReceipt.environment_digests;
  fs.writeFileSync(receipt,JSON.stringify(oldReceipt));
  for(const failure of [{TEST_MISSING_VARIANT:'1'},{TEST_ARGS_MISMATCH:'1'},{TEST_IMAGE_CONTROLLER:'different-binary'}]){
    const rejected=runUpgrade({...ciEnv,...failure},['123-2']);
    assert.notEqual(rejected.status,0,'invalid CI DinD candidate passed preflight');
    assert.ok(!rejected.calls.some(a=>a.includes('pause-all')||a[0]==='web-upgrade'));
    if(!failure.TEST_IMAGE_CONTROLLER)assert.deepEqual(JSON.parse(fs.readFileSync(receipt)),oldReceipt,'failed image validation replaced the old receipt');
  }
  upgraded=runUpgrade({...ciEnv,TEST_HOST_CACHED:'1',TEST_DIND_NO_CACHE:'1'},['123-2']);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(dindPaused(),false);
  assert.equal(fs.readFileSync(dindBinary,'utf8'),'changed');
  const ciManifest=JSON.parse(fs.readFileSync(path.join(dindState,'current-release.json')));
  assert.equal(ciManifest.release.source_sha,revision);
  assert.equal(ciManifest.release.image_set,'123-2');
  assert.equal(ciManifest.release.variants.length,3);
  assert.ok(ciManifest.release.variants.every(v=>v.local_image.includes('-ci-123-2')));
  const currentNamed=()=>upgradeDb.query('SELECT * FROM pipeline_provider_environment WHERE provider_id=2 AND current_environment_id IS NULL ORDER BY ordinal').rows;
  const installedNamed=currentNamed();
  assert.deepEqual(installedNamed.map(row=>JSON.parse(row.environment_json).image),['b','2','4'].map(d=>releaseEnv.MOONHUB_RELEASE_ECR_PREFIX+'/runner@sha256:'+d.repeat(64)).concat(named[3].image));
  assert.deepEqual(installedNamed.map(row=>String(row.id)),named.map(value=>value.id));
  assert.equal(JSON.parse(upgradeDb.query('SELECT config_json FROM pipeline_provider WHERE id=2').rows[0].config_json).runner_image,JSON.parse(installedNamed[0].environment_json).image);
  assert.equal(upgraded.calls.filter(a=>a[0]==='image-acceptance').length,3);
  const dindPulls=upgraded.calls.filter(a=>a[0]==='--config'&&a.includes('-H')&&a.includes('pull'));
  assert.equal(dindPulls.length,3,'missing independent-daemon variants were not pulled');
  assert.ok(dindPulls.every(a=>a.at(-1).includes('@sha256:')));
  assert.ok(!fs.existsSync(dindPulls[0][1]),'temporary ECR credentials survived deployment');
  assert.equal(upgraded.calls.filter(a=>a.includes('get-login-password')).length,1,'DinD did not reuse temporary ECR auth');
  const environmentDigests=JSON.parse(fs.readFileSync(receipt)).environment_digests;
  assert.deepEqual(Object.keys(environmentDigests).sort(),['debian-12','ubuntu-22.04','ubuntu-24.04']);
  const revisionAfter=upgradeDb.query('SELECT config_revision FROM pipeline_provider WHERE id=2').rows[0].config_revision;
  upgraded=runUpgrade({...ciEnv,TEST_HOST_CACHED:'1'},['123-2']);assert.equal(upgraded.status,0,upgraded.stderr);
  assert.ok(!upgraded.calls.some(a=>a.includes('get-login-password')),'cached images initialized unnecessary ECR auth');
  assert.ok(!upgraded.calls.some(a=>a.includes('describe-images')),'repeated CI deploy resolved mutable tags again');
  assert.equal(upgradeDb.query('SELECT config_revision FROM pipeline_provider WHERE id=2').rows[0].config_revision,revisionAfter);
  const ciStatus=([imageSet]=['123-2'])=>spawnSync('bash',['deploy/production.sh','status',imageSet],{cwd:fixture,env:{...upgradeEnv,...ciEnv},encoding:'utf8'});
  assert.equal(ciStatus().status,0);
  assert.notEqual(ciStatus(['345-1']).status,0,'status accepted a manifest from another CI batch');
  const currentRelease=path.join(dindState,'current-release.json');
  const savedRelease=fs.readFileSync(currentRelease,'utf8');
  fs.writeFileSync(currentRelease,JSON.stringify({...ciManifest,release:{...ciManifest.release,source_sha:'a'.repeat(40)}}));
  assert.notEqual(ciStatus().status,0,'status accepted a manifest from another source SHA');
  fs.writeFileSync(currentRelease,savedRelease);
  upgraded=runUpgrade({...ciEnv,TEST_DIND_NOT_READY:'1'},['345-1']);assert.notEqual(upgraded.status,0);
  upgraded=runUpgrade(ciEnv,['123-2']);assert.equal(upgraded.status,0,upgraded.stderr);
  assert.match(upgraded.stdout,/Recovered DinD/);
  assert.equal(dindPaused(),false);
  upgraded=runUpgrade({...ciEnv,TEST_DIND_INTERRUPT:'1'},['345-1']);assert.equal(upgraded.signal,'SIGKILL');
  upgraded=runUpgrade(ciEnv,['123-2']);assert.equal(upgraded.status,0,upgraded.stderr);
  assert.match(upgraded.stdout,/Recovered DinD/);
  assert.equal(dindPaused(),false);
  assert.deepEqual(currentNamed().map(row=>JSON.parse(row.environment_json).image),installedNamed.map(row=>JSON.parse(row.environment_json).image));
  const asgReleases = path.join(root, 'runner-releases');
  fs.mkdirSync(asgReleases);
  fs.writeFileSync(path.join(asgReleases, 'pending.json'), JSON.stringify({before:[{id:'1'}]}));
  const handoffEnv = {...ciEnv, MOONHUB_RUNNER_RELEASE_PREPARED:'1', MOONHUB_RUNNER_RELEASE_STATE:asgReleases};
  upgraded=runUpgrade({...handoffEnv,TEST_WEB_FAIL:'1'},['123-2']);
  assert.notEqual(upgraded.status,0);
  assert.equal(paused(),false,'failed Web cutover did not restore the release-managed ASG');
  assert.equal(dindPaused(),false,'failed Web cutover did not restore DinD');
  upgraded=runUpgrade(handoffEnv,['123-2']);
  assert.equal(upgraded.status,0,upgraded.stderr);
  assert.equal(paused(),true,'successful Web cutover resumed ASG claims ahead of runner rollout');
  assert.equal(dindPaused(),false,'runner handoff blocked DinD canary claims');
  upgradeDb.query('UPDATE pipeline_provider SET paused=false');
  upgraded=runUpgrade({...handoffEnv,TEST_UNKNOWN:'1'},['123-2']);
  assert.notEqual(upgraded.status,0);
  assert.match(upgraded.stderr,/Web switch incomplete/);
  assert.equal(paused(),true);
  assert.equal(dindPaused(),true);
  assert.ok(!upgraded.calls.some(a=>a[0]==='systemctl' && a[1]==='start'));
  assert.ok(fs.existsSync(path.join(asgReleases,'pending.json')));
  upgradeDb.close();
  console.log('Production deployment: atomic pause/restore, idle-worker switch, strict controller drain, failure recovery, safe unit and builds passed.');
} finally { fs.rmSync(root,{recursive:true,force:true}); }
