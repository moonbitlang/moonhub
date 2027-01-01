#!/usr/bin/env node
'use strict';

const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SUPPORTED_MANIFEST_VERSION = 1;
const VALID_OS = new Set(['linux', 'darwin', 'windows']);
const VALID_ARCH = new Set(['x86_64', 'aarch64', 'arm64']);
const VALID_CHANNELS = new Set(['latest', 'nightly', 'pinned']);
const VALID_ROLES = new Set([
  'toolchain',
  'core',
  'deps_lock',
  'deps_bundle',
  'test_data',
]);
const VALID_SOURCES = new Set([
  'immutable_release',
  'cache_v4',
  'workspace',
  'artifact_v4',
]);
const SHA256_HEX_RE = /^[0-9a-f]{64}$/;
const SHA256_PREFIXED_RE = /^sha256:[0-9a-f]{64}$/;
const FORBIDDEN_PATH_SEGMENTS = new Set([
  '.ssh',
  '.aws',
  '.gnupg',
  '.kube',
  '.moonhub',
]);

function sha256Hex(buffer) {
  return crypto.createHash('sha256').update(buffer).digest('hex');
}

function manifestIdFromBytes(rawBytes) {
  const buf = Buffer.isBuffer(rawBytes) ? rawBytes : Buffer.from(rawBytes, 'utf8');
  return 'sha256:' + sha256Hex(buf);
}

/**
 * Lightweight strict JSON duplicate-key scanner (RFC 0006 strict validation).
 */
function findDuplicateJsonKey(text) {
  let i = 0;
  const n = text.length;
  function skipWs() {
    while (i < n && (text[i] === ' ' || text[i] === '\t' || text[i] === '\n' || text[i] === '\r')) {
      i++;
    }
  }
  function readString() {
    if (text[i] !== '"') return null;
    let start = i;
    i++;
    while (i < n) {
      const ch = text[i];
      if (ch === '\\') {
        i += 2;
      } else if (ch === '"') {
        i++;
        return JSON.parse(text.slice(start, i));
      } else {
        i++;
      }
    }
    return null;
  }
  function scanValue() {
    skipWs();
    if (i >= n) return null;
    const ch = text[i];
    if (ch === '{') {
      i++;
      const keys = new Set();
      skipWs();
      if (text[i] === '}') {
        i++;
        return null;
      }
      while (i < n) {
        skipWs();
        const key = readString();
        if (key === null) return null;
        if (keys.has(key)) return key;
        keys.add(key);
        skipWs();
        if (text[i] !== ':') return null;
        i++;
        const dup = scanValue();
        if (dup !== null) return dup;
        skipWs();
        if (text[i] === ',') {
          i++;
          continue;
        }
        if (text[i] === '}') {
          i++;
          return null;
        }
        return null;
      }
    } else if (ch === '[') {
      i++;
      skipWs();
      if (text[i] === ']') {
        i++;
        return null;
      }
      while (i < n) {
        const dup = scanValue();
        if (dup !== null) return dup;
        skipWs();
        if (text[i] === ',') {
          i++;
          continue;
        }
        if (text[i] === ']') {
          i++;
          return null;
        }
        return null;
      }
    } else if (ch === '"') {
      readString();
    } else {
      while (i < n && !',]} \t\r\n'.includes(text[i])) i++;
    }
    return null;
  }
  return scanValue();
}

function validateSafeRelativePath(relPath) {
  if (typeof relPath !== 'string' || relPath.length === 0 || relPath.length > 512) {
    return 'path must be a non-empty string up to 512 chars';
  }
  if (relPath.includes('\0') || relPath.includes('\\') || relPath.startsWith('/')) {
    return 'path must be a relative POSIX path without NUL or backslashes';
  }
  if (/^[a-zA-Z]:/.test(relPath)) {
    return 'path must not contain a drive prefix';
  }
  const segments = relPath.split('/');
  for (const seg of segments) {
    if (seg === '' || seg === '.' || seg === '..') {
      return 'path must not contain empty, "." or ".." segments';
    }
    if (FORBIDDEN_PATH_SEGMENTS.has(seg.toLowerCase())) {
      return `path references forbidden sensitive segment: ${seg}`;
    }
  }
  return null;
}

