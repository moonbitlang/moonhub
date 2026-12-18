const fs = require('node:fs');
const path = require('node:path');
const {execFileSync} = require('node:child_process');
const {createHash} = require('node:crypto');
const root = path.resolve(__dirname, '..');
const symbols = ['DbRow::get_name', 'DbClient::batch_execute'];
for (const handle of ['DbClient', 'DbTransaction', 'DbReadSnapshot']) {
  for (const method of ['query_all', 'query_one', 'query_opt', 'execute']) {
    if (handle !== 'DbReadSnapshot' || method !== 'execute') symbols.push(handle + '::' + method);
  }
}

function fingerprint(symbol, ref, source) {
  const file = path.relative(root, ref.path).split(path.sep).join('/');
  if (ref.is_test || /^moonhub_server\/(database|test_support|web\/testkit)\//.test(file)) return;
  const line = Number(ref.range.split(':')[0]);
  const lines = source.split('\n');
  let begin = line - 1, end = line;
  while (begin && !lines[begin].startsWith('///|')) begin--;
  while (end < lines.length && !lines[end].startsWith('///|')) end++;
  const block = lines.slice(begin,end).join('\n');
  return [file, symbol, line - begin, createHash('sha256').update(block).digest('hex').slice(0,16)].join(' ');
}

function inventory() {
  const sites = [];
  const sources = new Map();
  for (const symbol of symbols) {
    const refs = JSON.parse(execFileSync('moon', ['ide','find-references',symbol,'--json',...(sources.size ? ['--no-check'] : [])], {cwd:root, encoding:'utf8'}));
    for (const ref of refs || []) {
      if (!sources.has(ref.path)) sources.set(ref.path, fs.readFileSync(ref.path,'utf8'));
      const key = fingerprint(symbol,ref,sources.get(ref.path));
      if (key) sites.push(key);
    }
  }
  return sites.sort().join('\n') + '\n';
}

function checkInterface(source) {
  return !/\b(DbRow|DbParam|DbFromValue|running_attempt_sql)\b/.test(source);
}

module.exports = {inventory, fingerprint, checkInterface};

function forbiddenDependency(from, target) {
  if (from === 'database') return false;
  if (['moonbitstack/moondb','moonbit-community/postgres'].includes(target.module)) {
    return !['', 'identity'].includes(from);
  }
  return from.startsWith('database/') && target.module === 'hackwaly/moonhub_server' &&
    target.rel !== 'database' && !target.rel.endsWith('/model');
}
module.exports.forbiddenDependency = forbiddenDependency;
