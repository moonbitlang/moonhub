const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const {test} = require('node:test');
const {createRunnerFixture, runWithConcurrency, serviceHealthOptions} = require('./linux-ci-smoke.cjs');

for (const cancel of [false, true]) {
  test(`Linux CI fixture keeps valid leases across clock ticks (${cancel ? 'cancellation' : 'execution'})`, async t => {
    const token = 'a'.repeat(64);
    // Every read crosses a millisecond boundary, making the old two-read bug deterministic.
    let time = 1700000000000;
    const fixture = createRunnerFixture({token, cancel, now: () => time++});
    const {server} = fixture;
    t.after(async () => {
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
    });
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', resolve);
    });
    let deadline;
    const execution = 'b'.repeat(32);
    async function post(operation, body = {}) {
      const response = await fetch(`http://127.0.0.1:${server.address().port}/-/runner-api/v1/attempts/1/${operation}`, {
        method: 'POST',
        headers: {Authorization: 'Bearer ' + token, 'Content-Type': 'application/json'},
        body: JSON.stringify({version: 1, ...body}),
      });
      if (fixture.failure) throw fixture.failure;
      assert.equal(response.status, 200);
      const state = await response.json();
      const now = BigInt(state.server_time_ms);
      assert.equal(BigInt(state.lease_until_ms) - now, 60000n, `${operation}: invalid lease`);
      if (deadline === undefined) {
        deadline = BigInt(state.deadline_ms);
        assert.equal(deadline - now, 300000n);
      }
      assert.equal(BigInt(state.deadline_ms), deadline, 'heartbeats must not extend the job deadline');
      assert.equal(state.execution_id, execution);
      assert.equal(state.attempt_id, '1');
      assert.deepEqual(fixture.events.at(-1).response, state, 'failure diagnostics retain the actual lease response');
      return state;
    }
    const start = await post('start', {execution_id: execution});
    assert.equal(start.state, 'running');
    assert.equal(start.cancel_requested, false);
    await post('steps', {step_id: 'probe', state: 'running'});
    const firstLog = await post('logs', {sequence: '1', text: 'building image\n'});
    assert.equal(firstLog.log_sequence, '1');
    assert.equal(firstLog.cancel_requested, false);
    assert.equal((await post('heartbeat')).cancel_requested, false);
    const ready = await post('logs', {sequence: '2', text: 'CI_DOCKER_READY\n'});
    assert.equal(ready.log_sequence, '2');
    assert.equal(ready.cancel_requested, cancel);
    const heartbeat = await post('heartbeat');
    assert.equal(heartbeat.cancel_requested, cancel);
    assert.equal(heartbeat.log_sequence, '2');
    assert.ok(BigInt(heartbeat.server_time_ms) > BigInt(start.server_time_ms));
    const conclusion = cancel ? 'cancelled' : 'success';
    await post('steps', {step_id: 'probe', state: conclusion});
    const complete = await post('complete', {conclusion, last_log_sequence: '2'});
    assert.equal(complete.state, 'completed');
    assert.equal(complete.conclusion, conclusion);
    assert.equal(fixture.conclusion, conclusion);
    assert.deepEqual(fixture.logs, ['building image\n', 'CI_DOCKER_READY\n']);
  });
}

