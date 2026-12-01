import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs/promises';
import path from 'node:path';
import { ActionRuntime } from '../runner/actions/runtime.mjs';

const { directory, repository, sha, server, token, oid } = JSON.parse(await fs.readFile(process.argv[2]));
const checkout = 'actions/checkout@d23441a48e516b6c34aea4fa41551a30e30af803';
process.env.MOONHUB_ACTION_DEPENDENCY_TOKEN = token;
process.env.MOONHUB_ACTION_DEPENDENCY_URL = server + '/-/runner-api/v1/dependencies';
const actions = {};
for (const lfs of [true, false]) {
  const workspace = path.join(directory, `workspace-${lfs}`);
  const temp = path.join(directory, `temp-${lfs}`);
  await fs.mkdir(workspace);
  await fs.mkdir(temp);
  const runtime = new ActionRuntime({
    workspace, temp, repository, sha, server, context: { ref: 'refs/heads/pipeline' },
  }, { actions });
  const result = await runtime.action(checkout, { lfs: String(lfs), 'persist-credentials': 'false', ...(lfs ? {} : { 'fetch-depth': '0' }) });
  assert.equal(result.code, 0);
  const file = await fs.readFile(path.join(workspace, 'sample.bin'));
  if (lfs) {
    assert.equal(createHash('sha256').update(file).digest('hex'), oid);
  } else {
    assert.match(file.toString(), /^version https:\/\/git-lfs\.github\.com\/spec\/v1\n/);
  }
  assert.equal(execFileSync('git', ['rev-parse', 'HEAD'], { cwd: workspace, encoding: 'utf8' }).trim(), sha);
  assert.equal(await runtime.posts(), 0);
}