function assertNoEscapingSymlink(rootDir, relPath) {
  const realRoot = fs.realpathSync(rootDir);
  const segments = relPath.split('/');
  let cur = realRoot;
  for (const seg of segments) {
    cur = path.join(cur, seg);
    const stat = fs.lstatSync(cur);
    if (stat.isSymbolicLink()) {
      throw new Error(`escaping or disallowed symlink in environment input: ${relPath}`);
    }
  }
  const resolved = path.resolve(realRoot, relPath);
  if (resolved !== realRoot && !resolved.startsWith(realRoot + path.sep)) {
    throw new Error(`path escapes root directory: ${relPath}`);
  }
  return resolved;
}

function validateManifestRaw(rawBytes, expected = {}) {
  const buf = Buffer.isBuffer(rawBytes) ? rawBytes : Buffer.from(rawBytes, 'utf8');
  const manifestId = manifestIdFromBytes(buf);
  const text = buf.toString('utf8');

  if (expected.manifestId && expected.manifestId !== manifestId) {
    return {
      ok: false,
      code: 'manifest_digest_mismatch',
      message: `Manifest SHA-256 mismatch: expected ${expected.manifestId}, got ${manifestId}`,
      manifestId,
    };
  }

  let parsed;
  try {
    parsed = JSON.parse(text);
  } catch (err) {
    return {
      ok: false,
      code: 'invalid_json',
      message: `Invalid environment manifest JSON: ${err.message}`,
      manifestId,
    };
  }

  const dupKey = findDuplicateJsonKey(text);
  if (dupKey !== null) {
    return {
      ok: false,
      code: 'duplicate_key',
      message: `Duplicate JSON key in environment manifest: ${dupKey}`,
      manifestId,
    };
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: 'Environment manifest root must be a JSON object',
      manifestId,
    };
  }

  if (parsed.version !== SUPPORTED_MANIFEST_VERSION) {
    return {
      ok: false,
      code: 'unsupported_version',
      message: `Unsupported environment manifest version: ${String(parsed.version)} (supported: ${SUPPORTED_MANIFEST_VERSION})`,
      manifestId,
    };
  }

  if (!VALID_OS.has(parsed.os)) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: `Unsupported os: ${String(parsed.os)}`,
      manifestId,
    };
  }

  if (!VALID_ARCH.has(parsed.arch)) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: `Unsupported arch: ${String(parsed.arch)}`,
      manifestId,
    };
  }

  if (typeof parsed.base_image_digest !== 'string' || !SHA256_PREFIXED_RE.test(parsed.base_image_digest)) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: 'base_image_digest must match sha256:<64 lowercase hex>',
      manifestId,
    };
  }

  if (!VALID_CHANNELS.has(parsed.channel)) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: `Unsupported channel: ${String(parsed.channel)}`,
      manifestId,
    };
  }

  if (typeof parsed.release !== 'string' || parsed.release.trim().length === 0) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: 'release must be a non-empty exact release string',
      manifestId,
    };
  }

  if (!Array.isArray(parsed.objects) || parsed.objects.length === 0) {
    return {
      ok: false,
      code: 'invalid_schema',
      message: 'objects must be a non-empty array',
      manifestId,
    };
  }

  const seenPaths = new Set();
  let hasToolchain = false;
  for (let idx = 0; idx < parsed.objects.length; idx++) {
    const obj = parsed.objects[idx];
    if (!obj || typeof obj !== 'object' || Array.isArray(obj)) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}] must be an object`,
        manifestId,
      };
    }
    if (!VALID_ROLES.has(obj.role)) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].role is invalid: ${String(obj.role)}`,
        manifestId,
      };
    }
    if (obj.role === 'toolchain') hasToolchain = true;
    if (typeof obj.name !== 'string' || obj.name.trim().length === 0) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].name must be a non-empty string`,
        manifestId,
      };
    }
    if (typeof obj.version !== 'string' || obj.version.trim().length === 0) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].version must be a non-empty exact version string`,
        manifestId,
      };
    }
    if (!VALID_SOURCES.has(obj.source)) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].source is invalid: ${String(obj.source)}`,
        manifestId,
      };
    }
    const pathErr = validateSafeRelativePath(obj.path);
    if (pathErr) {
      return {
        ok: false,
        code: 'unsafe_path',
        message: `objects[${idx}].path invalid: ${pathErr}`,
        manifestId,
      };
    }
    if (seenPaths.has(obj.path)) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `duplicate object path in manifest: ${obj.path}`,
        manifestId,
      };
    }
    seenPaths.add(obj.path);
    if (typeof obj.bytes !== 'number' || !Number.isSafeInteger(obj.bytes) || obj.bytes < 0) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].bytes must be a non-negative integer`,
        manifestId,
      };
    }
    if (typeof obj.sha256 !== 'string' || !SHA256_HEX_RE.test(obj.sha256)) {
      return {
        ok: false,
        code: 'invalid_schema',
        message: `objects[${idx}].sha256 must be 64 lowercase hex characters`,
        manifestId,
      };
    }
  }

  if (!hasToolchain) {
    return {
      ok: false,
      code: 'incomplete_environment',
      message: 'Manifest omits a pinned toolchain object and cannot claim full reproducibility',
      manifestId,
    };
  }

  if (expected.os && parsed.os !== expected.os) {
    return {
      ok: false,
      code: 'platform_mismatch',
      message: `OS mismatch: manifest targets ${parsed.os}, current host is ${expected.os}`,
      manifestId,
    };
  }

  if (expected.arch && parsed.arch !== expected.arch) {
    return {
      ok: false,
      code: 'platform_mismatch',
      message: `Arch mismatch: manifest targets ${parsed.arch}, current host is ${expected.arch}`,
      manifestId,
    };
  }

  if (expected.baseImageDigest && parsed.base_image_digest !== expected.baseImageDigest) {
    return {
      ok: false,
      code: 'base_image_mismatch',
      message: `Base image digest mismatch: manifest requires ${parsed.base_image_digest}, got ${expected.baseImageDigest}`,
      manifestId,
    };
  }

  return {
    ok: true,
    manifestId,
    manifest: parsed,
  };
}

