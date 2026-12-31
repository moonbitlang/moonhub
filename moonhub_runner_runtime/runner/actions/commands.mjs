import { expandMasks, maskText } from './masking.mjs';
export { expandMasks, maskText } from './masking.mjs';
import { annotation } from './reports.mjs';
import { StringDecoder } from 'node:string_decoder';
export function parseFileCommands(text) {
  if (Buffer.byteLength(text) > 1048576 || text.includes('\0')) throw new Error('Action file command exceeds limits');
  const lines = text.replaceAll('\r\n', '\n').split('\n'), result = Object.create(null);
  for (let index = 0; index < lines.length;) {
    const line = lines[index++];
    if (!line) continue;
    const equal = line.indexOf('='), delimiter = line.indexOf('<<');
    if (delimiter > 0 && (equal < 0 || delimiter < equal)) {
      const name = line.slice(0, delimiter), end = line.slice(delimiter + 2), values = [];
      if (!end) throw new Error('Invalid file command delimiter');
      while (index < lines.length && lines[index] !== end) values.push(lines[index++]);
      if (index === lines.length) throw new Error('Unterminated file command');
      result[name] = values.join('\n'); index++;
    } else if (equal > 0) result[line.slice(0, equal)] = line.slice(equal + 1);
    else throw new Error('Invalid file command');
    if (Object.keys(result).length > 300) throw new Error('Too many file commands');
  }
  return result;
}
export function validEnvName(name) {
  return /^[A-Za-z_][A-Za-z0-9_]{0,99}$/.test(name) && !/^(GITHUB_|RUNNER_|MOONHUB_|LD_|DYLD_)/i.test(name) &&
    !['BASH_ENV', 'ENV', 'SHELLOPTS', 'BASHOPTS', 'NODE_OPTIONS', 'ACTIONS_RUNTIME_TOKEN', 'ACTIONS_RESULTS_URL', 'ACTIONS_RUNTIME_URL', 'ACTIONS_CACHE_URL', 'ACTIONS_CACHE_SERVICE_V2', 'ACTIONS_CACHE_MODE', 'ACTIONS_ID_TOKEN_REQUEST_URL', 'ACTIONS_ID_TOKEN_REQUEST_TOKEN'].includes(name.toUpperCase());
}
const unescape = value => value.replaceAll('%0D', '\r').replaceAll('%0A', '\n').replaceAll('%25', '%');
const ansiPattern = /\x1b\[[0-?]*[ -/]*[@-~]/g;
const stripAnsi = value => value.replace(ansiPattern, '');

function normalizeDiagnosticPath(rawPath, workspace) {
  let file = String(rawPath || '').trim().replaceAll('\\', '/');
  if (workspace) {
    const root = String(workspace).replaceAll('\\', '/').replace(/\/+$/, '');
    if (root && file.startsWith(root + '/')) {
      file = file.slice(root.length + 1);
    }
  }
  while (file.startsWith('./')) file = file.slice(2);
  return file;
}

// Built-in MoonBit compiler and test problem matcher so MoonBit workflows get
// file:line diagnostics in run reports and PR diffs without custom YAML config.
class MoonBitProblemMatcher {
  constructor(workspace, emit) {
    this.workspace = workspace || '';
    this.emit = emit;
    this.pending = null;
    this.seen = new Set();
  }
  publish(severity, message, props) {
    const file = normalizeDiagnosticPath(props.file, this.workspace);
    const normalized = { ...props, file };
    const key = `${severity}\0${file}\0${normalized.line || ''}\0${normalized.col || ''}\0${message}`;
    if (this.seen.has(key)) return;
    this.seen.add(key);
    this.emit(severity, message, normalized);
  }
  flush() {
    if (this.pending && this.pending.file && this.pending.message) {
      this.publish(this.pending.severity, this.pending.message, {
        title: this.pending.title,
        file: this.pending.file,
        line: this.pending.line,
        endLine: this.pending.endLine,
        col: this.pending.col,
        endColumn: this.pending.endColumn,
      });
    }
    this.pending = null;
  }
  feed(rawLine) {
    const line = stripAnsi(rawLine).trimEnd();
    const trimmed = line.trim();

    // Example:
    // [pkg] test web/context/security_wbtest.mbt:22 ("name") failed: web/context/security_wbtest.mbt:67:5-67:51@pkg FAILED: ...
    const testFailure = /^\[[^\]]+\]\s+test\s+(\S+?):(\d+)\s+\("([^"]+)"\)\s+failed:\s*(.+)$/.exec(trimmed);
    if (testFailure) {
      this.flush();
      const [, testFile, testLine, testName, detail] = testFailure;
      const assertLoc = /^(\S+?):(\d+):(\d+)(?:-(\d+):(\d+))?(?:@\S+)?\s+(.+)$/.exec(detail);
      if (assertLoc) {
        const [, file, startLine, col, endLine, endColumn, message] = assertLoc;
        this.publish('error', message, {
          title: `Test failed: ${testName}`,
          file,
          line: startLine,
          endLine: endLine || startLine,
          col,
          endColumn: endColumn || '',
        });
      } else {
        this.publish('error', detail, {
          title: `Test failed: ${testName}`,
          file: testFile,
          line: testLine,
        });
      }
      return;
    }

    const header = /^(Error|Warning):\s*(?:\[(\d+)\])?\s*(.*)$/.exec(trimmed);
    if (header) {
      this.flush();
      const [, kind, code = '', trailing = ''] = header;
      this.pending = {
        severity: kind.toLowerCase(),
        title: code ? `MoonBit ${kind} [${code}]` : `MoonBit ${kind}`,
        file: '',
        line: '',
        endLine: '',
        col: '',
        endColumn: '',
        message: trailing.trim(),
      };
      return;
    }

    if (!this.pending) return;

    const location = /╭─\[\s*(.+?):(\d+):(\d+)(?:-(\d+):(\d+))?\s*\]/.exec(line);
    if (location) {
      this.pending.file = location[1];
      this.pending.line = location[2];
      this.pending.col = location[3];
      this.pending.endLine = location[4] || location[2];
      this.pending.endColumn = location[5] || '';
      return;
    }

    const note = /╰─+\s+(.+)$/.exec(line);
    if (note) {
      const text = note[1].trim();
      if (text) {
        this.pending.message = this.pending.message ? `${this.pending.message}: ${text}` : text;
      }
      if (text.startsWith('Error Warning')) this.pending.severity = 'error';
      return;
    }

    if (/^─+╯$/.test(trimmed)) {
      this.flush();
    }
  }
}

