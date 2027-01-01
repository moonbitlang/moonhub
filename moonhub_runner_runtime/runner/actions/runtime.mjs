import { captureReport, reportSnapshot } from './reports.mjs';
import fs from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import { parseDocument } from 'yaml';
import { reference, resolveCommit, downloadArchive, extractArchive } from './download.mjs';
import { evaluateAsync as evaluate, interpolateAsync as interpolate, truthy, string } from './expression.mjs';
import { LogCommands, parseFileCommands, validEnvName, expandMasks, maskText } from './commands.mjs';
import { encodeState, decodeState } from './state.mjs';
import { DependencyClient, gitSetting, sourceEnvironment } from './dependencies.mjs';
import { ContainerSession, imageName, argumentWords } from './containers.mjs';
import { windows, runnerOS, nullDevice, validRelative, isWithin, environment, shellCommand, scriptSource } from './platform.mjs';

const limit = 1048576;
const own = (object, key) => Object.hasOwn(object, key);
const mapping = (value, label) => {
  if (!value || typeof value !== 'object' || Array.isArray(value)) throw new Error(`${label} must be a mapping`);
  return value;
};
const scalarMap = (value, label) => Object.fromEntries(Object.entries(value ? mapping(value, label) : {}).map(([key, item]) => {
  if (item !== null && !['string', 'number', 'boolean'].includes(typeof item)) throw new Error(`${label}.${key} must be a scalar`);
  return [key, string(item)];
}));
async function actionInputs(definitions, provided, context) {
  const inputs = Object.assign(Object.create(null), provided);
  for (const [name, definition] of Object.entries(definitions || {})) {
    const key = name.toLowerCase();
    if (!own(inputs, key)) inputs[key] = await interpolate(definition.default ?? '', context);
  }
  return inputs;
}
export async function readBounded(filename, maximum = limit) {
  const handle = await fs.open(filename, 'r');
  try {
    const stat = await handle.stat();
    if (!stat.isFile() || stat.size > maximum) throw new Error('Action runtime file exceeds limits');
    const buffer = Buffer.alloc(maximum + 1);
    let size = 0;
    while (size < buffer.length) { const read = await handle.read(buffer, size, buffer.length - size, null); if (!read.bytesRead) break; size += read.bytesRead; }
    if (size > maximum) throw new Error('Action runtime file exceeds limits');
    return buffer.subarray(0, size).toString('utf8');
  } finally { await handle.close(); }
}
async function contained(root, relative) {
  if (!validRelative(relative)) throw new Error('Action path escapes its directory');
  const base = await fs.realpath(root), resolved = await fs.realpath(path.resolve(base, relative));
  if (!isWithin(base, resolved)) throw new Error('Action path escapes its directory');
  return resolved;
}
export async function metadata(directory) {
  let filename;
  for (const name of ['action.yml', 'action.yaml']) {
    try { filename = await contained(directory, name); break; }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
  if (!filename) throw new Error('Action has no action.yml or action.yaml');
  const source = await readBounded(filename, 65536);
  const document = parseDocument(source, { uniqueKeys: true, maxAliasCount: 0, customTags: [], strict: true });
  if (document.errors.length) throw new Error('Invalid action metadata YAML');
  // Reject anchors/aliases before conversion, bounding depth and node count.
  let count = 0;
  const walk = (node, depth = 0) => {
    if (++count > 8192 || depth > 32) throw new Error('Action metadata exceeds YAML limits');
    if (!node || typeof node !== 'object') return;
    if (node.anchor || node.source && node.constructor?.name === 'Alias') throw new Error('Action metadata aliases are unsupported');
    if (node.items) for (const item of node.items) walk(item, depth + 1);
    if (node.key) walk(node.key, depth + 1);
    if (node.value && typeof node.value === 'object') walk(node.value, depth + 1);
  };
  walk(document.contents);
  const value = mapping(document.toJS({ maxAliasCount: 0 }), 'action');
  const runs = mapping(value.runs, 'action.runs');
  if (!['node20', 'node24', 'composite', 'docker'].includes(runs.using)) throw new Error(`Unsupported action runtime: ${runs.using}; supported: node20, node24, composite, docker`);
  const allowed = runs.using === 'composite' ? ['using', 'steps'] : runs.using === 'docker' ? ['using', 'image', 'entrypoint', 'args', 'env'] : ['using', 'main', 'pre', 'pre-if', 'post', 'post-if'];
  for (const field of Object.keys(runs)) if (!allowed.includes(field)) throw new Error(`Unsupported action.runs.${field}`);
  if (runs.using === 'composite') {
    if (!Array.isArray(runs.steps) || !runs.steps.length || runs.steps.length > 64) throw new Error('Composite action requires 1 to 64 steps');
  } else if (runs.using === 'docker') {
    if (typeof runs.image !== 'string' || (runs.args !== undefined && (!Array.isArray(runs.args) || runs.args.length > 128 || runs.args.some(value => typeof value !== 'string')))) throw new Error('Invalid Docker action metadata');
    scalarMap(runs.env, 'action.runs.env');
  } else if (typeof runs.main !== 'string') throw new Error('JavaScript action requires runs.main');
  const inputNames = new Set();
  for (const [name, input] of Object.entries(value.inputs || {})) {
    if (!/^[A-Za-z0-9_-]{1,100}$/.test(name)) throw new Error('Invalid action input name');
    if (inputNames.has(name.toLowerCase())) throw new Error('Duplicate action input name');
    inputNames.add(name.toLowerCase());
    mapping(input, 'input');
  }
  return value;
}
export class ActionRuntime {
  constructor(config, state = {}, adapters = {}) {
    this.config = config;
    this.reportStep = config.step?.id || "";
    this.state = Object.assign(state, { env: {}, path: [], steps: {}, posts: [], actions: {}, masks: [], ...state });
    this.adapters = { resolveCommit, downloadArchive, ...adapters };
    this.containerSession = config.container_isolation === true && config.container_id ? new ContainerSession(config, this.state, adapters) : null;
    if (config.container_plan && !this.containerSession) throw new Error('Workflow containers require an isolated Linux VM');
    this.artifact = process.env.MOONHUB_ACTION_ARTIFACT_TOKEN ? { token: process.env.MOONHUB_ACTION_ARTIFACT_TOKEN, url: process.env.MOONHUB_ACTION_ARTIFACT_URL } : undefined;
    if (this.artifact && !this.state.masks.includes(this.artifact.token)) this.state.masks.push(this.artifact.token);
    this.dependency = process.env.MOONHUB_ACTION_DEPENDENCY_TOKEN ? new DependencyClient(config, process.env.MOONHUB_ACTION_DEPENDENCY_TOKEN, process.env.MOONHUB_ACTION_DEPENDENCY_URL, adapters.dependencyFetch) : null;
    if (this.dependency && !this.state.masks.includes(this.dependency.token)) this.state.masks.push(this.dependency.token);
    this.sourceToken = process.env.MOONHUB_ACTION_SOURCE_TOKEN;
    this.sourceError = process.env.MOONHUB_ACTION_SOURCE_ERROR;
    if (this.sourceToken) {
      if (!/^[a-f0-9]{64}$/.test(this.sourceToken) || !/^[1-9][0-9]*$/.test(config.attempt_id)) throw new Error('Invalid Git source grant');
      const encoded = Buffer.from(`x-access-token:${this.sourceToken}`).toString('base64');
      for (const secret of [this.sourceToken, encoded]) {
        if (!this.state.masks.includes(secret)) this.state.masks.push(secret);
      }
    }
    this.apiToken = process.env.MOONHUB_ACTION_API_TOKEN;
    if (this.apiToken && !this.state.masks.includes(this.apiToken)) this.state.masks.push(this.apiToken);
    this.oidc = process.env.MOONHUB_ACTION_OIDC_TOKEN ? { token: process.env.MOONHUB_ACTION_OIDC_TOKEN, url: process.env.MOONHUB_ACTION_OIDC_URL } : undefined;
    if (this.oidc && !this.state.masks.includes(this.oidc.token)) this.state.masks.push(this.oidc.token);
    this.baseEnv = environment(Object.fromEntries(Object.entries(process.env).filter(([name]) => !name.toUpperCase().startsWith("MOONHUB_ACTION_"))));
    this.workspace = path.resolve(config.workspace);
    this.temp = path.resolve(config.temp);
    this.variablesContext = config.variables_context === true;
    const variables = mapping(config.variables ?? {}, 'repository variables');
    if (!this.variablesContext && Object.keys(variables).length) throw new Error('Repository variables require assignment version 9');
    if (Object.keys(variables).length > 500 || Object.entries(variables).some(([name, value]) =>
      !/^[A-Z_][A-Z0-9_]{0,99}$/.test(name) || ['__PROTO__', 'PROTOTYPE', 'CONSTRUCTOR'].includes(name) ||
      ['GITHUB_', 'MOONHUB_', 'RUNNER_'].some(prefix => name.startsWith(prefix)) ||
      typeof value !== 'string' || value.includes('\0') || Buffer.byteLength(value) > 49152)) throw new Error('Invalid repository variables');
    const variableSource = JSON.stringify(variables);
    if (Buffer.byteLength(variableSource) > 262144) throw new Error('Repository variables exceed limits');
    this.variables = JSON.parse(variableSource);
    this.dispatchContext = config.dispatch_context === true;
    const inputs = mapping(config.dispatch_inputs ?? {}, 'dispatch inputs');
    if (Object.keys(inputs).length > 25 || Object.entries(inputs).some(([name, value]) =>
      !/^[A-Za-z_][A-Za-z0-9_-]{0,99}$/.test(name) || ['__proto__', 'prototype', 'constructor'].includes(name.toLowerCase()) ||
      !['string', 'number', 'boolean'].includes(typeof value) || (typeof value === 'number' && !Number.isFinite(value)) ||
      (typeof value === 'string' && value.includes('\0')))) throw new Error('Invalid dispatch inputs');
    if (new Set(Object.keys(inputs).map(name => name.toLowerCase())).size !== Object.keys(inputs).length) throw new Error('Duplicate dispatch input names');
    if (!this.dispatchContext && (Object.keys(inputs).length || Object.keys(mapping(config.event ?? {}, 'event payload')).length)) throw new Error('Dispatch context requires assignment version 8');
    const inputSource = JSON.stringify(inputs);
    if (Buffer.byteLength(inputSource) > 65535) throw new Error('Dispatch inputs exceed limits');
    this.inputs = JSON.parse(inputSource);
    this.eventSource = JSON.stringify(mapping(config.event ?? {}, 'event payload'));
    if (Buffer.byteLength(this.eventSource) > 196608) throw new Error('Event payload exceeds limits');
    this.event = JSON.parse(this.eventSource);
    this.eventPath = path.join(this.temp, `_event-${randomUUID()}.json`);
    this.failure = Boolean(config.failure || state.failure);
    this.cancelled = Boolean(config.cancelled);
    this.count = 0;
  }
  context(extra = {}) {
    const github = { repository: this.config.repository, sha: this.config.sha, server_url: this.config.server,
      api_url: `${this.config.server}/api/v3`, ref: this.config.context?.ref || this.config.sha,
      workflow: this.config.context?.workflow || '', actor: this.config.context?.actor || '', run_id: this.config.context?.run_id || this.config.run_id || '0', run_attempt: this.config.context?.run_attempt || '1', job: this.config.job_id || '',
      ...(this.config.context?.run_number ? { run_number: this.config.context.run_number } : {}),
      event_name: this.config.context?.event_name || 'workflow_dispatch', ...(this.dispatchContext ? { event: this.event, event_path: this.eventPath } : {}), token: this.apiToken || (this.config.contents_read === false ? '' : 'moonhub-local-source'),
      workspace: this.workspace, head_ref: this.config.context?.head_ref || '', base_ref: this.config.context?.base_ref || '', ...extra.github };
    const job = { ...(this.containerSession?.jobContext() || { services: {}, container: {} }), status: this.cancelled ? 'cancelled' : this.failure ? 'failure' : 'success' };
    return { github, job, env: environment(this.baseEnv, this.state.env), runner: { os: runnerOS, arch: process.arch === 'arm64' ? 'ARM64' : 'X64', temp: this.temp, tool_cache: path.join(this.baseEnv.HOME || this.baseEnv.USERPROFILE, '.tool-cache') },
      ...(this.variablesContext ? { vars: this.variables } : {}), ...(this.dispatchContext ? { inputs: this.inputs } : {}), steps: this.state.steps, needs: this.config.needs || {}, matrix: this.config.matrix || {}, strategy: this.config.strategy || {}, failure: this.failure, cancelled: this.cancelled, ...extra };
  }
  async resolve(uses) {
    if (uses.startsWith('./')) return { directory: await contained(this.workspace, uses), repository: this.config.repository, ref: this.config.sha };
    const requested = reference(uses);
    const key = createHash('sha256').update(requested.repository + '@' + requested.ref).digest('hex');
    let action = this.state.actions[key];
    const privateCommit = this.dependency ? await this.dependency.resolve(requested.repository, requested.ref) : null;
    if (action && (action.private || privateCommit) && privateCommit !== action.commit) throw new Error('Private action grant is no longer current');
    if (!action) {
      const gitEnv = environment(this.baseEnv, { GIT_TERMINAL_PROMPT: '0', GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: nullDevice });
      const commit = privateCommit || await this.adapters.resolveCommit(requested.repository, requested.ref, gitEnv);
      const directory = path.join(this.temp, '_actions', key);
      await extractArchive(privateCommit ? await this.dependency.archive(requested.repository, requested.ref) : await this.adapters.downloadArchive(requested.repository, commit), directory);
      action = { directory, repository: requested.repository, ref: requested.ref, commit, private: Boolean(privateCommit) };
      this.state.actions[key] = action;
      process.stdout.write(`Resolved ${requested.repository}@${requested.ref} to ${commit}\n`);
    }
    return { ...action, root: action.directory, directory: requested.path ? await contained(action.directory, requested.path) : action.directory };
  }
  async process(program, args, env, cwd, result, native = false) {
    if (this.containerSession && !native) ({ program, args, env, cwd } = await this.containerSession.command(program, args, env, cwd, this.context()));
    const publish = (stream, text) => {
      if (this.artifact && ['actions/upload-artifact', 'actions/download-artifact'].includes(env.GITHUB_ACTION_REPOSITORY?.toLowerCase()) && env.GITHUB_SERVER_URL === 'http://moonhub.localhost') {
        const suffix = `/${this.config.repository}/actions/runs/${this.config.run_id}/artifacts/`;
        text = text.replaceAll('http://moonhub.localhost' + suffix, this.config.server + suffix);
      }
      stream.write(text);
    };
    const stdout = new LogCommands(this.state, text => publish(process.stdout, text), result, { workspace: this.workspace });
    const stderr = new LogCommands(this.state, text => publish(process.stderr, text), result, { workspace: this.workspace });
    const child = spawn(program, args, { env, cwd, stdio: ['ignore', 'pipe', 'pipe'],
      windowsVerbatimArguments: windows && program.toLowerCase() === 'cmd.exe' });
    const closed = new Promise(resolve => child.once('close', resolve));
    let streamError;
    const write = (sink, chunk) => { try { sink.write(chunk); } catch (error) { streamError = error; child.kill('SIGKILL'); } };
    child.stdout.on('data', chunk => write(stdout, chunk)); child.stderr.on('data', chunk => write(stderr, chunk));
    const code = await new Promise((resolve, reject) => { child.once('error', reject); child.once('exit', (code, signal) => resolve(signal ? 1 : windows ? (code | 0) : code)); });
    // Match the native executor's bounded drain even for a detached pipe holder.
    let timer;
    await Promise.race([closed, new Promise(resolve => { timer = setTimeout(resolve, 250); })]);
    clearTimeout(timer);
    child.stdout.destroy(); child.stderr.destroy();
    stdout.end(); stderr.end();
    if (streamError) throw streamError;
    return code === 0 && !result.failed ? 0 : code || 1;
  }
  async files(env, result, execute) {
    const directory = path.join(this.temp, '_commands', randomUUID());
    await fs.mkdir(directory, { recursive: true, mode: 0o700 });
    if (this.apiToken) {
      const host = new URL(this.config.server).host;
      const ghConfig = path.join(directory, 'gh');
      await fs.mkdir(ghConfig, {recursive:true,mode:0o700});
      await fs.writeFile(path.join(ghConfig,'hosts.yml'), JSON.stringify({[host]:{oauth_token:this.apiToken,git_protocol:'https',user:'moonhub-job',users:{'moonhub-job':{oauth_token:this.apiToken}}}}), {mode:0o600});
      await fs.writeFile(path.join(ghConfig,'config.yml'), JSON.stringify({version:'1'}), {mode:0o600});
      env.GH_HOST=host; env.GH_CONFIG_DIR=ghConfig; env.GH_PROMPT_DISABLED='1';
      if (env.GH_TOKEN === this.apiToken) delete env.GH_TOKEN;
      if (env.GITHUB_TOKEN === this.apiToken) delete env.GITHUB_TOKEN;
    }
    if (this.dependency && this.apiToken && (this.config.api_permissions & 2)) {
      const url = `${this.config.server}/-/api/v1/repos/${this.config.repository}/git/`;
      gitSetting(env, `http.${url}.extraheader`, 'Authorization: Bearer ' + this.apiToken);
      gitSetting(env, 'http.followRedirects', 'false');
    }
    const names = ['ENV', 'PATH', 'OUTPUT', 'STATE', 'STEP_SUMMARY'];
    const files = Object.fromEntries(names.map(name => [name, path.join(directory, name)]));
    for (const [name, filename] of Object.entries(files)) { await fs.writeFile(filename, '', { flag: 'wx', mode: 0o600 }); env[`GITHUB_${name}`] = filename; }
    // Rewrite the captured payload for every pre/main/post/script invocation.
    // An Action may edit its own file, but cannot change a later step's event.
    try {
      if (this.dispatchContext) await fs.writeFile(this.eventPath, this.eventSource, { flag: 'wx', mode: 0o600 });
      const code = await execute();
      const changes = parseFileCommands(await readBounded(files.ENV));
      for (const [key, value] of Object.entries(changes)) {
        // Gradle's setup action exports this flag even when dependency graph
        // submission is disabled. It is independent of runner-owned context.
        if (key === 'GITHUB_DEPENDENCY_GRAPH_ENABLED' && value === 'false') continue;
        if (!validEnvName(key)) throw new Error(`Reserved or unsafe action environment variable: ${key}`);
      }
      this.state.env = environment(this.state.env, changes);
      const paths = (await readBounded(files.PATH)).replaceAll('\r\n', '\n').split('\n').filter(Boolean);
      if (paths.some(item => !path.isAbsolute(item) || (windows ? /[\x00-\x1f\x7f;]/ : /[\x00-\x1f\x7f:]/).test(item))) throw new Error('Invalid GITHUB_PATH entry');
      this.state.path = [...new Set([...paths.reverse(), ...this.state.path])];
      if (this.state.path.length > 300) throw new Error('Too many action PATH entries');
      result.outputs = { ...result.outputs, ...parseFileCommands(await readBounded(files.OUTPUT)) };
      result.state = { ...result.state, ...parseFileCommands(await readBounded(files.STATE)) };

      if (!this.config.reports_enabled) {
        const summary = await readBounded(files.STEP_SUMMARY);
        if (summary && ((await fs.stat(path.join(this.temp, 'summary.md')).catch(() => ({size: 0}))).size + Buffer.byteLength(summary) > limit)) throw new Error('Action summaries exceed 1 MiB');
        if (summary) await fs.appendFile(path.join(this.temp, 'summary.md'), summary, {mode:0o600});
      }
      return code;
    } finally {
      try {
        if (this.config.reports_enabled) captureReport(this.state, this.reportStep, await readBounded(files.STEP_SUMMARY), result.annotations || []);
      } finally {
        if (this.dispatchContext) await fs.rm(this.eventPath, { force: true });
        await fs.rm(directory, { recursive: true, force: true });
      }
    }
  }
  environment(extra = {}, context = this.context()) {
    const env = environment(this.baseEnv, this.state.env, extra);
    env.PATH = [...this.state.path, env.PATH].filter(Boolean).join(path.delimiter);
    Object.assign(env, { GITHUB_WORKSPACE: this.workspace, GITHUB_REPOSITORY: this.config.repository, GITHUB_SHA: this.config.sha,
      GITHUB_SERVER_URL: this.config.server, GITHUB_API_URL: `${this.config.server}/api/v3`, GITHUB_EVENT_NAME: context.github.event_name, ...(this.dispatchContext ? { GITHUB_EVENT_PATH: this.eventPath } : {}),
      GITHUB_WORKFLOW: context.github.workflow, GITHUB_ACTOR: context.github.actor,
      GITHUB_REF: context.github.ref, GITHUB_HEAD_REF: context.github.head_ref, GITHUB_BASE_REF: context.github.base_ref,
      GITHUB_ACTIONS: 'true', GITHUB_ACTION: this.config.step?.id || 'post',
      GITHUB_RUN_ID: context.github.run_id, GITHUB_RUN_ATTEMPT: context.github.run_attempt, GITHUB_JOB: this.config.job_id || '',
      RUNNER_OS: context.runner.os, RUNNER_ARCH: context.runner.arch, RUNNER_TEMP: this.temp, RUNNER_TOOL_CACHE: context.runner.tool_cache });
    if (context.github.run_number) env.GITHUB_RUN_NUMBER = context.github.run_number;
    delete env.ACTIONS_ID_TOKEN_REQUEST_URL;
    delete env.ACTIONS_ID_TOKEN_REQUEST_TOKEN;
    if (this.oidc) {
      env.ACTIONS_ID_TOKEN_REQUEST_URL = this.oidc.url;
      env.ACTIONS_ID_TOKEN_REQUEST_TOKEN = this.oidc.token;
    }
    if (context.github.action_path) env.GITHUB_ACTION_PATH = context.github.action_path;
    return env;
  }
  async javascript(action, value, inputs, supplied, context, saved, phase) {
    let source;
    let sourceCommit = this.config.sha;
    const repositoryName = action.repository.toLowerCase();
    const checkout = repositoryName === 'actions/checkout';
    const lfs = checkout && inputs.lfs?.trim().toUpperCase() === 'TRUE';
    if (lfs && phase === 'main' && !this.dependency) throw new Error('Git LFS checkout requires authorized MoonHub source access');
    const managedCheckout = checkout && phase === 'main';
    const primary = (inputs.repository || this.config.repository) === this.config.repository;
    if (checkout) {
      if (managedCheckout && this.config.contents_read === false) throw new Error('Job permissions deny contents access');
      inputs = { ...inputs, 'persist-credentials': 'false', 'fetch-depth': inputs['fetch-depth']?.trim() };
      const rawFetchDepth = inputs['fetch-depth'];
      const parsedFetchDepth = rawFetchDepth ? Number(rawFetchDepth) : NaN;
      const needsHistory = Number.isFinite(parsedFetchDepth) && (Math.trunc(parsedFetchDepth) <= 0 || Math.trunc(parsedFetchDepth) > 1);
      const repository = inputs.repository || this.config.repository;
      // Checkout uses the runtime origin. Keep the scoped Git authorization
      // out of user-configurable host and credential inputs.
      inputs['github-server-url'] = this.config.server;
      inputs.token = 'moonhub-local-source';
      inputs['ssh-key'] = '';
      if (managedCheckout && !primary && !this.dependency) throw new Error('Secondary checkout requires a repository grant');
      if (primary) {
        const original = this.config.context?.ref || '';
        const head = this.event.pull_request?.head;
        const checkoutHead = this.config.context?.event_name === 'pull_request' &&
          head?.repo?.full_name === this.config.repository && /^[a-f0-9]{40}$/.test(head.sha) && inputs.ref === head.sha;
        if (checkoutHead) sourceCommit = head.sha;
        if (inputs.ref && ![sourceCommit, original, original.replace(/^refs\/heads\//, ''), original.replace(/^refs\/tags\//, '')].includes(inputs.ref)) throw new Error('Primary checkout must retain the run commit or its captured pull request head');
        // An empty ref lets upstream checkout use both the captured branch and
        // GITHUB_SHA. A SHA-only input deliberately checks out a detached HEAD.
        const bundledTag = original.startsWith('refs/tags/') && (lfs || needsHistory);
        inputs.ref = inputs.ref === sourceCommit || !original || bundledTag ? sourceCommit : '';
      } else {
        inputs.path = inputs.path?.trim();
        if (!inputs.ref || !validRelative(inputs.path)) throw new Error('Secondary checkout requires an explicit granted ref and separate path');
        const target = path.relative(this.workspace, path.resolve(this.workspace, inputs.path));
        if (!target) throw new Error('Secondary checkout requires a separate path');
        const parts = target.split(path.sep);
        if (parts.some(part => part.toLowerCase() === '.git')) throw new Error('Secondary checkout requires a path outside Git metadata');
        let directory = this.workspace;
        for (const part of parts) {
          directory = path.join(directory, part);
          const info = await fs.lstat(directory).catch(error => {
            if (error.code !== 'ENOENT') throw error;
          });
          if (!info) break;
          if (info.isSymbolicLink()) throw new Error('Secondary checkout requires a path without symbolic links');
        }
      }
      if (phase === 'main' && (lfs || !primary || needsHistory)) {
        if (!this.dependency) throw new Error('This checkout requires MoonHub dependency access');
        source = await this.dependency.source(repository, primary ? sourceCommit : inputs.ref, needsHistory, this.baseEnv, lfs);
        if (!primary) inputs.ref = source.sha;
      }
    }
    // The direct endpoint exposes a one-commit view, as the former default source did.
    if (managedCheckout && primary && !source) inputs['fetch-depth'] = '1';
    const result = { outputs: {}, state: {}, failed: false };
    const inputEnv = Object.fromEntries(Object.entries(inputs).map(([name, value]) => [`INPUT_${name.toUpperCase()}`, value]));
    const stateEnv = Object.fromEntries(Object.entries(saved || {}).map(([name, value]) => [`STATE_${name}`, value]));
    const env = this.environment({ ...supplied, ...inputEnv, ...stateEnv, GITHUB_ACTION_PATH: action.directory,
      GITHUB_ACTION_REPOSITORY: action.repository, GITHUB_ACTION_REF: action.ref }, context);
    if (repositoryName === 'actions/setup-dotnet' && runnerOS === 'Linux' && !env.DOTNET_INSTALL_DIR) {
      env.DOTNET_INSTALL_DIR = path.join(this.temp, 'dotnet');
    }
    if (source) {
      sourceEnvironment(env, source, this.config);
      if (lfs) gitSetting(env, 'lfs.url', pathToFileURL(source.git).href);
    } else if (managedCheckout && primary) {
      if (!this.sourceToken) {
        throw new Error(this.sourceError ? `Git source grant failed (${this.sourceError})` : 'Missing Git source grant');
      }
      const origin = `${this.config.server}/${this.config.repository}`;
      const target = `${this.config.server}/-/ci-source/${this.config.attempt_id}/${this.config.repository}.git`;
      gitSetting(env, `url.${target}.insteadOf`, origin);
      gitSetting(env, `http.${target}.extraheader`, '');
      gitSetting(env, `http.${target}.extraheader`, `Authorization: Basic ${Buffer.from(`x-access-token:${this.sourceToken}`).toString('base64')}`);
      if (sourceCommit !== this.config.sha) gitSetting(env, `http.${target}.extraheader`, `X-MoonHub-Source-Commit: ${sourceCommit}`);
      gitSetting(env, 'http.followRedirects', 'false');
      gitSetting(env, 'protocol.version', '0');
    }
    const artifactAction = ['actions/upload-artifact', 'actions/download-artifact'].includes(action.repository.toLowerCase());
    if (artifactAction && this.artifact && inputs['github-token'] && !this.dependency) throw new Error('Cross-run artifact downloads require assignment v17 or newer');
    if (this.artifact) {
      env.ACTIONS_RUNTIME_TOKEN = this.artifact.token;
      env.ACTIONS_RESULTS_URL = this.artifact.url;
      env.ACTIONS_CACHE_URL = this.artifact.url + '/';
      env.ACTIONS_CACHE_SERVICE_V2 = 'true';
      env.GITHUB_RETENTION_DAYS = '90';
    }
    // Upstream v4 deliberately rejects non-GitHub server hosts. Its supported
    // localhost compatibility identity avoids modifying downloaded executable
    // code; the actual Results service and authorization remain MoonHub scoped.
    if (this.artifact) env.GITHUB_SERVER_URL = 'http://moonhub.localhost';
    const node = value.runs.using === 'node20' ? this.config.node20 || (windows ? 'C:/moonhub/bin/node20.exe' : '/opt/actions/node20/bin/node') : this.config.node24 || process.execPath;
    // Subdirectory Actions (cache/restore, cache/save) legitimately refer to
    // ../dist. Resolve within the downloaded repository, never beyond it.
    const root = action.root || action.directory;
    const filename = await contained(root, path.relative(root, path.resolve(action.directory, value.runs[phase])).split(path.sep).join('/'));
    if (!(await fs.stat(filename)).isFile()) throw new Error('Action JavaScript entry is not a file');
    const code = await this.files(env, result, async () => {
      const code = await this.process(node, [filename], env, this.workspace, result);
      if (!code && managedCheckout && phase === 'main' && (inputs.repository || this.config.repository) === this.config.repository && (this.config.api_permissions & 2)) {
        const cwd = await contained(this.workspace, inputs.path || '.');
        return this.process('git', ['remote', 'set-url', '--push', 'origin', `${this.config.server}/-/api/v1/repos/${this.config.repository}/git`], env, cwd, result);
      }
      return code;
    });
    if (artifactAction && result.outputs['artifact-id']) result.outputs['artifact-url'] = `${this.config.server}/${this.config.repository}/actions/runs/${this.config.run_id}/artifacts/${result.outputs['artifact-id']}`;
    return { ...result, code };
  }
  async action(uses, provided = {}, supplied = {}, extra = {}, depth = 0) {
    // Toolkits use real paths for archive manifests; aliases such as macOS /tmp
    // must identify the same workspace when tar computes relative paths.
    this.workspace = await fs.realpath(this.workspace);
    this.temp = await fs.realpath(this.temp);
    if (depth > 8 || ++this.count > 256) throw new Error('Action nesting or invocation count exceeds limits');
    if (uses.startsWith('docker://')) {
      imageName(uses.slice(9));
      return this.dockerAction({ directory: this.workspace, repository: '', ref: '' }, { runs: { image: uses } }, provided, supplied, this.context(extra));
    }
    const action = await this.resolve(uses), value = await metadata(action.directory);
    const context = this.context({ ...extra, env: environment(this.context().env, extra.env, supplied), github: { ...this.context().github, ...extra.github, action_path: action.directory } });
    const explicitInputs = Object.create(null);
    for (const [name, item] of Object.entries(provided)) {
      if (!/^[A-Za-z0-9_-]{1,100}$/.test(name)) throw new Error('Invalid action input name');
      explicitInputs[name.toLowerCase()] = string(item);
    }
    const inputs = await actionInputs(value.inputs, explicitInputs, context);
    const inputContext = { ...context, inputs };
    if (value.runs.using === 'composite') {
      const steps = Object.create(null), outputs = Object.create(null);
      let compositeCode = 0;
      for (const [index, step] of value.runs.steps.entries()) {
        const ctx = { ...inputContext, failure: compositeCode !== 0, cancelled: this.cancelled, steps, env: { ...this.context().env, ...supplied } };
        const id = step.id || `step_${index + 1}`;
        if (own(steps, id)) throw new Error('Duplicate composite step id');
        let result, tolerate = false;
        try {
          if (typeof step.run === 'string' && !['bash', 'sh', 'pwsh', 'cmd'].includes(step.shell)) throw new Error('Composite steps require a supported shell: bash, sh, pwsh or cmd');
          const condition = step.if === undefined ? !compositeCode : truthy(await evaluate(string(step.if), ctx, true));
          if (!condition) { steps[id] = { outputs: {}, outcome: 'skipped', conclusion: 'skipped' }; continue; }
          const allowed = ['id', 'name', 'if', 'run', 'shell', 'working-directory', 'env', 'uses', 'with', 'continue-on-error'];
          for (const field of Object.keys(step)) if (!allowed.includes(field)) throw new Error(`Unsupported composite step.${field}`);
          const env = { ...supplied };
          for (const [name, item] of Object.entries(scalarMap(step.env, 'step.env'))) {
            if (!validEnvName(name)) throw new Error('Invalid composite environment variable');
            env[name] = await interpolate(item, ctx);
          }
          const stepContext = { ...ctx, env: environment(ctx.env, env) };
          tolerate = step['continue-on-error'] === undefined ? false : truthy(await evaluate(string(step['continue-on-error']), stepContext));
          if (typeof step.uses === 'string' && step.run === undefined) {
            const with_ = {};
            for (const [key, item] of Object.entries(scalarMap(step.with, 'step.with'))) with_[key] = await interpolate(item, stepContext);
            result = await this.action(step.uses, with_, env, stepContext, depth + 1);
          } else if (typeof step.run === 'string' && step.uses === undefined && ['bash', 'sh', 'pwsh', 'cmd'].includes(step.shell)) {
            result = await this.script(await interpolate(step.run, stepContext), step.shell, await interpolate(step['working-directory'] || '.', stepContext), env, stepContext);
          } else throw new Error('Composite steps require run with bash/sh/pwsh/cmd or uses');
        } catch (error) {
          this.error(error);
          result = { code: 1, outputs: {} };
        }
        const failed = result.code !== 0;
        steps[id] = { outputs: result.outputs, outcome: failed ? 'failure' : 'success', conclusion: failed && !tolerate ? 'failure' : 'success' };
        if (failed && !tolerate) compositeCode ||= result.code;
      }
      for (const [name, output] of Object.entries(value.outputs || {})) outputs[name] = await interpolate(output.value || '', { ...inputContext, steps });
      return { code: compositeCode, outputs, state: {} };
    }
    if (value.runs.using === 'docker') return this.dockerAction(action, value, inputs, supplied, inputContext);
    // Pre and main share private action state; post handlers run once, LIFO.
    let saved = {};
    let post;
    if (value.runs.post) {
      post = { step_id: this.reportStep, action, value, inputs: explicitInputs, env: supplied, saved, condition: value.runs['post-if'] || 'always()' };
      this.state.posts.push(post);
    }
    if (value.runs.pre && truthy(await evaluate(value.runs['pre-if'] || 'always()', context))) {
      const pre = await this.javascript(action, value, inputs, supplied, context, saved, 'pre'); saved = pre.state;
      if (post) post.saved = saved;
      if (pre.code) return pre;
    }
    const main = await this.javascript(action, value, inputs, supplied, context, saved, 'main');
    if (post) post.saved = { ...saved, ...main.state };
    return main;
  }
  async dockerAction(action, value, inputs, supplied, context) {
    if (!this.containerSession) throw new Error('Docker actions require an isolated Linux CI provider and assignment v16');
    let image = value.runs.image;
    if (image.startsWith('docker://')) image = imageName(image.slice(9));
    else image = await this.containerSession.build(action.directory, await contained(action.directory, image));
    const inputEnv = {};
    for (const [name, value] of Object.entries(inputs)) {
      if (!/^[A-Za-z0-9_-]{1,100}$/.test(name) || typeof value !== 'string') throw new Error('Invalid Docker action input');
      inputEnv[`INPUT_${name.toUpperCase()}`] = value;
    }
    const actionEnv = {};
    for (const [name, item] of Object.entries(scalarMap(value.runs.env, 'action.runs.env'))) {
      if (!validEnvName(name)) throw new Error('Invalid Docker action environment variable');
      actionEnv[name] = await interpolate(item, { ...context, inputs });
    }
    const env = this.environment({ ...supplied, ...inputEnv, ...actionEnv, GITHUB_ACTION_PATH: action.directory }, context);
    const result = { outputs: {}, state: {}, failed: false };
    const args = value.runs.args ? await Promise.all(value.runs.args.map(value => interpolate(value, { ...context, inputs }))) : argumentWords(inputs.args || '');
    const entrypoint = value.runs.entrypoint || inputs.entrypoint || '';
    const code = await this.files(env, result, () => this.containerSession.action(image, args, entrypoint, env, this.workspace, context,
      (program, args, environment, cwd) => this.process(program, args, environment, cwd, result, true)));
    return { ...result, code };
  }
  async script(run, shell = '', directory = '.', supplied = {}, context = this.context()) {
    if (!shell && this.containerSession?.plan.job) shell = 'sh';
    const cwd = await contained(this.workspace, directory);
    const filename = path.join(this.temp, `script-${randomUUID()}${shell === 'cmd' ? '.cmd' : shell === 'pwsh' || (!shell && windows) ? '.ps1' : '.sh'}`);
    const [program, args] = shellCommand(shell, filename);
    await fs.writeFile(filename, scriptSource(run, shell), { flag: 'wx', mode: 0o600 });
    const env = this.environment(supplied, context), result = { outputs: {}, state: {}, failed: false };
    try { const code = await this.files(env, result, () => this.process(program, args, env, cwd, result)); return { ...result, code }; }
    catch (error) {
      if (error.code === 'ENOENT') throw new Error(`Shell ${shell || (windows ? 'pwsh' : 'bash')} is unavailable on this runner; install the shell or select another runner`);
      throw error;
    }
    finally { await fs.rm(filename, { force: true }); }
  }
  error(error) {
    const raw = error instanceof Error ? error.message : 'Action execution failed';
    // Mask before sanitizing so multiline secrets cannot become unmasked fragments.
    const message = Buffer.byteLength(raw) > limit ? 'Action error exceeds limits' :
      maskText(raw, expandMasks(this.state.masks)).replace(/[\x00-\x1f\x7f]/g, ' ').slice(0, 4096);
    process.stderr.write(`runner: ${message}\n`);
  }
  async posts() {
    let code = 0;
    while (this.state.posts.length) {
      const post = this.state.posts.pop(), context = this.context();
      context.github.action_path = post.action.directory;
      this.reportStep = post.step_id || this.reportStep;
      try {
        if (!truthy(await evaluate(post.condition, context))) continue;
        const inputs = await actionInputs(post.value.inputs, post.inputs, context);
        const result = await this.javascript(post.action, post.value, inputs, post.env, context, post.saved, 'post');
        if (result.code) { code = result.code; this.failure = true; this.state.failure = true; }
      } catch { process.stderr.write('runner: action post failed\n'); code = 1; this.failure = true; this.state.failure = true; }
    }
    return code;
  }
}

export async function execute(config, state = {}, adapters = {}) {
  const runtime = new ActionRuntime(config, state, adapters);
  await fs.mkdir(runtime.temp, { recursive: true, mode: 0o700 });
  if (config.phase === 'post') {
    const code = await runtime.posts();
    const outputs = await resolveJobOutputs(config.job_outputs || {}, runtime.context(), runtime.state.masks);
    return { code, conclusion: code === 0 ? 'success' : 'failure', outputs, state: runtime.state };
  }
  const previousFailure = runtime.failure;
  const step = config.step, templates = step.templates || {};
  let result, tolerate = false;
  try {
    if (runtime.containerSession) await runtime.containerSession.ensure(runtime.context());
    const envKey = key => windows ? key.toUpperCase() : key;
    const overrides = new Set((step.env_overrides ?? Object.keys(step.env || {})).map(envKey));
    const inheritedExport = key => own(runtime.state.env, envKey(key)) && !overrides.has(envKey(key));
    const supplied = Object.fromEntries(Object.entries(step.env || {}).filter(([key]) => !inheritedExport(key)));
    const condition = templates.if ?? 'success()';
    if (!truthy(await evaluate(condition, runtime.context({ env: environment(runtime.context().env, supplied) }), true))) {
      runtime.state.steps[step.id] = { outputs: {}, outcome: 'skipped', conclusion: 'skipped' };
      return { code: 0, conclusion: 'skipped', state: runtime.state };
    }
    for (const key of Object.keys(step.secret_env || {})) {
      if (!own(process.env, key)) throw new Error('Action secret was not delivered');
      const input = typeof step.uses === "string" && Object.keys(step.inputs || {}).some(name => `INPUT_${name.toUpperCase()}` === key);
      if (input || !inheritedExport(key)) supplied[key] = process.env[key];
      if (process.env[key] && !runtime.state.masks.includes(process.env[key])) runtime.state.masks.push(process.env[key]);
    }
    const envContext = runtime.context({ env: environment(runtime.context().env, supplied) });
    for (const [key, template] of Object.entries(templates)) if (key.startsWith('env:') && !inheritedExport(key.slice(4))) supplied[key.slice(4)] = await interpolate(template, envContext);
    const context = runtime.context({ env: environment(runtime.context().env, supplied) });
    const inputs = { ...step.inputs };
    for (const [key, template] of Object.entries(templates)) if (key.startsWith('with:')) inputs[key.slice(5)] = await interpolate(template, context);
    for (const name of Object.keys(inputs)) {
      const key = `INPUT_${name.toUpperCase()}`;
      if (own(step.secret_env || {}, key)) inputs[name] = supplied[key];
    }
    tolerate = templates['continue-on-error'] === undefined ? false : truthy(await evaluate(templates['continue-on-error'], context));
    result = typeof step.uses === "string" ? await runtime.action(step.uses, inputs, supplied) :
      await runtime.script(step.run.includes('${{') ? await interpolate(step.run, context) : step.run, step.shell, step.working_directory, supplied);
  } catch (error) {
    runtime.error(error);
    result = { code: 1, outputs: {} };
  }
  const outcome = result.code ? 'failure' : 'success', conclusion = result.code && !tolerate ? 'failure' : 'success';
  runtime.state.steps[step.id] = { outputs: result.outputs, outcome, conclusion };
  runtime.state.failure = previousFailure || conclusion === 'failure';
  return { code: conclusion === 'failure' ? result.code : 0, conclusion, state: runtime.state };
}

export async function resolveJobOutputs(templates, context, masks = []) {
  if (!templates || typeof templates !== 'object' || Array.isArray(templates) || Object.keys(templates).length > 100) throw new Error('Invalid job output definitions');
  const expandedMasks = expandMasks(masks);
  const outputs = Object.create(null);
  for (const [name, template] of Object.entries(templates)) {
    if (!/^[A-Za-z_][A-Za-z0-9_-]{0,99}$/.test(name) || ['__proto__','prototype','constructor'].includes(name.toLowerCase()) || typeof template !== 'string') throw new Error('Invalid job output definition');
    const value = await interpolate(template, context);
    if (value === '') continue;
    if (expandedMasks.some(mask => mask && value.includes(mask))) {
      process.stderr.write('runner: skipped a job output because it may contain a secret\n');
      continue;
    }
    if (value.includes('\0') || Buffer.byteLength(value) > 16384) throw new Error('Job output exceeds limits');
    outputs[name] = value;
    if (Buffer.byteLength(JSON.stringify(outputs)) > 32768) throw new Error('Job outputs exceed limits');
  }
  return outputs;
}

export function decodeNodePhase(phase) {
  if (phase === 'Post') return { phase: 'post' };
  if (!Array.isArray(phase) || phase.length !== 3) throw new Error('Invalid Node phase');
  const [kind, common, payload] = phase;
  if (!common?.id || typeof common.id !== 'string' || !payload ||
      ['run', 'uses', 'inputs', 'shell', 'working_directory'].some(key => own(common, key)))
    throw new Error('Invalid Node step');
  if (Object.keys(common.templates || {}).some(key => key === 'run' || key.startsWith('with:')))
    throw new Error('Conflicting Node step templates');
  if (kind === 'Run' && typeof payload.run === 'string' && payload.run.trim() &&
      typeof payload.shell === 'string' && typeof payload.working_directory === 'string' &&
      !own(payload, 'reference')) {
    const templates = { ...common.templates };
    return { phase: 'run', step: { ...common, templates, run: payload.run, shell: payload.shell, working_directory: payload.working_directory } };
  }
  if (kind !== 'Action' || own(payload, 'run') || !payload.inputs ||
      typeof payload.inputs !== 'object' || Array.isArray(payload.inputs))
    throw new Error('Invalid action phase');
  const ref = payload.reference;
  let uses;
  if (ref?.kind === 'local' && typeof ref.path === 'string') uses = './' + ref.path;
  else if (ref?.kind === 'docker' && typeof ref.image === 'string') uses = 'docker://' + ref.image;
  else if (ref?.kind === 'github' && typeof ref.repository === 'string' && typeof ref.revision === 'string' &&
           (ref.path === null || typeof ref.path === 'string'))
    uses = ref.repository + (ref.path === null ? '' : '/' + ref.path) + '@' + ref.revision;
  else throw new Error('Invalid action reference');
  const inputs = Object.create(null), templates = { ...common.templates };
  for (const [key, input] of Object.entries(payload.inputs)) {
    if (!Array.isArray(input) || input.length !== 2 || typeof input[1] !== 'string')
      throw new Error('Invalid action input');
    const [source, value] = input;
    if (source === 'Literal') inputs[key] = value;
    else if (source === 'Template') templates['with:' + key] = value;
    else if (source === 'Secret' && common.secret_env?.['INPUT_' + key.toUpperCase()] === value)
      inputs[key] = undefined;
    else throw new Error('Invalid action input source');
  }
  return { phase: 'action', step: { ...common, uses, inputs, templates } };
}

async function main() {
  const filename = process.argv[2], stateFile = process.argv[3];
  if (!filename || !stateFile) throw new Error('Action runtime requires a plan and state path');
  const config = JSON.parse(await readBounded(filename, 2097152));
  if (own(config, 'step')) throw new Error('Unexpected step outside Node phase');
  Object.assign(config, decodeNodePhase(config.phase));
  const key = process.env.MOONHUB_ACTION_STATE_KEY;
  delete process.env.MOONHUB_ACTION_STATE_KEY;
  let state = {};
  try { state = decodeState(await readBounded(stateFile, 6000000), key); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  const runtime = new ActionRuntime(config, state);
  let result;
  try {
    // Keep runtime state even when main fails, so registered cleanup runs.
    result = await execute(config, runtime.state);
  } catch (error) {
    process.stderr.write("runner: action runtime evaluation failed\n");
    runtime.state.failure = true;
    result = { code: 1, state: runtime.state };
  }
  const report = config.reports_enabled ? reportSnapshot(result.state) : null;
  await fs.writeFile(stateFile, encodeState(result.state, key), { mode: 0o600 });
  if (config.result_file) await fs.writeFile(config.result_file, JSON.stringify({ ...(report ? {report} : {}), conclusion: result.conclusion || 'failure', ...(config.phase === 'post' ? { outputs: result.outputs || {} } : {}) }), { mode: 0o600 });
  process.exitCode = result.code;
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(() => { process.stderr.write('runner: action runtime failed\n'); process.exitCode = 1; });
}