function createManifest({
  os,
  arch,
  baseImageDigest,
  channel,
  release,
  objects,
  rootDir,
  privateInputExpiresAt = null,
}) {
  const resolvedObjects = [];
  for (const spec of objects) {
    const pathErr = validateSafeRelativePath(spec.path);
    if (pathErr) {
      throw new Error(`Invalid object path ${spec.path}: ${pathErr}`);
    }
    let bytes = spec.bytes;
    let sha256 = spec.sha256;
    if (spec.filePath || rootDir) {
      let fullPath;
      if (spec.filePath) {
        const stat = fs.lstatSync(spec.filePath);
        if (stat.isSymbolicLink()) {
          throw new Error(`Symlink input is disallowed: ${spec.filePath}`);
        }
        fullPath = spec.filePath;
      } else {
        fullPath = assertNoEscapingSymlink(rootDir, spec.path);
      }
      const data = fs.readFileSync(fullPath);
      bytes = data.length;
      sha256 = sha256Hex(data);
    }
    resolvedObjects.push({
      role: spec.role,
      name: spec.name,
      version: spec.version,
      source: spec.source,
      path: spec.path,
      bytes,
      sha256,
    });
  }

  const manifest = {
    version: SUPPORTED_MANIFEST_VERSION,
    os,
    arch,
    base_image_digest: baseImageDigest,
    channel,
    release,
    objects: resolvedObjects,
  };
  if (privateInputExpiresAt) {
    manifest.private_input_expires_at = privateInputExpiresAt;
  }

  const json = JSON.stringify(manifest, null, 2) + '\n';
  const rawBytes = Buffer.from(json, 'utf8');
  const validated = validateManifestRaw(rawBytes);
  if (!validated.ok) {
    throw new Error(`Generated manifest failed validation (${validated.code}): ${validated.message}`);
  }
  return {
    manifest,
    json,
    bytes: rawBytes,
    manifestId: validated.manifestId,
  };
}

function cacheObjectPath(cacheDir, obj) {
  return path.join(cacheDir, obj.role, obj.name, obj.version, obj.sha256);
}

function immutableObjectPath(immutableDir, obj) {
  return path.join(immutableDir, obj.path);
}

