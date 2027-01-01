'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const bridge = require('./sarif-to-moonhub.cjs');

function mkTmp(prefix) {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

function writeJson(filePath, obj) {
  fs.mkdirSync(path.dirname(filePath), { recursive: true });
  fs.writeFileSync(filePath, JSON.stringify(obj, null, 2));
}

test('OSV-Scanner SARIF + call analysis blocks reachable HIGH CVE and downgrades unreachable CVE', () => {
  const dir = mkTmp('mh-sarif-osv-');
  const osvSarif = path.join(dir, 'osv.sarif');
  const osvJson = path.join(dir, 'osv.json');

  writeJson(osvJson, {
    results: [
      {
        packages: [
          {
            groups: [
              {
                ids: ['GHSA-reach-0001'],
                max_severity: '8.8',
                experimentalAnalysis: {
                  'pkg:example': { called: true },
                },
              },
              {
                ids: ['GHSA-dead-0002'],
                max_severity: '9.1',
                experimentalAnalysis: {
                  'pkg:unused': { called: false },
                },
              },
            ],
          },
        ],
      },
    ],
  });

  writeJson(osvSarif, {
    version: '2.1.0',
    runs: [
      {
        tool: {
          driver: {
            name: 'osv-scanner',
            rules: [
              { id: 'GHSA-reach-0001', shortDescription: { text: 'Remote code execution in parser' } },
              { id: 'GHSA-dead-0002', shortDescription: { text: 'Unused transitive helper vulnerability' } },
            ],
          },
        },
        results: [
          {
            ruleId: 'GHSA-reach-0001',
            level: 'error',
            message: { text: 'Reachable RCE in dep@1.0.0' },
            locations: [{ physicalLocation: { artifactLocation: { uri: 'package-lock.json' }, region: { startLine: 42 } } }],
          },
          {
            ruleId: 'GHSA-dead-0002',
            level: 'error',
            message: { text: 'Critical CVE in uncalled function' },
            locations: [{ physicalLocation: { artifactLocation: { uri: 'package-lock.json' }, region: { startLine: 118 } } }],
          },
        ],
      },
    ],
  });

  const report = bridge.runPipeline({
    sarifFiles: [osvSarif],
    osvJsonFiles: [osvJson],
    failOn: 'high',
    reachableOnly: true,
  });

  assert.equal(report.passed, false);
  assert.equal(report.blockingCount, 1);
  assert.equal(report.counts.high, 1);
  assert.equal(report.counts.unreachable, 1);
  assert.match(report.annotations[0], /^::error file=package-lock\.json,line=42,title=\[osv-scanner\] GHSA-reach-0001 \(HIGH\)::Reachable RCE/);
  assert.match(report.annotations[1], /^::notice file=package-lock\.json,line=118,title=\[osv-scanner\] GHSA-dead-0002 \(CRITICAL\)::\[Unreachable via call analysis\]/);
  assert.match(report.summaryMarkdown, /BLOCKED \(1 blocking finding\)/);
});

test('Semgrep SARIF emits exact MR inline annotation coordinates and escapes workflow command delimiters', () => {
  const dir = mkTmp('mh-sarif-semgrep-');
  const semgrepSarif = path.join(dir, 'semgrep.sarif');

  writeJson(semgrepSarif, {
    version: '2.1.0',
    runs: [
      {
        tool: {
          driver: {
            name: 'semgrep',
            rules: [
              {
                id: 'javascript.express.security.audit.xss',
                properties: { 'security-severity': '7.5' },
              },
              {
                id: 'javascript.lang.best-practice.console-log',
                properties: { 'security-severity': '3.0' },
              },
            ],
          },
        },
        results: [
          {
            ruleId: 'javascript.express.security.audit.xss',
            level: 'error',
            message: { text: 'Unsanitized HTML: line1\nline2 100% unsafe' },
            locations: [
              {
                physicalLocation: {
                  artifactLocation: { uri: './src/web/render.js' },
                  region: { startLine: 10, endLine: 12, startColumn: 5, endColumn: 28 },
                },
              },
            ],
          },
          {
            ruleId: 'javascript.lang.best-practice.console-log',
            level: 'note',
            message: { text: 'Avoid debug logging in production' },
            locations: [
              {
                physicalLocation: {
                  artifactLocation: { uri: 'src/web/render.js' },
                  region: { startLine: 30 },
                },
              },
            ],
          },
        ],
      },
    ],
  });

  const report = bridge.runPipeline({ sarifFiles: [semgrepSarif], failOn: 'high' });
  assert.equal(report.passed, false);
  assert.equal(report.blockingCount, 1);
  assert.equal(report.counts.high, 1);
  assert.equal(report.counts.low, 1);
  assert.equal(
    report.annotations[0],
    '::error file=src/web/render.js,line=10,endLine=12,col=5,endColumn=28,title=[semgrep] javascript.express.security.audit.xss (HIGH)::Unsanitized HTML: line1%0Aline2 100%25 unsafe'
  );
  assert.match(report.annotations[1], /^::notice file=src\/web\/render\.js,line=30/);
});

test('expiry-gated waivers suppress valid issues and fail closed once expired', () => {
  const dir = mkTmp('mh-sarif-waiver-');
  const sarif = path.join(dir, 'scan.sarif');
  const waivers = path.join(dir, 'security-ignore.json');

  writeJson(sarif, {
    version: '2.1.0',
    runs: [
      {
        tool: { driver: { name: 'semgrep', rules: [{ id: 'sql-injection', properties: { 'security-severity': '9.4' } }] } },
        results: [
          {
            ruleId: 'sql-injection',
            level: 'error',
            message: { text: 'Potential SQL interpolation' },
            locations: [{ physicalLocation: { artifactLocation: { uri: 'src/db.js' }, region: { startLine: 9 } } }],
          },
        ],
      },
    ],
  });

  writeJson(waivers, {
    ignore: [
      {
        id: 'sql-injection',
        path: 'src/db.js',
        reason: 'Parameterized via upstream wrapper; tracked in #999',
        expires_at: '2027-02-01T00:00:00Z',
      },
    ],
  });

  // Before expiry: suppressed cleanly, gate passes
  const before = bridge.runPipeline({
    sarifFiles: [sarif],
    waiverFile: waivers,
    failOn: 'high',
    nowMs: Date.parse('2027-01-15T00:00:00Z'),
  });
  assert.equal(before.passed, true);
  assert.equal(before.counts.waived, 1);
  assert.match(before.annotations[0], /^::notice .*\[Waived until 2027-02-01T00:00:00Z/);

  // After expiry: waiver is ignored and finding blocks merge!
  const after = bridge.runPipeline({
    sarifFiles: [sarif],
    waiverFile: waivers,
    failOn: 'high',
    nowMs: Date.parse('2027-02-02T00:00:00Z'),
  });
  assert.equal(after.passed, false);
  assert.equal(after.blockingCount, 1);
  assert.equal(after.expiredWaivers.length, 1);
  assert.match(after.summaryMarkdown, /Expired waivers ignored.*sql-injection/);
});

test('enforces MoonHub 200-annotation limit and fails closed on missing or malformed SARIF', () => {
  const dir = mkTmp('mh-sarif-cap-');
  const hugeSarif = path.join(dir, 'huge.sarif');
  const results = [];
  for (let i = 1; i <= 250; i++) {
    results.push({
      ruleId: `rule-${i}`,
      level: 'warning',
      message: { text: `Finding #${i}` },
      locations: [{ physicalLocation: { artifactLocation: { uri: `src/f${i}.js` }, region: { startLine: i } } }],
    });
  }
  writeJson(hugeSarif, {
    version: '2.1.0',
    runs: [{ tool: { driver: { name: 'semgrep', rules: [] } }, results }],
  });

  const report = bridge.runPipeline({ sarifFiles: [hugeSarif], failOn: 'high' });
  assert.equal(report.passed, true);
  assert.equal(report.truncatedCount, 50);
  // 200 findings + 1 truncation notice
  assert.equal(report.annotations.length, 201);
  assert.match(report.annotations[200], /Truncated 50 additional/);

  // Malformed or missing SARIF fails closed via CLI exit code 1
  const badPath = path.join(dir, 'broken.sarif');
  fs.writeFileSync(badPath, '{invalid-json');
  assert.equal(bridge.main(['--sarif', badPath]), 1);
  assert.equal(bridge.main(['--sarif', path.join(dir, 'nonexistent.sarif')]), 1);
});
