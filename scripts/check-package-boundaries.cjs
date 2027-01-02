const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const path = require('node:path');

const { fixture, webTestViolations } = require('./web-test-boundaries.cjs');
require('./web-test-boundaries-test.cjs');
const db = require('./database-boundaries.cjs');
require('./database-boundaries-test.cjs');
const root = path.resolve(__dirname, '..');
const { modules, directories, dependencies } = require('./workspace-modules.cjs');
const { readFileSync } = require('node:fs');
const read = file => readFileSync(path.join(root, file), 'utf8');
assert.deepEqual(Array.from(read('moon.work').matchAll(/"\.\/([^"]+)"/g), m => m[1]), directories);
const versions = new Map();
for (const [key, { directory, name }] of Object.entries(modules)) {
  const manifest = read(directory + '/moon.mod');
  assert.equal(manifest.match(/^name = "([^"]+)"/m)?.[1], name);
  for (const [, dependency, version] of manifest.matchAll(/"(hackwaly\/moonhub[^@"]*)@([^"]+)"/g)) {
    assert.ok(dependencies[key].some(k => modules[k].name === dependency), directory + ' cannot import ' + dependency);
    assert.equal(versions.get(dependency), version, directory + ' requires earlier matching ' + dependency);
  }
  versions.set(name, manifest.match(/^version = "([^"]+)"/m)[1]);
}

function packageGraph(directory, target = 'native') {
  const graph = JSON.parse(execFileSync('moon', ['tree', '--package', '--json', '--target', target], {
    cwd: path.join(root, directory),
    encoding: 'utf8',
    maxBuffer: 10 * 1024 * 1024,
  }));
  assert.equal(graph.status, 'success', JSON.stringify(graph.error));
  assert.ok([2, 3].includes(graph.version), 'Update this check for the new moon tree schema');
  db.checkDependencies(graph, target);
  return graph;
}

const graphs = Object.fromEntries(Object.entries(modules).map(([key, value]) => [
  key, packageGraph(value.directory),
]));
const packages = Object.fromEntries(Object.entries(modules).map(([key, value]) => [
  key, new Set(graphs[key].root.filter(id => graphs[key].nodes[id].module === value.name)),
]));
const packageRules = {
  server: {
    allowed: [
      'database/test_support', 'database/webhooks', 'database/repository',
      'identity/model',
      'database/identity',
      'database/mail',
      'repository/model',
      'database/attachments',
      'database/ssh',
      'database/releases',
      'database/cas',
      'database/collaboration',
      'gitops/model',
      'database/pipeline',
      'database/oidc',
      'database/results',
      'database/runtime',
      '', 'acceptance', 'attachments', 'cas', 'cmd/moonhub-diff-worker', 'collaboration', 'config', 'database',
      'diff/compute', 'git_transport', 'gitops', 'identity', 'mail', 'pipeline',
      'pipeline/oidc', 'pipeline/results', 'pipeline/runtime', 'pipeline/workflow',
      'releases', 'repository', 'ssh', 'storage', 'test_support', 'web', 'web/api/common',
      'web/api/github', 'web/api/native', 'web/assembly', 'web/assets', 'web/client', 'web/context',
      'web/commands', 'web/dto', 'web/git_http', 'web/mcp', 'web/pipeline_api', 'web/spa', 'web/testkit',
      'web/testkit/http', 'web/testkit/page', 'web/testkit/repository', 'web/testkit/browser',
      'web/ui', 'web/views/account', 'web/views/attachments', 'web/views/auth',
      'web/views/issues', 'web/views/merge_requests', 'web/views/namespaces',
      'web/views/notifications', 'web/views/pipelines', 'web/views/releases',
      'web/views/repositories', 'web/views/settings', 'webhooks',
    ],
    edges: {
      '': ['database/ssh',
        'config', 'database', 'identity', 'gitops', 'git_transport', 'repository', 'ssh', 'web',
        'pipeline', 'storage', 'pipeline/runtime', 'pipeline/oidc', 'provider',
      ],
      acceptance: ['api/v1'],
      attachments: ['cas', 'database/attachments', 'filelock', 'domain', 'database', 'identity', 'repository'],
      'cmd/moonhub-diff-worker': ['diff/protocol', 'diff/compute'],
      collaboration: ['acceptance', 'database/repository', 'database/collaboration', 'domain', 'database', 'identity', 'gitops', 'repository', 'attachments'],
      'identity/model': [],
      'database/test_support': ['database'],
      'database/identity': ['identity/model', 'database'],
      'database/mail': ['database'],
      'repository/model': [],
      'database/attachments': ['database'],
      'database/ssh': ['database'],
      'database/releases': ['database'],
      'database/cas': ['database'],
      'database/collaboration': ['gitops/model', 'database'],
      'gitops/model': [],
      'database/pipeline': ['repository/model', 'database'],
      'database/oidc': ['database', 'pipeline/workflow'],
      'database/results': ['database'],
      'database/runtime': ['database', 'pipeline/workflow'],
      database: ['domain', 'mail', 'repository'],
      'database/webhooks': ['database'],
      'database/repository': ['repository/model', 'gitops/model', 'database'],
      'diff/compute': ['diff/protocol'],
      git_transport: ['collaboration', 'database', 'domain', 'identity', 'repository'],
      gitops: ['gitops/model', 'filelock', 'domain', 'diff/protocol'],
      identity: ['database/mail', 'database/identity', 'identity/model', 'domain', 'database'],
      mail: ['database/mail', 'domain', 'database', 'identity', 'repository'],
      pipeline: ['database/collaboration', 'database/webhooks', 'database/pipeline',
        'domain', 'database', 'identity', 'gitops', 'repository', 'collaboration',
        'pipeline/workflow', 'pipeline/runtime', 'pipeline/results', 'pipeline/oidc',
        'pipeline/environment', 'pipeline/protocol', 'storage',
      ],
      'pipeline/oidc': ['database/oidc', 'database/runtime',
        'domain', 'database', 'identity', 'pipeline/runtime', 'pipeline/protocol', 'pipeline/workflow', 'repository',
      ],
      'pipeline/results': ['database/results', 'database/runtime', 'database/oidc',
        'domain', 'database', 'identity', 'repository', 'storage', 'pipeline/runtime', 'pipeline/protocol',
      ],
      'pipeline/runtime': ['acceptance', 'database/collaboration', 'database/runtime', 'database/repository',
        'pipeline/actions', 'domain', 'database', 'identity', 'gitops', 'repository', 'pipeline/workflow',
        'pipeline/protocol', 'pipeline/environment', 'cas', 'storage',
      ],
      'pipeline/workflow': ['api/v1', 'pipeline/protocol', 'pipeline/actions', 'pipeline/environment'],
      releases: ['database/releases', 'database/repository', 'domain', 'database', 'identity', 'repository', 'gitops', 'storage'],
      cas: ['database/cas', 'domain', 'database', 'identity', 'repository', 'storage'],
      repository: ['repository/model', 'database/repository', 'filelock', 'domain', 'config', 'database', 'identity', 'gitops'],
      test_support: ['database/test_support', 'database', 'gitops', 'repository'],
      web: [
        'attachments', 'cas', 'collaboration', 'config', 'database', 'domain', 'gitops', 'identity',
        'mail', 'pipeline', 'pipeline/oidc', 'pipeline/results', 'pipeline/runtime', 'releases',
        'repository', 'storage', 'web/api/github', 'web/api/native', 'web/assembly', 'web/assets', 'web/client',
        'web/context', 'web/git_http', 'web/mcp', 'web/pipeline_api', 'web/views/account',
        'web/views/attachments', 'web/views/auth', 'web/views/issues', 'web/views/merge_requests',
        'web/views/namespaces', 'web/views/notifications', 'web/views/pipelines',
        'web/views/releases', 'web/views/repositories', 'web/views/settings', 'webhooks',
      ],
      ssh: ['cas', 'database/ssh', 'database/repository', 'domain', 'database', 'identity', 'gitops', 'git_transport', 'repository', 'collaboration'],
      webhooks: ['database/webhooks', 'database/repository', 'domain', 'database', 'identity', 'repository', 'gitops'],
      'web/views/releases': ['releases', 'domain', 'repository', 'web/context', 'web/ui'],
      'web/git_http': ['cas', 'database', 'domain', 'git_transport', 'identity', 'pipeline/runtime', 'repository', 'storage', 'web/context'],
      'web/api/native': [
        'api/v1', 'web/api/common', 'cas', 'releases', 'webhooks', 'domain', 'database', 'identity', 'repository', 'ssh',
        'gitops', 'collaboration', 'pipeline', 'pipeline/runtime', 'attachments', 'web/dto', 'web/commands', 'web/context',
      ],
      'web/api/github': [
        'web/api/common', 'domain', 'database', 'identity', 'repository', 'collaboration', 'pipeline/runtime',
        'pipeline/results', 'releases', 'web/context',
      ],
      'web/api/common': ['domain'],
      'web/mcp': [
        'diff/protocol',
        'domain', 'database', 'identity', 'repository', 'ssh', 'gitops', 'collaboration', 'pipeline',
        'pipeline/runtime', 'attachments', 'web/dto', 'web/commands', 'web/context',
      ],
      'web/commands': ['api/v1', 'cas', 'domain', 'database', 'identity', 'attachments', 'collaboration', 'repository', 'gitops'],
      'web/dto': ['pipeline/environment', 'api/v1', 'domain', 'collaboration', 'pipeline/runtime', 'ssh'],
      'web/pipeline_api': [
        'acceptance', 'domain', 'identity', 'pipeline/protocol', 'pipeline/runtime', 'pipeline/results', 'pipeline/oidc',
        'web/context',
      ],
      'web/assets': ['domain'],
      'web/context': [
        'cas', 'releases', 'diff/protocol', 'webhooks', 'domain', 'database', 'gitops', 'identity', 'repository',
        'pipeline/runtime', 'pipeline/results', 'pipeline/oidc', 'web/ui',
      ],
      'web/ui': ['diff/protocol', 'gitops', 'domain', 'identity', 'repository', 'collaboration', 'web/assets', 'web/spa'],
      'web/spa': [],
      'web/client': ['web/spa', 'domain', 'diff/protocol'],
      'web/views/notifications': ['collaboration', 'domain', 'web/context', 'web/ui'],
      'web/views/attachments': ['attachments', 'cas', 'domain', 'repository', 'web/context', 'web/ui'],
      'web/views/auth': ['domain', 'database', 'identity', 'web/context', 'web/ui'],
      'web/views/account': ['domain', 'identity', 'ssh', 'web/context', 'web/ui'],
      'web/views/namespaces': ['domain', 'identity', 'pipeline/runtime', 'repository', 'webhooks', 'web/context', 'web/ui'],
      'web/views/repositories': [
        'domain', 'database', 'gitops', 'identity', 'pipeline/runtime', 'repository', 'releases', 'ssh',
        'webhooks', 'web/assets', 'web/context', 'web/ui',
      ],
      'web/views/issues': ['domain', 'identity', 'repository', 'collaboration', 'web/assets', 'web/context', 'web/ui'],
      'web/views/merge_requests': [
        'database', 'diff/protocol',
        'domain', 'gitops', 'identity', 'repository', 'collaboration', 'pipeline/runtime', 'web/assets', 'web/context', 'web/ui',
      ],
      'web/views/settings': ['domain', 'identity', 'mail', 'repository', 'web/assets', 'web/context', 'web/ui'],
      'web/views/pipelines': [
        'web/dto',
        'domain', 'database', 'identity', 'repository', 'pipeline', 'pipeline/runtime', 'pipeline/results', 'pipeline/protocol',
        'pipeline/environment', 'web/assets', 'web/context', 'web/ui',
      ],
      'web/assembly': ['web/assets', 'web/context', 'collaboration', 'identity', 'repository'],
      'web/testkit': [
        'database/test_support', 'domain', 'database', 'identity', 'repository',
        'web/context', 'web/testkit/http',
      ],
      'web/testkit/http': [],
      'web/testkit/page': [
        'database', 'repository', 'web/context', 'web/assembly', 'web/testkit',
      ],
      'web/testkit/repository': ['web/assembly', 'pipeline/runtime', 'releases', 'database', 'gitops', 'test_support', 'web/context', 'web/testkit'],
      'web/testkit/browser': ['web/assembly', 'gitops', 'releases', 'web/context', 'web/testkit'],
    },
  },
  runner: {
    allowed: ['cmd/moonhub-runner', 'provider'],
    edges: {
      'cmd/moonhub-runner': ['provider'],
      provider: [],
    },
  },
  runner_runtime: {
    allowed: ['runner', 'runner/cli', 'runner/platform', 'test_support'],
    edges: {
      runner: ['pipeline/protocol', 'pipeline/environment', 'pipeline/actions', 'runner/platform'],
      'runner/cli': ['runner', 'pipeline/protocol', 'runner/platform'],
      'runner/platform': [],
      test_support: [],
    },
  },
  runner_protocol: {
    allowed: ['pipeline/actions', 'pipeline/environment', 'pipeline/protocol'],
    edges: {
      'pipeline/actions': [],
      'pipeline/environment': [],
      'pipeline/protocol': ['pipeline/actions', 'pipeline/environment'],
    },
  },
  cli: { allowed: ['cli', 'cmd/moonhub'], edges: { cli: ['dispatch', 'api/v1', 'domain', 'diff/protocol'], 'cmd/moonhub': ['cli'] } },
  shared_types: { allowed: ['dispatch', 'environment', 'ids', ''], edges: {} },
  domain: { allowed: [''], edges: {} },
  api: { allowed: ['v1'], edges: {} },
  diff_protocol: { allowed: [''], edges: {} },
  io: { allowed: ['filelock', 'client', 'xet'], edges: {} },
};

const failures = webTestViolations(graphs.server);
for (const [moduleKey, { name: moduleName }] of Object.entries(modules)) {
  const graph = graphs[moduleKey];
  const local = packages[moduleKey];
  const rules = packageRules[moduleKey];
  for (const id of local) {
    const rel = graph.nodes[id].rel;
    if (moduleKey === 'server' && rel !== 'database' && rel !== 'web/client') {
      const api = read(path.join('moonhub_server', rel, 'pkg.generated.mbti'));
      if (!db.checkInterface(api)) {
        failures.push(rel + ' exposes a database implementation type');
      }
    }
    if (!rules.allowed.includes(rel)) failures.push(`Unclassified package in ${moduleName}: ${rel}`);
  }
  for (const edge of graph.edges) {
    if (!local.has(edge.from)) continue;
    const from = graph.nodes[edge.from].rel;
    const target = graph.nodes[edge.to];
    const production = edge.kinds.includes('source');
    if (local.has(edge.to) && production && !rules.edges[from]?.includes(target.rel)) {
      failures.push(`${moduleName}/${from || '(root)'} must not import ${target.rel || '(root)'} in production`);
    }
    if (production && local.has(edge.to) && target.rel === 'test_support' && !fixture(from)) {
      failures.push(`${moduleName}/${from || '(root)'} must not import test fixtures in production`);
    }
    const external = {
      shared_types: [], api: [], runner_protocol: [], domain: ['moonbit-community/email'],
      diff_protocol: ['moonbit-community/moondiff'], io: ['moonbitlang/async'],
    };
    if (external[moduleKey] && target.module !== 'moonbitlang/core' && target.module !== moduleName &&
        !dependencies[moduleKey].some(key => modules[key].name === target.module) &&
        !external[moduleKey].includes(target.module)) {
      failures.push(`${moduleName}/${from} must not import ${edge.to}`);
    }
    if (moduleKey === 'server' && ['pipeline/runtime', 'pipeline/results', 'pipeline/oidc'].includes(from) && local.has(edge.to) && target.rel === 'pipeline') {
      failures.push(`${from} must not depend on Pipeline orchestration, including in tests`);
    }
    if (moduleKey === 'server' && from === 'pipeline/runtime' && local.has(edge.to) && ['pipeline/results', 'pipeline/oidc'].includes(target.rel)) {
      failures.push(`${from} must not depend on Results or OIDC, including in tests`);
    }
    if (moduleKey === 'server' && from === 'web/dto' && (
      target.module === 'moonbitlang/moonback' ||
      (target.module === 'moonbitlang/async' && /^http(?:\/|$)/.test(target.rel)) ||
      target.module === 'moonbit-community/postgres' ||
      (local.has(edge.to) && target.rel === 'database')
    )) {
      failures.push('web/dto must not directly depend on Moonback, HTTP or database packages');
    }
    if (moduleKey === 'server' && from === 'web/api/common' && production &&
        !['moonbitlang/core', 'moonbitlang/moonback', 'moonbitlang/async'].includes(target.module) &&
        !(target.module === modules.domain.name && target.rel === '')) {
      failures.push('web/api/common must depend only on shared domain, Moonback, async and core');
    }
    if (moduleKey === 'server' && ['web/api/native', 'web/api/github'].includes(from) &&
        ['web/api/native', 'web/api/github'].includes(target.rel) && from !== target.rel) {
      failures.push(`${from} must not depend on sibling API adapter ${target.rel}, including in tests`);
    }
    const fromWeb = from === 'web' || from.startsWith('web/');
    if (target.module === 'moonbitlang/moonback' && !fromWeb) {
      failures.push(`${moduleName}/${from || '(root)'} must not depend on the Web framework`);
    }
    if (moduleKey === 'server' && local.has(edge.to) &&
        (target.rel === 'web' || target.rel.startsWith('web/')) && !fromWeb && from !== '' && from !== 'test_support') {
      failures.push(`${from} must not depend on web packages, including in tests`);
    }
    if (moduleKey === 'server' && from.startsWith('web/views/') &&
        target.rel.startsWith('web/views/') && from !== target.rel) {
      failures.push(`${from} must not depend on sibling page package ${target.rel}`);
    }
  }
}

// The native graph omits the browser client's JS-only edges.
const browser = packageGraph(modules.server.directory, 'js');
const client = browser.root.find(id => browser.nodes[id].rel === 'web/client');
assert.ok(client !== undefined, 'Missing web/client in the JS package graph');
for (const edge of browser.edges) {
  if (edge.from !== client || !edge.kinds.includes('source')) continue;
  const target = browser.nodes[edge.to];
  if (Object.values(modules).some(module => module.name === target.module) &&
      !(target.module === modules.server.name && target.rel === 'web/spa') &&
      ![modules.domain.name, modules.diff_protocol.name].includes(target.module)) {
    failures.push(`web/client must not import ${target.module}/${target.rel}`);
  }
}

function assertNoModuleImport(sourceKey, forbiddenKeys) {
  const graph = graphs[sourceKey];
  const local = packages[sourceKey];
  for (const edge of graph.edges) {
    if (!local.has(edge.from)) continue;
    const targetModule = graph.nodes[edge.to].module;
    if (forbiddenKeys.some(key => modules[key].name === targetModule)) {
      failures.push(`${modules[sourceKey].name}/${graph.nodes[edge.from].rel} must not depend on ${targetModule}`);
    }
  }
}

assertNoModuleImport('cli', ['server', 'runner', 'runner_runtime', 'runner_protocol']);
assertNoModuleImport('runner_protocol', ['server', 'cli', 'runner']);
assertNoModuleImport('runner_runtime', ['server', 'cli', 'runner']);
assertNoModuleImport('runner', ['server', 'cli']);

for (const moduleKey of Object.keys(modules)) {
  assert.ok(packages[moduleKey].size > 0, `Expected packages in ${modules[moduleKey].name}`);
}

assert.deepEqual(failures, [], failures.join('\n'));
const violations = db.inventory();
assert.deepEqual(violations, [], violations.join('\n'));
const count = Object.values(packages).reduce((total, local) => total + local.size, 0);
console.log(`Package boundaries verified for ${count} packages across ${Object.keys(modules).length} modules.`);
