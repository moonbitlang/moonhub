const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const http = require('node:http');
const { spawn } = require('node:child_process');
const { test } = require('node:test');
const delay = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
async function scenario(failCleanup = false, remoteImage = false, stopIdle = false, asg = false, oldGuest = false) {
    const { macGuestHealth } = await import('../deploy/macos/guest.mjs');
    const root = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-tart-state-')),
      file = path.join(root, 'state.json');
    fs.writeFileSync(file, JSON.stringify({ vms: {}, healthAttempts: 0, executions: 0, deleted: 0 }));
    const adapter = path.join(root, 'tart');
    fs.writeFileSync(
      adapter,
      `#!${process.execPath}
const fs = require('node:fs');
const file = ${JSON.stringify(file)};
const state = JSON.parse(fs.readFileSync(file));
const args = process.argv.slice(2);
const save = () => {
  const temp = file + '.' + process.pid;
  fs.writeFileSync(temp, JSON.stringify(state));
  fs.renameSync(temp, file);
};
const asg=${asg};
if(args[0]==='--version')console.log('2.41.1');
else if(args[0]==='list')console.log(JSON.stringify(Object.keys(state.vms).map(Name=>({Name}))));
else if(args[0]==='pull'){}
else if(args[0]==='get'&&args[1].includes('/'))process.exit(2);
else if(args[0]==='get')console.log(JSON.stringify({OS:'darwin',State:state.vms[args[1]]?.running?'running':'stopped',Running:!!state.vms[args[1]]?.running}));
else if(args[0]==='clone'){state.vms[args[2]]={running:false};save();}
else if(args[0]==='set'){}
else if(args[0]==='run'){if(asg&&(!args.includes('--net-softnet')||!args.includes('@host,169.254.0.0/16')))process.exit(2);state.vms[args[1]].running=true;state.vms[args[1]].pid=process.pid;save();setInterval(()=>{},1000);}
else if(args[0]==='stop'){try{process.kill(state.vms[args[1]].pid,'SIGKILL')}catch{} state.vms[args[1]].running=false;save();}
else if(args[0]==='delete'){if(${JSON.stringify(failCleanup)})process.exit(1);delete state.vms[args[1]];state.deleted++;save();}
else if(args[0]==='exec'&&args.at(-1)==='health'){const vm=state.vms[args[1]];if(!vm?.running||vm.used)process.exit(2);state.healthAttempts++;save();
  if (state.healthAttempts === 1) process.exit(2);
  const health = ${JSON.stringify(macGuestHealth(asg, '15.7.7', {assignment_version:20,capabilities:['scripts','actions','checkout','moonbit','oidc','api','dependencies','secrets','reports','containers']}))};
  if (${oldGuest}) health.version = 1;
  console.log(JSON.stringify(health));
}
else if(args[0]==='exec'){let input='';process.stdin.on('data',b=>input+=b);process.stdin.on('end',()=>{const body=JSON.parse(input);if(body.version!==2||!/^[a-f0-9]{64}$/.test(body.token)||body.administrator!==asg||Object.keys(body).some(key=>!['token','version','server','allow_http','administrator','assignment'].includes(key)))process.exit(2);const name=args[2];state.vms[name].used=true;state.executions++;save();console.log(JSON.stringify({executor_code:0,completion:{reported:true,conclusion:'success',steps:[]}}));});}
else process.exit(2);
`,
      { mode: 0o700 },
    );
    const state = () => JSON.parse(fs.readFileSync(file));
    const registration = 'a'.repeat(64);
    fs.writeFileSync(path.join(root, 'registration'), registration, { mode: 0o600 });
    const bootstrap = path.join(root, 'bootstrap.json');
    let isolated = !asg;
    let config = asg ? { execution_mode:'macos-vm', runner_image:'local:template', cpus:'2', memory_mib:'4096' } : undefined;
    let token,
      schema,
      workerKey,
      applied = '0',
      ready = 0,
      claims = 0,
      diagnostics = [],
      drained = false,
      failed = false,
      failure;
    const server = http.createServer(async (req, res) => {
      try {
        let raw = '';
        for await (const b of req) raw += b;
        const body = JSON.parse(raw);
        let reply;
        const route = req.url.split('/').pop();
        if (route === 'register' && req.url.includes('providers')) {
          token = body.provider_token;
          config = body.defaults;
          schema = body.schema;
          reply = {
            version: 1,
            id: '1',
            mode: 'tart',
            paused: false,
            config_revision: '1',
            schema,
            config,
            queued_jobs: 1,
            workers: [],
          };
        } else if (req.url.includes('providers/sync')) {
          applied = body.applied_revision;
          reply = {
            version: 1,
            id: '1',
            mode: 'tart',
            paused: false,
            config_revision: '1',
            schema,
            config,
            queued_jobs: 1,
            workers: ready
              ? [
                  {
                    id: '1',
                    key: workerKey,
                    state: 'ready',
                    draining: false,
                    applied_revision: '1',
                    last_seen_ms: String(Date.now()),
                    idle_since_ms: String(Date.now()),
                    active_attempts: 0,
                  },
                ]
              : [],
          };
        } else if (req.url.includes('workers/register')) {
          workerKey = body.key;
          reply = { version: 1, id: '1' };
        } else if (req.url.includes('workers/sync')) {
          if (body.state === 'ready') {
            assert.ok(isolated, 'advertised ready before the controller isolation gate');
            const st = state();
            assert.equal(Object.values(st.vms).filter((vm) => vm.running && !vm.used).length, 1);
            assert.equal(st.deleted, st.executions);
            ready++;
          }
          if (body.state === 'failed') { if(failCleanup || stopIdle || oldGuest)failed=true;else throw Error('worker failed'); }
          if (body.state === 'drained') {
            assert.deepEqual(state().vms, {}, 'drained before VM cleanup');
            drained = true;
          }
          reply = {
            version: 1,
            provider_id: '1',
            worker_id: '1',
            paused: false,
            isolation_revision: isolated ? '1' : '0',
            draining: state().executions === 2,
            config_revision: '1',
            config,
          };
        } else if (route === 'diagnostics') {
          assert.equal(body.version, 1);
          assert.equal(body.execution_id, undefined);
          assert.ok(body.event && body.event.source === 'Worker');
          assert.equal(body.event.phase, 'dispatch');
          assert.equal(body.event.kind, 'HostFailure');
          diagnostics.push(body.event);
          reply = {};
        } else if (route === 'claims') {
          assert.equal(body.runner_os, 'macos');
          assert.ok(ready > 0);
          assert.ok(isolated);
          const st = state();
          assert.equal(st.deleted, st.executions);
          if (stopIdle || (!asg && applied !== '1')) reply = { version: 1, assignment: null };
          else {
            claims++;
            const now = Date.now();
            reply = {
              version: 1,
              assignment: {
                version:20,
                attempt_id: String(claims),
                run_id: '1',
                job_id: '1',
                repository: 'a/b',
                commit_sha: 'a'.repeat(40),
                state: 'leased',
                server_time_ms: String(now),
                lease_until_ms: String(now + 60000),
                job: { dependencies:'Denied',permissions:{contents:'SourceOnly',actions_read:false,pull_requests_write:false,checks_write:false,id_token_write:false},variables:{},dispatch_inputs:{},event:{},outputs:{},needs:{},context:{},matrix:{},strategy:{},reports:false,
                  id: 'mac',
                  name: 'Mac',
                  runs_on: ['self-hosted', 'macos'],
                  timeout_minutes: 1,
                  steps: [
                    {
                      id: 'check',
                      name: 'Check',
                      kind:['Run',{run:'true',shell:'bash',working_directory:'.'}],settings:{bindings:{}}, timeout_minutes: 0,
                    },
                  ],
                },
              },
            };
          }
        } else if (route === 'drain') reply = { version: 1 };
        else throw Error(req.url);
        res.writeHead(200, { 'Content-Type': 'application/json', Connection: 'close' });
        res.end(JSON.stringify(reply));
      } catch (error) {
        failure = error;
        res.writeHead(500);
        res.end('{}');
      }
    });
    let child,
      output = '';
    try {
      await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
      const address = `http://127.0.0.1:${server.address().port}`;
      if (asg) {
        fs.writeFileSync(bootstrap, JSON.stringify({ server:address, token:registration,
          allow_http:true, runner_os:'macos', runner_image:'local:template', macos_vm:true }), {mode:0o600});
        fs.writeFileSync(path.join(root,'softnet'), '#!/bin/sh\nexit 0\n', {mode:0o700});
      }
      const args = asg ? ['worker','--bootstrap-file',bootstrap,'--softnet-dir',root] : [
        'run', '--mode', 'tart', '--name', 'fixture', '--server', address, '--allow-http',
        '--registration-token-file', path.join(root, 'registration'),
        '--state-dir', path.join(root, 'controller'), '--runner-image',
        remoteImage ? 'ghcr.io/example/macos@sha256:'+'a'.repeat(64) : 'local:template',
      ];
      child = spawn(
        path.resolve('_build/native/debug/build/hackwaly/moonhub_runner/cmd/moonhub-runner/moonhub-runner.exe'),
        [
          ...args,
          '--workspace-root',
          path.join(root, 'workspace'),
          '--tart',
          adapter,
          '--tart-home',
          path.join(root, 'vms'),
        ],
        { stdio: ['ignore', 'pipe', 'pipe'] },
      );
      child.stdout.on('data', (b) => (output += b));
      child.stderr.on('data', (b) => (output += b));
      let exited = false,
        code;
      const closed = new Promise((resolve, reject) => {
        child.once('error', reject);
        child.once('close', (c) => {
          exited = true;
          code = c;
          resolve();
        });
      });
      let stopped=false;
      for (let i = 0; i < 550 && !exited && !failure && !drained; i++) {
        if(asg && !isolated && state().healthAttempts>0 && i>=65) {
          assert.equal(ready,0);assert.equal(claims,0);isolated=true;
        }
        if(stopIdle && ready>0 && !stopped) { stopped=true;child.kill('SIGINT'); }
        await delay(100);
      }
      if (failure) throw failure;
      if (oldGuest) {
        assert.ok(exited, output);
        await closed;
        assert.notEqual(code, 0);
        assert.match(output, /rebuild the Tart guest template/);
        assert.doesNotMatch(output, /macOS VM prepared_ms=/);
        assert.equal(failed, true);
        assert.equal(ready, 0);
        assert.equal(claims, 0);
        assert.ok(state().healthAttempts >= 2, 'retried an unavailable health command during boot');
        assert.equal(state().deleted, 1);
        assert.deepEqual(state().vms, {});
      } else if(asg) {
        assert.ok(drained,output);await closed;assert.equal(code,0,output);
        assert.equal(claims,1);assert.equal(state().executions,1);assert.equal(state().deleted,1);
        assert.deepEqual(state().vms,{});assert.equal(fs.existsSync(bootstrap),false);
        assert.equal(fs.readFileSync(path.join(root,'workspace/ci-consumed'),'utf8'),'1');
      } else if(stopIdle) {
        assert.ok(exited,output);await closed;
        assert.equal(claims,0);assert.equal(state().executions,0);
        assert.equal(state().deleted,1,'shutdown left a prepared VM behind');
        assert.deepEqual(state().vms,{},output);
      } else if(failCleanup) {
        assert.ok(exited,output);await closed;assert.notEqual(code,0);assert.equal(failed,true);
        assert.equal(claims,1);assert.equal(state().executions,1);assert.equal(state().deleted,0);assert.equal(drained,false);
        assert.equal(diagnostics.length, 1);
      } else {
        assert.ok(drained, output);
        assert.equal(exited, false, output);
        child.kill('SIGINT');
        await closed;
        assert.equal(claims, 2);
        assert.equal(state().executions, 2);
        assert.equal(state().deleted, 3);
        assert.equal(drained, true);
        assert.deepEqual(state().vms, {});
      }
    } finally {
      child?.kill('SIGKILL');
      for (const vm of Object.values(state().vms))
        try {
          process.kill(vm.pid, 'SIGKILL');
        } catch {}
      server.closeAllConnections();
      await new Promise((resolve) => server.close(resolve));
      fs.rmSync(root, { recursive: true, force: true });
    }
  }

test('macOS worker claims only after guest readiness and replaces each consumed slot', {skip:process.platform !== 'darwin',timeout:60000}, () => scenario());
test('macOS cleanup failure prevents readiness and further claims', {skip:process.platform !== 'darwin',timeout:60000}, () => scenario(true));

test('immutable OCI VM sources are inspected through their local clone', {skip:process.platform !== 'darwin',timeout:60000}, () => scenario(false,true));

test('interrupting an idle Mac worker removes its prepared VM', {skip:process.platform !== 'darwin',timeout:60000}, () => scenario(false,false,true));

test('macOS ASG worker waits for isolation and exits after deleting one administrator guest', {skip:process.platform !== 'darwin',timeout:60000}, () => scenario(false,false,false,true));

test('incompatible Mac guest is rejected before readiness after a transient boot probe failure',
  {skip: process.platform !== 'darwin', timeout: 60000},
  () => scenario(false, false, false, false, true));
