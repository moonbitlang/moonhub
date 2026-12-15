const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const image = process.env.MOONHUB_RUNNER_IMAGE || 'registry.example/moonhub-runner@sha256:' + '0'.repeat(64);
const env = {
  ...process.env, MOONHUB_POSTGRES_CONFIG_DIR: '/private/operator/postgres',
  MOONHUB_RUNNER_IMAGE: image,
  MOONHUB_PROVIDER_TOKEN_FILE: process.env.MOONHUB_PROVIDER_TOKEN_FILE || '/dev/null',
};
const config = JSON.parse(execFileSync('docker', [
  'compose', '-f', 'compose.yaml', '-f', 'deploy/compose.pipeline.yaml',
  'config', '--format', 'json',
], { cwd: root, env, encoding: 'utf8' }));
const services = config.services;
assert.ok(services.web);
assert.ok(services['pipeline-provider']);
assert.ok(services['pipeline-docker']);

const provider = services['pipeline-provider'];
const dind = services['pipeline-docker'];
const web = services.web;
for (const service of [web, services.ssh]) {
  assert.equal(service.environment.MOONHUB_POSTGRES_CONFIG, '/run/moonhub/postgres.json');
  const mount = service.volumes.find(v => v.target === '/run/secrets/moonhub-postgres');
  assert.equal(mount.source, '/private/operator/postgres');
  assert.equal(mount.read_only, true);
  assert.notEqual(mount.bind?.create_host_path, true);
}
for (const service of [provider, dind]) {
  assert.ok(!service.volumes.some(v => v.target === '/run/secrets/moonhub-postgres'));
  assert.ok(!service.environment?.MOONHUB_POSTGRES_CONFIG);
}
assert.equal(dind.privileged, true, 'only the DinD service may be privileged');
assert.notEqual(provider.privileged, true, 'provider must not be privileged');
assert.ok(provider.build && provider.build.target === 'provider');
assert.equal(provider.environment.DOCKER_HOST, 'unix:///run/moonhub-docker/docker.sock');
assert.equal(provider.environment.MOONHUB_RUNNER_NETWORK, 'bridge');
assert.equal(provider.environment.MOONHUB_RUNNER_MEMORY, process.env.MOONHUB_RUNNER_MEMORY || '512m');
assert.equal(provider.environment.MOONHUB_RUNNER_CPUS, process.env.MOONHUB_RUNNER_CPUS || '1');
assert.equal(provider.environment.MOONHUB_RUNNER_PIDS_LIMIT, process.env.MOONHUB_RUNNER_PIDS_LIMIT || '256');
assert.ok(!provider.ports);
assert.ok(!dind.ports);
assert.ok(provider.secrets.some(secret => secret.target === '/run/secrets/provider_token'));
assert.ok(provider.volumes.some(volume => volume.target === '/var/lib/moonhub/provider'));
assert.ok(dind.volumes.some(volume => volume.target === '/var/lib/moonhub/provider'));
assert.ok(!provider.volumes.some(volume => volume.source === '/var/run/docker.sock'));
assert.ok(!dind.volumes.some(volume => volume.source === '/var/run/docker.sock'));
assert.ok(dind.entrypoint == null, 'retain the official DinD initialization');
assert.equal(dind.command[0], 'dockerd', 'skip automatic TCP listener arguments');
assert.ok(!dind.command.some(value => value.includes('tcp://')));
assert.ok(dind.command.includes('--host=unix:///run/moonhub-docker/docker.sock'));
assert.ok(provider.volumes.some(volume => volume.target === '/run/moonhub-docker'));
assert.ok(!web.volumes.some(volume => volume.target === '/run/moonhub-docker'));
assert.ok(web.networks.default !== undefined);
assert.ok(web.networks.pipeline);
assert.equal(provider.networks.pipeline.ipv4_address, '172.30.90.12');
assert.equal(dind.networks.pipeline.ipv4_address, '172.30.90.11');
assert.equal(web.networks.pipeline.ipv4_address, '172.30.90.10');
console.log('Pipeline deployment smoke passed: Compose isolation, secret mount, shared control volume, and privileged boundary verified.');
const oidc = JSON.parse(execFileSync('docker', [
  'compose', '-f', 'compose.yaml', '-f', 'deploy/compose.pipeline.yaml', '-f', 'deploy/compose.oidc.yaml',
  'config', '--format', 'json',
], { cwd: root, env: { ...env, MOONHUB_OIDC_CONFIG_FILE: '/private/operator/workflow-oidc.json' }, encoding: 'utf8' }));
assert.equal(oidc.services.web.environment.MOONHUB_OIDC_CONFIG, '/run/secrets/workflow_oidc');
const oidcMount = oidc.services.web.volumes.find(v => v.target === '/run/secrets/workflow_oidc');
assert.equal(oidcMount.source, '/private/operator/workflow-oidc.json');
assert.equal(oidcMount.read_only, true);
// Compose versions may omit an explicitly false boolean when rendering JSON.
assert.notEqual(oidcMount.bind?.create_host_path, true);
for (const name of ['ssh', 'pipeline-provider', 'pipeline-docker']) {
  assert.ok(!oidc.services[name].volumes.some(v => v.target === '/run/secrets/workflow_oidc'));
  assert.ok(!oidc.services[name].environment?.MOONHUB_OIDC_CONFIG);
}
console.log('Workflow OIDC Compose mount is read-only and restricted to Web.');

