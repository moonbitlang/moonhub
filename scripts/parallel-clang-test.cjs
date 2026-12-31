const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const root = path.resolve(__dirname, '..');
const wrapper = path.join(root, 'deploy/parallel-clang.py');

test('parallel-clang.py splits MoonBit-shaped C units, compiles in parallel, and links cleanly', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-pcc-test-'));
  try {
    const src = path.join(tmp, 'sample.c');
    const obj = path.join(tmp, 'sample.o');
    const exe = path.join(tmp, 'sample');
    fs.writeFileSync(src, `#include <stdint.h>
#include <stdio.h>

#define ADD_ONE(x) \\
  ((x) + 1)

#if 1
static inline int32_t fast_builtin(int32_t x) { return x; }
#else
int32_t fast_builtin(int32_t x) {
  return undeclared_fallback_table[x];
}
#endif

double helper_mul(double x) {
  return x * 2.0;
}

struct _M0Pair {
  int32_t a;
  int32_t b;
};

static int32_t _M0fn_a(int32_t x);
static int32_t _M0fn_b(int32_t x);
static int32_t _M0fn_c(int32_t x);
static int32_t _M0fn_d(int32_t x);

static struct {
  int32_t len;
  int32_t data[2];
} const moonbit_lit_1 = { 2, { 10, 20 } };

static int32_t _M0global_acc;

static int32_t _M0fn_a(int32_t x) {
  return ADD_ONE(x) + moonbit_lit_1.data[0];
}

static int32_t _M0fn_b(int32_t x) {
  return _M0fn_a(x) + moonbit_lit_1.data[1];
}

static int32_t _M0fn_c(int32_t x) {
  _M0global_acc = _M0fn_b(x);
  return _M0global_acc + (int32_t)helper_mul(3.0);
}

static int32_t _M0fn_d(int32_t x) {
  return _M0fn_c(x) + 5;
}

int main(void) {
  printf("%d\\n", _M0fn_d(1));
  return 0;
}
`);
    execFileSync(wrapper, ['-O2', '-c', src, '-o', obj], {
      env: { ...process.env, MOONHUB_PARALLEL_CC_MIN_MB: '0', MOONHUB_PARALLEL_CC_JOBS: '2' },
    });
    assert.ok(fs.existsSync(obj));
    execFileSync(wrapper, [obj, '-o', exe]);
    const out = execFileSync(exe, { encoding: 'utf8' }).trim();
    assert.equal(out, '43');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});

test('parallel-clang.py transparently falls back to clang for small or non-MoonBit C files', () => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'moonhub-pcc-small-'));
  try {
    const src = path.join(tmp, 'plain.c');
    const obj = path.join(tmp, 'plain.o');
    const exe = path.join(tmp, 'plain');
    fs.writeFileSync(src, '#include <stdio.h>\nint main(void) { puts("ok"); return 0; }\n');
    execFileSync(wrapper, ['-O2', '-c', src, '-o', obj]);
    execFileSync(wrapper, [obj, '-o', exe]);
    assert.equal(execFileSync(exe, { encoding: 'utf8' }).trim(), 'ok');
  } finally {
    fs.rmSync(tmp, { recursive: true, force: true });
  }
});
