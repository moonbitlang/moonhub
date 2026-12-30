const { modules } = require('./workspace-modules.cjs');

const fixture = rel => /^web\/testkit(?:\/|$)/.test(rel);
const adapter = rel => /^web\/api\/(native|github)$/.test(rel);

// A test binary sees all imports of its own package but only the source
// imports of dependencies. Following dependencies' tests would invent cycles.
function webTestViolations({ root, nodes, edges }) {
  const failures = [];
  const outgoing = nodes.map(() => []);
  for (const edge of edges) outgoing[edge.from].push(edge);
  for (const id of root) {
    const { module, rel } = nodes[id];
    if (module !== modules.server.name) continue;
    for (const { to, kinds } of outgoing[id]) {
      const target = nodes[to];
      if (!fixture(rel) && kinds.includes('source') && target.module === module && fixture(target.rel)) {
        failures.push(`${rel} must not import ${target.rel} in production`);
      }
    }
    if (!rel.startsWith('web/')) continue;
    const seen = new Set([id]);
    const queue = [[id, [rel]]];
    for (const [current, path] of queue) {
      for (const { to, kinds } of outgoing[current]) {
        if (current !== id && !kinds.includes('source')) continue;
        if (seen.has(to)) continue;
        seen.add(to);
        const target = nodes[to];
        if (target.module !== module) continue;
        const next = [...path, target.rel];
        if (target.rel === 'web' ||
            (fixture(rel) && target.rel.startsWith('web/views/')) ||
            (rel.startsWith('web/views/') && target.rel.startsWith('web/views/')) ||
            (adapter(rel) && adapter(target.rel))) {
          failures.push('Forbidden Web test dependency: ' + next.join(' -> '));
          continue;
        }
        queue.push([to, next]);
      }
    }
  }
  return failures;
}

module.exports = { fixture, webTestViolations };
