#!/usr/bin/env node
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const MAX_ANNOTATIONS = 200;
const MAX_TITLE_BYTES = 200;
const MAX_PATH_BYTES = 1024;
const MAX_MESSAGE_BYTES = 16384;

const SEVERITY_RANK = {
  critical: 4,
  high: 3,
  medium: 2,
  low: 1,
  info: 0,
};

function truncateUtf8(str, maxBytes) {
  const buf = Buffer.from(String(str || ''), 'utf8');
  if (buf.length <= maxBytes) return String(str || '');
  let end = maxBytes;
  // Walk back from UTF-8 continuation bytes (10xxxxxx)
  while (end > 0 && (buf[end] & 0xc0) === 0x80) {
    end--;
  }
  return buf.subarray(0, end).toString('utf8');
}

function escapeCommandValue(str) {
  return String(str || '')
    .replace(/%/g, '%25')
    .replace(/\r/g, '%0D')
    .replace(/\n/g, '%0A');
}

function escapeCommandProperty(str) {
  return escapeCommandValue(str)
    .replace(/:/g, '%3A')
    .replace(/,/g, '%2C');
}

function normalizePath(uri) {
  if (typeof uri !== 'string' || uri.trim().length === 0) return '';
  let clean = uri.trim();
  if (clean.startsWith('file://')) {
    clean = clean.slice('file://'.length);
  }
  clean = clean.replace(/\\/g, '/').replace(/^\/+/, '').replace(/^\.\//, '');
  if (clean.includes('..') || clean.includes('\0')) return '';
  return truncateUtf8(clean, MAX_PATH_BYTES);
}

function parseNumericSeverity(val) {
  if (typeof val === 'number' && Number.isFinite(val)) return val;
  if (typeof val === 'string') {
    const n = Number.parseFloat(val.trim());
    if (Number.isFinite(n)) return n;
  }
  return null;
}

function classifySeverity({ score, rawSeverity, sarifLevel }) {
  const numeric = parseNumericSeverity(score);
  if (numeric !== null) {
    if (numeric >= 9.0) return 'critical';
    if (numeric >= 7.0) return 'high';
    if (numeric >= 4.0) return 'medium';
    if (numeric > 0) return 'low';
    return 'info';
  }
  if (typeof rawSeverity === 'string') {
    const s = rawSeverity.trim().toLowerCase();
    if (s === 'critical') return 'critical';
    if (s === 'high' || s === 'error') return 'high';
    if (s === 'medium' || s === 'moderate' || s === 'warning') return 'medium';
    if (s === 'low') return 'low';
    if (s === 'info' || s === 'note') return 'info';
  }
  switch (sarifLevel) {
    case 'error':
      return 'high';
    case 'warning':
      return 'medium';
    case 'note':
      return 'low';
    default:
      return 'medium';
  }
}

function annotationLevelForFinding(finding) {
  if (finding.suppressed || finding.reachable === false) {
    return 'notice';
  }
  if (finding.severity === 'critical' || finding.severity === 'high') {
    return 'error';
  }
  if (finding.severity === 'medium') {
    return 'warning';
  }
  return 'notice';
}

/**
 * Parse OSV-Scanner JSON output (`osv-scanner --format=json --experimental-call-analysis=all`)
 * into a lookup map: advisoryId -> { called: boolean | null, maxScore: number | null }.
 */
function parseOsvReachabilityMap(osvJson) {
  const map = new Map();
  if (!osvJson || typeof osvJson !== 'object' || !Array.isArray(osvJson.results)) {
    return map;
  }
  for (const result of osvJson.results) {
    const packages = Array.isArray(result.packages) ? result.packages : [];
    for (const pkg of packages) {
      const groups = Array.isArray(pkg.groups) ? pkg.groups : [];
      for (const group of groups) {
        const ids = Array.isArray(group.ids) ? group.ids : [];
        const maxScore = parseNumericSeverity(group.max_severity);
        let called = null;
        if (group.experimentalAnalysis && typeof group.experimentalAnalysis === 'object') {
          const analyses = Object.values(group.experimentalAnalysis);
          if (analyses.length > 0) {
            called = analyses.some((entry) => entry && entry.called === true);
          }
        }
        for (const id of ids) {
          if (typeof id !== 'string') continue;
          const prev = map.get(id);
          // Conservative merge: if ANY package instance marks an advisory called=true, keep true.
          const mergedCalled =
            prev && prev.called === true
              ? true
              : called !== null
                ? called
                : prev
                  ? prev.called
                  : null;
          const mergedScore =
            prev && prev.maxScore !== null && maxScore !== null
              ? Math.max(prev.maxScore, maxScore)
              : maxScore !== null
                ? maxScore
                : prev
                  ? prev.maxScore
                  : null;
          map.set(id, { called: mergedCalled, maxScore: mergedScore });
        }
      }
    }
  }
  return map;
}

/**
 * Load `.moonhub/security-ignore.json` suppressions with mandatory `expires_at`.
 * Expired waivers are reported and NEVER suppress findings (fail-closed).
 */
function loadWaivers(waiverFile, nowMs = Date.now()) {
  const active = new Map();
  const expired = [];
  if (!waiverFile || !fs.existsSync(waiverFile)) {
    return { active, expired };
  }
  const raw = JSON.parse(fs.readFileSync(waiverFile, 'utf8'));
  if (!raw || typeof raw !== 'object' || !Array.isArray(raw.ignore)) {
    throw new Error('Invalid security ignore file: expected {"ignore": [...]}');
  }
  for (let i = 0; i < raw.ignore.length; i++) {
    const entry = raw.ignore[i];
    if (
      !entry ||
      typeof entry.id !== 'string' ||
      entry.id.trim().length === 0 ||
      typeof entry.reason !== 'string' ||
      entry.reason.trim().length === 0 ||
      typeof entry.expires_at !== 'string'
    ) {
      throw new Error(`Invalid security ignore entry at index ${i}: id, reason, and expires_at are required`);
    }
    const expiresMs = Date.parse(entry.expires_at);
    if (!Number.isFinite(expiresMs)) {
      throw new Error(`Invalid expires_at timestamp for waiver ${entry.id}: ${entry.expires_at}`);
    }
    if (expiresMs <= nowMs) {
      expired.push({ id: entry.id.trim(), expires_at: entry.expires_at, reason: entry.reason.trim() });
    } else {
      active.set(entry.id.trim(), {
        id: entry.id.trim(),
        expires_at: entry.expires_at,
        reason: entry.reason.trim(),
        path: typeof entry.path === 'string' ? normalizePath(entry.path) : null,
      });
    }
  }
  return { active, expired };
}

function parseSarifDocument(sarifDoc, { osvReachability = new Map(), waivers = { active: new Map(), expired: [] }, reachableOnly = true } = {}) {
  if (!sarifDoc || typeof sarifDoc !== 'object' || !Array.isArray(sarifDoc.runs)) {
    throw new Error('Invalid SARIF 2.1.0 document: missing runs array');
  }

  const findings = [];
  const seen = new Set();

  for (const run of sarifDoc.runs) {
    const driver = run && run.tool && run.tool.driver ? run.tool.driver : {};
    const toolName = typeof driver.name === 'string' && driver.name.trim() ? driver.name.trim() : 'security-scanner';
    const ruleMap = new Map();
    const rules = Array.isArray(driver.rules) ? driver.rules : [];
    for (const rule of rules) {
      if (rule && typeof rule.id === 'string') {
        ruleMap.set(rule.id, rule);
      }
    }

    const results = Array.isArray(run.results) ? run.results : [];
    for (const result of results) {
      if (!result || typeof result !== 'object') continue;
      // Respect native SARIF suppressions only when explicitly accepted and non-empty
      const ruleId = typeof result.ruleId === 'string' && result.ruleId.trim() ? result.ruleId.trim() : 'unknown-rule';
      const rule = ruleMap.get(ruleId) || {};
      const ruleProps = rule.properties && typeof rule.properties === 'object' ? rule.properties : {};
      const resProps = result.properties && typeof result.properties === 'object' ? result.properties : {};

      const osvInfo = osvReachability.get(ruleId) || null;
      const score =
        resProps['security-severity'] ??
        ruleProps['security-severity'] ??
        (osvInfo ? osvInfo.maxScore : null);
      const rawSeverity = resProps.severity ?? ruleProps.severity ?? null;
      const severity = classifySeverity({
        score,
        rawSeverity,
        sarifLevel: result.level || (rule.defaultConfiguration && rule.defaultConfiguration.level),
      });

      // Reachability determination:
      // 1. Explicit SARIF property `reachable` / `called`
      // 2. OSV-Scanner call-analysis map
      // 3. Default `true` (fail closed for SAST or unknown CVE reachability)
      let reachable = true;
      if (typeof resProps.reachable === 'boolean') {
        reachable = resProps.reachable;
      } else if (typeof resProps.called === 'boolean') {
        reachable = resProps.called;
      } else if (osvInfo && typeof osvInfo.called === 'boolean') {
        reachable = osvInfo.called;
      }

      const loc = Array.isArray(result.locations) && result.locations.length > 0 ? result.locations[0] : null;
      const phys = loc && loc.physicalLocation ? loc.physicalLocation : null;
      const file = phys && phys.artifactLocation ? normalizePath(phys.artifactLocation.uri) : '';
      const region = phys && phys.region ? phys.region : {};
      const startLine = Number.isInteger(region.startLine) && region.startLine > 0 ? region.startLine : null;
      const endLine = Number.isInteger(region.endLine) && region.endLine >= (startLine || 1) ? region.endLine : null;
      const startColumn = Number.isInteger(region.startColumn) && region.startColumn > 0 ? region.startColumn : null;
      const endColumn = Number.isInteger(region.endColumn) && region.endColumn >= (startColumn || 1) ? region.endColumn : null;

      const messageText =
        (result.message && typeof result.message.text === 'string' && result.message.text.trim()) ||
        (rule.shortDescription && typeof rule.shortDescription.text === 'string' && rule.shortDescription.text.trim()) ||
        `${toolName} finding ${ruleId}`;

      const waiver = waivers.active.get(ruleId) || null;
      const suppressed = Boolean(waiver && (!waiver.path || waiver.path === file));

      const dedupKey = `${toolName}\0${ruleId}\0${file}\0${startLine || 0}\0${messageText}`;
      if (seen.has(dedupKey)) continue;
      seen.add(dedupKey);

      const finding = {
        tool: toolName,
        ruleId,
        severity,
        reachable,
        suppressed,
        waiverReason: suppressed ? waiver.reason : null,
        waiverExpiresAt: suppressed ? waiver.expires_at : null,
        file,
        startLine,
        endLine,
        startColumn,
        endColumn,
        title: truncateUtf8(`[${toolName}] ${ruleId} (${severity.toUpperCase()})`, MAX_TITLE_BYTES),
        message: truncateUtf8(
          suppressed
            ? `[Waived until ${waiver.expires_at}: ${waiver.reason}] ${messageText}`
            : reachable === false && reachableOnly
              ? `[Unreachable via call analysis] ${messageText}`
              : messageText,
          MAX_MESSAGE_BYTES
        ),
      };
      findings.push(finding);
    }
  }

  // Sort highest severity & reachable first so annotation truncation keeps critical issues visible.
  findings.sort((a, b) => {
    const aActive = !a.suppressed && a.reachable !== false ? 1 : 0;
    const bActive = !b.suppressed && b.reachable !== false ? 1 : 0;
    if (aActive !== bActive) return bActive - aActive;
    const rankDiff = (SEVERITY_RANK[b.severity] || 0) - (SEVERITY_RANK[a.severity] || 0);
    if (rankDiff !== 0) return rankDiff;
    return `${a.file}:${a.startLine || 0}:${a.ruleId}`.localeCompare(`${b.file}:${b.startLine || 0}:${b.ruleId}`);
  });

  return findings;
}

function formatWorkflowAnnotation(finding) {
  const level = annotationLevelForFinding(finding);
  const props = [];
  if (finding.file) props.push(`file=${escapeCommandProperty(finding.file)}`);
  if (finding.startLine !== null) props.push(`line=${finding.startLine}`);
  if (finding.endLine !== null) props.push(`endLine=${finding.endLine}`);
  if (finding.startColumn !== null) props.push(`col=${finding.startColumn}`);
  if (finding.endColumn !== null) props.push(`endColumn=${finding.endColumn}`);
  props.push(`title=${escapeCommandProperty(finding.title)}`);
  return `::${level} ${props.join(',')}::${escapeCommandValue(finding.message)}`;
}

function evaluateSecurityFindings(findings, { failOn = 'high', reachableOnly = true, expiredWaivers = [] } = {}) {
  const failRank = failOn === 'none' ? 99 : SEVERITY_RANK[failOn] ?? SEVERITY_RANK.high;
  const counts = {
    critical: 0,
    high: 0,
    medium: 0,
    low: 0,
    info: 0,
    unreachable: 0,
    waived: 0,
  };
  const blocking = [];

  for (const f of findings) {
    if (f.suppressed) {
      counts.waived++;
      continue;
    }
    if (reachableOnly && f.reachable === false) {
      counts.unreachable++;
      continue;
    }
    counts[f.severity] = (counts[f.severity] || 0) + 1;
    if ((SEVERITY_RANK[f.severity] || 0) >= failRank) {
      blocking.push(f);
    }
  }

  const emittedFindings = findings.slice(0, MAX_ANNOTATIONS);
  const annotations = emittedFindings.map(formatWorkflowAnnotation);
  const truncatedCount = Math.max(0, findings.length - MAX_ANNOTATIONS);
  if (truncatedCount > 0) {
    annotations.push(
      `::notice title=Security scan annotation limit::Truncated ${truncatedCount} additional low-priority security findings (limit ${MAX_ANNOTATIONS} per job).`
    );
  }

  const summaryLines = [
    '### Security Scan Summary (OSV-Scanner / Semgrep / SARIF)',
    '',
    `- **Gate threshold**: \`${failOn}\` (${reachableOnly ? 'reachable findings only' : 'all findings'})`,
    `- **Status**: ${blocking.length === 0 ? 'PASSED' : `BLOCKED (${blocking.length} blocking finding${blocking.length === 1 ? '' : 's'})`}`,
    `- **Active findings**: Critical: ${counts.critical} · High: ${counts.high} · Medium: ${counts.medium} · Low: ${counts.low} · Info: ${counts.info}`,
    `- **Noise filtered**: ${counts.unreachable} unreachable CVE(s) · ${counts.waived} active waiver(s)`,
  ];

  if (expiredWaivers.length > 0) {
    summaryLines.push(
      `- **Expired waivers ignored**: ${expiredWaivers.map((w) => `\`${w.id}\` (expired ${w.expires_at})`).join(', ')}`
    );
  }

  if (blocking.length > 0) {
    summaryLines.push('', '| Tool | Rule / CVE | Severity | Location | Message |', '| --- | --- | --- | --- | --- |');
    for (const f of blocking.slice(0, 25)) {
      const loc = f.file ? `\`${f.file}${f.startLine ? `:${f.startLine}` : ''}\`` : 'repository';
      const safeMsg = f.message.replace(/[|\r\n<>]/g, ' ').slice(0, 140);
      summaryLines.push(`| ${f.tool.replace(/[|<>]/g, '')} | \`${f.ruleId.replace(/[`|<>]/g, '')}\` | ${f.severity.toUpperCase()} | ${loc} | ${safeMsg} |`);
    }
  }

  return {
    passed: blocking.length === 0,
    blockingCount: blocking.length,
    totalFindings: findings.length,
    counts,
    expiredWaivers,
    truncatedCount,
    annotations,
    summaryMarkdown: summaryLines.join('\n') + '\n',
    findings,
  };
}

