#!/usr/bin/env node
'use strict';

/**
 * Progressive CI (RFC 0001) Fail-Closed Risk Classifier.
 *
 * Classifies a pull_request or merge_group diff into one of:
 *   - L1_DOCS_ONLY: every changed path matches the trusted docs-only allowlist.
 *   - L1_AFFECTED:  ordinary code changes mapped to affected packages/modules.
 *   - L2_FULL:      merge_group event, high-risk path match, unclassified path,
 *                   diff failure, or invalid/unreadable rules (fail-closed).
 */

const { execFileSync } = require('node:child_process');
const { readFileSync } = require('node:fs');

const DEFAULT_RULES = Object.freeze({
  version: 1,
  docsOnlyPatterns: [
    '^docs/',
    '^README\\.md$',
    '^CHANGELOG\\.md$',
    '^LICENSE$',
    '\\.md$',
  ],
  highRiskPatterns: [
    '^\\.github/',
    '^db/',
    '^deploy/',
    '^scripts/',
    '^moonhub_runner_protocol/',
    '^moonhub_server/database/',
    '^moonhub_server/identity/',
    '^moonhub_server/pipeline/oidc/',
    '^moon\\.mod\\.json$',
    '^Dockerfile',
  ],
  codePrefixes: [
    'moonhub/',
    'moonhub_api/',
    'moonhub_domain/',
    'moonhub_io/',
    'moonhub_runner_runtime/',
    'moonhub_server/',
    'moonhub_shared_types/',
    'js/',
    'src/',
    'cmd/',
    'lib/',
    'packages/',
  ],
});

function compilePatterns(list, label) {
  if (!Array.isArray(list)) {
    throw new Error(`invalid rules: ${label} must be an array`);
  }
  return list.map((pattern) => {
    if (typeof pattern !== 'string' || pattern.length === 0) {
      throw new Error(`invalid rules: ${label} entries must be non-empty strings`);
    }
    return new RegExp(pattern);
  });
}

function validateRules(raw) {
  if (!raw || typeof raw !== 'object' || raw.version !== 1) {
    throw new Error('invalid rules: version must be 1');
  }
  return {
    docsOnly: compilePatterns(raw.docsOnlyPatterns, 'docsOnlyPatterns'),
    highRisk: compilePatterns(raw.highRiskPatterns, 'highRiskPatterns'),
    codePrefixes: Array.isArray(raw.codePrefixes) &&
      raw.codePrefixes.every((p) => typeof p === 'string' && p.length > 0)
      ? raw.codePrefixes
      : (() => {
          throw new Error('invalid rules: codePrefixes must be non-empty strings');
        })(),
  };
}

