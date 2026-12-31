#!/usr/bin/env node
'use strict';

/**
 * Controlled CI Auto-Fix Worker Prototype (RFC 0001).
 *
 * Enforces every RFC 0001 safety and circuit-breaker invariant:
 *  1. Mechanical-failure allowlist only (MoonBit compiler errors, moon fmt,
 *     .mbti interface drift, single-file unit test failure). Never auto-fixes
 *     timeouts, infra/E2E failures, high-risk security/schema/workflow paths,
 *     or RFC 0004 acceptance report failures.
 *  2. Persistent budget keyed by (repository_id, mr_number, root_human_source_sha)
 *     with hard limit K = 2 attempts per human source SHA.
 *  3. Bot commit attribution tracked independently of Git author/message.
 *     Bot commits, target advances, reruns, and duplicate deliveries reuse the
 *     same root human budget and never reset it.
 *  4. Atomic pre-reservation on disk BEFORE executing the sandbox; timeouts or
 *     worker crashes never refund budget. Emits at most ONE handoff summary
 *     when budget is exhausted.
 *  5. Zero-secrets sandbox environment (strips all tokens/secrets/cloud creds
 *     and disables AWS IMDS) + head-SHA CAS push guard that discards stale
 *     patches if a human pushed concurrently.
 */

const { mkdirSync, readFileSync, renameSync, writeFileSync, existsSync } = require('node:fs');
const { dirname } = require('node:path');

const MAX_ATTEMPTS_PER_HUMAN_SHA = 2;
const DEFAULT_ATTEMPT_TIMEOUT_MS = 180_000;

const FORBIDDEN_AUTOFIX_PATHS = [
  /^\.github\//,
  /^db\//,
  /^deploy\//,
  /^scripts\//,
  /^moonhub_server\/identity\//,
  /^moonhub_server\/pipeline\/oidc\//,
  /secret/i,
  /auth/i,
  /schema/i,
];

const MOONBIT_COMPILER_CODE_RE = /\b(?:Error|Warning)\s*\[[0-4][0-9]{3}\]/;