// Process commands before publishing any log bytes. Chunk boundaries (including
// split UTF-8, masks and command prefixes) must not expose masked values.
export class LogCommands {
  constructor(state, output, result, options = {}) {
    this.state = state;
    this.output = output;
    this.result = result;
    this.pending = '';
    this.decoder = new StringDecoder('utf8');
    this.stop = '';
    this.cachedMaskCount = -1;
    this.cachedMasks = [];
    this.matcher = new MoonBitProblemMatcher(options.workspace || '', (severity, message, props) => {
      const items = this.result.annotations ||= [];
      if (items.length < 201) items.push(annotation(severity, message, props, this.state));
      else this.state.report_truncated = true;
    });
  }
  expandedMasks() {
    if (this.cachedMaskCount !== this.state.masks.length) {
      this.cachedMaskCount = this.state.masks.length;
      this.cachedMasks = expandMasks(this.state.masks);
    }
    return this.cachedMasks;
  }
  write(chunk) {
    this.pending += this.decoder.write(chunk);
    let end;
    while ((end = this.pending.indexOf('\n')) >= 0) { this.line(this.pending.slice(0, end)); this.pending = this.pending.slice(end + 1); }
    if (Buffer.byteLength(this.pending) > 1048576) throw new Error('Action log line exceeds 1 MiB');
  }
  end() {
    this.pending += this.decoder.end();
    if (this.pending) this.line(this.pending, false);
    this.pending = '';
    this.matcher.flush();
  }
  line(line, terminated = true) {
    if (Buffer.byteLength(line) > 1048576) throw new Error('Action log line exceeds 1 MiB');
    const text = line.replace(/\r$/, '');
    if (this.stop) { if (text === `::${this.stop}::`) { this.stop = ''; return; } }
    else {
      const command = /^::([\w-]+)(?: ([^:]*))?::(.*)$/.exec(text);
      if (command) {
        const [, name, properties = '', raw] = command, value = unescape(raw);
        const props = Object.fromEntries(properties.split(',').filter(Boolean).map(part => { const i = part.indexOf('='); return [part.slice(0, i), unescape(part.slice(i + 1)).replaceAll('%3A', ':').replaceAll('%2C', ',')]; }));
        if (name === 'add-mask') {
          for (const mask of [...expandMasks([value]), ...value.split(/\s+/)]) if (mask && !this.state.masks.includes(mask)) this.state.masks.push(mask);
          if (this.state.masks.length > 4096) throw new Error('Too many action masks');
          return;
        }
        if (['notice', 'warning', 'error'].includes(name)) {
          const items = this.result.annotations ||= [];
          if (items.length < 201) items.push(annotation(name, value, props, this.state));
          else this.state.report_truncated = true;
        }
        if (['debug', 'add-matcher', 'remove-matcher'].includes(name)) return;
        if (name === 'stop-commands') { this.stop = value; return; }
        if (name === 'set-output') { if (props.name) this.result.outputs[props.name] = value; return; }
        if (name === 'save-state') { if (props.name) this.result.state[props.name] = value; return; }
        if (['set-env', 'add-path'].includes(name)) throw new Error('Deprecated unsafe workflow command; use environment files');
      } else {
        this.matcher.feed(text);
      }
    }
    this.output(maskText(line, this.expandedMasks()) + (terminated ? '\n' : ''));
  }
}
