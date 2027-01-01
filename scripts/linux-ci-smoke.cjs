// Accept the native runner and workflow containers on a disposable Ubuntu VM.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const crypto = require('node:crypto');
const {promisify} = require('node:util');
const {spawn, execFile} = require('node:child_process');
const execFileAsync = promisify(execFile);
// Keep subprocess checks non-blocking: concurrent fixtures share this event loop
// and executor diagnostic uploads enforce a strict 500 ms client timeout.
const docker = async (args, options = {}) => (await execFileAsync('docker', args, {
  encoding: 'utf8', timeout: 120000, maxBuffer: 4 * 1024 * 1024, ...options,
})).stdout;
function createRunnerFixture({token, cancel, containerMode = '', now = Date.now, runDocker = docker, attempt = '1'}) {
  const logs = [], events = []; let execution = '', sequence = 0, conclusion = '', started = 0, cancelReady = false, timeoutAt = 0, cleanupVerified = false, failure;
  const server = http.createServer(async (req, res) => {
    try {
      assert.equal(req.headers.authorization, 'Bearer ' + token);
      let source = ''; for await (const chunk of req) { source += chunk; assert.ok(source.length < 65536); }
      const body = JSON.parse(source), operation = req.url.split('/').at(-1);
      // A second clock read can make the lease exceed the protocol's 60000 ms limit.
      const time = now();
      const event = {operation, state: body.state, sequence: body.sequence};
      events.push(event);
      if (operation === 'diagnostics') {
        assert.equal(body.version, 1);
        assert.ok(execution && !conclusion);
        assert.equal(body.execution_id, execution);
        assert.equal(body.event.source, 'Executor');
        assert.ok(!source.includes(token));
        const {kind, step_id, exit_code} = body.event;
        event.diagnostic = {kind, step_id, exit_code};
        // Diagnostics acknowledge receipt without returning or renewing a lease.
        res.writeHead(200, {'Content-Type': 'application/json'});
        res.end('{}');
        return;
      }
      if (operation === 'artifact-runtime') {
        assert.equal(body.version, 1); assert.equal(body.execution_id, execution);
        assert.equal(body.origin, runnerOrigin(server));
        res.writeHead(200, {'Content-Type': 'application/json'});
        res.end(JSON.stringify({token: crypto.randomBytes(32).toString('hex'), results_url: body.origin, expires_ms: String(time + 300000)})); return;
      }
      if (operation === 'start') { execution = body.execution_id; started = time; }
      else if (operation === 'logs') {
        assert.equal(body.sequence, String(++sequence));
        assert.ok(!body.text.includes(token)); logs.push(body.text);
        if (body.text.includes('CI_DOCKER_READY')) { cancelReady = true; if (containerMode === 'timeout' && !timeoutAt) timeoutAt = time + 1500; }
      } else if (operation === 'complete') {
        conclusion = body.conclusion;
        if (containerMode) {
          for (const args of [['ps', '-aq'], ['network', 'ls', '-q'], ['image', 'ls', '-q']]) {
            const prefix = ['--host', 'unix:///var/run/docker.sock'];
            assert.equal((await runDocker([...prefix, ...args, '--filter', 'label=io.moonhub.workflow=' + execution])).trim(), '', 'job resources survived completion');
          }
          cleanupVerified = true;
        }
      }
      else assert.ok(['heartbeat', 'steps'].includes(operation));
      const response = {version: 1, execution_id: execution, attempt_id: attempt,
        state: conclusion ? 'completed' : 'running', server_time_ms: String(time),
        lease_until_ms: String(time + 60000), deadline_ms: String(timeoutAt || started + 300000),
        cancel_requested: cancel && cancelReady, log_sequence: String(sequence), conclusion};
      event.response = response;
      res.writeHead(200, {'Content-Type': 'application/json'});
      res.end(JSON.stringify(response));
    } catch (error) { failure = error; res.writeHead(500); res.end('fixture rejected request'); }
  });
  return {server, logs, events, get failure() { return failure; }, get conclusion() { return conclusion; }, get cleanupVerified() { return cleanupVerified; }};
}
function runnerOrigin(server) {
  return 'http://127.0.0.1:' + server.address().port;
}
const usedAttempts = new Set();
function allocateAttempt() {
  let attempt;
  do { attempt = String(crypto.randomInt(1000000, 2147483647)); } while (usedAttempts.has(attempt));
  usedAttempts.add(attempt);
  return attempt;
}
async function runWithConcurrency(items, limit, run) {
  const queue = [...items];
  let failure;
  await Promise.all(Array.from({length: Math.min(limit, queue.length)}, async () => {
    while (queue.length && !failure) {
      try { await run(queue.shift()); }
      catch (error) { failure = failure || error; }
    }
  }));
  if (failure) throw failure;
}
function serviceHealthOptions(containerMode) {
  if (containerMode === 'startup') {
    return ['--health-cmd', 'false', '--health-interval', '1s', '--health-retries', '1', '--health-timeout', '1s'];
  }
  // Concurrent postgres:16-bookworm containers perform initdb + temporary startup
  // on the same CI VM; allow a start period so slow initialization does not trip
  // unhealthy before the first pg_isready succeeds.
  return ['--health-cmd', 'pg_isready -U postgres', '--health-interval', '1s', '--health-start-period', '20s', '--health-retries', '5', '--health-timeout', '2s'];
}
async function scenario(cancel, containerMode = '') {
  const root = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'moonhub-ci-smoke-'));
  const name = 'moonhub-ci-smoke-' + crypto.randomBytes(8).toString('hex');
  const token = crypto.randomBytes(32).toString('hex');
  const attempt = allocateAttempt();
  const fixture = createRunnerFixture({token, cancel, containerMode, attempt});
  const {server, logs, events} = fixture;
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const script = [
    'test "$(id -u)" = 10001',
    'test "$(sudo -n id -u)" = 0',
    '! systemd-detect-virt --quiet --container', 'grep -Fq /moonhub.slice/moonhub-job.slice/moonhub-linux-job- /proc/self/cgroup',
      'slice=/sys/fs/cgroup/moonhub.slice/moonhub-job.slice',
      'test "$(cat "$slice/cpu.max")" = "200000 100000"',
      'test "$(cat "$slice/memory.max")" = 3221225472',
      'test "$(cat "$slice/pids.max")" = 512',
      'test "$(cat /run/moonhub-ci/profile)" = linux-vm-v1',
    ...(!cancel && !containerMode ? ['/usr/local/libexec/moonhub-job-tools'] : []),
      'sudo -n test ! -e /root/.aws/credentials',
      'sudo -n test ! -e /var/lib/amazon/ssm/credentials',
    'core_pattern="$(cat /proc/sys/kernel/core_pattern)"; sudo sysctl -w "kernel.core_pattern=$core_pattern" >/dev/null',
    'test ! -e /run/moonhub-runner/bootstrap.json',
    'sudo mkdir -p /usr/local/share/moonhub-probe',
    'test -S /var/run/docker.sock',
    'test "$(docker info --format "{{.CgroupVersion}}")" = 2',
    'mkdir image; printf "FROM busybox:1.37\\nCOPY proof /proof\\n" > image/Dockerfile',
    'echo shared-workspace > image/proof',
    'docker pull busybox:1.37',
    'docker build -t ci-probe image',
    'docker run --rm ci-probe grep -q shared-workspace /proof',
    'docker run --rm --cgroupns host ci-probe grep -Fq /moonhub.slice/moonhub-job.slice/ /proc/self/cgroup',
    'node -e \'require("http").createServer((q,s)=>s.end("same-network")).listen(18789,"0.0.0.0")\' >/dev/null 2>&1 &',
    'docker run --rm --init --network host --ipc=host --memory 128m --cpus 0.5 --pids-limit 32 --volume "$GITHUB_WORKSPACE:$GITHUB_WORKSPACE" --workdir "$GITHUB_WORKSPACE" ci-probe sh -ec \'test "$(cat /sys/fs/cgroup/memory.max)" = 134217728; test "$(cat /sys/fs/cgroup/pids.max)" = 32; grep -q shared-workspace image/proof; wget -qO- http://127.0.0.1:18789 | grep -q same-network\'',
    ...(cancel ? [`docker run --detach --name ${name}-background busybox:1.37 sleep 120 >/dev/null`] : []),
    'echo CI_DOCKER_READY',
    ...(cancel ? ['sleep 120'] : ['echo CI_JOB_PASSED']),
  ].join('\n');
  const now = Date.now();
  const assignment = {version:20, attempt_id: attempt, run_id: '1', job_id: '1', repository: 'test/ci',
    commit_sha: 'a'.repeat(40), lease_until_ms: String(now + 60000), server_time_ms: String(now), state: 'leased',
    job: { dependencies:'Denied',permissions:{contents:'Denied',actions_read:false,pull_requests_write:false,checks_write:false,id_token_write:false},variables:{},dispatch_inputs:{},event:{},outputs:{},needs:{},context:{},matrix:{},strategy:{},reports:false, id: 'ci', name: 'CI profile', runs_on: ['self-hosted', 'linux'], timeout_minutes: 5,
      steps: [{id: 'probe', name: 'Probe', kind: ['Run',{run:script,shell:'bash',working_directory:'.'}],settings:{bindings:{}}, timeout_minutes: 0}]}};
  if (containerMode) {
    const spec = (image, env = {}, options = []) => ({ image, env, options, ports: [] });
    const plan = { job: spec('postgres:16-bookworm'), services: { database: spec('postgres:16-bookworm', { POSTGRES_PASSWORD: 'fixture-password' }, serviceHealthOptions(containerMode)) } };
    const step = (id, run, extra = {}) => ({ id, name: id, kind: ['Run',{run,shell:'',working_directory:'.'}],settings:{bindings:{}}, timeout_minutes: 0, ...extra });
    assignment.job.context = { container_plan: JSON.stringify(plan), run_attempt: '1', ref: 'refs/heads/main' };
    assignment.job.steps = [
      step('probe', [
        'test "$(id -u)" = 0',
        'test ! -S /var/run/docker.sock',
        'test ! -e /control/assignment.json',
        'PGPASSWORD=fixture-password psql -h database -U postgres -c "CREATE TABLE probe (value int); INSERT INTO probe VALUES (42);"',
        'test "$(PGPASSWORD=fixture-password psql -h database -U postgres -Atc \'SELECT value FROM probe\')" = 42',
        'echo shared > proof',
        'echo NEXT_VALUE=shared >> "$GITHUB_ENV"',
        'mkdir action',
        'printf \'FROM busybox:1.37\\nCOPY entrypoint.sh /entrypoint.sh\\nRUN chmod +x /entrypoint.sh\\n\' > action/Dockerfile',
        'printf \'#!/bin/sh\\nset -eu\\ntest "$1" = "input with spaces"\\ntest "$NEXT_VALUE" = shared\\ngrep -q shared proof\\necho answer=42 >> "$GITHUB_OUTPUT"\\n\' > action/entrypoint.sh',
        'printf \'inputs:\\n  name: {default: fallback}\\nruns:\\n  using: docker\\n  image: Dockerfile\\n  entrypoint: /entrypoint.sh\\n  args: ["\\044{{ inputs.name }}"]\\n\' > action/action.yml',
      ].join('\n')),
      step('docker', '', { kind: ['Action',{reference:{kind:'local',path:'action'},inputs: { name: ['Literal','input with spaces'] }}] }),
      step('image', '', { kind: ['Action',{reference:{kind:'docker',image:'busybox:1.37'},inputs: { entrypoint: ['Literal','sh'], args: ['Literal','-ec \'test "$NEXT_VALUE" = shared; grep -q shared proof\''] }}] }),
      step('verify', 'test "${{ steps.docker.outputs.answer }}" = 42\necho CI_DOCKER_READY\n' + (containerMode === 'failure' ? 'exit 17' : cancel || containerMode === 'timeout' ? 'sleep 120' : 'echo CI_JOB_PASSED')),
    ];
  }
  const manifest = path.join(root, 'assignment.json'); await fs.promises.writeFile(manifest, JSON.stringify(assignment), {mode: 0o644});
  const stop = async () => {
    await execFileAsync('sudo', ['-n', 'systemctl', 'stop', `moonhub-linux-job-${attempt}.service`], {timeout: 15000});
  };
  let timer;
  try {
    const child = spawn('sudo', ['-n', '/usr/local/libexec/moonhub-ci-host', 'execute', attempt,
      manifest, runnerOrigin(server), '2', '3072m', '--allow-http'], {stdio: ['pipe', 'pipe', 'pipe']});
    let output = '', diagnostic = '';
    child.stdout.on('data', chunk => { output += chunk; }); child.stderr.on('data', chunk => { diagnostic += chunk; });
    child.stdin.on('error', () => {}); child.stdin.end(token + '\n');
    timer = setTimeout(() => { stop().catch(() => {}); }, 360000);
    const code = await new Promise((resolve, reject) => { child.once('error', reject); child.once('close', resolve); });
    if (fixture.failure) throw fixture.failure;
    const expected = cancel ? 'cancelled' : containerMode === 'timeout' ? 'timed_out' : ['failure', 'startup'].includes(containerMode) ? 'failure' : 'success';
    assert.equal(code, expected === 'success' ? 0 : 1, diagnostic + '\n' + output + '\n' + JSON.stringify(events) + '\n' + logs.join(''));
    const report = JSON.parse(output.trim()); assert.equal(report.reported, true);
    assert.equal(report.conclusion, expected); assert.equal(fixture.conclusion, report.conclusion);
    if (containerMode === 'failure') {
      assert.ok(events.some(({diagnostic}) => diagnostic?.kind === 'ProcessExit' &&
        diagnostic.step_id === 'verify' && diagnostic.exit_code === 17),
        'missing exit 17 diagnostic for the verify step\n' + diagnostic + '\n' + output + '\n' + JSON.stringify(events) + '\n' + logs.join(''));
    }
    if (containerMode !== 'startup') assert.ok(logs.join('').includes('CI_DOCKER_READY'));
    if (containerMode) assert.ok(fixture.cleanupVerified);
    console.log('LINUX_VM_' + (containerMode || 'native') + '_' + expected + '_OK');
  } finally {
    clearTimeout(timer);
    try { await stop(); } catch {}
    if (cancel && !containerMode) {
      try { await docker(['--host', 'unix:///var/run/docker.sock', 'rm', '-f', name + '-background']); } catch {}

    }
    server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); await fs.promises.rm(root, {recursive: true, force: true});
  }
}
module.exports = {createRunnerFixture, runWithConcurrency, serviceHealthOptions};
if (require.main === module) {
  assert.equal(process.platform, 'linux');
  (async () => {
    await scenario(false);
    await scenario(true);
    try { await docker(['--host', 'unix:///var/run/docker.sock', 'image', 'inspect', 'postgres:16-bookworm']); }
    catch { await docker(['--host', 'unix:///var/run/docker.sock', 'pull', 'postgres:16-bookworm']); }
    await runWithConcurrency(['startup', 'success', 'failure', 'cancel', 'timeout'], 3,
      mode => scenario(mode === 'cancel', mode));
  })().catch(error => {console.error(error); process.exitCode = 1;});
}
