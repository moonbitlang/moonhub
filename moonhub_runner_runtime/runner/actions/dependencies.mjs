import fs from 'node:fs/promises';
import path from 'node:path';
import { createHash, randomUUID } from 'node:crypto';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { pathToFileURL } from 'node:url';
import { readArchive, reference } from './download.mjs';
import { nullDevice } from './platform.mjs';
const exec = promisify(execFile);

export function gitSetting(env, name, value) {
  const index = Number(env.GIT_CONFIG_COUNT || 0);
  if (!Number.isInteger(index) || index < 0 || index > 100) throw new Error('Invalid Git configuration');
  env[`GIT_CONFIG_KEY_${index}`] = name; env[`GIT_CONFIG_VALUE_${index}`] = value; env.GIT_CONFIG_COUNT = String(index + 1);
}
export class DependencyClient {
  constructor(config, token, url, fetcher = fetch) {
    if (!/^[a-f0-9]{64}$/.test(token) || url !== config.server + '/-/runner-api/v1/dependencies') throw new Error('Invalid dependency service credential');
    this.config = config; this.token = token; this.url = url; this.fetcher = fetcher;
  }
  async request(operation, repository, ref, full_history = false) {
    reference(`${repository}@${ref}`);
    const response = await this.fetcher(this.url + '/' + operation, { method: 'POST', headers: { Authorization: 'Bearer ' + this.token, 'Content-Type': 'application/json' }, body: JSON.stringify({ repository, ref, ...(operation === 'source' ? { full_history } : {}) }), redirect: 'error', signal: AbortSignal.timeout(70000) });
    if (!response.ok && operation !== 'source-lfs') {
      let detail = '';
      try {
        const body = JSON.parse((await this.bytes(response, 4096)).toString());
        if (typeof body.error?.message === 'string') detail = body.error.message;
      } catch {
        // Keep the status useful when older coordinators return another format.
      }
      throw new Error(`Dependency access failed (${response.status})${detail ? `: ${detail}` : '; verify repository/ref grants, token lifetime and source limits'}`);
    }
    return response;
  }
  async resolve(repository, ref) {
    const response = await this.request('resolve', repository, ref);
    const value = JSON.parse((await this.bytes(response, 4096)).toString());
    if (value.private === false) return null;
    if (value.private !== true || !/^[a-f0-9]{40}$/.test(value.sha)) throw new Error('Invalid private action resolution');
    return value.sha;
  }
  async archive(repository, ref) { return readArchive((await this.request('archive', repository, ref)).body); }
  async bytes(response, limit = 67108864) {
    const chunks = []; let size = 0;
    for await (const chunk of response.body) { size += chunk.length; if (size > limit) throw new Error('Dependency response exceeds limits'); chunks.push(chunk); }
    return Buffer.concat(chunks);
  }
  async source(repository, ref, fullHistory, env, lfs = false) {
    const response = await this.request('source', repository, ref, fullHistory);
    const sha = response.headers.get('x-moonhub-commit');
    if (!/^[a-f0-9]{40}$/.test(sha)) throw new Error('Invalid source commit');
    const directory = path.join(this.config.temp, '_sources', randomUUID());
    await fs.mkdir(directory, { recursive: true, mode: 0o700 });
    const bundle = path.join(directory, 'source.bundle'), git = path.join(directory, 'source.git');
    try {
      await fs.writeFile(bundle, await this.bytes(response), { mode: 0o600, flag: 'wx' });
      const options = { env: { PATH: env.PATH, HOME: env.HOME || env.USERPROFILE, SystemRoot: env.SYSTEMROOT, GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: nullDevice, GIT_TERMINAL_PROMPT: '0' }, timeout: 30000, maxBuffer: 1048576 };
      await exec('git', ['-c', `core.hooksPath=${nullDevice}`, 'init', '--bare', '--quiet', git], options);
      const { stdout } = await exec('git', ['-c', `core.hooksPath=${nullDevice}`, '--git-dir', git, 'bundle', 'unbundle', bundle], options);
      const lines = stdout.trim().split(/\r?\n/);
      if (lines.length > 4097) throw new Error('Source tag limit exceeded');
      for (const line of lines) {
        const match = /^([a-f0-9]{40}) (refs\/heads\/moonhub-source|refs\/tags\/[^\s]+)$/.exec(line);
        if (!match) throw new Error('Invalid source bundle ref');
        reference(`source/repository@${match[2]}`);
        await exec('git', ['-c', `core.hooksPath=${nullDevice}`, '--git-dir', git, 'update-ref', match[2], match[1]], options);
      }
      await exec('git', ['--git-dir', git, 'cat-file', '-e', `${sha}^{commit}`], options);
      if (!fullHistory) await fs.writeFile(path.join(git, 'shallow'), sha + '\n', { mode: 0o600 });
      await fs.rm(bundle);
    } catch { await fs.rm(directory, { recursive: true, force: true }); throw new Error('Source bundle preparation failed; verify source limits and Git availability'); }
    if (lfs) {
      try {
        await this.sourceLfs(repository, ref, sha, git);
      } catch (error) {
        await fs.rm(directory, { recursive: true, force: true });
        throw error;
      }
    }
    return { sha, git, repository };
  }

