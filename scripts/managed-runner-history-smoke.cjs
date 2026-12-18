const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const {spawn} = require('node:child_process');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function scenario(missing, mode = 'rotation') {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-history-'));
  const log = path.join(root, 'docker.jsonl');
  const restored = path.join(root, 'restored');
  const barrier = path.join(root, 'barrier');
  const started = path.join(root, 'started');
  const cancelled = path.join(root, 'cancelled');
  const failedProbe = path.join(root, 'failed-probe');
  const profile = (id, digest) => ({id:String(id), is_default:id === 11, environment:{
    name:'debian', selector:'debian-12', architecture:'x64', labels:[],
    image:'registry.example/runner@sha256:' + digest.repeat(64),
  }});
  const current = profile(11, 'a');
  const history = [profile(21, 'b'), profile(22, 'c'), profile(23, 'd')];
  const background = !['rotation', 'prepared'].includes(mode);
  const absent = (mode === 'prepared' ? [history[1]] : history.slice(0, missing)).map(value => value.environment.image);
  const adapter = path.join(root, 'docker');
  fs.writeFileSync(log, '');
  fs.writeFileSync(adapter, `#!${process.execPath}
const fs = require('node:fs'), args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({args, time:Date.now()})+'\\n');
const absent = ${JSON.stringify(absent)};
if (${JSON.stringify(background)} && args.at(-1) === ${JSON.stringify('registry.example/runner@sha256:'+'b'.repeat(64))}) {
  if (args[0] === 'image') process.exit(1);
  if (args[0] === 'pull') {
    fs.writeFileSync(${JSON.stringify(started)}, String(process.pid));
    process.on('SIGTERM', () => {fs.writeFileSync(${JSON.stringify(cancelled)}, 'joined');process.exit(0);});
    setInterval(() => {if(fs.existsSync(${JSON.stringify(barrier)}))process.exit(0);}, 10);
    return;
  }
}
if ((args[0] === 'image' || args[0] === 'pull') && absent.includes(args.at(-1)) &&
    !(args.at(-1) === absent[0] && fs.existsSync(${JSON.stringify(restored)}))) process.exit(1);
if (${JSON.stringify(mode)} === 'cleanup') {
  if (args.includes('--probe-environment') && args.includes(${JSON.stringify('registry.example/runner@sha256:'+'b'.repeat(64))})) fs.writeFileSync(${JSON.stringify(failedProbe)}, 'probe');
  if (args[0] === 'ps' && args.at(-1).startsWith('name=^moonhub-pipeline-environment-') && fs.existsSync(${JSON.stringify(failedProbe)})) process.exit(1);
}
if (args[0] === 'volume' && args[1] === 'create') console.log(args.at(-1));
if (args.includes('--probe-environment')) console.log(JSON.stringify({assignment_version:20,capabilities:
  ${JSON.stringify(mode)} === 'success' && args.includes(${JSON.stringify(history[0].environment.image)}) ?
    ['scripts','checkout'] : ['scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports','containers'],environment_protocol:1,
  architecture:'x64', os_release:'ID=debian\\nVERSION_ID=12'}));
else if (args[0] === 'run') {process.stdin.resume(); console.log(JSON.stringify({reported:true,conclusion:'success',steps:[]}));}
`, {mode:0o755});
  const calls = () => fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  const attempts = () => calls().filter(({args}) => args[0] === 'image' && history.some(p => p.environment.image === args.at(-1)));
  let failure, currentAfterHistory = false, acknowledged = [], currentClaimed = false, historyClaimed = false, staleSent = false;
  const requests = [];
  let syncs = 0, failedCandidate = false, changed = false, drained = false, acted = false;
  const server = http.createServer(async (req, res) => {
    try {
      assert.equal(req.headers.authorization, 'Bearer ' + 'a'.repeat(64));
      let text = ''; for await (const chunk of req) text += chunk;
      const body = JSON.parse(text);
      let result;
      if (req.url.endsWith('/workers/sync')) {
        syncs++; requests.push({body,time:Date.now()});
        assert.equal(body.environment_protocol, 2);
        assert.match(body.historical_environment_after, /^(0|[1-9][0-9]*)$/);
        assert.ok((body.environments || []).length <= 2);
        if (body.state === 'drained') drained = true;
        if (body.state === 'ready') {
          if (!changed || mode !== 'config' && mode !== 'late') assert.ok(body.environments.includes(current.id));
          if (changed && (mode === 'config' || mode === 'late') && body.applied_revision === '2') assert.deepEqual(body.environments, ['12']);
          if (background && !fs.existsSync(barrier)) assert.ok(!body.environments.includes('21'), 'unprepared history was advertised');
          acknowledged = body.environments;
        }
        if (mode === 'prepared' && body.historical_environment_after === '22' && !body.environments.includes('22')) failedCandidate = true;
        const after = BigInt(body.historical_environment_after);
        const candidates = mode === 'success' ? [history[0]] : mode === 'prepared' ? history.slice(0,2) : history;
        let candidate = candidates.find(p => BigInt(p.id) > after) || candidates[0];
        let echo = body.historical_environment_after;
        // Simulate an older background response arriving after cursor advancement.
        if (!staleSent && after > 0n && body.state === 'ready') {
          candidate = history[0]; echo = '0'; staleSent = true;
        }
        result = {version:1, provider_id:'1', worker_id:'1', paused:changed && mode === 'pause', draining:changed && mode === 'drain',
          config_revision:changed && (mode === 'config' || mode === 'late') ? '2' : '1', config:{runner_image:current.environment.image},
          environments:changed && (mode === 'config' || mode === 'late') ? [{...profile(12, 'e'),is_default:true}] : [current], historical_environment_after:echo,
          historical_environment:historyClaimed || changed ? undefined : candidate};
      } else if (req.url.endsWith('/claims')) {
        assert.ok(body.environments.every(id => acknowledged.includes(id)), 'claim preceded readiness acknowledgement');
        if (mode === 'success' && acknowledged.includes(history[0].id)) {
          if (body.environments.includes(current.id)) {
            assert.deepEqual(body.environments, [current.id]);
            assert.ok(body.capabilities.includes('reports') && body.capabilities.includes('actions'));
            currentAfterHistory = true;
          } else {
            assert.deepEqual(body.environments, [history[0].id]);
            assert.deepEqual(body.capabilities, ['scripts', 'checkout']);
          }
        }
        let selected;
        if (!currentClaimed) {selected = current; currentClaimed = true;}
        else if (!historyClaimed && !changed) {
          selected = history.find(p => body.environments.includes(p.id) && (mode !== 'prepared' || p.id === '22'));
          if (selected) historyClaimed = true;
        }
        const now = Date.now();
        result = {version:1, assignment:selected ? {version:20, attempt_id:selected.id,
          run_id:'1', job_id:selected.id, repository:'alice/demo', commit_sha:'a'.repeat(40),
          lease_until_ms:String(now + 60000), server_time_ms:String(now), state:'leased',
          environment:selected.environment, job:{ dependencies:'Denied',permissions:{contents:'SourceOnly',actions_read:false,pull_requests_write:false,checks_write:false,id_token_write:false},variables:{},dispatch_inputs:{},event:{},outputs:{},needs:{},context:{},matrix:{},strategy:{},reports:false, id:'build', name:'Build', runs_on:['self-hosted','linux'],
            timeout_minutes:1, steps:[{id:'check', name:'Check', kind:['Run',{run:'true',shell:'bash',working_directory:'.'}],settings:{bindings:{}}, timeout_minutes:0}]}} : null};
      } else throw Error('Unexpected worker route');
      res.writeHead(200, {'Content-Type':'application/json'}); res.end(JSON.stringify(result));
    } catch (error) {failure = error; res.writeHead(500); res.end('{}');}
  });
  let child, exited = false, output = '';
  try {
    await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
    const bootstrap = path.join(root, 'bootstrap.json');
    fs.writeFileSync(bootstrap, JSON.stringify({server:`http://127.0.0.1:${server.address().port}`,
      token:'a'.repeat(64), allow_http:true, runner_image:current.environment.image}), {mode:0o600});
    child = spawn(path.resolve('_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe'),
      ['worker', '--bootstrap-file', bootstrap, '--docker', adapter, '--workspace-root', path.join(root, 'workspace')],
      {stdio:['ignore','pipe','pipe']});
    child.stdout.on('data', bytes => {output += bytes;}); child.stderr.on('data', bytes => {output += bytes;});
    child.on('exit', () => {exited = true;});
    const deadline = Date.now() + 25000;
    for (;;) {
      if (failure) throw failure;
      const prepared = attempts();
      const executions = calls().filter(({args}) => args[0] === 'run' && !args.includes('--probe-environment'));
      if (background) {
        if (!acted && fs.existsSync(started) && executions.length === 1 && (mode !== 'cleanup' || calls().some(({args})=>args[0]==='volume' && args[1]==='rm'))) {
          assert.ok(currentClaimed && executions[0].args.includes(current.environment.image), 'current job did not execute during the blocked pull');
          assert.ok(!fs.existsSync(barrier), 'historical barrier opened before current execution');
          acted = true;
          if (mode === 'success' || mode === 'late' || mode === 'cleanup') fs.writeFileSync(barrier, 'released');
          if (mode !== 'success' && mode !== 'cleanup') changed = true;
          if (mode === 'exit') child.kill('SIGTERM');
        }
        if (mode === 'success' && executions.length === 2 && historyClaimed && currentAfterHistory) break;
        if (acted && mode === 'cleanup' && exited) {
          assert.equal(historyClaimed, false, 'cleanup failure allowed a historical claim');
          assert.ok(!acknowledged.includes('21'), 'cleanup failure advertised historical readiness');
          break;
        }
        if (acted && mode !== 'success' && mode !== 'cleanup') {
          const historyPid = fs.readFileSync(started, 'utf8');
          const joined = !fs.existsSync('/proc/' + historyPid);
          const configured = mode === 'config' || mode === 'late' ? acknowledged.includes('12') : true;
          if (joined && configured && (mode !== 'drain' || drained) && (mode !== 'exit' || exited)) {
            assert.equal(historyClaimed, false, 'stale historical result was claimed');
            if (mode !== 'late') assert.ok(fs.existsSync(cancelled), 'historical pull was not cancelled');
            break;
          }
        }
        if (exited && mode !== 'exit' || Date.now() > deadline) throw Error(`Background ${mode} stopped/timed out: ${output}; ack=${acknowledged}; changed=${changed}; acted=${acted}; cancelled=${fs.existsSync(cancelled)}; requests=${JSON.stringify(requests.slice(-4))}; calls=${JSON.stringify(calls().slice(-8))}`);
        await delay(25);
        continue;
      }
      if (mode === 'prepared' && failedCandidate) fs.writeFileSync(restored, 'available');
      if (missing === 3 && prepared.length >= 4 && currentClaimed && !fs.existsSync(restored)) {
        assert.equal(executions.length, 1, 'current job did not run while all history was unavailable');
        fs.writeFileSync(restored, 'available');
      }
      if (executions.length === 2 && historyClaimed) {
        assert.ok(staleSent, 'stale cursor response was not exercised');
        assert.deepEqual(prepared.slice(0, Math.min(missing + 1, 3)).map(({args}) => args.at(-1)),
          history.slice(0, Math.min(missing + 1, 3)).map(p => p.environment.image));
        const expected = mode === 'prepared' ? history[1] : missing === 3 ? history[0] : history[missing];
        if (mode === 'prepared') assert.ok(prepared.filter(({args})=>args.at(-1)===history[1].environment.image).length>=2, 'prepared history blocked retrying another version');
        assert.ok(executions[0].args.includes(current.environment.image));
        assert.ok(executions[1].args.includes(expected.environment.image));
        const currentProbes = calls().filter(({args}) => args.includes('--probe-environment') && args.includes(current.environment.image));
        assert.equal(currentProbes.length, 1, 'history rotation prepared current images again');
        for (let index = 1; index < prepared.length; index++) {
          assert.ok(prepared[index].time - prepared[index - 1].time >= 1000,
            'failed preparation retried before the polling interval');
        }
        assert.ok(syncs >= 3);
        break;
      }
      if (exited || Date.now() > deadline) throw Error(`History smoke stopped/timed out: ${output}; attempts=${prepared.length}`);
      await delay(50);
    }
    console.log(`Managed history ${mode}: ${!background ? missing + ' missing image(s), rotation and recovery' : 'blocked pull, current work and safe completion'} passed.`);
  } finally {
    if (child && !exited) {
      child.kill('SIGTERM');
      await Promise.race([new Promise(resolve => child.once('exit', resolve)), delay(5000)]);
      if (!exited) child.kill('SIGKILL');
    }
    server.closeAllConnections(); await new Promise(resolve => server.close(resolve));
    fs.rmSync(root, {recursive:true, force:true});
  }
}

module.exports = async () => {
  if (process.platform !== 'linux') {
    console.log('Managed history smoke skipped: worker bootstrap validation requires Linux.');
    return;
  }
  if (!process.argv.includes('--background')) {
    for (const missing of [1, 2, 3]) await scenario(missing);
    await scenario(0, 'prepared');
  }
  for (const mode of ['success', 'config', 'pause', 'drain', 'exit', 'late', 'cleanup']) await scenario(0, mode);
};
if (require.main === module) module.exports().catch(error => {console.error(error); process.exitCode = 1;});