function runPipeline({
  sarifFiles = [],
  osvJsonFiles = [],
  waiverFile = null,
  failOn = 'high',
  reachableOnly = true,
  nowMs = Date.now(),
}) {
  if (!Array.isArray(sarifFiles) || sarifFiles.length === 0) {
    throw new Error('At least one --sarif input file is required (fail-closed)');
  }
  const osvReachability = new Map();
  for (const osvPath of osvJsonFiles) {
    const doc = JSON.parse(fs.readFileSync(osvPath, 'utf8'));
    const partial = parseOsvReachabilityMap(doc);
    for (const [k, v] of partial.entries()) {
      osvReachability.set(k, v);
    }
  }
  const waivers = loadWaivers(waiverFile, nowMs);
  const allFindings = [];
  for (const sarifPath of sarifFiles) {
    const doc = JSON.parse(fs.readFileSync(sarifPath, 'utf8'));
    const parsed = parseSarifDocument(doc, { osvReachability, waivers, reachableOnly });
    allFindings.push(...parsed);
  }
  return evaluateSecurityFindings(allFindings, {
    failOn,
    reachableOnly,
    expiredWaivers: waivers.expired,
  });
}

function main(argv) {
  if (argv.includes('--help') || argv.includes('-h') || argv.length === 0) {
    process.stdout.write(
      [
        'Usage: node scripts/sarif-to-moonhub.cjs --sarif <file.sarif> [--sarif <file2.sarif>] [options]',
        'Options:',
        '  --sarif <path>          SARIF 2.1.0 input file (repeatable)',
        '  --osv-json <path>       Optional OSV-Scanner JSON output for call-analysis reachability',
        '  --waivers <path>        Optional expiry-gated waivers JSON (.moonhub/security-ignore.json)',
        '  --fail-on <level>       critical | high | medium | low | none (default: high)',
        '  --include-unreachable   Treat unreachable CVEs as blocking (default: filtered to notice)',
        '  --summary-out <path>    Write Markdown summary (defaults to $GITHUB_STEP_SUMMARY if set)',
        '  --json-out <path>       Write normalized JSON report',
      ].join('\n') + '\n'
    );
    return 0;
  }

  const sarifFiles = [];
  const osvJsonFiles = [];
  let waiverFile = null;
  let failOn = 'high';
  let reachableOnly = true;
  let summaryOut = process.env.GITHUB_STEP_SUMMARY || null;
  let jsonOut = null;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === '--sarif' && i + 1 < argv.length) {
      sarifFiles.push(argv[++i]);
    } else if (arg === '--osv-json' && i + 1 < argv.length) {
      osvJsonFiles.push(argv[++i]);
    } else if (arg === '--waivers' && i + 1 < argv.length) {
      waiverFile = argv[++i];
    } else if (arg === '--fail-on' && i + 1 < argv.length) {
      failOn = argv[++i].toLowerCase();
    } else if (arg === '--include-unreachable') {
      reachableOnly = false;
    } else if (arg === '--summary-out' && i + 1 < argv.length) {
      summaryOut = argv[++i];
    } else if (arg === '--json-out' && i + 1 < argv.length) {
      jsonOut = argv[++i];
    } else {
      process.stderr.write(`Unknown or incomplete argument: ${arg}\n`);
      return 2;
    }
  }

  let report;
  try {
    report = runPipeline({ sarifFiles, osvJsonFiles, waiverFile, failOn, reachableOnly });
  } catch (err) {
    process.stderr.write(`::error title=Security scan failed closed::${escapeCommandValue(err.message)}\n`);
    return 1;
  }

  for (const line of report.annotations) {
    process.stdout.write(line + '\n');
  }
  if (summaryOut) {
    fs.mkdirSync(path.dirname(summaryOut), { recursive: true });
    fs.appendFileSync(summaryOut, report.summaryMarkdown, 'utf8');
  }
  if (jsonOut) {
    fs.mkdirSync(path.dirname(jsonOut), { recursive: true });
    fs.writeFileSync(jsonOut, JSON.stringify(report, null, 2) + '\n', 'utf8');
  }
  return report.passed ? 0 : 1;
}

if (require.main === module) {
  process.exitCode = main(process.argv.slice(2));
}

module.exports = {
  MAX_ANNOTATIONS,
  parseOsvReachabilityMap,
  loadWaivers,
  parseSarifDocument,
  formatWorkflowAnnotation,
  evaluateSecurityFindings,
  runPipeline,
  main,
};
