// Match the server's delivered-secret policy (secret_masks.mbt): expand
// multiline values line-by-line (trimming trailing CRs) and extract decoded
// strings from JSON credential payloads.
export function expandMasks(masks) {
  const values = new Set();
  for (const mask of masks) {
    if (!mask) continue;
    values.add(mask);
    for (const line of mask.split('\n')) {
      const value = line.replace(/\r+$/, '');
      if (value) values.add(value);
    }
    let parsed;
    try { parsed = JSON.parse(mask); } catch { continue; }
    const pending = [parsed];
    while (pending.length) {
      const item = pending.pop();
      if (typeof item === 'string' && item) values.add(item);
      else if (item && typeof item === 'object') {
        for (const child of Object.values(item)) pending.push(child);
      }
    }
  }
  return [...values];
}

export function maskText(text, masks) {
  let masked = text;
  // Union overlapping occurrences so partially overlapping masks cannot leak.
  const spans = [];
  for (const mask of masks) if (mask) for (let i = masked.indexOf(mask); i >= 0; i = masked.indexOf(mask, i + 1)) spans.push([i, i + mask.length]);
  spans.sort((a, b) => a[0] - b[0]);
  const merged = [];
  for (const span of spans) { const last = merged.at(-1); if (last && span[0] <= last[1]) last[1] = Math.max(last[1], span[1]); else merged.push(span); }
  for (const [start, end] of merged.reverse()) masked = masked.slice(0, start) + '***' + masked.slice(end);
  return masked;
}