function artifactObjectPath(artifactDir, obj) {
  return path.join(artifactDir, obj.path);
}

/**
 * Two-tier RFC 0006 P0 materializer:
 * - Never resolves floating channels (`latest`/`nightly`) or runs `moon update`.
 * - Resolves `immutable_release` / `cache_v4` objects from Cache v4 first, then
 *   from immutable release store (survives 7-day Artifact v4 expiry).
 * - Resolves `artifact_v4` private test data strictly from artifact store;
 *   if expired/missing, fails closed with `input_expired`.
 * - Strictly verifies byte size & SHA-256 of EVERY object before installing.
 */
function verifyAndMaterialize({
  rawManifestBytes,
  expectedManifestId,
  targetOs,
  targetArch,
  expectedBaseImageDigest,
  destDir,
  stores = {},
}) {
  const checked = validateManifestRaw(rawManifestBytes, {
    manifestId: expectedManifestId,
    os: targetOs,
    arch: targetArch,
    baseImageDigest: expectedBaseImageDigest,
  });
  if (!checked.ok) {
    return checked;
  }
  const { manifest, manifestId } = checked;

  fs.mkdirSync(destDir, { recursive: true });
  const materialized = [];

  for (const obj of manifest.objects) {
    let sourcePath = null;
    let resolvedVia = null;

    if (obj.source === 'workspace') {
      if (stores.workspaceDir) {
        try {
          const candidate = assertNoEscapingSymlink(stores.workspaceDir, obj.path);
          if (fs.existsSync(candidate)) {
            sourcePath = candidate;
            resolvedVia = 'workspace';
          }
        } catch (err) {
          return {
            ok: false,
            code: 'unsafe_path',
            message: err.message,
            manifestId,
          };
        }
      }
      if (!sourcePath) {
        return {
          ok: false,
          code: 'input_missing',
          message: `Workspace input missing: ${obj.path}`,
          object: obj,
          manifestId,
        };
      }
    } else if (obj.source === 'immutable_release' || obj.source === 'cache_v4') {
      if (stores.cacheDir) {
        const cached = cacheObjectPath(stores.cacheDir, obj);
        if (fs.existsSync(cached)) {
          sourcePath = cached;
          resolvedVia = 'cache_v4';
        }
      }
      if (!sourcePath && stores.immutableReleaseDir) {
        const imm = immutableObjectPath(stores.immutableReleaseDir, obj);
        if (fs.existsSync(imm)) {
          sourcePath = imm;
          resolvedVia = 'immutable_release';
        }
      }
      if (!sourcePath) {
        return {
          ok: false,
          code: 'input_unavailable',
          message: `Pinned ${obj.source} object unavailable for ${obj.name}@${obj.version} (${obj.sha256}); refusing floating fallback`,
          object: obj,
          manifestId,
        };
      }
    } else if (obj.source === 'artifact_v4') {
      if (stores.artifactDir) {
        const art = artifactObjectPath(stores.artifactDir, obj);
        if (fs.existsSync(art)) {
          sourcePath = art;
          resolvedVia = 'artifact_v4';
        }
      }
      if (!sourcePath) {
        return {
          ok: false,
          code: 'input_expired',
          message: `Private Artifact v4 input expired or unavailable: ${obj.path} (${obj.name}@${obj.version}); refusing silent fallback`,
          object: obj,
          manifestId,
        };
      }
    }

    const stat = fs.lstatSync(sourcePath);
    if (stat.isSymbolicLink() || !stat.isFile()) {
      return {
        ok: false,
        code: 'unsafe_path',
        message: `Resolved input is not a regular file: ${obj.path}`,
        object: obj,
        manifestId,
      };
    }

    const data = fs.readFileSync(sourcePath);
    const actualSha = sha256Hex(data);
    if (data.length !== obj.bytes || actualSha !== obj.sha256) {
      return {
        ok: false,
        code: 'checksum_mismatch',
        message: `Integrity check failed for ${obj.path} (via ${resolvedVia}): expected ${obj.bytes}B/${obj.sha256}, got ${data.length}B/${actualSha}`,
        object: obj,
        manifestId,
      };
    }

    // Populate Cache v4 on miss from immutable_release for cross-run reuse.
    if (resolvedVia === 'immutable_release' && stores.cacheDir) {
      const cachedDest = cacheObjectPath(stores.cacheDir, obj);
      fs.mkdirSync(path.dirname(cachedDest), { recursive: true });
      fs.writeFileSync(cachedDest, data);
    }

    const targetPath = path.resolve(destDir, obj.path);
    const realDest = fs.realpathSync(destDir);
    if (!targetPath.startsWith(realDest + path.sep)) {
      return {
        ok: false,
        code: 'unsafe_path',
        message: `Target path escapes destination directory: ${obj.path}`,
        object: obj,
        manifestId,
      };
    }
    fs.mkdirSync(path.dirname(targetPath), { recursive: true });
    fs.writeFileSync(targetPath, data);
    materialized.push({
      path: obj.path,
      role: obj.role,
      name: obj.name,
      version: obj.version,
      sha256: obj.sha256,
      resolvedVia,
      targetPath,
    });
  }

  return {
    ok: true,
    manifestId,
    channel: manifest.channel,
    release: manifest.release,
    os: manifest.os,
    arch: manifest.arch,
    materialized,
  };
}

