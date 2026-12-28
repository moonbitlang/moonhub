const assert = require('node:assert/strict');
const { test } = require('node:test');
const { deploy } = require('./aliyun-deploy.cjs');

const env = {
  GITHUB_SHA: 'a'.repeat(40), GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '2', ALIYUN_REGION: 'cn-hangzhou',
  ALIYUN_ECS_INSTANCE_ID: 'i-target', ALIYUN_COMMAND_ID: 'c-deploy', ALIYUN_IMAGE_DIGEST: 'sha256:' + 'b'.repeat(64),
};
const fingerprint = 'SHA256:' + 'A'.repeat(43);
const marker = 'MOONHUB_ALIYUN_OK:' + env.GITHUB_SHA + ':' + env.ALIYUN_IMAGE_DIGEST + ' ' + fingerprint;

function invocation(override = {}) {
  return {
    InvokeId: 't-request', InstanceId: 'i-target', CommandId: 'c-deploy', InvocationStatus: 'Success', ExitCode: 0,
    Output: Buffer.from(marker + '\n').toString('base64'), ...override,
  };
}

function mock(results) {
  const calls = [];
  const options = {
    env, sleep: async () => {}, log: () => {},
    verify(key) { calls.push(['verify', key]); },
    aliyun(args) {
      calls.push(args);
      if (args[1] === 'InvokeCommand') return { InvokeId: 't-request' };
      assert.equal(args[1], 'DescribeInvocationResults');
      assert.equal(args[args.indexOf('--InvokeId') + 1], 't-request');
      assert.ok(results.length, 'unexpected result poll');
      return { Invocation: { InvocationResults: { InvocationResult: results.shift() } } };
    },
  };
  return { options, calls };
}

test('passes only the pinned revision and digest and verifies the exact ECS result', async () => {
  const { options, calls } = mock([[invocation({ InstanceId: 'i-other' })], [invocation({ InvocationStatus: 'Running' })], [invocation()]]);
  await deploy(options);
  const request = calls[0];
  assert.deepEqual(JSON.parse(request[request.indexOf('--Parameters') + 1]), {
    Revision: env.GITHUB_SHA, Digest: env.ALIYUN_IMAGE_DIGEST,
  });
  assert.match(request[request.indexOf('--ClientToken') + 1], /^[a-f0-9]{64}$/);
  assert.deepEqual(calls.at(-1), ['verify', fingerprint]);
});

test('fails on a terminal invocation failure or a success without verification', async () => {
  for (const [row, expected] of [
    [invocation({ InvocationStatus: 'Failed', ExitCode: 1 }), /ended with Failed/],
    [invocation({ ExitCode: null }), /ended with Success/],
    [invocation({ Output: Buffer.from(marker.replace(env.ALIYUN_IMAGE_DIGEST, 'wrong')).toString('base64') }), /without the expected/],
  ]) {
    const { options, calls } = mock([[row]]);
    await assert.rejects(deploy(options), expected);
    assert.ok(calls.every(call => call[0] !== 'verify'));
  }
});

test('a public endpoint failure fails the deployment job independently of Cloud Assistant', async () => {
  const { options } = mock([[invocation()]]);
  await assert.rejects(deploy({ ...options, verify() { throw new Error('wrong Git SSH key'); } }), /wrong Git SSH key/);
});