function packageKeyForPath(filePath) {
  const normalized = filePath.replace(/\\/g, '/').replace(/^\.\//, '');
  const parts = normalized.split('/').filter(Boolean);
  if (parts.length <= 1) return parts[0] || '.';
  if (parts.length === 2) return parts[0];
  return `${parts[0]}/${parts[1]}`;
}

function classifyChanges({
  eventName,
  baseSha = '',
  headSha = '',
  files = null,
  diffError = null,
  rules = DEFAULT_RULES,
}) {
  if (eventName === 'merge_group') {
    return {
      tier: 'L2_FULL',
      reason: 'merge_group candidate always runs full L2 verification',
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: false,
    };
  }

  if (eventName !== 'pull_request' && eventName !== 'push') {
    return {
      tier: 'L2_FULL',
      reason: `unrecognized event '${eventName}' fails closed to L2_FULL`,
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: false,
    };
  }

  let compiled;
  try {
    compiled = validateRules(rules);
  } catch (err) {
    return {
      tier: 'L2_FULL',
      reason: `rule validation failed (${err.message}); failing closed to L2_FULL`,
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: false,
    };
  }

  if (diffError || !Array.isArray(files)) {
    return {
      tier: 'L2_FULL',
      reason: `unable to compute diff (${diffError || 'missing file list'}); failing closed to L2_FULL`,
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: false,
    };
  }

  const normalized = files
    .map((f) => (typeof f === 'string' ? f.trim().replace(/\\/g, '/') : ''))
    .filter((f) => f.length > 0);

  if (normalized.length === 0) {
    return {
      tier: 'L2_FULL',
      reason: 'empty diff file list fails closed to L2_FULL',
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: false,
    };
  }

  const highRiskFiles = [];
  const unclassifiedFiles = [];
  const codeFiles = [];
  const docsFiles = [];

  for (const file of normalized) {
    if (compiled.highRisk.some((re) => re.test(file))) {
      highRiskFiles.push(file);
    } else if (compiled.docsOnly.some((re) => re.test(file))) {
      docsFiles.push(file);
    } else if (compiled.codePrefixes.some((prefix) => file.startsWith(prefix))) {
      codeFiles.push(file);
    } else {
      unclassifiedFiles.push(file);
    }
  }

  if (highRiskFiles.length > 0) {
    return {
      tier: 'L2_FULL',
      reason: `high-risk paths changed: ${highRiskFiles.slice(0, 5).join(', ')}`,
      baseSha,
      headSha,
      affectedPackages: [...new Set(codeFiles.map(packageKeyForPath))].sort(),
      highRiskFiles,
      unclassifiedFiles,
      docsSkipped: false,
    };
  }

  if (unclassifiedFiles.length > 0) {
    return {
      tier: 'L2_FULL',
      reason: `unclassified paths changed (${unclassifiedFiles.slice(0, 5).join(', ')}); failing closed to L2_FULL`,
      baseSha,
      headSha,
      affectedPackages: [...new Set(codeFiles.map(packageKeyForPath))].sort(),
      highRiskFiles,
      unclassifiedFiles,
      docsSkipped: false,
    };
  }

  if (codeFiles.length === 0 && docsFiles.length > 0) {
    return {
      tier: 'L1_DOCS_ONLY',
      reason: `only docs allowlist files changed (${docsFiles.length} file(s)); heavy build/test skipped on PR`,
      baseSha,
      headSha,
      affectedPackages: [],
      highRiskFiles: [],
      unclassifiedFiles: [],
      docsSkipped: true,
    };
  }

  return {
    tier: 'L1_AFFECTED',
    reason: `ordinary code change across ${codeFiles.length} file(s); running fast affected checks on PR`,
    baseSha,
    headSha,
    affectedPackages: [...new Set(codeFiles.map(packageKeyForPath))].sort(),
    highRiskFiles: [],
    unclassifiedFiles: [],
    docsSkipped: false,
  };
}

function gitChangedFiles(cwd, baseSha, headSha) {
  if (!/^[0-9a-f]{40}$/.test(baseSha) || !/^[0-9a-f]{40}$/.test(headSha)) {
    throw new Error('baseSha and headSha must be 40-char lowercase hex SHAs');
  }
  const out = execFileSync(
    'git',
    ['diff', '--name-only', '--no-renames', `${baseSha}..${headSha}`],
    { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] },
  );
  return out
    .split('\n')
    .map((line) => line.trim())
    .filter(Boolean);
}

function main(argv) {
  const args = {};
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i].startsWith('--')) {
      const key = argv[i].slice(2);
      args[key] = argv[i + 1] ?? '';
      i += 1;
    }
  }
  const eventName = args.event || process.env.GITHUB_EVENT_NAME || 'pull_request';
  const baseSha = args['base-sha'] || '';
  const headSha = args['head-sha'] || '';
  let rules = DEFAULT_RULES;
  if (args.rules) {
    try {
      rules = JSON.parse(readFileSync(args.rules, 'utf8'));
    } catch (err) {
      const res = classifyChanges({
        eventName,
        baseSha,
        headSha,
        rules: null,
        diffError: `failed to read rules: ${err.message}`,
      });
      process.stdout.write(`${JSON.stringify(res, null, 2)}\n`);
      return;
    }
  }
  let files = null;
  let diffError = null;
  if (args['files-json']) {
    try {
      files = JSON.parse(args['files-json']);
    } catch (err) {
      diffError = err.message;
    }
  } else if (eventName !== 'merge_group') {
    try {
      files = gitChangedFiles(args.cwd || process.cwd(), baseSha, headSha);
    } catch (err) {
      diffError = err.message;
    }
  }
  const result = classifyChanges({
    eventName,
    baseSha,
    headSha,
    files,
    diffError,
    rules,
  });
  process.stdout.write(`${JSON.stringify(result, null, 2)}\n`);
}

if (require.main === module) {
  main(process.argv.slice(2));
}

module.exports = {
  DEFAULT_RULES,
  classifyChanges,
  gitChangedFiles,
  validateRules,
};
