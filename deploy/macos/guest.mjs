import fs from 'node:fs/promises';
import { spawn, execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import assert from 'node:assert/strict';
const protocolVersion = 2;
const root = '/var/lib/moonhub-guest';
const marker = '/Library/Application Support/MoonHub/guest.json';
const user = '_moonhub';
let phase = 'identity';
export function validatePayload(value) {
  assert.equal(value?.version, protocolVersion);
  assert.ok(value.administrator === undefined || typeof value.administrator === 'boolean');
  assert.ok(typeof value.token === 'string' && /^[a-f0-9]{64}$/.test(value.token));
  const url = new URL(value.server);
  assert.ok(
    (url.protocol === 'https:' || (value.allow_http === true && url.protocol === 'http:')) &&
      !url.username &&
      !url.password &&
      url.pathname === '/' &&
      !url.search &&
      !url.hash,
  );
  assert.equal(url.origin, value.server);
  assert.ok(value.assignment?.job?.runs_on?.includes('macos'));
  assert.ok(!value.assignment.job.runs_on.some((os) => ['linux', 'windows'].includes(os)));
  assert.match(value.assignment.attempt_id, /^[1-9][0-9]*$/);
  return value;
}
async function identity() {
  assert.equal(process.platform, 'darwin');
  assert.equal(process.arch, 'arm64');
  assert.equal(process.getuid(), 0);
  assert.equal(
    execFileSync('/usr/sbin/sysctl', ['-n', 'kern.hv_vmm_present'], { encoding: 'utf8' }).trim(),
    '1',
  );
  const st = await fs.lstat(marker);
  assert.ok(st.isFile() && st.uid === 0 && !(st.mode & 0o022));
  const info = JSON.parse(await fs.readFile(marker, 'utf8'));
  assert.equal(info.version, 1);
  const uid = Number(execFileSync('/usr/bin/id', ['-u', user], { encoding: 'utf8' }).trim());
  const gid = Number(execFileSync('/usr/bin/id', ['-g', user], { encoding: 'utf8' }).trim());
  const groups = execFileSync('/usr/bin/id', ['-Gn', user], { encoding: 'utf8' })
    .trim()
    .split(/\s+/);
  const administrator = info.administrator === true;
  assert.ok(uid > 0 && gid > 0);
  assert.equal(groups.includes('admin'), administrator);
  for (const name of [
    '/usr/local/bin/moonhub-runner',
    '/usr/local/bin/moonhub-runner-step',
    '/usr/local/lib/moonhub/bin/node',
  ]) {
    const file = await fs.stat(name);
    assert.ok(file.isFile() && file.uid === 0 && !(file.mode & 0o022));
  }
  return { uid, gid, administrator };
}
// Observe process exit separately from pipe closure: detached descendants can
// retain stdout/stderr after the executor has exited. The host destroys the
// complete guest next, so reporting must not wait indefinitely for their EOF.
export async function collectExecution(child, token, timeoutMs) {
  const output = [],
    diagnostic = [];
  let outputBytes = 0,
    diagnosticBytes = 0,
    overflow = false,
    drainTimer;
  child.stdout.on('data', (chunk) => {
    outputBytes += chunk.length;
    if (outputBytes > 65536) {
      overflow = true;
      child.kill('SIGKILL');
    } else output.push(chunk);
  });
  child.stderr.on('data', (chunk) => {
    if (diagnosticBytes < 8192) {
      const retained = chunk.subarray(0, 8192 - diagnosticBytes);
      diagnostic.push(retained);
      diagnosticBytes += retained.length;
    }
  });
  const closed = new Promise((resolve) => child.once('close', resolve));
  const exited = new Promise((resolve, reject) => {
    child.once('error', reject);
    child.once('exit', resolve);
  });
  let watchdog = false;
  const timeout = setTimeout(() => { watchdog = true; child.kill('SIGKILL'); }, timeoutMs);
  child.stdin.on('error', () => {});
  child.stdin.end(token + '\n');
  try {
    const code = await exited;
    await Promise.race([
      closed,
      new Promise((resolve) => {
        drainTimer = setTimeout(resolve, 250);
      }),
    ]);
    assert.ok(!overflow, 'Executor response exceeds limits');
    return {
      code, watchdog,
      output: Buffer.concat(output).toString('utf8'),
      diagnostic: Buffer.concat(diagnostic).toString('utf8'),
    };
  } finally {
    clearTimeout(timeout);
    clearTimeout(drainTimer);
    child.stdout.destroy();
    child.stderr.destroy();
  }
}

export function macGuestHealth(administrator, product_version, probe) {
  return { version: protocolVersion, os: 'macos', arch: 'arm64', clean: true,
    assignment_version: probe.assignment_version, capabilities: probe.capabilities, runtime: 1, administrator, product_version };
}

async function main() {
  const { uid, gid, administrator } = await identity();
  if (process.argv[2] === 'health') {
    const probe = JSON.parse(execFileSync('/usr/local/bin/moonhub-runner', ['execute', '--probe-environment'], { encoding: 'utf8' }));
    assert.deepEqual(await fs.readdir(root), []);
    const product_version = execFileSync('/usr/bin/sw_vers', ['-productVersion'], {
      encoding: 'utf8',
    }).trim();
    if (administrator) {
      assert.match(product_version, /^15\./);
      assert.equal(
        execFileSync('/usr/bin/sudo', ['-n', '-u', user, '/usr/bin/sudo', '-n', '/usr/bin/id', '-u'], {
          encoding: 'utf8',
        }).trim(),
        '0',
      );
    }
    console.log(JSON.stringify(macGuestHealth(administrator, product_version, probe)));
    return;
  }
  assert.equal(process.argv[2], 'execute');
  phase = 'payload';
  let input = '';
  for await (const chunk of process.stdin) {
    input += chunk;
    assert.ok(Buffer.byteLength(input) <= 2097152 + 65536);
  }
  const payload = validatePayload(JSON.parse(input));
  assert.equal(payload.administrator === true, administrator);
  // CreateNew makes this guest single-use, including failed/crashed executions.
  phase = 'workspace';
  const consumed = await fs.open(path.join(root, 'consumed'), 'wx', 0o600);
  await consumed.close();
  const workspace = path.join(root, 'workspace');
  await fs.mkdir(workspace, { mode: 0o700 });
  await fs.chown(workspace, uid, gid);
  const assignment = path.join(root, 'assignment.json');
  await fs.writeFile(assignment, JSON.stringify(payload.assignment), { flag: 'wx', mode: 0o644 });
  const args = [
    'execute',
    '--server',
    payload.server,
    '--assignment',
    assignment,
    '--workspace',
    workspace,
  ];
  if (payload.allow_http) args.push('--allow-http');
  if (administrator) args.push('--macos-vm');
  phase = 'spawn';
  // sudo initializes the account's supplementary groups on Darwin. Node's
  // uid/gid spawn options only switch the process IDs.
  const command = administrator ? '/usr/bin/sudo' : '/usr/local/bin/moonhub-runner';
  const argv = administrator
    ? ['-n', '-u', user, '--', '/usr/local/bin/moonhub-runner', ...args]
    : args;
  const child = spawn(command, argv, {
    ...(administrator ? {} : { uid, gid }),
    env: { PATH: '/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin', TMPDIR: '/tmp', HOME: workspace },
    stdio: ['pipe', 'pipe', 'pipe'],
  });
  const { code, output, diagnostic, watchdog } = await collectExecution(
    child,
    payload.token,
    payload.assignment.job.timeout_minutes * 60000 + 15000,
  );
  // Protocol output only. Guest diagnostics can include private data.
  let report;
  try {
    report = JSON.parse(output);
  } catch {
    const reason = diagnostic.includes('isolated non-administrator')
      ? 'isolation'
      : diagnostic.includes('workspace must')
        ? 'workspace'
        : diagnostic.includes('launcher is not')
          ? 'launcher'
          : diagnostic.includes('invalid step plan')
            ? 'assignment'
            : 'runtime';
    console.log(JSON.stringify({ executor_code: code,
      error: watchdog ? 'watchdog' : reason === 'runtime' ? (output.trim() ? 'invalid' : 'missing') : reason }));
    process.exitCode = 2;
    return;
  }
  console.log(JSON.stringify({ executor_code: code, completion: report }));
  process.exitCode = report?.reported && (code === 0 || code === 1) ? code : 2;
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url))
  main().catch(() => {
    console.log(JSON.stringify({ reported: false, error: phase }));
    process.exitCode = 2;
  });
