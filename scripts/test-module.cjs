const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const { nativePackageSelectors } = require('./self-check.cjs');

const modules = new Set(require('./workspace-modules.cjs').directories);
const DEFAULT_PACKAGE_WEIGHT = 1;
const TEST_BLOCK_PATTERN = /^[ \t]*(?:async[ \t]+)?test\b/gm;
const splitPackageFiles = new Set(['hackwaly/moonhub_server/pipeline']);

// Relative duration weights (seconds) based on package timings and estimated
// time transferred with the Web integration tests
// so LPT sharding keeps CI matrix jobs balanced around the heaviest package.
const serverPackageWeights = Object.freeze({
  'hackwaly/moonhub_server/pipeline': 253,
  // Cross-page and cross-protocol tests moved into the Web suite. Keep it
  // together so the full application is linked on one shard only.
  'hackwaly/moonhub_server/web': 63,
  'hackwaly/moonhub_server/web/api/native': 37,
  'hackwaly/moonhub_server/web/pipeline_api': 33,
  'hackwaly/moonhub_server/identity': 35,
  'hackwaly/moonhub_server/web/views/auth': 34,
  'hackwaly/moonhub_server/web/views/repositories': 28,
  'hackwaly/moonhub_server/gitops': 31,
  'hackwaly/moonhub_server/web/views/merge_requests': 26,
  'hackwaly/moonhub_server/web/views/namespaces': 17,
  'hackwaly/moonhub_server/repository': 22,
  'hackwaly/moonhub_server/collaboration': 22,
  'hackwaly/moonhub_server/web/mcp': 20,
  'hackwaly/moonhub_server/web/views/pipelines': 19,
  'hackwaly/moonhub_server/web/api/github': 13,
  'hackwaly/moonhub_server/pipeline/runtime': 13,
  'hackwaly/moonhub_server/web/views/account': 10,
  'hackwaly/moonhub_server/web/ui': 4,
  'hackwaly/moonhub_server/web/views/settings': 8,
  'hackwaly/moonhub_server/web/views/issues': 11,
  'hackwaly/moonhub_server/web/views/notifications': 3,
  'hackwaly/moonhub_server/web/git_http': 4,
  'hackwaly/moonhub_server/web/context': 6,
  'hackwaly/moonhub_server/web/views/releases': 9,
  'hackwaly/moonhub_server/database': 7,
  'hackwaly/moonhub_server/web/views/attachments': 7,
  'hackwaly/moonhub_server/webhooks': 6,
  'hackwaly/moonhub_server/releases': 6,
  'hackwaly/moonhub_server/attachments': 5,
  'hackwaly/moonhub_server/mail': 5,
  'hackwaly/moonhub_server/pipeline/workflow': 5,
  'hackwaly/moonhub_server/ssh': 4,
  'hackwaly/moonhub_server/web/api/common': 4,
  'hackwaly/moonhub_server/git_transport': 3,
  'hackwaly/moonhub_server/storage': 3,
  'hackwaly/moonhub_server/diff/compute': 3,
  'hackwaly/moonhub_server/pipeline/oidc': 3,
  'hackwaly/moonhub_server/pipeline/results': 3,
  'hackwaly/moonhub_server': 2,
});

function usage() {
  return `Usage: node scripts/test-module.cjs <${[...modules].join('|')}> [--update] [--shard <index>/<total>]`;
}

function compareStrings(a, b) {
  return a < b ? -1 : a > b ? 1 : 0;
}

function parseShardSpec(spec) {
  const match = typeof spec === 'string' && /^([1-9]\d*)\/([1-9]\d*)$/.exec(spec.trim());
  if (!match) {
    throw new Error(`Invalid --shard value: ${spec} (expected <index>/<total> with 1 <= index <= total)`);
  }
  const index = Number(match[1]);
  const total = Number(match[2]);
  if (!Number.isSafeInteger(index) || !Number.isSafeInteger(total) || index > total) {
    throw new Error(`Invalid --shard value: ${spec} (expected <index>/<total> with 1 <= index <= total)`);
  }
  return { index, total };
}

function selectShardPackages(selectors, shardSpec, weights = serverPackageWeights) {
  const { index, total } = parseShardSpec(shardSpec);
  const unique = [...new Set(selectors)].sort(compareStrings);
  if (total === 1) return unique;
  const toWeighted = items => items
    .map(selector => {
      const candidate = weights && Object.prototype.hasOwnProperty.call(weights, selector)
        ? weights[selector] : DEFAULT_PACKAGE_WEIGHT;
      const weight = Number.isFinite(candidate) && candidate > 0 ? candidate : DEFAULT_PACKAGE_WEIGHT;
      return { selector, weight };
    })
    .sort((a, b) => (b.weight - a.weight) || compareStrings(a.selector, b.selector));
  // Distribute split test-file targets first so serial per-package binaries
  // (e.g. pipeline) balance evenly across shards before placing whole packages.
  const fileTargets = unique.filter(selector => selector.endsWith('.mbt') || selector.endsWith('.mbt.md'));
  const packageTargets = unique.filter(selector => !selector.endsWith('.mbt') && !selector.endsWith('.mbt.md'));
  const buckets = Array.from({ length: total }, () => ({ load: 0, packages: [] }));
  for (const group of [toWeighted(fileTargets), toWeighted(packageTargets)]) {
    for (const item of group) {
      let best = 0;
      for (let i = 1; i < buckets.length; i++) {
        if (buckets[i].load < buckets[best].load) best = i;
      }
      buckets[best].load += item.weight;
      buckets[best].packages.push(item.selector);
    }
  }
  return buckets[index - 1].packages.sort(compareStrings);
}