const DEFAULT_ALLOWED_COMMANDS = new Set([
  'moon check',
  'moon test',
  'moon build',
  'moon version',
]);

function isAllowedCommand(argv, allowedCommands = DEFAULT_ALLOWED_COMMANDS) {
  if (!Array.isArray(argv) || argv.length === 0) return false;
  for (const arg of argv) {
    if (typeof arg !== 'string' || arg.includes('\0')) return false;
  }
  // Explicitly prohibit floating dependency refresh commands in consumer / repro jobs.
  if (argv[0] === 'moon' && argv[1] === 'update') {
    return false;
  }
  const key = argv.slice(0, 2).join(' ');
  return allowedCommands.has(key) || allowedCommands.has(argv[0]);
}

function offlineReproduce({
  rawManifestBytes,
  expectedManifestId,
  expectedCheckoutSha,
  actualCheckoutSha,
  targetOs,
  targetArch,
  expectedBaseImageDigest,
  destDir,
  stores,
  command,
  allowedCommands = DEFAULT_ALLOWED_COMMANDS,
  reproOfAttemptId = null,
  runner = null,
}) {
  if (expectedCheckoutSha && actualCheckoutSha !== expectedCheckoutSha) {
    return {
      ok: false,
      code: 'checkout_sha_mismatch',
      message: `Checkout SHA mismatch: expected ${expectedCheckoutSha}, got ${actualCheckoutSha}`,
    };
  }
  if (!isAllowedCommand(command, allowedCommands)) {
    return {
      ok: false,
      code: 'disallowed_command',
      message: `Command is not on the offline reproduction whitelist: ${JSON.stringify(command)}`,
    };
  }

  const mat = verifyAndMaterialize({
    rawManifestBytes,
    expectedManifestId,
    targetOs,
    targetArch,
    expectedBaseImageDigest,
    destDir,
    stores,
  });
  if (!mat.ok) {
    return mat;
  }

  let execResult;
  if (typeof runner === 'function') {
    execResult = runner({
      command,
      cwd: destDir,
      release: mat.release,
      channel: mat.channel,
      manifestId: mat.manifestId,
      materialized: mat.materialized,
    });
  } else {
    const cleanEnv = {
      PATH: process.env.PATH || '/usr/bin:/bin',
      MOONHUB_ENV_MANIFEST_ID: mat.manifestId,
      MOONHUB_ENV_RELEASE: mat.release,
      MOONHUB_OFFLINE_REPRO: '1',
    };
    const res = spawnSync(command[0], command.slice(1), {
      cwd: destDir,
      env: cleanEnv,
      shell: false,
      encoding: 'utf8',
    });
    execResult = {
      exitCode: res.status === null ? 1 : res.status,
      stdout: res.stdout || '',
      stderr: res.stderr || '',
    };
  }

  const combined = `${execResult.stderr || ''}\n${execResult.stdout || ''}`.trim();
  const firstDiagnostic = combined
    .split(/\r?\n/)
    .map((line) => line.trim())
    .find((line) => line.length > 0) || '';

  return {
    ok: true,
    diagnosticOnly: true,
    grantsMergeEligibility: false,
    reproOfAttemptId,
    manifestId: mat.manifestId,
    channel: mat.channel,
    release: mat.release,
    checkoutSha: actualCheckoutSha || expectedCheckoutSha || null,
    command,
    exitCode: execResult.exitCode,
    firstDiagnostic,
    materialized: mat.materialized,
  };
}

