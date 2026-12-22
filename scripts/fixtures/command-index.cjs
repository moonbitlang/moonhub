const assert = require('node:assert/strict');

// An absent command would otherwise sort before every recorded command.
function commandIndex(commands, matches) {
  const index = commands.findIndex(matches);
  assert.notEqual(index, -1, `Missing command matching ${matches}`);
  return index;
}

module.exports = { commandIndex };
