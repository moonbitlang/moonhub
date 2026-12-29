#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const a = process.argv.slice(2);
const line = a.join(' ');
fs.appendFileSync(process.env.TEST_LOG, line + '\n');
if (a[0] === 'compose' && a.includes('build')) {
  fs.appendFileSync(process.env.TEST_LOG, 'compose-base ' + process.env.MOONHUB_BASE_IMAGE + '\n');
}
const fail = process.env.TEST_FAIL;
if (line.includes(' python3 scripts/pr-sha-refs.py preflight ')) process.exit(fail === 'preflight' ? 1 : 0);
if (fail === 'migrate' && line.includes(' web python3 scripts/pr-sha-refs.py upgrade ')) process.exit(1);
if (fail === 'export' && (line.startsWith('save ') || line.includes('docker.sock save '))) {
  process.stdout.write('incomplete export');
  process.exit(1);
}
const id = n => 'sha256:' + String(n).repeat(64);
const roles = ['web', 'ssh'];
const volume = (Destination, Name) => ({ Type: 'volume', Destination, Name, RW: true });
const bind = Destination => ({ Type: 'bind', Destination, Source: '/old/secret', RW: false });
const containers = roles.map((role, i) => ({
  Id: role + '-id', Image: id(i < 2 ? 1 : i),
  Config: { Labels: { 'com.docker.compose.service': role }, Env: ['LITERAL=$not_an_env'],
    Entrypoint: ['/entrypoint'], Cmd: [role], User: '', WorkingDir: '/app',
    Healthcheck: { Test: ['CMD-SHELL', 'test "$(true)" = ""'], Interval: 1000000000, Timeout: 1000000000, Retries: 3 } },
  HostConfig: { RestartPolicy: { Name: 'unless-stopped' }, Privileged: false, ReadonlyRootfs: false,
    PortBindings: role === 'web' ? { '8080/tcp': [{ HostPort: '8080', HostIp: '127.0.0.1' }] } :
      role === 'ssh' ? { '2222/tcp': [{ HostPort: '2222', HostIp: '127.0.0.1' }] } : {} },
  Mounts: role === 'web' ? [volume('/data', 'old_data'), bind('/run/secrets/root_password'), bind('/run/secrets/ssh-import')] :
    [volume('/data', 'old_data'), volume('/var/lib/moonhub/ssh', 'old_keys')],
  NetworkSettings: { Networks: { old_default: { IPAMConfig: null } } },
}));
if (process.env.TEST_BAD_MOUNT === '1') containers[0].Mounts.push(bind('/unsupported-secret'));
if (process.env.TEST_OIDC === '1') {
  containers[0].Mounts.push(bind('/run/secrets/workflow_oidc'));
  containers[0].Config.Env.push('MOONHUB_OIDC_CONFIG=/run/secrets/workflow_oidc');
}
if (process.env.TEST_MISSING_POSTGRES !== '1') {
  for (const container of containers.filter(c => ['web-id', 'ssh-id'].includes(c.Id))) {
    container.Mounts.push({ ...bind('/run/secrets/moonhub-postgres'),
      Source: process.env.TEST_LIVE_POSTGRES_DIR || process.env.MOONHUB_POSTGRES_CONFIG_DIR });
    container.Config.Env.push('MOONHUB_POSTGRES_CONFIG=/run/moonhub/postgres.json');
  }
}
if (process.env.TEST_STORAGE_CONFIG === '1') {
  containers[0].Mounts.push(bind('/run/secrets/blob_storage'));
  containers[0].Config.Env.push('MOONHUB_STORAGE_CONFIG=/run/secrets/blob_storage');
}
if (process.env.TEST_STORAGE_AWS === '1') {
  containers[0].Mounts.push(bind('/run/secrets/storage_aws'));
  containers[0].Config.Env.push('AWS_CONFIG_FILE=/run/secrets/storage_aws/config');
}
if (process.env.TEST_RESTORED_COMPOSE) {
  const { volumes } = JSON.parse(fs.readFileSync(process.env.TEST_RESTORED_COMPOSE));
  for (const { Mounts } of containers) for (const mount of Mounts) {
    if (mount.Destination === '/data') mount.Name = volumes.data.name;
    if (mount.Destination === '/var/lib/moonhub/ssh') mount.Name = volumes['ssh-host-keys'].name;
  }
}
if (process.env.TEST_RESOURCE_LIMITS === '1') for (const c of containers) Object.assign(c.HostConfig, {
  CgroupParent: 'moonhub.slice', CgroupnsMode: 'private', NanoCpus: 500000000,
  Memory: 536870912, MemorySwap: 536870912, PidsLimit: 128,
  LogConfig: { Type: 'json-file', Config: { 'max-size': '10m', 'max-file': '3' } },
});
function out(value) { console.log(typeof value === 'string' ? value : JSON.stringify(value)); }
if (/(^| )build /.test(line)) {
  if (fail === 'build' || (fail === 'base-build' && line.includes('base.Dockerfile'))) process.exit(1);
  if (line.includes('base.Dockerfile')) fs.writeFileSync(process.env.TEST_LOG + '.base', 'built');
  process.exit(0);
}
if (a[0] === 'compose' && line.endsWith('config --format json')) {
  fs.appendFileSync(process.env.TEST_LOG, `resolved-root-user=${process.env.MOONHUB_ROOT_USER || 'root'}\n`);
  out({
    volumes: { data: { name: process.env.MOONHUB_DATA_VOLUME || 'old_data' },
      'ssh-host-keys': { name: process.env.MOONHUB_SSH_KEYS_VOLUME || 'old_keys' } },
    services: { web: { environment: [`MOONHUB_ROOT_USER=${process.env.MOONHUB_ROOT_USER || 'root'}`], volumes: [{ target: '/run/secrets/moonhub-postgres', source: process.env.MOONHUB_POSTGRES_CONFIG_DIR }] } },
    networks: { default: { name: 'fixture_default' } },
  });
}
else if (a.at(-1) === '-' && a.includes('node') && ['exec', 'run'].includes(a[0])) {
  if (!fs.readFileSync(0, 'utf8').includes('current_schema()')) process.exit(1);
  if (a[0] === 'run' && fail === 'empty-schema') process.exit(1);
  out((a[0] === 'run' && fail === 'wrong-schema' ? '2' : '1').repeat(64));
}
else if (line.startsWith('image inspect ')) {
  if (fail === 'image') process.exit(1);
  if (process.env.TEST_BASE_MISSING === '1' && line.includes('moonhub-base:') && !fs.existsSync(process.env.TEST_LOG + '.base')) process.exit(1);
  if (a[2] === '-f') out(process.env.TEST_STORAGE_CHANGE === '1' ? id(9) : a.at(-1).replace('moonhub-recovery:', 'sha256:'));
  else out([{ Id: id(1) }]);
}
else if (line.startsWith('info --format')) out('linux/amd64');
else if (line.startsWith('network inspect ')) out([{ Name: 'old_default', Labels: { 'com.docker.compose.network': 'default' }, IPAM: { Config: [] } }]);
else if (line.startsWith('ps -aq --filter')) { if (process.env.TEST_FRESH !== '1') out(roles.map(r => r + '-id').join('\n')); }
else if (line.startsWith('ps -q --filter')) {
  if (process.env.TEST_FRESH !== '1') {
    const service = a.at(-1).split('=').at(-1); out(service + '-id');
  }
}
else if (line.startsWith('inspect -f {{.State.Running}}')) out('false');
else if (line.startsWith('inspect -f {{.State.Status}}')) out('running');
else if (line.startsWith('inspect ')) {
  out(containers);
}
else if (line.startsWith('cp ')) {
  if (fail === 'backup') process.exit(1);
  if (a[2] === '-') process.stdout.write('archive');
  else if (a[1].endsWith('/ssh-import') || a[1].endsWith('/storage_aws')) fs.mkdirSync(a[2]);
  else fs.writeFileSync(a[2], 'secret');
} else if (line.includes('ps -q ')) out('running-id');
else if (line.startsWith('save ')) out('image');
else if (line.startsWith('run ')) { fs.readFileSync(0); if (fail === 'extract' || (line.includes('oidc-check') && fail === 'oidc-config') || (line.includes('storage-check') && fail === 'storage-config')) process.exit(1); }
else if (line.includes('exec -T --user git web node')) { fs.readFileSync(0); if (fail === 'oidc-health') process.exit(1); }
else if (line.includes(' up ') && fail === 'start') process.exit(1);
else if (line.startsWith('exec -i ')) fs.readFileSync(0);
