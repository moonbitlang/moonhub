const { execFileSync } = require('node:child_process');
const { randomBytes } = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

// Test projects never inherit the operator's database or publish a database port.
function postgresDirectory(root, host = 'postgres') {
  const dir = fs.mkdtempSync(path.join(root, 'postgres-'));
  const password = randomBytes(32).toString('hex');
  fs.writeFileSync(path.join(dir, 'password'), password, { mode: 0o600 });
  fs.writeFileSync(path.join(dir, 'postgres.json'), JSON.stringify({
    host, user: 'postgres', database: 'moonhub', password, tls: false,
  }), { mode: 0o600 });
  return dir;
}

// The upgrade and recovery drills retain their projects for inspection.
// Keep PostgreSQL outside the deployment's container/volume inventory. Compose
// owns the default network, which the Web and SSH services use to reach it.
function startPostgres(root, project, { dump, createNetwork = true } = {}) {
  const host = project + '-postgres-' + randomBytes(4).toString('hex');
  const dir = postgresDirectory(root, host);
  const docker = args => execFileSync('docker', args, { timeout: 180000, encoding: 'utf8' });
  const image = 'postgres:16-alpine';
  if (createNetwork) {
    const fixture = path.join(dir, 'network.json');
    fs.writeFileSync(fixture, JSON.stringify({ services: { seed: { image } } }));
    const compose = ['compose', '--project-name', project, '-f', fixture];
    docker([...compose, 'create', 'seed']);
    docker([...compose, 'rm', '-f', '-v', 'seed']);
    fs.unlinkSync(fixture);
  }
  docker(['run', '-d', '--name', host, '--network', project + '_default',
    '--mount', 'type=bind,src=' + path.join(dir, 'password') + ',dst=/run/secrets/password,readonly',
    '-e', 'POSTGRES_PASSWORD_FILE=/run/secrets/password', '-e', 'POSTGRES_DB=moonhub', image]);
  docker(['exec', host, 'sh', '-ec',
    'for i in $(seq 1 60); do pg_isready -h 127.0.0.1 -U postgres -d moonhub && exit 0; sleep 1; done; exit 1']);
  if (dump) {
    const input = fs.openSync(dump, 'r');
    try {
      execFileSync('docker', ['exec', '-i', host, 'pg_restore', '-U', 'postgres', '-d', 'moonhub', '--exit-on-error'],
        { stdio: [input, 'pipe', 'inherit'], timeout: 180000 });
    } finally { fs.closeSync(input); }
  }
  return dir;
}

function dumpPostgres(dir, dump) {
  const { host } = JSON.parse(fs.readFileSync(path.join(dir, 'postgres.json')));
  const output = fs.openSync(dump, 'wx', 0o600);
  try {
    execFileSync('docker', ['exec', host, 'pg_dump', '-U', 'postgres', '-Fc', 'moonhub'],
      { stdio: ['ignore', output, 'inherit'], timeout: 180000 });
  } finally { fs.closeSync(output); }
}

if (require.main === module) console.log(postgresDirectory(process.argv[2]));
module.exports = { postgresDirectory, startPostgres, dumpPostgres };
