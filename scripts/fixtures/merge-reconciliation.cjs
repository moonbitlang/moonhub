const { DatabaseSync } = require('node:sqlite');
const { setTimeout: delay } = require('node:timers/promises');

// Browser fixtures sometimes use raw update-ref instead of the receive hook.
// Make their repository due for the regular reconciliation pass.
async function reconcileMergeVersion(database, number, expected) {
  const db = new DatabaseSync(database, { timeout: 5000 });
  try {
    db.prepare('UPDATE merge_request SET comparison_poll_after=0 WHERE number=?').run(number);
    const current = db.prepare('SELECT current_version FROM merge_request WHERE number=?');
    const deadline = performance.now() + 15000;
    do {
      if (current.get(number)?.current_version === expected) return;
      await delay(50);
    } while (performance.now() < deadline);
    throw new Error(`Merge request !${number} did not publish version ${expected}`);
  } finally {
    db.close();
  }
}

module.exports = { reconcileMergeVersion };