for (const [containerMode, conclusion] of [
  ['success', 'success'], ['failure', 'failure'], ['startup', 'failure'],
  ['cancel', 'cancelled'], ['timeout', 'timed_out'],
]) {
  test(`Linux CI container fixture preserves leases and cleanup (${containerMode})`, async t => {
    const token = 'a'.repeat(64), execution = 'b'.repeat(32);
    let time = 1700000000000;
    const cleanup = [];
    const fixture = createRunnerFixture({
      token, containerMode, cancel: containerMode === 'cancel', now: () => time++,
      runDocker: args => { cleanup.push(args); return ''; },
    });
    const {server} = fixture;
    t.after(async () => {
      server.closeAllConnections();
      await new Promise(resolve => server.close(resolve));
    });
    await new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(0, '127.0.0.1', resolve);
    });
    let deadline;
    async function post(operation, body = {}) {
      const requestTime = time;
      const response = await fetch(`http://127.0.0.1:${server.address().port}/-/runner-api/v1/attempts/1/${operation}`, {
        method: 'POST',
        headers: {Authorization: 'Bearer ' + token, 'Content-Type': 'application/json'},
        body: JSON.stringify({version: 1, ...body}),
      });
      if (fixture.failure) throw fixture.failure;
      assert.equal(response.status, 200);
      assert.equal(time, requestTime + 1, 'each request reads the clock once');
      const state = await response.json();
      if (operation === 'diagnostics') {
        assert.deepEqual(state, {});
      } else if (operation === 'artifact-runtime') {
        assert.match(state.token, /^[a-f0-9]{64}$/);
        assert.equal(state.results_url, body.origin);
        assert.equal(state.expires_ms, String(requestTime + 300000));
      } else {
        assert.equal(state.server_time_ms, String(requestTime));
        assert.equal(state.lease_until_ms, String(requestTime + 60000));
        assert.deepEqual(fixture.events.at(-1).response, state);
        if (operation === 'start') deadline = requestTime + 300000;
        if (containerMode === 'timeout' && operation === 'logs' && body.sequence === '1') deadline = requestTime + 1500;
        assert.equal(state.deadline_ms, String(deadline));
      }
      return state;
    }
    await post('start', {execution_id: execution});
    await post('artifact-runtime', {execution_id: execution, origin: `http://127.0.0.1:${server.address().port}`});
    assert.equal((await post('heartbeat')).cancel_requested, false);
    if (containerMode !== 'startup') {
      await post('logs', {sequence: '1', text: 'CI_DOCKER_READY\n'});
      // Repeated readiness logs must not extend the shortened timeout deadline.
      await post('logs', {sequence: '2', text: 'CI_DOCKER_READY\n'});
      assert.equal((await post('heartbeat')).cancel_requested, containerMode === 'cancel');
    }
    if (containerMode === 'failure' || containerMode === 'timeout') {
      const event = {source: 'Executor', event_id: 1, phase: 'script', step_id: 'verify',
        ...(containerMode === 'failure' ? {kind: 'ProcessExit', exit_code: 17} : {kind: 'JobTimeout', limit_ms: 300000})};
      await post('diagnostics', {execution_id: execution, event});
      assert.equal(fixture.events.at(-1).diagnostic.kind, event.kind);
      assert.equal(fixture.conclusion, '');
      assert.equal((await post('heartbeat')).log_sequence, '2');
      assert.equal(fixture.logs.length, 2);
    }
    assert.equal(fixture.cleanupVerified, false);
    assert.deepEqual(cleanup, []);
    const complete = await post('complete', {conclusion});
    assert.equal(complete.state, 'completed');
    assert.equal(complete.conclusion, conclusion);
    assert.equal(fixture.conclusion, conclusion);
    assert.equal(fixture.cleanupVerified, true);
    assert.deepEqual(cleanup, [['ps', '-aq'], ['network', 'ls', '-q'], ['image', 'ls', '-q']].map(args =>
      ['--host', 'unix:///var/run/docker.sock', ...args, '--filter', 'label=io.moonhub.workflow=' + execution]));
  });
}

