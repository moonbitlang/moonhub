const fs = require('node:fs');
const { execFileSync } = require('node:child_process');

async function deploy({ mode = 'deploy', env = process.env, aws = callAws, reserve = () => {},
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)), log = console.log } = {}) {
  const revision = env.GITHUB_SHA;
  const instance = env.DEPLOY_INSTANCE_ID || env.MOONHUB_DEPLOY_INSTANCE_ID;
  const document = env.DEPLOY_DOCUMENT || env.MOONHUB_DEPLOY_DOCUMENT;
  if (!/^[0-9a-f]{40}$/.test(revision || '')) throw new Error('GITHUB_SHA must be a full commit SHA');
  if (!/^i-[0-9a-f]+$/.test(instance || '')) throw new Error('Missing/invalid deployment instance');
  if (document !== 'MoonHub-Deploy') throw new Error('Unexpected deployment document');
  const imageSource = env.PRODUCTION_IMAGE_SOURCE || 'ec2';
  const imageSet = env.RELEASE_IMAGE_SET || '';
  const release = (env.DEPLOY_RELEASE || env.MOONHUB_RELEASE) === '1';
  const manifest = env.RELEASE_RUNNER_MANIFEST_SHA || env.RUNNER_MANIFEST_SHA || '';
  const drainOnly = mode === 'drain';
  const runnerOnly = mode === 'runners';
  const webPreflight = mode === 'web-preflight';
  const webBlueGreen = env.WEB_BLUE_GREEN === 'true';
  if (!['deploy', 'drain', 'runners', 'web-preflight'].includes(mode)) throw new Error('Invalid production operation');
  if (webPreflight && !webBlueGreen) throw new Error('Web preflight requires a blue-green release');
  if (webBlueGreen && (!release || drainOnly || runnerOnly || manifest)) throw new Error('A blue-green Web rollout requires an application release');
  if (drainOnly && (!release || manifest)) throw new Error('A drain operation requires a release without a runner manifest');
  if (imageSource !== 'ec2' && imageSource !== 'ci') throw new Error('Invalid production image source');
  if (!drainOnly && !runnerOnly && (imageSource === 'ci' ? !/^[1-9][0-9]*-[1-9][0-9]*$/.test(imageSet) : imageSet !== '')) {
    throw new Error('Invalid release image set for the selected image source');
  }
  if (manifest && (!release || !/^[0-9a-f]{64}$/.test(manifest))) throw new Error('Invalid release runner manifest');
  if (runnerOnly && (!release || !manifest || imageSet)) throw new Error('A runner refresh requires a release manifest without an application image set');
  const parameters = { Revision: [revision] };
  if (!drainOnly && imageSet) parameters.ImageSet = [imageSet];
  if (manifest) parameters.RunnerManifest = [manifest];
  if (release && (runnerOnly || manifest)) parameters.RunnerOnly = [String(runnerOnly)];
  if (release) parameters.DrainOnly = [String(drainOnly)];
  if (webBlueGreen) parameters.WebBlueGreen = ['true'];
  if (webPreflight) parameters.WebBlueGreenPreflight = ['true'];
  if (release && !drainOnly && !runnerOnly && !webPreflight) reserve();
  const sent = aws(['ssm', 'send-command', '--instance-ids', instance, '--document-name', document,
    '--document-version', webBlueGreen ? '7' : release ? '6' : imageSet ? '2' : '1', '--parameters', JSON.stringify(parameters),
    '--timeout-seconds', '600', '--comment', `GitHub production ${revision}`]);
  const commandId = sent.Command.CommandId;
  log(`SSM command ${commandId}; commit ${revision}`);
  // SSM's default CLI waiter stops after a few minutes. Builds can take longer.
  const maximumPolls = release ? 520 : 300;
  for (let poll = 0; poll < maximumPolls; poll++) {
    await sleep(15000);
    let result;
    try {
      result = aws(['ssm', 'get-command-invocation', '--command-id', commandId, '--instance-id', instance]);
    } catch (error) {
      if (String(error.stderr).includes('InvocationDoesNotExist')) continue;
      throw error;
    }
    if (['Pending', 'InProgress', 'Delayed'].includes(result.Status)) {
      if (poll % 4 === 0) log(`SSM ${commandId}: ${result.Status}`);
      continue;
    }
    log(result.StandardOutputContent || '');
    log(result.StandardErrorContent || '');
    if (result.Status !== 'Success') throw new Error(`SSM deployment ${commandId}: ${result.Status} (${result.ResponseCode})`);
    const marker = `MOONHUB_DEPLOY_OK:${revision}`;
    const drainMarker = `MOONHUB_DRAIN_OK:${revision}`;
    const skipped = `MOONHUB_DEPLOY_SKIPPED:${revision}`;
    const lines = (result.StandardOutputContent || '').split(/\r?\n/);
    const deployed = lines.includes(marker);
    if (drainOnly) {
      if (!lines.includes(drainMarker)) throw new Error('SSM returned success without a pipeline drain verification marker');
      if (env.GITHUB_OUTPUT) fs.appendFileSync(env.GITHUB_OUTPUT, 'drained=true\n');
      if (env.GITHUB_STEP_SUMMARY) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `Production workflows drained before release: \`${revision}\`\n\nSSM command: \`${commandId}\`\n`);
      return result;
    }
    if (webPreflight) {
      if (!lines.includes(`MOONHUB_WEB_BLUE_GREEN_PREFLIGHT_OK:${revision}`)) {
        throw new Error('SSM returned success without a blue-green Web preflight verification marker');
      }
      return result;
    }
    if (webBlueGreen && !lines.includes(`MOONHUB_WEB_BLUE_GREEN_OK:${revision}`)) {
      throw new Error('SSM returned success without a blue-green Web verification marker');
    }
    if (manifest && !lines.includes(`MOONHUB_RUNNERS_OK:${revision}:${manifest}`)) {
      throw new Error('SSM returned success without a runner release verification marker');
    }
    if (runnerOnly && !lines.includes(`MOONHUB_RUNNER_REFRESH_OK:${revision}:${manifest}`)) {
      throw new Error('SSM returned success without a rolling runner refresh verification marker');
    }
    if (!deployed && (release || !lines.some(line => line.startsWith(`${skipped} (`) || line === skipped))) {
      throw new Error('SSM returned success without a deployment verification marker');
    }
    const outcome = deployed ? 'Deployed and verified' : 'Skipped superseded commit';
    if (env.GITHUB_OUTPUT) fs.appendFileSync(env.GITHUB_OUTPUT, `deployed=${deployed}\n`);
    if (runnerOnly && env.GITHUB_OUTPUT) {
      fs.appendFileSync(env.GITHUB_OUTPUT, 'runner-refresh=true\n');
    }
    if (env.GITHUB_STEP_SUMMARY) fs.appendFileSync(env.GITHUB_STEP_SUMMARY, `${outcome}: \`${revision}\`\n\nSSM command: \`${commandId}\`\n`);
    return result;
  }
  throw new Error(`Timed out waiting for SSM ${commandId}; inspect the command before retrying`);
}

function callAws(args) {
  return JSON.parse(execFileSync('aws', [...args, '--output', 'json', '--no-cli-pager'], {
    encoding: 'utf8', timeout: 60000, stdio: ['ignore', 'pipe', 'pipe'],
  }));
}

module.exports = { deploy };
if (require.main === module) {
  const { release } = require('./github-release.cjs');
  deploy({ mode: process.argv[2] || 'deploy', reserve: () => release('begin', { deferRecovery: true }) })
    .catch(error => { console.error(error.message); process.exitCode = 1; });
}
