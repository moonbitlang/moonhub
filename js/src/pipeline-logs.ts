import { parseLog, styledLogText, type LogLine } from './log-ansi';

type Timing = { completed: boolean; started_at_ms?: string; finished_at_ms?: string };
type StepUpdate = Timing & { step_id: string; name: string; ordinal: number; state: string; exit_code: number };
type JobDisplay = Timing & { id: string; name: string; needs: string[]; required_labels: string[]; steps: StepUpdate[] };
type RunState = { status: string; conclusion: string | null };
type JobDetail = RunState & {
  key: string;
  attempt_id: string | null;
  reused_from: string | null;
  actual_conclusion: string | null;
  scheduling_error: string | null;
  environment: { name: string; architecture: string; image: string; selector: string; labels: string[] } | null;
};
type JobUpdate = { report_revision: string; id: string; job: JobDetail; reason: string; display: JobDisplay };
type RunUpdate = { deployment_signature: string; run: RunState; display: Timing & { now_ms: string }; jobs: JobUpdate[] };
type LogChunk = { id: string; text: string; step: string; stream: string };
type LogPage = { chunks: LogChunk[]; next_cursor: string; has_more: boolean; complete: boolean };
const label = (state: string) => ({ success: 'Success', failure: 'Failure', timed_out: 'Timed out', lost: 'Runner lost', leased: 'In progress', running: 'In progress', cancelled: 'Cancelled', pending: 'Pending', waiting: 'Waiting', queued: 'Queued', skipped: 'Skipped', completed: 'Completed' }[state] ?? state);
const defaultOpen = (state: string) => ['running', 'failure', 'timed_out', 'lost'].includes(state);
const windowSize = 1200;
const stylesPerWindow = 4096;
class PollError extends Error {
  constructor(message: string, readonly permanent = false) { super(message); }
}

