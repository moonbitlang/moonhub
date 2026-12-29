const { spawnSync } = require('node:child_process');
const path = require('node:path');
const { nativePackageSelectors } = require('./self-check.cjs');

const modules = new Set(require('./workspace-modules.cjs').directories);
const DEFAULT_PACKAGE_WEIGHT = 1;

// Relative duration weights (seconds) measured across moonhub_server native packages
// so LPT sharding keeps CI matrix jobs balanced around the heaviest package.
const serverPackageWeights = Object.freeze({
  'hackwaly/moonhub_server/pipeline': 253,
  'hackwaly/moonhub_server/web/api/native': 43,
  'hackwaly/moonhub_server/web/pipeline_api': 36,
  'hackwaly/moonhub_server/identity': 35,
  'hackwaly/moonhub_server/web/views/auth': 34,
  'hackwaly/moonhub_server/web/views/repositories': 33,
  'hackwaly/moonhub_server/gitops': 31,
  'hackwaly/moonhub_server/web/views/merge_requests': 30,
  'hackwaly/moonhub_server/web/views/namespaces': 26,
  'hackwaly/moonhub_server/repository': 22,
  'hackwaly/moonhub_server/collaboration': 22,
  'hackwaly/moonhub_server/web/mcp': 22,
  'hackwaly/moonhub_server/web/views/pipelines': 21,
  'hackwaly/moonhub_server/web/api/github': 17,
  'hackwaly/moonhub_server/web': 15,
  'hackwaly/moonhub_server/pipeline/runtime': 13,
  'hackwaly/moonhub_server/web/views/account': 12,
  'hackwaly/moonhub_server/web/ui': 12,
  'hackwaly/moonhub_server/web/views/settings': 11,
  'hackwaly/moonhub_server/web/views/issues': 11,
  'hackwaly/moonhub_server/web/views/notifications': 11,
  'hackwaly/moonhub_server/web/git_http': 11,
  'hackwaly/moonhub_server/web/context': 9,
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
  const weighted = unique
    .map(selector => {
      const candidate = weights && Object.prototype.hasOwnProperty.call(weights, selector)
        ? weights[selector] : DEFAULT_PACKAGE_WEIGHT;
      const weight = Number.isFinite(candidate) && candidate > 0 ? candidate : DEFAULT_PACKAGE_WEIGHT;
      return { selector, weight };
    })
    .sort((a, b) => (b.weight - a.weight) || compareStrings(a.selector, b.selector));
  const buckets = Array.from({ length: total }, () => ({ load: 0, packages: [] }));
  for (const item of weighted) {
    let best = 0;
    for (let i = 1; i < buckets.length; i++) {
      if (buckets[i].load < buckets[best].load) best = i;
    }
    buckets[best].load += item.weight;
    buckets[best].packages.push(item.selector);
  }
  return buckets[index - 1].packages.sort(compareStrings);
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
  const selectors = shard === null ? allSelectors : selectShardPackages(allSelectors, shard);
  if (shard !== null) {
    console.log(`Running ${moduleName} shard ${shard}: ${selectors.length}/${allSelectors.length} native packages`);
    if (selectors.length === 0) {
      process.exitCode = 0;
      return;
    }
  }
  const result = spawnSync('moon', [
    '-C', moduleName, 'test', '--target', 'native', '--strip', '--deny-warn',
    ...(update ? ['--update'] : []),
    '-p', ...selectors,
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

module.exports = { main, modules, parseArgs, parseShardSpec, selectShardPackages, serverPackageWeights };
