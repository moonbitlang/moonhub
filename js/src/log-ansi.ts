type Style = {
  foreground?: string;
  background?: string;
  bold?: boolean;
  dim?: boolean;
  italic?: boolean;
  underline?: boolean;
  inverse?: boolean;
  strike?: boolean;
};

export type LogLine = { text: string; spans?: { from: number; to: number; style: Style }[] };

function sameStyle(left: Style, right: Style) {
  return left === right || left.foreground === right.foreground && left.background === right.background
    && left.bold === right.bold && left.dim === right.dim && left.italic === right.italic
    && left.underline === right.underline && left.inverse === right.inverse && left.strike === right.strike;
}

// Named ANSI colors for the light log background, followed by their bright variants.
const colors = [
  '#24292f', '#a40e26', '#116329', '#633c01', '#0550ae', '#6639ba', '#1b6372', '#6e7781',
  '#57606a', '#cf222e', '#1a7f37', '#7d4e00', '#0969da', '#8250df', '#096b72', '#767e87',
];

function indexedColor(index: number) {
  if (index < 16) return colors[index];
  if (index < 232) {
    const levels = [0, 95, 135, 175, 215, 255];
    const value = index - 16;
    return 'rgb(' + [levels[Math.floor(value / 36)], levels[Math.floor(value / 6) % 6], levels[value % 6]].join(', ') + ')';
  }
  const gray = 8 + 10 * (index - 232);
  return 'rgb(' + [gray, gray, gray].join(', ') + ')';
}

function applySgr(previous: Style | undefined, parameters: string): Style | undefined {
  if (!/^[0-9;:]*$/.test(parameters)) return previous;
  let style = { ...previous };
  const codes = parameters.split(';');
  const byte = (value: string | undefined) => value !== undefined && /^\d+$/.test(value) && Number(value) <= 255;
  for (let i = 0; i < codes.length; i++) {
    const [code, ...subparameters] = codes[i].split(':');
    const n = Number(code);
    if (n === 38 || n === 48 || n === 58) {
      const field = n === 38 ? 'foreground' : 'background';
      const colonForm = subparameters.length > 0;
      const mode = colonForm ? subparameters.shift() : codes[++i];
      if (mode === '5') {
        const index = colonForm ? subparameters[0] : codes[++i];
        if (n !== 58 && byte(index)) style[field] = indexedColor(Number(index));
      } else if (mode === '2') {
        const rgb = colonForm ? subparameters.slice(-3) : codes.slice(i + 1, i + 4);
        if (!colonForm) i += 3;
        if (n !== 58 && rgb.length === 3 && rgb.every(byte)) style[field] = 'rgb(' + rgb.map(Number).join(', ') + ')';
      }
      continue;
    }
    if (n >= 30 && n <= 37) style.foreground = colors[n - 30];
    else if (n >= 40 && n <= 47) style.background = colors[n - 40];
    else if (n >= 90 && n <= 97) style.foreground = colors[n - 82];
    else if (n >= 100 && n <= 107) style.background = colors[n - 92];
    else switch (n) {
      case 0: style = {}; break;
      case 1: style.bold = true; break;
      case 2: style.dim = true; break;
      case 3: style.italic = true; break;
      case 4: case 21: style.underline = true; break;
      case 7: style.inverse = true; break;
      case 9: style.strike = true; break;
      case 22: delete style.bold; delete style.dim; break;
      case 23: delete style.italic; break;
      case 24: delete style.underline; break;
      case 27: delete style.inverse; break;
      case 29: delete style.strike; break;
      case 39: delete style.foreground; break;
      case 49: delete style.background; break;
    }
  }
  return Object.keys(style).length ? style : undefined;
}

const escapes = new RegExp([
  // CSI commands, including Select Graphic Rendition (SGR).
  /(?:\x1b\[|\x9b)(?<parameters>[0-?]*)(?<intermediates>[ -/]*)(?<csi>[@-~]|$)/,
  // Terminal strings, including OSC hyperlink metadata.
  /(?:\x1b[PX\]^_]|[\x90\x98\x9d-\x9f])[^\x07\x1b\x9c\r\n]*(?:[\x07\x9c]|\x1b\\|(?<stringTail>\x1b?$)|(?=[\x1b\r\n]))/,
  /\x1b[ -/]*(?<command>[0-~]|$)/,
  /[\x00-\x08\x0b-\x1f\x7f-\x9f]/,
].map(pattern => pattern.source).join('|'), 'g');

export function parseLog(chunks: readonly { stream: string; text: string }[]) {
  const streams = new Map<string, { pending: string; style?: Style }>();
  let line: LogLine = { text: '' };
  const lines = [line];
  function append(text: string, style: Style | undefined) {
    const parts = text.split('\n');
    for (const [i, part] of parts.entries()) {
      if (i !== 0) {
        line = { text: '' };
        lines.push(line);
      }
      if (style && part.length) {
        const spans = line.spans ??= [];
        const last = spans.at(-1);
        const to = line.text.length + part.length;
        if (last?.to === line.text.length && sameStyle(last.style, style)) last.to = to;
        else spans.push({ from: line.text.length, to, style });
      }
      line.text += part;
    }
  }
  for (const chunk of chunks) {
    let state = streams.get(chunk.stream);
    if (!state) {
      state = { pending: '' };
      streams.set(chunk.stream, state);
    }
    const text = state.pending + chunk.text;
    state.pending = '';
    let cursor = 0;
    for (const match of text.matchAll(escapes)) {
      const { parameters, intermediates, csi, stringTail, command } = match.groups!;
      append(text.slice(cursor, match.index), state.style);
      if (csi === 'm' && !intermediates) state.style = applySgr(state.style, parameters);
      // Keep the introducer for an unfinished string. Cap unfinished commands
      // so large control sequences cannot be scanned again on every chunk.
      if (stringTail !== undefined) state.pending = '\x1b]' + stringTail;
      else if (csi === '') state.pending = match[0].length <= 128 ? match[0] : '\x1b[?' + intermediates.slice(0, 1);
      else if (command === '') state.pending = match[0].slice(0, 2);
      cursor = match.index + match[0].length;
    }
    append(text.slice(cursor), state.style);
  }
  const text = lines.map(line => line.text).join('\n');
  if (!line.text) lines.pop();
  return { text, lines };
}

function contrastingForeground(background: string) {
  const rgb = background.startsWith('#')
    ? [1, 3, 5].map(offset => parseInt(background.slice(offset, offset + 2), 16))
    : background.slice(4, -1).split(', ').map(Number);
  const [red, green, blue] = rgb.map(channel => {
    const s = channel / 255;
    return s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * red + 0.7152 * green + 0.0722 * blue > 0.179 ? '#000' : '#fff';
}

export function styledLogText(text: string, style: Style) {
  const span = document.createElement('span');
  span.textContent = text;
  const foreground = style.inverse ? style.background : style.foreground;
  const background = style.inverse ? style.foreground ?? '#1f2328' : style.background;
  span.style.color = foreground ?? (background ? contrastingForeground(background) : '');
  span.style.backgroundColor = background ?? '';
  if (style.dim) span.style.opacity = '0.7';
  if (style.bold) span.style.fontWeight = '700';
  if (style.italic) span.style.fontStyle = 'italic';
  span.style.textDecorationLine = [style.underline && 'underline', style.strike && 'line-through'].filter(Boolean).join(' ');
  return span;
}