export function mountPipelineLogs(signal: AbortSignal) {
  const run = document.querySelector<HTMLElement>('[data-pipeline-run]');
  if (!run) return;
  const base = run.dataset.runUrl!;
  const error = run.querySelector<HTMLElement>('[data-update-error]')!;
  const summary = run.querySelector<HTMLElement>('[data-run-summary]')!;
  const navigation = run.querySelector<HTMLDetailsElement>('.run-navigation')!;
  const mobile = matchMedia('(max-width: 900px)');
  let mobileNavigationOpen = false;
  function setNavigationOpen(open: boolean) {
    if (!open && navigation.querySelector('.job-navigation :focus')) {
      navigation.querySelector('summary')!.focus();
    }
    navigation.open = open;
  }
  setNavigationOpen(!mobile.matches);
  mobile.addEventListener('change', event => {
    if (!event.matches) mobileNavigationOpen = navigation.open;
    setNavigationOpen(!event.matches || mobileNavigationOpen);
  }, { signal });
  let selected = '';
  let pendingLine: { job: string; step: string; line: number } | null = null;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let controller: AbortController | null = null;
  let stopped = false, retryDelay = 2000, serverOffset = Number(run.dataset.nowMs) - Date.now();
  type Step = { element: HTMLDetailsElement; log: HTMLPreElement; chunks: LogChunk[]; lines: LogLine[]; text: string; start: number; rendered: string; touched: boolean; state: string };
  type Job = { element: HTMLElement; panel: HTMLElement; chunks: Map<string, LogChunk>; steps: Map<string, Step>; query: string; match: number; follow: boolean; wrap: boolean; matches: { step: string; line: number; at: number }[] };
  function createJob(element: HTMLElement): Job {
    const panel = element.querySelector<HTMLElement>('.pipeline-logs')!;
    const chunks = new Map([...panel.querySelectorAll<HTMLElement>('[data-log-chunk]')].map(chunk => [chunk.dataset.logChunk!, {
      id: chunk.dataset.logChunk!, step: chunk.dataset.logStep!, stream: chunk.dataset.logStream!, text: JSON.parse(chunk.textContent!),
    }]));
    panel.querySelector('[data-log-source]')?.remove();
    const steps = new Map<string, Step>([...element.querySelectorAll<HTMLDetailsElement>('[data-step-id]')].map(step => [step.dataset.stepId!, { element: step, log: step.querySelector('pre')!, chunks: [], lines: [], text: '', start: 0, rendered: '', touched: false, state: step.querySelector<HTMLElement>('[data-step-state]')?.dataset.state ?? '' }]));
    return { element, panel, chunks, steps, query: '', match: 0, follow: false, wrap: true, matches: [] };
  }
  const jobs = new Map([...run.querySelectorAll<HTMLElement>('[data-pipeline-job]')].map(element => [element.dataset.pipelineJob!, createJob(element)]));

  function feedback(job: Job, text: string) {
    const element = job.element.querySelector<HTMLElement>('[data-log-feedback]')!;
    element.textContent = text; element.hidden = !text;
  }
  function setURL(url: URL, push = true) {
    const event = new CustomEvent('moonhub:replace-view-url', { bubbles: true, cancelable: true, detail: { url: url.href, push } });
    return run!.dispatchEvent(event);
  }
  function chooseJob(id: string, url?: URL) {
    if (id && !jobs.has(id)) return;
    if (url && !setURL(url)) return;
    selected = id;
    summary.hidden = !!id;
    for (const [key, job] of jobs) job.element.hidden = key !== id;
    for (const link of run!.querySelectorAll<HTMLElement>('.job-navigation [data-job-select], [data-run-summary-link]')) {
      if (id ? link.dataset.jobSelect === id : link.hasAttribute('data-run-summary-link') && !link.getAttribute('href')?.includes('#')) link.setAttribute('aria-current', 'page');
      else link.removeAttribute('aria-current');
    }
    if (url && mobile.matches) setNavigationOpen(false);
    const job = jobs.get(id);
    if (job) renderLog(job);
  }
  const initialURL = new URL(location.href);
  const legacyJob = initialURL.hash.match(/^#job-(\d+)/)?.[1] ?? '';
  chooseJob(initialURL.searchParams.get('job') ?? legacyJob);
  run.addEventListener('click', event => {
    if (event.defaultPrevented || event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    const link = (event.target as Element).closest<HTMLAnchorElement>('[data-job-select], [data-run-summary-link]');
    if (!link) return;
    event.preventDefault();
    chooseJob(link.dataset.jobSelect ?? '', new URL(link.href));
    if (link.hash === '#all-jobs') run.querySelector('#all-jobs')?.scrollIntoView({ block: 'start' });
  }, { signal });

  function updateBadge(badge: HTMLElement | null, value: string) {
    if (!badge) return;
    badge.dataset.state = value; badge.textContent = label(value); badge.setAttribute('aria-label', label(value));
  }
  function setTiming(element: HTMLElement, timing: Timing) {
    element.dataset.completed = String(timing.completed); element.dataset.startMs = timing.started_at_ms ?? ''; element.dataset.finishMs = timing.finished_at_ms ?? '';
  }
  function updateDurations() {
    const now = Date.now() + serverOffset;
    for (const duration of run!.querySelectorAll<HTMLElement>('[data-duration]')) {
      if (!duration.dataset.startMs || duration.dataset.completed === 'true' && !duration.dataset.finishMs) { duration.textContent = '—'; continue; }
      const seconds = Math.max(0, Math.floor((Number(duration.dataset.finishMs || now) - Number(duration.dataset.startMs)) / 1000));
      duration.textContent = seconds >= 3600 ? `${Math.floor(seconds / 3600)}h ${Math.floor(seconds % 3600 / 60)}m ${seconds % 60}s` : seconds >= 60 ? `${Math.floor(seconds / 60)}m ${seconds % 60}s` : `${seconds}s`;
    }
  }
  const durationTimer = setInterval(() => { if (!document.hidden) updateDurations(); }, 1000);
  updateDurations();

  // Keep partial lines intact across chunks. Unattributed output has its own row.
  function groupLogs(job: Job) {
    const grouped = new Map([...job.steps.values()].map(step => [step, [] as LogChunk[]]));
    const unassigned = job.steps.get('')!;
    for (const chunk of job.chunks.values()) {
      grouped.get(job.steps.get(chunk.step) ?? unassigned)!.push(chunk);
    }
    for (const [step, chunks] of grouped) {
      if (chunks.length === step.chunks.length && chunks.every((chunk, i) => chunk === step.chunks[i])) continue;
      step.chunks = chunks;
      const { text, lines } = parseLog(chunks);
      step.text = text;
      step.lines = lines;
      step.rendered = '';
    }
    unassigned.element.hidden = !unassigned.text;
  }
  function followEnd(job: Job) {
    const open = [...job.steps.values()].filter(step => step.element.open && !step.element.hidden);
    open.at(-1)?.log.scrollIntoView({ block: 'end' });
  }
  function renderLog(job: Job, reveal = false) {
    const scroll = window.scrollY;
    job.matches = [];
    if (job.query) for (const [id, step] of job.steps) {
      if (!step.element.open || step.element.hidden) continue;
      for (const [line, { text }] of step.lines.entries()) {
        const lower = text.toLowerCase(), query = job.query.toLowerCase();
        for (let at = lower.indexOf(query); at !== -1; at = lower.indexOf(query, at + query.length)) job.matches.push({ step: id, line, at });
      }
    }
    job.match = job.matches.length ? (job.match + job.matches.length) % job.matches.length : 0;
    const active = job.matches[job.match];
    let revealMatch = reveal;
    if (active) {
      const step = job.steps.get(active.step)!;
      if (reveal || active.line < step.start || active.line >= step.start + windowSize) {
        step.start = Math.max(0, active.line - Math.floor(windowSize / 2)); revealMatch = true;
      }
    }
    const linkURL = new URL(location.href);
    const linkedStep = linkURL.searchParams.get('job') === job.element.dataset.pipelineJob ? linkURL.searchParams.get('step') : null;
    const linkedLine = linkedStep === null ? null : linkURL.searchParams.get('line');
    for (const [id, step] of job.steps) {
      if (!step.element.open || step.element.hidden) {
        if (step.log.childNodes.length) { step.log.replaceChildren(); step.rendered = ''; }
        continue;
      }
      const lines = step.lines;
      if (job.follow) step.start = Math.max(0, lines.length - windowSize);
      step.start = Math.max(0, Math.min(step.start, Math.max(0, lines.length - windowSize)));
      const end = Math.min(lines.length, step.start + windowSize);
      const signature = JSON.stringify([step.start, job.query, active?.step, active?.line, active?.at, linkedStep, linkedLine]);
      if (signature === step.rendered) continue;
      step.rendered = signature;
      const fragment = document.createDocumentFragment();
      function windowButton(text: string, start: number) {
        const button = document.createElement('button'); button.type = 'button'; button.className = 'log-window-button'; button.textContent = text;
        button.addEventListener('click', () => { step.start = start; renderLog(job); step.log.scrollIntoView({ block: 'start' }); }, { signal });
        fragment.append(button);
      }
      if (step.start > 0) windowButton(`Load earlier lines (${step.start} preceding)`, Math.max(0, step.start - windowSize));
      // Keep the DOM window bounded even for a single line with thousands of color changes.
      let remainingStyles = stylesPerWindow;
      for (let i = step.start; i < end; i++) {
        const row = document.createElement('span'); row.className = 'log-line'; row.dataset.line = String(i + 1);
        if (linkedStep === id && linkedLine === String(i + 1)) row.dataset.selected = 'true';
        const number = document.createElement('a'); number.className = 'log-line-number'; number.textContent = String(i + 1); number.setAttribute('aria-label', `Link to line ${i + 1}`);
        const url = new URL(location.href); url.searchParams.set('job', job.element.dataset.pipelineJob!); url.searchParams.set('step', id); url.searchParams.set('line', String(i + 1)); url.hash = '';
        number.href = url.href;
        number.addEventListener('click', event => {
          if (event.button || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
          event.preventDefault(); if (setURL(url)) { job.element.querySelector('.log-line[data-selected]')?.removeAttribute('data-selected'); row.dataset.selected = 'true'; }
        }, { signal });
        row.append(number);
        const text = document.createElement('span'); text.dataset.lineText = '';
        const { text: line, spans = [] } = lines[i];
        let cursor = 0, spanIndex = 0;
        function appendUntil(end: number) {
          while (remainingStyles > 0 && cursor < end) {
            while (spans[spanIndex] && spans[spanIndex].to <= cursor) spanIndex++;
            const span = spans[spanIndex];
            if (span && span.from <= cursor) {
              const limit = Math.min(end, span.to);
              text.append(styledLogText(line.slice(cursor, limit), span.style));
              remainingStyles--;
              cursor = limit;
            } else {
              const limit = Math.min(end, span?.from ?? end);
              text.append(line.slice(cursor, limit));
              cursor = limit;
            }
          }
          if (cursor < end) {
            text.append(line.slice(cursor, end));
            cursor = end;
          }
        }
        if (job.query) {
          const lower = line.toLowerCase(), query = job.query.toLowerCase();
          for (let at = lower.indexOf(query); at !== -1; at = lower.indexOf(query, cursor)) {
            appendUntil(at);
            const mark = document.createElement('mark');
            if (active?.step === id && active.line === i && active.at === at) mark.dataset.current = 'true';
            cursor = at + query.length;
            mark.textContent = line.slice(at, cursor);
            text.append(mark);
          }
        }
        appendUntil(line.length);
        if (i < lines.length - 1 || step.text.endsWith('\n')) text.append('\n');
        row.append(text); fragment.append(row);
      }
      if (end < lines.length) windowButton(`Load later lines (${lines.length - end} remaining)`, Math.min(lines.length - windowSize, step.start + windowSize));
      step.log.replaceChildren(fragment);
    }
    job.element.querySelector<HTMLElement>('[data-log-matches]')!.textContent = job.query ? `${job.matches.length ? job.match + 1 : 0}/${job.matches.length}` : '';
    job.element.querySelector<HTMLButtonElement>('[data-log-previous]')!.disabled = !job.matches.length;
    job.element.querySelector<HTMLButtonElement>('[data-log-next]')!.disabled = !job.matches.length;
    if (job.element.dataset.pipelineJob !== selected) return;
    if (job.follow) followEnd(job);
    else if (revealMatch) job.element.querySelector('mark[data-current]')?.scrollIntoView({ block: 'center' });
    else if (window.scrollY !== scroll) window.scrollTo({ top: scroll });
  }
  function ingest(job: Job, page: LogPage) {
    for (const chunk of page.chunks) job.chunks.set(chunk.id, chunk);
    if (BigInt(page.next_cursor) < BigInt(job.panel.dataset.logCursor ?? '0')) return;
    const ordered = [...job.chunks].sort(([a], [b]) => BigInt(a) < BigInt(b) ? -1 : BigInt(a) > BigInt(b) ? 1 : 0);
    job.chunks.clear(); for (const [id, chunk] of ordered) job.chunks.set(id, chunk);
    job.panel.dataset.logCursor = page.next_cursor; job.panel.dataset.logComplete = String(page.complete); job.panel.dataset.logMore = String(page.has_more);
    groupLogs(job);
    const pending = pendingLine;
    if (pending && pending.job === job.element.dataset.pipelineJob) {
      const target = job.steps.get(pending.step);
      if (target && target.lines.length >= pending.line) {
        const line = pending.line; target.start = Math.max(0, line - Math.floor(windowSize / 2)); renderLog(job);
        const row = target.log.querySelector<HTMLElement>(`[data-line="${line}"]`);
        if (row) { row.dataset.selected = 'true'; requestAnimationFrame(() => { if (!signal.aborted) row.scrollIntoView({ block: 'center' }); }); }
        pendingLine = null;
      }
    }
    renderLog(job);
  }
  function mountJob(job: Job) {
    groupLogs(job);
    job.element.querySelector<HTMLElement>('.log-toolbar')!.hidden = false;
    const search = job.element.querySelector<HTMLInputElement>('[data-log-search]')!;
    const follow = job.element.querySelector<HTMLInputElement>('[data-log-follow]')!;
    const stopFollowing = () => { job.follow = false; follow.checked = false; };
    search.addEventListener('input', () => { pendingLine = null; job.query = search.value; job.match = 0; stopFollowing(); renderLog(job, true); }, { signal });
    for (const [selector, direction] of [['[data-log-previous]', -1], ['[data-log-next]', 1]] as const) job.element.querySelector(selector)!.addEventListener('click', () => { job.match += direction; renderLog(job, true); }, { signal });
    for (const [selector, open] of [['[data-log-expand]', true], ['[data-log-collapse]', false]] as const) job.element.querySelector(selector)!.addEventListener('click', () => {
      for (const step of job.steps.values()) { step.touched = true; step.element.open = open; }
      renderLog(job);
    }, { signal });
    for (const step of job.steps.values()) {
      step.element.querySelector('summary')!.addEventListener('click', () => { step.touched = true; }, { signal });
      step.element.addEventListener('toggle', () => { renderLog(job); }, { signal });
    }
    job.element.querySelector('[data-log-wrap]')!.addEventListener('change', event => { job.wrap = (event.target as HTMLInputElement).checked; job.panel.dataset.wrap = String(job.wrap); }, { signal });
    follow.addEventListener('change', () => { job.follow = follow.checked; (follow.closest('.run-menu') as HTMLDetailsElement).open = false; renderLog(job); }, { signal });
    window.addEventListener('wheel', event => { if (event.deltaY < 0 && selected === job.element.dataset.pipelineJob) stopFollowing(); }, { signal, passive: true });
    let previousScroll = window.scrollY;
    window.addEventListener('scroll', () => { if (window.scrollY < previousScroll - 2 && selected === job.element.dataset.pipelineJob) stopFollowing(); previousScroll = window.scrollY; }, { signal, passive: true });
    job.element.querySelector('[data-log-copy]')!.addEventListener('click', async () => {
      try { await navigator.clipboard.writeText([...job.steps.values()].filter(step => step.element.open && !step.element.hidden).map(step => step.text).join('')); feedback(job, 'Logs copied.'); }
      catch { feedback(job, 'Unable to copy logs.'); }
    }, { signal });
    job.element.querySelector('[data-log-download]')!.addEventListener('click', async event => {
      const button = event.currentTarget as HTMLButtonElement; button.disabled = true;
      try {
        // Capture all currently available pages, including output beyond the DOM window.
        let readLatest = !!job.element.dataset.attemptId && job.panel.dataset.logComplete !== 'true';
        while (readLatest || job.panel.dataset.logMore === 'true') {
          readLatest = false;
          const response = await fetch(`${base}/live/attempts/${encodeURIComponent(job.element.dataset.attemptId!)}/logs?after=${job.panel.dataset.logCursor}`, { signal, cache: 'no-store', credentials: 'same-origin' });
          if (!response.ok || response.redirected) throw new Error();
          ingest(job, await response.json());
        }
        const text = [...job.chunks.values()].map(chunk => chunk.text).join('');
        const url = URL.createObjectURL(new Blob([text], { type: 'text/plain;charset=utf-8' }));
        const link = document.createElement('a'); link.href = url; link.download = `run-${base.split('/').at(-1)}-job-${job.element.dataset.pipelineJob}.txt`; link.click();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      } catch { if (!signal.aborted) feedback(job, 'Unable to download logs.'); }
      finally { button.disabled = false; }
    }, { signal });
    renderLog(job);
  }
  for (const job of jobs.values()) mountJob(job);
  function revealURL() {
    const job = jobs.get(selected); if (!job) return;
    const stepID = initialURL.searchParams.get('step');
    if (stepID === null) return;
    const step = job.steps.get(stepID); if (!step) return;
    step.element.open = true; step.touched = true;
    const requestedLine = Number(initialURL.searchParams.get('line'));
    const line = Number.isSafeInteger(requestedLine) && requestedLine > 0 ? requestedLine : 1;
    if (step.lines.length < line) pendingLine = { job: selected, step: stepID, line };
    step.start = Math.max(0, line - Math.floor(windowSize / 2)); renderLog(job);
    const target = step.log.querySelector<HTMLElement>(`[data-line="${line}"]`) ?? step.element;
    target.dataset.selected = 'true'; requestAnimationFrame(() => { if (!signal.aborted) target.scrollIntoView({ block: 'center' }); });
  }
  revealURL();
  function updateStatus(update: RunUpdate) {
    const runResult = update.run.conclusion ?? update.run.status;
    run!.dataset.runPhase = update.run.status; serverOffset = Number(update.display.now_ms) - Date.now();
    updateBadge(run!.querySelector('[data-run-state]'), runResult);
    run!.querySelector<HTMLElement>('[data-summary-state]')!.textContent = label(runResult);
    setTiming(summary.querySelector('[data-duration]')!, update.display);
    const cancel = run!.querySelector<HTMLElement>('[data-run-cancel]'), rerun = run!.querySelector<HTMLElement>('[data-run-rerun]');
    if (cancel) cancel.hidden = update.run.status === 'completed'; if (rerun) rerun.hidden = update.run.status !== 'completed';
    for (const status of update.jobs) {
      const job = jobs.get(status.id)!;
      const detail = status.job;
      const result = detail.conclusion ?? detail.status;
      updateBadge(job.element.querySelector('[data-job-state]'), result);
      job.element.querySelector<HTMLElement>('[data-job-result]')!.textContent = label(result);
      updateBadge(run!.querySelector(`.job-navigation [data-job-select="${status.id}"] [data-nav-job-state]`), result);
      const graph = run!.querySelector<HTMLElement>(`[data-graph-job="${status.id}"]`)!;
      updateBadge(graph.querySelector('[data-graph-state]'), result);
      setTiming(graph.querySelector('[data-duration]')!, status.display);
      setTiming(job.element.querySelector('[data-duration]')!, status.display);
      for (const [selector, text] of [['[data-queue-reason]', status.reason], ['[data-scheduling-error]', detail.scheduling_error]] as const) {
        const element = job.element.querySelector<HTMLElement>(selector); if (element) { element.textContent = text; element.hidden = !text; }
      }
      const labels = job.element.querySelector<HTMLElement>('[data-required-labels]')!;
      labels.hidden = !status.reason; labels.textContent = `Required labels: ${status.display.required_labels.join(', ')}`;
      const allowed = job.element.querySelector<HTMLElement>('[data-allowed-failure]'); if (allowed) allowed.hidden = !(detail.actual_conclusion === 'failure' && result === 'success');
      const environment = job.element.querySelector<HTMLElement>('[data-job-environment-image]');
      if (environment) {
        environment.hidden = !detail.environment;
        environment.querySelector<HTMLElement>('[data-job-environment]')!.textContent = detail.environment ? `${detail.environment.name} · ${detail.environment.architecture}` : '';
        environment.querySelector<HTMLElement>('[data-job-environment-reference]')!.textContent = detail.environment?.image ?? '';
      }
      if ((job.element.dataset.attemptId || null) !== detail.attempt_id) {
        job.element.dataset.attemptId = detail.attempt_id ?? ''; job.panel.dataset.logCursor = '0'; job.panel.dataset.logComplete = String(!detail.attempt_id); job.chunks.clear(); groupLogs(job);
      }
      for (const state of status.display.steps) {
        const step = job.steps.get(state.step_id); if (!step) continue;
        if (!step.touched && step.state !== state.state && defaultOpen(state.state)) step.element.open = true;
        step.state = state.state;
        updateBadge(step.element.querySelector('[data-step-state]'), state.state);
        setTiming(step.element.querySelector('[data-duration]')!, state);
        const exit = step.element.querySelector<HTMLElement>('[data-step-exit]')!;
        exit.hidden = state.state !== 'failure';
        exit.textContent = exit.hidden ? '' : `Process completed with exit code ${state.exit_code}.`;
      }
      renderLog(job);
    }
    updateDurations();
  }
  function settled() { return run!.dataset.runPhase === 'completed' && [...jobs.values()].every(job => !job.element.dataset.attemptId || job.panel.dataset.logComplete === 'true'); }
  function schedule(delay: number) { clearTimeout(timer); if (!stopped && !document.hidden && !signal.aborted) timer = setTimeout(poll, delay); }
  async function read<T>(url: string, request: AbortController): Promise<T> {
    const timeout = setTimeout(() => request.abort(), 15000);
    try {
      const response = await fetch(url, { credentials: 'same-origin', cache: 'no-store', signal: request.signal, headers: { Accept: 'application/json' } });
      if (response.redirected || [400, 401, 403, 404].includes(response.status)) throw new PollError('Updates stopped. Reload to check your access.', true);
      if (!response.ok) throw new PollError('Connection interrupted. Retrying…');
      return await response.json() as T;
    } finally { clearTimeout(timeout); }
  }
  async function refreshPresentation(update: RunUpdate, request: AbortController) {
    const changedReports = update.jobs.filter(status => jobs.get(status.id)?.element.dataset.reportRevision !== status.report_revision);
    const changedJobs = update.jobs.some(status => !jobs.has(status.id));
    const changedDeployment = run!.dataset.deploymentSignature !== update.deployment_signature;
    if (!changedJobs && !changedDeployment && !changedReports.length) return;
    const response = await fetch(`${base}?job=${encodeURIComponent(selected)}`, { signal: request.signal, credentials: 'same-origin', cache: 'no-store', headers: { Accept: 'text/html' } });
    if (response.redirected || [401, 403, 404].includes(response.status)) throw new PollError('Updates stopped. Reload to check your access.', true);
    if (!response.ok) throw new PollError('Connection interrupted. Retrying…');
    // The authorized SSR template already escapes logs and sanitizes Markdown.
    // Adopt only presentation regions; preserve mounted logs, controls and focus.
    const page = new DOMParser().parseFromString(await response.text(), 'text/html');
    const fresh = page.querySelector<HTMLElement>('[data-pipeline-run]');
    if (!fresh) throw new PollError('Unable to refresh this run.', true);
    if (changedJobs) {
      run!.querySelector('.job-navigation')!.replaceChildren(...fresh.querySelector('.job-navigation')!.childNodes);
      run!.querySelector('.run-graph ol')!.replaceChildren(...fresh.querySelector('.run-graph ol')!.childNodes);
      for (const element of fresh.querySelectorAll<HTMLElement>('[data-pipeline-job]')) {
        if (jobs.has(element.dataset.pipelineJob!)) continue;
        run!.querySelector('.pipeline-job-panels')!.append(element);
        const job = createJob(element); jobs.set(element.dataset.pipelineJob!, job); mountJob(job);
      }
    }
    for (const status of changedReports) {
      const job = jobs.get(status.id)!;
      const source = fresh.querySelector(`[data-pipeline-job="${status.id}"] [data-job-reports]`);
      if (source) job.element.querySelector('[data-job-reports]')!.replaceChildren(...source.childNodes);
      job.element.dataset.reportRevision = status.report_revision;
    }
    if (changedReports.length || changedJobs) {
      run!.querySelector('[data-summary-reports]')!.replaceChildren(...fresh.querySelector('[data-summary-reports]')!.childNodes);
    }
    if (changedDeployment) for (const [id, job] of jobs) {
      const source = fresh.querySelector(`[data-pipeline-job="${id}"] [data-job-deployment]`);
      if (source) job.element.querySelector('[data-job-deployment]')!.replaceChildren(...source.childNodes);
    }
    run!.dataset.deploymentSignature = update.deployment_signature;
    chooseJob(selected);
  }
  async function poll() {
    if (controller || stopped || document.hidden || signal.aborted) return;
    if (settled()) { stopped = true; run!.dataset.polling = 'stopped'; return; }
    run!.dataset.polling = 'active'; const request = new AbortController(); controller = request; let delay = 2000;
    try {
      if (run!.dataset.runPhase !== 'completed') {
        const update = await read<RunUpdate>(`${base}/live/updates`, request);
        await refreshPresentation(update, request); updateStatus(update);
      }
      const activeJobs = [...jobs.values()].filter(job => job.element.dataset.attemptId && job.panel.dataset.logComplete !== 'true');
      for (let i = 0; i < activeJobs.length; i += 4) {
        const pages = await Promise.all(activeJobs.slice(i, i + 4).map(async job => ({
          job,
          page: await read<LogPage>(`${base}/live/attempts/${encodeURIComponent(job.element.dataset.attemptId!)}/logs?after=${job.panel.dataset.logCursor}`, request),
        })));
        for (const { job, page } of pages) {
          ingest(job, page); if (page.has_more) delay = 0;
        }
      }
      retryDelay = 2000; error.hidden = true;
      if (settled()) { stopped = true; run!.dataset.polling = 'stopped'; }
    } catch (failure) {
      if (!signal.aborted && !document.hidden) {
        error.hidden = false; error.textContent = failure instanceof PollError ? failure.message : 'Connection interrupted. Retrying…';
        if (failure instanceof PollError && failure.permanent) { stopped = true; run!.dataset.polling = 'stopped'; }
        else { run!.dataset.polling = 'retrying'; delay = retryDelay; retryDelay = Math.min(30000, retryDelay * 2); }
      }
    } finally { controller = null; schedule(delay); }
  }
  document.addEventListener('visibilitychange', () => { if (document.hidden) { clearTimeout(timer); controller?.abort(); } else { updateDurations(); schedule(0); } }, { signal });
  signal.addEventListener('abort', () => { clearTimeout(timer); clearInterval(durationTimer); controller?.abort(); }, { once: true });
  schedule(0);
}