const storage = JSON.parse(execFileSync('docker', [
  'compose', '-f', 'compose.yaml', '-f', 'deploy/compose.pipeline.yaml', '-f', 'deploy/compose.storage.yaml',
  'config', '--format', 'json',
], { cwd: root, env: { ...env, MOONHUB_STORAGE_CONFIG_FILE: '/private/operator/storage.json' }, encoding: 'utf8' }));
assert.equal(storage.services.web.environment.MOONHUB_STORAGE_CONFIG, '/run/secrets/blob_storage');
const mount = storage.services.web.volumes.find(v => v.target === '/run/secrets/blob_storage');
assert.equal(mount.source, '/private/operator/storage.json');
assert.equal(mount.read_only, true);
for (const name of ['ssh', 'pipeline-provider', 'pipeline-docker']) {
  assert.ok(!storage.services[name].volumes.some(v => v.target === '/run/secrets/blob_storage'));
  assert.equal(storage.services[name].environment?.MOONHUB_STORAGE_CONFIG, undefined);
}
console.log('Storage configuration is mounted read-only into the Web service only.');

const storageAws = JSON.parse(execFileSync('docker', [
  'compose', '-f', 'compose.yaml', '-f', 'deploy/compose.pipeline.yaml',
  '-f', 'deploy/compose.storage.yaml', '-f', 'deploy/compose.storage-aws.yaml', 'config', '--format', 'json',
], { cwd: root, env: { ...env, MOONHUB_STORAGE_CONFIG_FILE: '/private/operator/storage.json', MOONHUB_STORAGE_AWS_DIR: '/private/operator/storage-aws' }, encoding: 'utf8' }));
assert.equal(storageAws.services.web.environment.AWS_CONFIG_FILE, '/run/secrets/storage_aws/config');
assert.equal(storageAws.services.web.environment.AWS_EC2_METADATA_DISABLED, 'true');
const awsMount = storageAws.services.web.volumes.find(v => v.target === '/run/secrets/storage_aws');
assert.equal(awsMount.source, '/private/operator/storage-aws');
assert.equal(awsMount.read_only, true);
for (const name of ['ssh', 'pipeline-provider', 'pipeline-docker']) {
  assert.ok(!storageAws.services[name].volumes.some(v => v.target === '/run/secrets/storage_aws'));
  assert.equal(storageAws.services[name].environment?.AWS_CONFIG_FILE, undefined);
}
console.log('Storage AWS identity is scoped to the Web service only.');