test('Linux CI container fixture rejects resources left after completion', async t => {
  const token = 'a'.repeat(64);
  const fixture = createRunnerFixture({token, cancel: false, containerMode: 'success', runDocker: () => 'leftover-container\n'});
  const {server} = fixture;
  t.after(async () => {
    server.closeAllConnections();
    await new Promise(resolve => server.close(resolve));
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const response = await fetch(`http://127.0.0.1:${server.address().port}/-/runner-api/v1/attempts/1/complete`, {
    method: 'POST', headers: {Authorization: 'Bearer ' + token}, body: JSON.stringify({conclusion: 'success'}),
  });
  assert.equal(response.status, 500);
  assert.match(fixture.failure.message, /job resources survived completion/);
  assert.equal(fixture.cleanupVerified, false);
});

test('Linux CI smoke runner bounds concurrency and waits for in-flight work on failure', async () => {
  let active = 0, peak = 0;
  const completed = [];
  await runWithConcurrency(['startup', 'success', 'failure', 'cancel', 'timeout'], 3, async mode => {
    active++;
    peak = Math.max(peak, active);
    await new Promise(resolve => setTimeout(resolve, 10));
    completed.push(mode);
    active--;
  });
  assert.equal(peak, 3);
  assert.deepEqual(completed.sort(), ['cancel', 'failure', 'startup', 'success', 'timeout']);

  let cleanedUp = false;
  await assert.rejects(
    runWithConcurrency(['boom', 'slow', 'skipped'], 2, async item => {
      if (item === 'boom') throw new Error('scenario failed');
      if (item === 'skipped') assert.fail('must not start queued work after failure');
      await new Promise(resolve => setTimeout(resolve, 20));
      cleanedUp = true;
    }),
    /scenario failed/,
  );
  assert.equal(cleanedUp, true);
});

test('Linux CI container fixture awaits async cleanup without blocking concurrent diagnostics', async t => {
  const tokenA = 'a'.repeat(64), tokenB = 'b'.repeat(64);
  const execA = 'c'.repeat(32), execB = 'd'.repeat(32);
  let releaseCleanup, cleanupStarted;
  const started = new Promise(resolve => { cleanupStarted = resolve; });
  const gate = new Promise(resolve => { releaseCleanup = resolve; });
  let dockerCalls = 0;
  const completing = createRunnerFixture({
    token: tokenA, containerMode: 'cancel', cancel: true,
    runDocker: async () => {
      if (++dockerCalls === 1) {
        cleanupStarted();
        await gate;
      }
      return '';
    },
  });
  const diagnosing = createRunnerFixture({token: tokenB, containerMode: 'failure', cancel: false});
  for (const fixture of [completing, diagnosing]) {
    t.after(async () => {
      fixture.server.closeAllConnections();
      await new Promise(resolve => fixture.server.close(resolve));
    });
    await new Promise((resolve, reject) => {
      fixture.server.once('error', reject);
      fixture.server.listen(0, '127.0.0.1', resolve);
    });
  }
  const post = (server, token, operation, body) => fetch(
    `http://127.0.0.1:${server.address().port}/-/runner-api/v1/attempts/1/${operation}`,
    {
      method: 'POST',
      headers: {Authorization: 'Bearer ' + token, 'Content-Type': 'application/json'},
      body: JSON.stringify({version: 1, ...body}),
    },
  );
  assert.equal((await post(completing.server, tokenA, 'start', {execution_id: execA})).status, 200);
  assert.equal((await post(diagnosing.server, tokenB, 'start', {execution_id: execB})).status, 200);

  const completePromise = post(completing.server, tokenA, 'complete', {conclusion: 'cancelled'});
  await started;
  // While the peer fixture is awaiting Docker cleanup verification, diagnostics
  // on the concurrent fixture must still be served immediately.
  const diagRes = await post(diagnosing.server, tokenB, 'diagnostics', {
    execution_id: execB,
    event: {source: 'Executor', event_id: 1, phase: 'script', step_id: 'verify', kind: 'ProcessExit', exit_code: 17},
  });
  assert.equal(diagRes.status, 200);
  assert.deepEqual(await diagRes.json(), {});
  assert.equal(completing.cleanupVerified, false);
  assert.deepEqual(diagnosing.events.at(-1).diagnostic, {kind: 'ProcessExit', step_id: 'verify', exit_code: 17});

  releaseCleanup();
  const completeRes = await completePromise;
  assert.equal(completeRes.status, 200);
  assert.equal(completing.cleanupVerified, true);
  assert.equal(dockerCalls, 3);

  const source = fs.readFileSync(path.join(__dirname, 'linux-ci-smoke.cjs'), 'utf8');
  assert.doesNotMatch(source, /\bexecFileSync\b|\bexecSync\b|\bspawnSync\b/,
    'linux-ci-smoke.cjs must not block the shared event loop with synchronous subprocess calls');
});

test('Linux CI service health options keep startup fast-failing and give postgres startup headroom', () => {
  assert.deepEqual(serviceHealthOptions('startup'), [
    '--health-cmd', 'false',
    '--health-interval', '1s',
    '--health-retries', '1',
    '--health-timeout', '1s',
  ]);
  for (const mode of ['success', 'failure', 'cancel', 'timeout']) {
    const opts = serviceHealthOptions(mode);
    assert.equal(opts[opts.indexOf('--health-cmd') + 1], 'pg_isready -U postgres');
    assert.ok(opts.includes('--health-start-period'), `${mode} must include --health-start-period`);
    assert.ok(Number(opts[opts.indexOf('--health-retries') + 1]) >= 5);
  }
});
