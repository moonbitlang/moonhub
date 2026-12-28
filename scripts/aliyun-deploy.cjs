const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const { appendFileSync } = require('node:fs');

const hostname = 'moonhub-dev.moonbit365.cn';

async function deploy({ env = process.env, aliyun = callAliyun, verify = verifyPublic,
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)), log = console.log } = {}) {
  const {
    GITHUB_SHA: revision, GITHUB_RUN_ID: runId, GITHUB_RUN_ATTEMPT: attempt,
    ALIYUN_REGION: region, ALIYUN_ECS_INSTANCE_ID: instance,
    ALIYUN_COMMAND_ID: command, ALIYUN_IMAGE_DIGEST: digest,
  } = env;
  if (!/^[0-9a-f]{40}$/.test(revision || '') || !/^sha256:[0-9a-f]{64}$/.test(digest || '') ||
      !/^[1-9][0-9]*$/.test(runId || '') || !/^[1-9][0-9]*$/.test(attempt || '')) {
    throw new Error('Expected a tested release revision, manifest digest and run identity');
  }
  if (!/^[a-z0-9]+(-[a-z0-9]+)+$/.test(region || '') || !/^i-[a-z0-9]+$/.test(instance || '') ||
      !/^c-[a-z0-9]+$/.test(command || '')) throw new Error('Invalid Cloud Assistant deployment target');

  const token = createHash('sha256').update([runId, attempt, revision, digest].join(':')).digest('hex');
  const { InvokeId: invocation } = aliyun(['ecs', 'InvokeCommand', '--region', region, '--RegionId', region,
    '--InstanceId.1', instance, '--CommandId', command, '--ClientToken', token,
    '--TerminationMode', 'ProcessTree',
    '--Parameters', JSON.stringify({ Revision: revision, Digest: digest })]);
  if (!/^t-[a-z0-9]+$/.test(invocation || '')) throw new Error('Cloud Assistant returned no invocation ID');
  log('Cloud Assistant invocation ' + invocation + ' for ' + revision);

  for (let count = 0; count < 132; count++) {
    await sleep(15000);
    const response = aliyun(['ecs', 'DescribeInvocationResults', '--region', region, '--RegionId', region,
      '--InvokeId', invocation, '--InstanceId', instance, '--CommandId', command]);
    const result = response.Invocation?.InvocationResults?.InvocationResult?.find(row =>
      row.InvokeId === invocation && row.InstanceId === instance && row.CommandId === command);
    if (!result || ['Pending', 'Running', 'Stopping'].includes(result.InvocationStatus)) continue;
    const output = Buffer.from(result.Output || '', 'base64').toString('utf8');
    // Write untrusted command output with a prefix to keep it out of workflow commands.
    if (output) log(output.trimEnd().split(/\r?\n/).map(line => '| ' + line).join('\n'));
    if (result.InvocationStatus !== 'Success' || ![0, '0'].includes(result.ExitCode)) {
      throw new Error('Cloud Assistant ' + invocation + ' ended with ' + result.InvocationStatus + ' (' + result.ExitCode + ')');
    }
    const marker = 'MOONHUB_ALIYUN_OK:' + revision + ':' + digest + ' ';
    const fingerprint = output.split(/\r?\n/).find(line => line.startsWith(marker))?.slice(marker.length);
    if (!/^SHA256:[A-Za-z0-9+/]{43}$/.test(fingerprint || '')) {
      throw new Error('Cloud Assistant returned success without the expected deployment verification marker');
    }
    verify(fingerprint);
    if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY,
      'Alibaba Cloud deployment verified at https://' + hostname + '\n\nCommit ' + revision +
      '\n\nACR manifest ' + digest + '\n\nCloud Assistant invocation ' + invocation + '\n');
    return;
  }
  throw new Error('Timed out waiting for Cloud Assistant ' + invocation + '; inspect it before retrying');
}

function callAliyun(args) {
  return JSON.parse(execFileSync('aliyun', args, { encoding: 'utf8', timeout: 30000 }));
}

function verifyPublic(fingerprint) {
  const status = execFileSync('curl', ['--silent', '--show-error', '--retry', '3', '--max-time', '15',
    '--output', '/dev/null', '--write-out', '%{http_code}', 'https://' + hostname + '/-/login'],
  { encoding: 'utf8', timeout: 90000 });
  if (status !== '200') throw new Error('Public MoonHub login returned HTTP ' + status);
  const key = execFileSync('ssh-keyscan', ['-t', 'ed25519', '-T', '10', hostname], { timeout: 30000 });
  const scanned = execFileSync('ssh-keygen', ['-E', 'sha256', '-lf', '-'], { encoding: 'utf8', input: key });
  if (scanned.trim().split('\n').some(line => line.split(/\s+/)[1] !== fingerprint) || !scanned.trim()) {
    throw new Error('Public Git SSH host key differs from the deployed container');
  }
}

module.exports = { deploy };
if (require.main === module) {
  deploy().catch(error => { console.error(error.message); process.exitCode = 1; });
}