function modulePackagePrefix(root, moduleName) {
  const manifest = fs.readFileSync(path.join(root, moduleName, 'moon.mod'), 'utf8');
  const match = /^name\s*=\s*"([^"]+)"/m.exec(manifest);
  if (!match) {
    throw new Error(`Missing module name in ${moduleName}/moon.mod`);
  }
  return match[1];
}

function selectorToTargetPath(selector, prefix) {
  if (selector === prefix) return '.';
  if (selector.startsWith(prefix + '/')) return selector.slice(prefix.length + 1);
  throw new Error(`Selector ${selector} does not belong to module ${prefix}`);
}

function discoverPackageTestFiles(root, moduleName, relDir) {
  const dir = path.join(root, moduleName, relDir);
  const entries = fs.readdirSync(dir, { withFileTypes: true });
  const discovered = [];
  for (const entry of entries) {
    if (!entry.isFile()) continue;
    const name = entry.name;
    if (!name.endsWith('.mbt') && !name.endsWith('.mbt.md')) continue;
    const content = fs.readFileSync(path.join(dir, name), 'utf8');
    const count = name.endsWith('.mbt.md')
      ? 1
      : (content.match(TEST_BLOCK_PATTERN) || []).length;
    if (count > 0) {
      discovered.push({
        target: relDir === '.' ? name : `${relDir}/${name}`,
        weight: Math.max(2, Math.round(count * 0.85)),
      });
    }
  }
  return discovered.sort((a, b) => compareStrings(a.target, b.target));
}

function expandShardTargets(root, moduleName, selectors, baseWeights = serverPackageWeights) {
  const prefix = modulePackagePrefix(root, moduleName);
  const targets = [];
  const weights = {};
  for (const selector of [...new Set(selectors)].sort(compareStrings)) {
    const relDir = selectorToTargetPath(selector, prefix);
    if (splitPackageFiles.has(selector)) {
      const files = discoverPackageTestFiles(root, moduleName, relDir);
      if (files.length > 0) {
        for (const file of files) {
          targets.push(file.target);
          weights[file.target] = file.weight;
        }
        continue;
      }
    }
    targets.push(relDir);
    if (baseWeights && Object.prototype.hasOwnProperty.call(baseWeights, selector)) {
      weights[relDir] = baseWeights[selector];
    }
  }
  return { targets, weights };
}

function parseArgs(argv) {
  let moduleName = null;
  let update = false;
  let shard = null;
  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--update') {
      update = true;
    } else if (arg === '--shard') {
      if (shard !== null || i + 1 >= argv.length) throw new Error(usage());
      shard = argv[++i];
    } else if (arg.startsWith('--shard=')) {
      if (shard !== null) throw new Error(usage());
      shard = arg.slice('--shard='.length);
    } else if (arg.startsWith('-')) {
      throw new Error(usage());
    } else if (moduleName === null) {
      moduleName = arg;
    } else {
      throw new Error(usage());
    }
  }
  return { moduleName, update, shard };
}

function main(moduleName, update = false, shard = null) {
  if (!modules.has(moduleName)) {
    throw new Error(usage());
  }
  const root = path.resolve(__dirname, '..');
  const allSelectors = nativePackageSelectors(root, moduleName);
  let targetArgs;
  if (shard === null) {
    targetArgs = ['-p', ...allSelectors];
  } else {
    const { targets, weights } = expandShardTargets(root, moduleName, allSelectors);
    const selected = selectShardPackages(targets, shard, weights);
    console.log(`Running ${moduleName} shard ${shard}: ${selected.length}/${targets.length} native targets`);
    if (selected.length === 0) {
      process.exitCode = 0;
      return;
    }
    targetArgs = selected;
  }
  const result = spawnSync('moon', [
    '-C', moduleName, 'test', '--target', 'native', '--strip', '--deny-warn',
    ...(update ? ['--update'] : []),
    ...targetArgs,
  ], { cwd: root, stdio: 'inherit' });
  if (result.error) throw result.error;
  process.exitCode = result.status ?? 1;
}

if (require.main === module) {
  try {
    const { moduleName, update, shard } = parseArgs(process.argv.slice(2));
    main(moduleName, update, shard);
  }
  catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}

module.exports = {
  discoverPackageTestFiles,
  expandShardTargets,
  main,
  modules,
  parseArgs,
  parseShardSpec,
  selectShardPackages,
  serverPackageWeights,
  splitPackageFiles,
};
