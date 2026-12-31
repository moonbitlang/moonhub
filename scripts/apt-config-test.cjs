const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const root = path.resolve(__dirname, '..');
const temporary = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-apt-test-'));
try {
  const args = { DEBIAN_MIRROR: 'http://mirrors.ustc.edu.cn/debian', DEBIAN_SECURITY_MIRROR: 'http://mirrors.ustc.edu.cn/debian-security' };
  const configure = (extra = {}) => spawnSync('sh', [path.join(root, 'deploy/configure-apt.sh'), temporary], {
    env: { ...process.env, ...args, MOONHUB_USE_CN_MIRRORS: '1', ...extra }, encoding: 'utf8', timeout: 5000,
  });
  const sources = path.join(temporary, 'sources.list.d/debian.sources');
  const network = path.join(temporary, 'apt.conf.d/99moonhub-network');
  const stanza = (uri, suites) => `Types: deb\nURIs: ${uri}\nSuites: ${suites}\nComponents: main\nSigned-By: /usr/share/keyrings/debian-archive-keyring.gpg\n`;
  let result = configure({ MOONHUB_USE_CN_MIRRORS: '' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(sources, 'utf8'), stanza('http://deb.debian.org/debian', 'bookworm bookworm-updates') + '\n' + stanza('http://deb.debian.org/debian-security', 'bookworm-security'), 'default did not use official sources');
  result = configure();
  assert.equal(result.status, 0, result.stderr);
  const expected = stanza(args.DEBIAN_MIRROR, 'bookworm bookworm-updates') + '\n' + stanza(args.DEBIAN_SECURITY_MIRROR, 'bookworm-security');
  assert.equal(fs.readFileSync(sources, 'utf8'), expected);
  assert.equal(fs.readFileSync(network, 'utf8'), 'Acquire::http::Timeout "30";\nAcquire::https::Timeout "30";\nAcquire::Retries "2";\nAPT::Update::Error-Mode "any";\n');
  assert.equal(configure().status, 0);
  assert.equal(fs.readFileSync(sources, 'utf8'), expected, 'repeat configuration appended duplicate sources');
  for (const bad of ['file:///tmp/repository', 'http://', 'http://example.invalid\nTrusted: yes']) {
    for (const key of Object.keys(args)) {
      assert.notEqual(configure({ [key]: bad }).status, 0, `${key} accepted invalid mirror`);
      assert.equal(fs.readFileSync(sources, 'utf8'), expected, 'invalid input changed existing sources');
    }
  }
  for (const bad of ['true', '2', ' 1']) {
    assert.notEqual(configure({ MOONHUB_USE_CN_MIRRORS: bad }).status, 0);
    assert.equal(fs.readFileSync(sources, 'utf8'), expected, 'invalid switch changed existing sources');
  }
  result = configure({ MOONHUB_USE_CN_MIRRORS: '0' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(sources, 'utf8'), stanza('http://deb.debian.org/debian', 'bookworm bookworm-updates') + '\n' + stanza('http://deb.debian.org/debian-security', 'bookworm-security'), 'disabled switch retained domestic mirror overrides');
  assert.equal(configure({ MOONHUB_USE_CN_MIRRORS: '1', DEBIAN_MIRROR: '', DEBIAN_SECURITY_MIRROR: '' }).status, 0);
  assert.equal(fs.readFileSync(sources, 'utf8'), expected, 'empty overrides did not use domestic defaults');
  result = configure({ DEBIAN_MIRROR: 'http://deb.debian.org/debian', DEBIAN_SECURITY_MIRROR: 'https://deb.debian.org/debian-security' });
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.readFileSync(sources, 'utf8'), stanza('http://deb.debian.org/debian', 'bookworm bookworm-updates') + '\n' + stanza('https://deb.debian.org/debian-security', 'bookworm-security'));
  const dockerfile = fs.readFileSync(path.join(root, 'deploy/base.Dockerfile'), 'utf8');
  assert.ok(dockerfile.includes('ARG MOONHUB_USE_CN_MIRRORS=0'));
  for (const compose of ['compose.yaml']) {
    assert.ok(fs.readFileSync(path.join(root, compose), 'utf8').includes('MOONHUB_BASE_IMAGE: ${MOONHUB_BASE_IMAGE:-moonhub-base:local}'));
  }
  for (const [key, value] of Object.entries(args)) assert.ok(dockerfile.includes(`ARG ${key}=${value}`));
  assert.ok(dockerfile.includes('RUN moon update && node scripts/resolve-dependencies.cjs'));
  const runnerDockerfile = fs.readFileSync(path.join(root, 'deploy/ubuntu/Dockerfile'), 'utf8');
  assert.ok(runnerDockerfile.includes('for attempt in 1 2 3; do'), 'Ubuntu runner apt install must retry archive publication races');
  assert.ok(runnerDockerfile.includes('rm -rf /var/lib/apt/lists/*; \\\n        sleep 5;'), 'Ubuntu runner apt retries must refresh indexes before retrying package downloads');
  const runnerDependencies = runnerDockerfile.indexOf('RUN moon update && node scripts/resolve-dependencies.cjs');
  const runnerBuild = runnerDockerfile.indexOf('RUN MOON_CC=clang moon -C moonhub_runner build');
  assert.ok(runnerDependencies >= 0 && runnerDependencies < runnerBuild, 'VM bundle must resolve workspace dependencies before building');
  assert.ok(dockerfile.includes('RUN npm ci --no-audit --no-fund'));
  const mainDockerfile = fs.readFileSync(path.join(root, 'Dockerfile'), 'utf8');
  assert.ok(mainDockerfile.includes('ARG MOONHUB_BASE_IMAGE=moonhub-base:local'));
  assert.ok(mainDockerfile.includes('COPY --from=build /src/_build/native/release/build/hackwaly/moonhub_server/moonhub_server.exe /usr/local/bin/moonhub'));
  assert.ok(mainDockerfile.includes('FROM ${MOONHUB_BASE_IMAGE} AS base'));
  const installer = path.join(root, 'deploy/install-server-git.sh');
  const git = fs.readFileSync(installer, 'utf8');
  const gitVersionMatch = git.match(/^version=(\d+\.\d+\.\d+)$/m);
  assert.ok(gitVersionMatch, 'deploy/install-server-git.sh must pin an exact Git version');
  const gitVersion = gitVersionMatch[1];
  assert.match(git, /^sha256=[0-9a-f]{64}$/m);
  assert.ok(git.includes('https://www.kernel.org/pub/software/scm/git/$archive'));
  assert.ok(git.includes('make -j2 ') && git.includes('USE_LIBPCRE2=1'));
  assert.ok(git.includes('merge-tree --write-tree --merge-base=HEAD'));
  const gitBuild = mainDockerfile.split('FROM base AS server-git\n');
  assert.equal(gitBuild.length, 2);
  assert.doesNotMatch(gitBuild[0] + dockerfile, /moonhub-git|server-git/);
  const [builder, runtime] = gitBuild[1].split('FROM base AS runtime\n');
  assert.ok(builder.includes('RUN sh install-server-git.sh download\nRUN --network=none sh install-server-git.sh install'));
  assert.doesNotMatch(builder + runtime, /^FROM /m);
  assert.ok(runtime.includes('COPY --from=server-git /opt/moonhub-git /opt/moonhub-git'));
  assert.ok(runtime.includes('sh /tmp/install-server-git.sh activate'));

  // A successful HTTP transfer with the wrong content must fail before extraction.
  const fakeCurl = path.join(temporary, 'curl');
  fs.writeFileSync(fakeCurl, '#!/bin/sh\nwhile [ "$1" != -o ]; do shift; done\necho corrupt > "$2"\n', { mode: 0o755 });
  for (const action of ['download', 'install']) {
    const check = spawnSync('sh', [installer, action], {
      cwd: temporary, encoding: 'utf8', timeout: 5000,
      env: { PATH: temporary + ':/usr/bin:/bin', LC_ALL: 'C' },
    });
    assert.equal(check.status, 1, check.stderr);
    assert.ok(check.stdout.includes(`git-${gitVersion}.tar.xz: FAILED`), check.stdout);
  }
  const sharedBase = mainDockerfile.split('FROM base AS assets')[0];
  const basePath = sharedBase.match(/^ENV PATH="([^"]+)"$/m)?.[1].split(':');
  assert.ok(basePath, 'shared application base must restore administrative PATH');
  for (const directory of ['/opt/moon/bin', '/usr/local/sbin', '/usr/local/bin', '/usr/sbin', '/usr/bin', '/sbin', '/bin']) {
    assert.ok(basePath.includes(directory), `shared application base PATH is missing ${directory}`);
  }
  assert.ok(sharedBase.includes('RUN --network=none command -v groupadd && command -v useradd && command -v usermod && command -v gosu'));
  assert.ok(mainDockerfile.includes('RUN --network=none npm run build'));
  assert.ok(mainDockerfile.includes('COPY moonhub_server/web/client/ moonhub_server/web/client/'));
  const assetsStage = mainDockerfile.split('FROM base AS assets')[1].split('RUN --network=none npm run build')[0];
  for (const pkg of ['shared_types', 'domain', 'diff_protocol']) {
    assert.ok(assetsStage.includes(`COPY moonhub_${pkg}/ moonhub_${pkg}/`));
  }
  assert.ok(mainDockerfile.includes('COPY moonhub_server/storage/s3/*.mjs /app/moonhub_server/storage/s3/'));
  assert.ok(mainDockerfile.includes('COPY --from=base /opt/moonhub-storage/node_modules /app/moonhub_server/storage/s3/node_modules'));
  assert.ok(mainDockerfile.includes('chmod a+rx /app /app/deploy /app/scripts'));
  assert.ok(mainDockerfile.includes('moon -C moonhub_server build --target native --release --deny-warn'));
  assert.ok(!/\bmoon\s+test\b/.test(mainDockerfile), 'image assembly must not execute the test suite');
  assert.ok(dockerfile.includes('RUN sh /tmp/configure-apt.sh && rm /tmp/configure-apt.sh'));
  console.log('APT configuration tests passed: domestic/default source switch, security updates, signatures, fail-fast policy, overrides and all Debian stages.');
} finally {
  fs.rmSync(temporary, { recursive: true, force: true });
}
