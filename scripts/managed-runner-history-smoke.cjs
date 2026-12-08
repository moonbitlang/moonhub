const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const {spawn} = require('node:child_process');
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));

async function scenario(missing) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-history-'));
  const log = path.join(root, 'docker.jsonl');
  const restored = path.join(root, 'restored');
  const profile = (id, digest) => ({id:String(id), is_default:id === 11, environment:{
    name:'debian', selector:'debian-12', architecture:'x64', labels:[],
    image:'registry.example/runner@sha256:' + digest.repeat(64),
  }});
  const current = profile(11, 'a');
  const history = [profile(21, 'b'), profile(22, 'c'), profile(23, 'd')];
  const absent = history.slice(0, missing).map(value => value.environment.image);
  const adapter = path.join(root, 'docker');
  fs.writeFileSync(log, '');
  fs.writeFileSync(adapter, `#!${process.execPath}
const fs = require('node:fs'), args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(log)}, JSON.stringify({args, time:Date.now()})+'\\n');
const absent = ${JSON.stringify(absent)};
if ((args[0] === 'image' || args[0] === 'pull') && absent.includes(args.at(-1)) &&
    !(args.at(-1) === absent[0] && fs.existsSync(${JSON.stringify(restored)}))) process.exit(1);
if (args[0] === 'volume' && args[1] === 'create') console.log(args.at(-1));
if (args.includes('--probe-environment')) console.log(JSON.stringify({environment_protocol:1,
  architecture:'x64', os_release:'ID=debian\\nVERSION_ID=12'}));
else if (args[0] === 'run') {process.stdin.resume(); console.log(JSON.stringify({reported:true,conclusion:'success'}));}
`, {mode:0o755});
  const calls = () => fs.readFileSync(log, 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse);
  const attempts = () => calls().filter(({args}) => args[0] === 'image' && history.some(p => p.environment.image === args.at(-1)));
  let failure, acknowledged = [], currentClaimed = false, historyClaimed = false, staleSent = false;
  let syncs = 0;
  const server = http.createServer(async (req, res) => {
    try {
      assert.equal(req.headers.authorization, 'Bearer ' + 'a'.repeat(64));
      let text = ''; for await (const chunk of req) text += chunk;
      const body = JSON.parse(text);
      let result;
      if (req.url.endsWith('/workers/sync')) {
        syncs++;
        assert.equal(body.environment_protocol, 2);
        assert.match(body.historical_environment_after, /^(0|[1-9][0-9]*)$/);
        assert.ok((body.environments || []).length <= 2);
        if (body.state === 'ready') {
          assert.ok(body.environments.includes(current.id));
          acknowledged = body.environments;
        }
        const after = BigInt(body.historical_environment_after);
        let candidate = history.find(p => BigInt(p.id) > after) || history[0];
        let echo = body.historical_environment_after;
        // Simulate an older background response arriving after cursor advancement.
        if (!staleSent && after > 0n && body.state === 'ready') {
          candidate = history[0]; echo = '0'; staleSent = true;
        }
        result = {version:1, provider_id:'1', worker_id:'1', paused:false, draining:false,
          config_revision:'1', config:{runner_image:current.environment.image},
          environments:[current], historical_environment_after:echo,
          historical_environment:historyClaimed ? null : candidate};
      } else if (req.url.endsWith('/claims')) {
        assert.ok(body.environments.every(id => acknowledged.includes(id)), 'claim preceded readiness acknowledgement');
        let selected;
        if (!currentClaimed) {selected = current; currentClaimed = true;}
        else if (!historyClaimed) {
          selected = history.find(p => body.environments.includes(p.id));
          if (selected) historyClaimed = true;
        }
        const now = Date.now();
        result = {version:1, assignment:selected ? {version:13, attempt_id:selected.id,
          run_id:'1', job_id:selected.id, repository:'alice/demo', commit_sha:'a'.repeat(40),
          lease_until_ms:String(now + 60000), server_time_ms:String(now), state:'leased',
          environment:selected.environment, job:{id:'build', name:'Build', runs_on:['self-hosted','linux'],
            timeout_minutes:1, steps:[{id:'check', name:'Check', run:'true', shell:'bash',
              working_directory:'.', env:{}, timeout_minutes:0}]}} : null};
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
    child = spawn(path.resolve('_build/native/debug/build/cmd/moonhub-runner/moonhub-runner.exe'),
      ['worker', '--bootstrap-file', bootstrap, '--docker', adapter, '--workspace-root', path.join(root, 'workspace')],
      {stdio:['ignore','pipe','pipe']});
    child.stdout.on('data', bytes => {output += bytes;}); child.stderr.on('data', bytes => {output += bytes;});
    child.on('exit', () => {exited = true;});
    const deadline = Date.now() + 25000;
    for (;;) {
      if (failure) throw failure;
      const prepared = attempts();
      const executions = calls().filter(({args}) => args[0] === 'run' && !args.includes('--probe-environment'));
      if (missing === 3 && prepared.length >= 4 && currentClaimed && !fs.existsSync(restored)) {
        assert.equal(executions.length, 1, 'current job did not run while all history was unavailable');
        fs.writeFileSync(restored, 'available');
      }
      if (executions.length === 2 && historyClaimed) {
        assert.ok(staleSent, 'stale cursor response was not exercised');
        assert.deepEqual(prepared.slice(0, Math.min(missing + 1, 3)).map(({args}) => args.at(-1)),
          history.slice(0, Math.min(missing + 1, 3)).map(p => p.environment.image));
        const expected = missing === 3 ? history[0] : history[missing];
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
    console.log(`Managed history: ${missing} missing image(s), rotation, current work and recovery passed.`);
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

module.exports = async () => {for (const missing of [1, 2, 3]) await scenario(missing);};
if (require.main === module) module.exports().catch(error => {console.error(error); process.exitCode = 1;});
