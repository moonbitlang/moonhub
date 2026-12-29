const { PostgresFixture } = require('./postgres.cjs');
const { setTimeout: delay } = require('node:timers/promises');

// Browser fixtures sometimes use raw update-ref instead of the receive hook.
// Make their repository due for the regular reconciliation pass.
async function reconcileMergeHead(database, number, expected) {
  const db = new PostgresFixture(database);
  try {
    db.query('UPDATE merge_request SET comparison_poll_after=0 WHERE number=$1', [number]);
    const current = 'SELECT head_sha FROM merge_request WHERE number=$1';
    const deadline = performance.now() + 15000;
    do {
      if (db.query(current, [number]).rows[0]?.head_sha === expected) return;
      await delay(50);
    } while (performance.now() < deadline);
    throw new Error(`Merge request !${number} did not publish head ${expected}`);
  } finally {
    db.close();
  }
}

module.exports = { reconcileMergeHead };