  async sourceLfs(repository, ref, sha, git) {
    const response = await this.request('source-lfs', repository, ref);
    if (!response.ok) {
      let message;
      try {
        const body = JSON.parse((await this.bytes(response, 4096)).toString());
        if (typeof body.error?.message === 'string') message = body.error.message;
      } catch {
        // Older coordinators may return a non-JSON route error.
      }
      throw new Error(`Git LFS source access failed (${response.status}): ${message || 'verify coordinator support and source permissions'}`);
    }
    if (response.headers.get('x-moonhub-commit') !== sha || !response.body) {
      throw new Error('Git LFS response does not match the pinned source commit');
    }
    const reader = response.body.getReader();
    let buffered = Buffer.alloc(0);
    try {
      let newline = -1;
      while (newline < 0) {
        const chunk = await reader.read();
        if (chunk.done) throw new Error('Git LFS source manifest is missing');
        buffered = Buffer.concat([buffered, chunk.value]);
        newline = buffered.indexOf(10);
        if ((newline < 0 ? buffered.length : newline) > 131072) {
          throw new Error('Git LFS source manifest exceeds limits');
        }
      }
      const manifest = JSON.parse(buffered.subarray(0, newline).toString());
      buffered = buffered.subarray(newline + 1);
      if (!Array.isArray(manifest) || manifest.length > 1024) {
        throw new Error('Invalid Git LFS source manifest');
      }
      const oids = new Set();
      let total = 0;
      for (const { oid, size } of manifest) {
        if (typeof oid !== 'string' || !/^[a-f0-9]{64}$/.test(oid) || oids.has(oid) ||
            !Number.isSafeInteger(size) || size < 1 || size > 268435456 - total) {
          throw new Error('Invalid Git LFS source object');
        }
        oids.add(oid);
        total += size;
        const directory = path.join(git, 'lfs', 'objects', oid.slice(0, 2), oid.slice(2, 4));
        await fs.mkdir(directory, { recursive: true, mode: 0o700 });
        const file = await fs.open(path.join(directory, oid), 'wx', 0o600);
        const hash = createHash('sha256');
        let remaining = size;
        try {
          while (remaining > 0) {
            if (buffered.length === 0) {
              const chunk = await reader.read();
              if (chunk.done) throw new Error(`Git LFS object ${oid} ended early`);
              buffered = Buffer.from(chunk.value);
            }
            const bytes = buffered.subarray(0, remaining);
            buffered = buffered.subarray(bytes.length);
            await file.writeFile(bytes);
            hash.update(bytes);
            remaining -= bytes.length;
          }
        } finally {
          await file.close();
        }
        if (hash.digest('hex') !== oid) throw new Error(`Git LFS object ${oid} failed SHA-256 verification`);
      }
      if (buffered.length || !(await reader.read()).done) throw new Error('Unexpected trailing Git LFS data');
    } finally {
      await reader.cancel().catch(() => {});
      reader.releaseLock();
    }
  }
}

export function sourceEnvironment(env, source, config) {
  // Replace the primary rewrite when expanding its history. Other repositories
  // get distinct URL prefixes and never inherit the primary checkout's scope.
  if (source.repository === config.repository && env.GIT_CONFIG_COUNT === '3') {
    env.GIT_CONFIG_KEY_0 = env.GIT_CONFIG_KEY_2 = `url.${pathToFileURL(source.git).href}.insteadOf`;
  } else {
    gitSetting(env, `url.${pathToFileURL(source.git).href}.insteadOf`, `${config.server}/${source.repository}`);
    gitSetting(env, `url.${pathToFileURL(source.git).href}.insteadOf`, `http://moonhub.localhost/${source.repository}`);
    gitSetting(env, 'protocol.file.allow', 'always');
  }
}