function isForbiddenPath(filePath) {
  const normalized = String(filePath || '').replace(/\\/g, '/').replace(/^\.\//, '');
  return FORBIDDEN_AUTOFIX_PATHS.some((re) => re.test(normalized));
}

/**
 * Classify structured CI annotations (from moonhub_get_run_reports /
 * moonhub_get_merge_request_checks) against the RFC 0001 mechanical allowlist.
 * Returns { eligible: boolean, category: string, reason: string, files: string[] }.
 */
function classifyFailureForAutofix({
  annotations = [],
  jobConclusion = 'failure',
  sourceKind = 'run_report',
}) {
  if (sourceKind === 'acceptance_report') {
    return {
      eligible: false,
      category: 'acceptance_report',
      reason: 'RFC 0004 acceptance reports never authorize automated code rewrites',
      files: [],
    };
  }
  if (jobConclusion === 'timed_out' || jobConclusion === 'cancelled' || jobConclusion === 'lost') {
    return {
      eligible: false,
      category: 'infrastructure',
      reason: `job conclusion '${jobConclusion}' is non-mechanical; hand off to human`,
      files: [],
    };
  }
  const errors = annotations.filter((a) => a && a.level === 'error');
  if (errors.length === 0) {
    return {
      eligible: false,
      category: 'unlocalized',
      reason: 'no structured error annotations available; hand off to human',
      files: [],
    };
  }

  const files = [...new Set(errors.map((a) => String(a.file || '').trim()).filter(Boolean))];
  if (files.length === 0) {
    return {
      eligible: false,
      category: 'unlocalized',
      reason: 'error annotations lack source file locations; hand off to human',
      files: [],
    };
  }
  for (const file of files) {
    if (isForbiddenPath(file)) {
      return {
        eligible: false,
        category: 'high_risk_path',
        reason: `high-risk/security/schema path '${file}' is excluded from Auto-Fix`,
        files,
      };
    }
  }

  const allCompiler = errors.every(
    (a) =>
      MOONBIT_COMPILER_CODE_RE.test(`${a.title || ''} ${a.message || ''}`) &&
      String(a.file || '').endsWith('.mbt'),
  );
  if (allCompiler) {
    return {
      eligible: true,
      category: 'moonbit_compiler',
      reason: `mechanical MoonBit compiler diagnostic(s) across ${files.length} file(s)`,
      files,
    };
  }

  const allFormatOrMbti = errors.every((a) => {
    const combined = `${a.title || ''} ${a.message || ''}`;
    return (
      String(a.file || '').endsWith('.mbti') ||
      /\bmoon fmt\b|format(?:ting)?\s+(?:drift|mismatch|check)|\.mbti\b/i.test(combined)
    );
  });
  if (allFormatOrMbti) {
    return {
      eligible: true,
      category: 'format_or_mbti',
      reason: 'mechanical format or .mbti interface drift',
      files,
    };
  }

  const allSingleFileUnitTest =
    files.length === 1 &&
    /_(?:wb)?test\.mbt$/.test(files[0]) &&
    errors.every((a) => /test .* failed|FAILED:|assertion/i.test(`${a.title || ''} ${a.message || ''}`));
  if (allSingleFileUnitTest) {
    return {
      eligible: true,
      category: 'single_file_unit_test',
      reason: `single-file MoonBit unit test failure in ${files[0]}`,
      files,
    };
  }

  return {
    eligible: false,
    category: 'non_mechanical',
    reason: 'failure is outside the mechanical allowlist; hand off to human',
    files,
  };
}

/**
 * Build a scrubbed zero-secrets environment for the Auto-Fix sandbox.
 * Never exposes repository/environment secrets, runner tokens, or cloud IMDS.
 */
function buildSandboxEnv(parentEnv = process.env) {
  const SAFE_KEYS = new Set([
    'PATH',
    'HOME',
    'LANG',
    'LC_ALL',
    'TERM',
    'TMPDIR',
    'TZ',
    'MOON_HOME',
  ]);
  const scrubbed = {};
  for (const [key, value] of Object.entries(parentEnv || {})) {
    if (SAFE_KEYS.has(key) && typeof value === 'string') {
      scrubbed[key] = value;
    }
  }
  scrubbed.AWS_EC2_METADATA_DISABLED = 'true';
  scrubbed.NO_PROXY = '169.254.169.254,fd00:ec2::254,metadata.google.internal';
  scrubbed.MOONHUB_AUTOFIX_SANDBOX = '1';
  return scrubbed;
}

class AutofixStateStore {
  constructor(filePath) {
    this.filePath = filePath;
    this.state = this._load();
  }

  _empty() {
    return {
      version: 1,
      budgets: {},
      botCommits: {},
      processedEvents: {},
    };
  }

  _load() {
    if (!this.filePath || !existsSync(this.filePath)) {
      return this._empty();
    }
    const raw = readFileSync(this.filePath, 'utf8');
    const parsed = JSON.parse(raw);
    if (!parsed || parsed.version !== 1) {
      throw new Error('corrupt autofix state store');
    }
    return parsed;
  }

  _persist() {
    if (!this.filePath) return;
    mkdirSync(dirname(this.filePath), { recursive: true });
    const tmp = `${this.filePath}.tmp.${process.pid}.${Date.now()}`;
    writeFileSync(tmp, JSON.stringify(this.state, null, 2), 'utf8');
    renameSync(tmp, this.filePath);
  }

  mrPrefix(repositoryId, mrNumber) {
    return `${repositoryId}:${mrNumber}`;
  }

  budgetKey(repositoryId, mrNumber, rootHumanSha) {
    return `${repositoryId}:${mrNumber}:${rootHumanSha}`;
  }

  eventKey({ repositoryId, mrNumber, runId, attemptId, jobId, failureFingerprint }) {
    return `${repositoryId}:${mrNumber}:${runId}:${attemptId}:${jobId}:${failureFingerprint}`;
  }

  resolveRootHumanSha(repositoryId, mrNumber, sourceSha, provenanceKnown) {
    const commitKey = `${this.mrPrefix(repositoryId, mrNumber)}:${sourceSha}`;
    if (this.state.botCommits[commitKey]) {
      return this.state.botCommits[commitKey];
    }
    if (!provenanceKnown) {
      return null;
    }
    return sourceSha;
  }

  hasProcessedEvent(key) {
    return Boolean(this.state.processedEvents[key]);
  }

  markEventProcessed(key, outcome) {
    this.state.processedEvents[key] = { outcome, at: new Date().toISOString() };
    this._persist();
  }

  /**
   * Atomically pre-reserve one attempt slot BEFORE launching the sandbox.
   * Crashes or timeouts never refund this reservation.
   */
  reserveAttempt(repositoryId, mrNumber, rootHumanSha, maxAttempts = MAX_ATTEMPTS_PER_HUMAN_SHA) {
    const key = this.budgetKey(repositoryId, mrNumber, rootHumanSha);
    const entry = this.state.budgets[key] || {
      used: 0,
      maxAttempts,
      summaryPosted: false,
    };
    if (entry.used >= entry.maxAttempts) {
      this.state.budgets[key] = entry;
      this._persist();
      return { reserved: false, used: entry.used, maxAttempts: entry.maxAttempts, summaryAlreadyPosted: entry.summaryPosted };
    }
    entry.used += 1;
    this.state.budgets[key] = entry;
    this._persist();
    return { reserved: true, used: entry.used, maxAttempts: entry.maxAttempts, summaryAlreadyPosted: entry.summaryPosted };
  }

  markSummaryPosted(repositoryId, mrNumber, rootHumanSha) {
    const key = this.budgetKey(repositoryId, mrNumber, rootHumanSha);
    const entry = this.state.budgets[key];
    if (!entry || entry.summaryPosted) return false;
    entry.summaryPosted = true;
    this._persist();
    return true;
  }

  recordBotCommit(repositoryId, mrNumber, botCommitSha, rootHumanSha) {
    const commitKey = `${this.mrPrefix(repositoryId, mrNumber)}:${botCommitSha}`;
    this.state.botCommits[commitKey] = rootHumanSha;
    this._persist();
  }

  getBudget(repositoryId, mrNumber, rootHumanSha) {
    return this.state.budgets[this.budgetKey(repositoryId, mrNumber, rootHumanSha)] || null;
  }
}

class ControlledAutofixWorker {
  constructor({
    statePath,
    maxAttempts = MAX_ATTEMPTS_PER_HUMAN_SHA,
    attemptTimeoutMs = DEFAULT_ATTEMPT_TIMEOUT_MS,
    generatePatch,
    readCurrentHeadSha,
    pushPatchWithCas,
    postHandoffSummary = async () => {},
    parentEnv = process.env,
  }) {
    this.store = new AutofixStateStore(statePath);
    this.maxAttempts = maxAttempts;
    this.attemptTimeoutMs = attemptTimeoutMs;
    this.generatePatch = generatePatch;
    this.readCurrentHeadSha = readCurrentHeadSha;
    this.pushPatchWithCas = pushPatchWithCas;
    this.postHandoffSummary = postHandoffSummary;
    this.parentEnv = parentEnv;
    this._queues = new Map();
  }

  /**
   * Process one CI failure event serially per budget key so concurrent
   * duplicate deliveries cannot race past the K=2 circuit breaker.
   */
  handleFailureEvent(event) {
    const rootHumanSha = this.store.resolveRootHumanSha(
      event.repositoryId,
      event.mrNumber,
      event.sourceSha,
      event.provenanceKnown !== false,
    );
    if (!rootHumanSha) {
      return Promise.resolve({
        action: 'handoff_human',
        reason: 'unknown source commit provenance; refusing to allocate budget',
      });
    }
    const queueKey = this.store.budgetKey(event.repositoryId, event.mrNumber, rootHumanSha);
    const prev = this._queues.get(queueKey) || Promise.resolve();
    const next = prev.then(() => this._processSerialized(event, rootHumanSha));
    this._queues.set(
      queueKey,
      next.catch(() => {}),
    );
    return next;
  }

  async _processSerialized(event, rootHumanSha) {
    const eventKey = this.store.eventKey({
      repositoryId: event.repositoryId,
      mrNumber: event.mrNumber,
      runId: event.runId,
      attemptId: event.attemptId,
      jobId: event.jobId,
      failureFingerprint: event.failureFingerprint || 'default',
    });
    if (this.store.hasProcessedEvent(eventKey)) {
      return { action: 'deduplicated', rootHumanSha };
    }

    const classification = classifyFailureForAutofix({
      annotations: event.annotations || [],
      jobConclusion: event.jobConclusion || 'failure',
      sourceKind: event.sourceKind || 'run_report',
    });
    if (!classification.eligible) {
      this.store.markEventProcessed(eventKey, `skipped:${classification.category}`);
      return {
        action: 'handoff_human',
        category: classification.category,
        reason: classification.reason,
        rootHumanSha,
      };
    }

    const reservation = this.store.reserveAttempt(
      event.repositoryId,
      event.mrNumber,
      rootHumanSha,
      this.maxAttempts,
    );
    if (!reservation.reserved) {
      this.store.markEventProcessed(eventKey, 'budget_exhausted');
      let postedSummary = false;
      if (this.store.markSummaryPosted(event.repositoryId, event.mrNumber, rootHumanSha)) {
        postedSummary = true;
        await this.postHandoffSummary({
          repositoryId: event.repositoryId,
          mrNumber: event.mrNumber,
          rootHumanSha,
          used: reservation.used,
          maxAttempts: reservation.maxAttempts,
        });
      }
      return {
        action: 'budget_exhausted',
        rootHumanSha,
        used: reservation.used,
        maxAttempts: reservation.maxAttempts,
        postedSummary,
      };
    }

    // Mark event processed immediately after reservation so restarts/redeliveries
    // never consume another attempt slot for the same failure event.
    this.store.markEventProcessed(eventKey, `attempt_${reservation.used}`);

    const sandboxEnv = buildSandboxEnv(this.parentEnv);
    let patch;
    try {
      patch = await this._runWithTimeout(
        () =>
          this.generatePatch({
            repositoryId: event.repositoryId,
            mrNumber: event.mrNumber,
            sourceSha: event.sourceSha,
            annotations: event.annotations,
            files: classification.files,
            sandboxEnv,
          }),
        this.attemptTimeoutMs,
      );
    } catch (err) {
      return {
        action: 'attempt_failed',
        reason: err.message,
        rootHumanSha,
        attemptNumber: reservation.used,
      };
    }

    if (!patch || typeof patch.diff !== 'string' || patch.diff.trim().length === 0) {
      return {
        action: 'no_patch',
        rootHumanSha,
        attemptNumber: reservation.used,
      };
    }

    // Re-check source branch head before pushing: if a human pushed concurrently,
    // discard the stale patch so we never overwrite or race a new human commit.
    const latestHeadSha = await this.readCurrentHeadSha({
      repositoryId: event.repositoryId,
      mrNumber: event.mrNumber,
    });
    if (latestHeadSha !== event.sourceSha) {
      return {
        action: 'discarded_stale_head',
        expectedHeadSha: event.sourceSha,
        observedHeadSha: latestHeadSha,
        rootHumanSha,
        attemptNumber: reservation.used,
      };
    }

    const pushResult = await this.pushPatchWithCas({
      repositoryId: event.repositoryId,
      mrNumber: event.mrNumber,
      expectedHeadSha: event.sourceSha,
      patch,
    });
    if (!pushResult || !pushResult.pushed) {
      return {
        action: 'discarded_cas_conflict',
        expectedHeadSha: event.sourceSha,
        rootHumanSha,
        attemptNumber: reservation.used,
      };
    }

    // Persist bot commit -> root human SHA mapping BEFORE returning so the
    // follow-up CI run on the bot commit stays within the same K=2 budget.
    this.store.recordBotCommit(
      event.repositoryId,
      event.mrNumber,
      pushResult.newHeadSha,
      rootHumanSha,
    );

    return {
      action: 'pushed_fix',
      botCommitSha: pushResult.newHeadSha,
      rootHumanSha,
      attemptNumber: reservation.used,
      category: classification.category,
    };
  }

  _runWithTimeout(fn, timeoutMs) {
    let timer;
    return Promise.race([
      Promise.resolve().then(fn),
      new Promise((_, reject) => {
        timer = setTimeout(
          () => reject(new Error(`autofix sandbox exceeded ${timeoutMs}ms timeout`)),
          timeoutMs,
        );
      }),
    ]).finally(() => clearTimeout(timer));
  }
}

module.exports = {
  MAX_ATTEMPTS_PER_HUMAN_SHA,
  DEFAULT_ATTEMPT_TIMEOUT_MS,
  classifyFailureForAutofix,
  buildSandboxEnv,
  AutofixStateStore,
  ControlledAutofixWorker,
};