function formatRunSummary(rawManifestBytes, options = {}) {
  const checked = validateManifestRaw(rawManifestBytes);
  if (!checked.ok) {
    throw new Error(`Cannot summarize invalid manifest (${checked.code}): ${checked.message}`);
  }
  const m = checked.manifest;
  const lines = [
    `### Reproducible Environment (${m.channel})`,
    `- **Release**: \`${m.release}\``,
    `- **Platform**: \`${m.os}/${m.arch}\``,
    `- **Manifest SHA-256**: \`${checked.manifestId}\``,
    `- **Base Image**: \`${m.base_image_digest}\``,
    `- **Objects**: ${m.objects.length} pinned (${m.objects.map((o) => `${o.role}:${o.name}@${o.version}`).join(', ')})`,
  ];
  if (m.private_input_expires_at || options.privateInputExpiresAt) {
    lines.push(
      `- **Private input expiry**: \`${m.private_input_expires_at || options.privateInputExpiresAt}\``
    );
  }
  return lines.join('\n') + '\n';
}

function main(argv) {
  const cmd = argv[0];
  if (!cmd || cmd === '--help' || cmd === '-h') {
    process.stdout.write(
      [
        'Usage: node scripts/env-manifest.cjs <command> [args]',
        'Commands:',
        '  validate <manifest.json> [--expected-id sha256:...] [--os linux] [--arch x86_64]',
        '  summary <manifest.json>',
        '  materialize <manifest.json> --dest <dir> [--cache <dir>] [--immutable <dir>] [--workspace <dir>] [--artifact <dir>] [--expected-id sha256:...] [--os linux] [--arch x86_64]',
      ].join('\n') + '\n'
    );
    return 0;
  }

  function flag(name) {
    const idx = argv.indexOf(name);
    return idx >= 0 && idx + 1 < argv.length ? argv[idx + 1] : undefined;
  }

  if (cmd === 'validate') {
    const file = argv[1];
    if (!file) {
      process.stderr.write('Missing manifest file path\n');
      return 2;
    }
    const raw = fs.readFileSync(file);
    const res = validateManifestRaw(raw, {
      manifestId: flag('--expected-id'),
      os: flag('--os'),
      arch: flag('--arch'),
    });
    process.stdout.write(JSON.stringify(res, null, 2) + '\n');
    return res.ok ? 0 : 1;
  }

  if (cmd === 'summary') {
    const file = argv[1];
    if (!file) {
      process.stderr.write('Missing manifest file path\n');
      return 2;
    }
    const raw = fs.readFileSync(file);
    process.stdout.write(formatRunSummary(raw));
    return 0;
  }

  if (cmd === 'materialize') {
    const file = argv[1];
    const destDir = flag('--dest');
    if (!file || !destDir) {
      process.stderr.write('Missing manifest file path or --dest\n');
      return 2;
    }
    const raw = fs.readFileSync(file);
    const res = verifyAndMaterialize({
      rawManifestBytes: raw,
      expectedManifestId: flag('--expected-id'),
      targetOs: flag('--os'),
      targetArch: flag('--arch'),
      destDir,
      stores: {
        cacheDir: flag('--cache'),
        immutableReleaseDir: flag('--immutable'),
        workspaceDir: flag('--workspace'),
        artifactDir: flag('--artifact'),
      },
    });
    process.stdout.write(JSON.stringify(res, null, 2) + '\n');
    return res.ok ? 0 : 1;
  }

  process.stderr.write(`Unknown command: ${cmd}\n`);
  return 2;
}

if (require.main === module) {
  process.exitCode = main(process.argv.slice(2));
}

module.exports = {
  SUPPORTED_MANIFEST_VERSION,
  manifestIdFromBytes,
  validateManifestRaw,
  createManifest,
  verifyAndMaterialize,
  offlineReproduce,
  formatRunSummary,
  isAllowedCommand,
};
