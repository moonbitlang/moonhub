import { DiffScheduler, Priority, type DiffSubscription } from "./diff-scheduler";
import { classifyDiffNoise } from "./diff-noise";
import { semanticDisplayOrder, reorderNotice, defaultContextLines, maxContextLines, maxInlineLines, diffProtocolVersion } from '../../_build/js/release/build/hackwaly/moonhub_server/web/client/client.js';
import { InlineCommentHeader } from "./inline-comment-header";
import { createRoot, type Root } from "react-dom/client";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore, type CSSProperties, type ReactNode } from "react";
import { getFiletypeFromFileName, getResolvedOrResolveLanguage } from "@pierre/diffs";
import { mountMarkdownEditors } from "./markdown-editor";
import { mountDraftForms } from "./page-shell";
import HighlightWorker from "./diff-highlight.worker?worker";

type Options = { mode: "lexical" | "ast" | "line"; ignore_comments: boolean; ignore_tests: boolean; context_lines?: number | null };
type File = { id: string; status: string; old_path: string; new_path: string; old_mode: string; new_mode: string; path_error?: string | null; additions?: number | null; deletions?: number | null; stats_status?: string };
type DiffSummary = { total_files?: number | null; binary_files: number; additions?: string | null; deletions?: string | null };
type Manifest = { summary?: DiffSummary | null; protocol: string; comparison_id: string; page: number; total_files?: number | null; has_more: boolean; base_sha: string; head_sha: string; files: File[] };
type Line = { number: number; segments: { kind: string; text: string }[] };
type Row = { kind: string; old?: Line; new?: Line };
type Hunk = { id: string; rows: Row[] };
type LineRange = { start: number; length: number };
type Section = { old?: LineRange; new?: LineRange; id: string; kind: string; old_context?: string; new_context?: string; hunks: Hunk[]; fallbacks: string[] };
type FileResult = { document_id: string; file: File; options: Options; error?: string | null; document?: { status: string; ignore_reason?: string; reordered: boolean; old_order: number[]; new_order: number[]; old_eol: string; new_eol: string; old_final_newline?: boolean; new_final_newline?: boolean; kind: string; sections: Section[] } | null };
type Token = { content: string; color?: string };

// Split pairs old and new lines for alignment. Unified emits each contiguous
// block in two passes while keeping the original lines for selections and links.
function unifiedRows(rows: Row[]): Row[] {
  const result: Row[] = [];
  const shared = (row: Row) => row.kind === "context" ||
    (row.kind === "ignored" && row.old && row.new &&
      row.old.segments.map(s => s.text).join("") === row.new.segments.map(s => s.text).join(""));
  for (let start = 0; start < rows.length;) {
    const row = rows[start];
    if (shared(row)) {
      result.push(row);
      start++;
      continue;
    }
    let end = start + 1;
    while (end < rows.length && rows[end].kind === row.kind && !shared(rows[end])) end++;
    for (let i = start; i < end; i++) {
      if (rows[i].old) result.push({ kind: row.kind, old: rows[i].old });
    }
    for (let i = start; i < end; i++) {
      if (rows[i].new) result.push({ kind: row.kind, new: rows[i].new });
    }
    start = end;
  }
  return result;
}

function optionsURL(base: string, options: Options) {
  const url = new URL(base, location.href);
  for (const [key, value] of Object.entries(options)) { if (value != null) url.searchParams.set(key, String(value)); }
  return url;
}

// A single generation owns all its requests and highlight worker. Disposing it
// cancels in-flight fetches, queued work and responses from the previous mode.
class Loader {
  controller = new AbortController();
  worker = new HighlightWorker();
  scheduler = new DiffScheduler<FileResult>();
  highlightId = 0;
  pending = new Map<number, (tokens: Token[][]) => void>();
  constructor(public endpoint: string, public manifest: Manifest, public options: Options) {
    this.worker.onmessage = ({ data }: MessageEvent<{ id: number; tokens: Token[][] }>) => {
      this.pending.get(data.id)?.(data.tokens); this.pending.delete(data.id);
    };
  }
  dispose() {
    this.controller.abort(); this.scheduler.dispose();
    this.cache.clear(); this.bytes = 0;
    this.worker.terminate(); this.pending.forEach(resolve => resolve([])); this.pending.clear();
  }
  expandedDocuments = new Set<string>();
  hiddenLines = new Map<string, Set<number>>();
  scrollOffsets = new Map<string, [number, number]>();
  cache = new Map<string, { value: FileResult; bytes: number }>();
  bytes = 0;
  peek(id: string, page: number, context: number): FileResult | undefined {
    return this.cache.get(`${page}:${id}:${context}`)?.value;
  }
  subscribe(id: string, page: number, context: number, priority: Priority): DiffSubscription<FileResult> {
    const key = `${page}:${id}:${context}`;
    const cached = this.cache.get(key);
    if (cached) {
      this.cache.delete(key); this.cache.set(key, cached);
      return { promise: Promise.resolve(cached.value), setPriority() {}, release() {} };
    }
    return this.scheduler.subscribe(key, priority, async signal => {
      this.controller.signal.throwIfAborted();
      const value = await this.fetchFile(id, page, context, signal);
      signal.throwIfAborted();
      // A conservative retained-memory estimate includes parsed strings and
      // arrays, rather than treating UTF-8 transfer size as heap usage.
      const bytes = JSON.stringify(value).length * 4 + 1024;
      if (bytes <= 32 * 1024 * 1024) {
        while (this.bytes + bytes > 32 * 1024 * 1024 && this.cache.size) {
          const oldest = this.cache.keys().next().value!;
          this.bytes -= this.cache.get(oldest)!.bytes; this.cache.delete(oldest);
        }
        this.cache.set(key, { value, bytes }); this.bytes += bytes;
      }
      return value;
    });
  }
  async fetchFile(id: string, page: number, context: number, signal: AbortSignal): Promise<FileResult> {
    const url = new URL(this.endpoint, location.href);
    url.searchParams.set("file_id", id); url.searchParams.set("page", String(page));
    url.searchParams.set("context_lines", String(context));
    for (const [key, value] of Object.entries(this.options).filter(([key]) => key !== "context_lines")) { if (value != null) url.searchParams.set(key, String(value)); }
    const response = await fetch(url, { signal, cache: "no-store", headers: { Accept: "application/json" } });
    if (!response.ok) throw new Error("Unable to load this file. Retry or select Line mode.");
    const result: FileResult & { comparison_id: string; protocol: string } = await response.json();
    if (result.protocol !== diffProtocolVersion() || result.comparison_id !== this.manifest.comparison_id || result.file.id !== id) throw new Error("Comparison changed. Refresh this page.");
    if (result.error || !result.document) throw new Error(result.error || "Unable to load this file. Retry or select Line mode.");
    return result;
  }
  highlight(text: string, path: string): Promise<Token[][]> {
    if (this.controller.signal.aborted) return Promise.resolve([]);
    const id = ++this.highlightId;
    return new Promise(resolve => {
      // Disposal must also settle requests still waiting for a grammar import.
      this.pending.set(id, resolve);
      void (async () => {
        try {
          const lang = /\.mbti?$/.test(path) ? "moonbit" : getFiletypeFromFileName(path);
          const grammar = lang === "text" || lang === "ansi" || lang === "moonbit"
            ? undefined : await getResolvedOrResolveLanguage(lang);
          if (!this.controller.signal.aborted) this.worker.postMessage({ id, text, lang, grammar: grammar?.data });
        } catch {
          this.pending.get(id)?.([]); this.pending.delete(id);
        }
      })();
    });
  }
}

function LineContent({ line, tokens }: { line: Line; tokens?: Token[] }) {
  // Intersect syntax tokens with the backend's intraline segments. Highlighting
  // only supplies color; the server alone determines changed/ignored spans.
  let offset = 0;
  const syntax = (tokens ?? []).map(token => { const start = offset; offset += token.content.length; return { ...token, start, end: offset }; });
  offset = 0;
  return <code>{line.segments.map((segment, index) => {
    const start = offset; offset += segment.text.length;
    const spans = syntax.filter(token => token.end > start && token.start < offset).map((token, i) => <span key={i} style={{ color: token.color }}>{segment.text.slice(Math.max(0, token.start - start), Math.min(segment.text.length, token.end - start))}</span>);
    return <span className={`segment-${segment.kind}`} key={index}>{spans.length ? spans : segment.text}</span>;
  })}</code>;
}

type Thread = { id: string; path: string; side: "old" | "new"; start: number; end: number; context: string; node: HTMLElement };

type Selection = { document: string; file: string; hunk: string; side: "old" | "new"; start: number; end: number };
type CiAnnotation = {
  workflow: string;
  run_number: number;
  job_id: number;
  job_name: string;
  job_state: string;
  step_id: string;
  severity: "error" | "warning" | "notice" | string;
  title: string;
  message: string;
  file: string;
  line: number;
  end_line: number;
  column: number;
  end_column: number;
};

function ciAnnotationMatchesFile(annotation: CiAnnotation, file: File): boolean {
  if (!annotation.file) return false;
  return annotation.file === file.new_path || annotation.file === file.old_path;
}

function CiAnnotationCard({ annotation, repoUrl }: { annotation: CiAnnotation; repoUrl?: string }) {
  const jobUrl = repoUrl
    ? `${repoUrl}/pipelines/${annotation.run_number}?job=${annotation.job_id}#job-${annotation.job_id}`
    : "";
  const loc = annotation.line > 0
    ? `Line ${annotation.line}${annotation.end_line > annotation.line ? `–${annotation.end_line}` : ""}${annotation.column > 0 ? `:${annotation.column}` : ""}`
    : "";
  return <div className="structured-ci-annotation" data-ci-severity={annotation.severity}>
    <header className="structured-ci-annotation-head">
      <span className="ci-diag-sev">{annotation.severity}</span>
      {annotation.title && <strong>{annotation.title}</strong>}
      {loc && <span className="muted">{loc}</span>}
      {jobUrl
        ? <a href={jobUrl}>{annotation.workflow} / {annotation.job_name}</a>
        : <span className="muted">{annotation.workflow} / {annotation.job_name}</span>}
    </header>
    {annotation.message && <pre>{annotation.message}</pre>}
  </div>;
}

// Keep the four-column tables (and spanning editor rows) intact. Only code is
// translated; one native scrollbar owns the offset for each side of this block.
function SplitScrollBlock({ children, enabled, label, offsetKey, offsets }: {
  children: ReactNode; enabled: boolean; label: string; offsetKey: string; offsets: Map<string, [number, number]>;
}) {
  const block = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = block.current!;
    const sides = ["old", "new"] as const;
    const bars = sides.map(side => node.querySelector<HTMLDivElement>(`.structured-scrollbar.${side}`)!);
    const saved = offsets.get(offsetKey) ?? [0, 0];
    const sync = (index: number) => node.style.setProperty(`--split-${sides[index]}-offset`, `${-bars[index].scrollLeft}px`);
    let frame = 0;
    const measure = () => {
      frame = 0;
      // A closed declaration/file has no measurable code. Preserve its offset
      // until it opens again rather than clamping it against a zero width.
      const widths = sides.map(side => {
        const cells = [...node.querySelectorAll<HTMLElement>(`.diff-source.${side} > div`)];
        return { viewport: cells[0]?.clientWidth ?? 0, content: Math.max(0, ...cells.map(cell => cell.querySelector("code")?.scrollWidth ?? 0)) };
      });
      widths.forEach(({ viewport, content }, index) => {
        if (!viewport) return;
        const bar = bars[index];
        bar.hidden = !enabled || content <= viewport;
        (bar.firstElementChild as HTMLElement).style.width = `${content}px`;
        bar.scrollLeft = enabled ? Math.min(bar.scrollLeft, Math.max(0, content - viewport)) : 0;
        sync(index);
      });
    };
    const schedule = () => { if (!frame) frame = requestAnimationFrame(measure); };
    const observer = new ResizeObserver(schedule);
    observer.observe(node);
    node.querySelectorAll(".diff-source > div, .diff-source code").forEach(line => observer.observe(line));
    const ancestors: HTMLDetailsElement[] = [];
    for (let parent = node.parentElement; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) {
      ancestors.push(parent); parent.addEventListener("toggle", schedule);
    }
    const sideAt = (target: EventTarget | null) => {
      const cell = target instanceof Element ? target.closest(".diff-source") : null;
      return cell && node.contains(cell) ? cell.classList.contains("old") ? 0 : 1 : -1;
    };
    const wheel = (event: WheelEvent) => {
      const index = sideAt(event.target);
      if (!enabled || event.ctrlKey || index < 0 || bars[index].hidden) return;
      if (!event.shiftKey && Math.abs(event.deltaY) > Math.abs(event.deltaX)) return;
      const delta = event.shiftKey && !event.deltaX ? event.deltaY : event.deltaX;
      if (!delta) return;
      event.preventDefault();
      bars[index].scrollLeft += delta * (event.deltaMode === 1 ? 20 : event.deltaMode === 2 ? bars[index].clientWidth : 1);
      sync(index);
    };
    let touch: { index: number; x: number; y: number; offset: number; axis?: "x" | "y" } | undefined;
    const touchStart = (event: TouchEvent) => {
      touch = undefined;
      const index = sideAt(event.target);
      if (enabled && event.touches.length === 1 && index >= 0 && !bars[index].hidden) {
        touch = { index, x: event.touches[0].clientX, y: event.touches[0].clientY, offset: bars[index].scrollLeft };
      }
    };
    const touchMove = (event: TouchEvent) => {
      if (!touch || event.touches.length !== 1) return;
      const dx = touch.x - event.touches[0].clientX, dy = touch.y - event.touches[0].clientY;
      if (!touch.axis && Math.max(Math.abs(dx), Math.abs(dy)) > 6) touch.axis = Math.abs(dx) > Math.abs(dy) ? "x" : "y";
      if (touch.axis !== "x") return;
      event.preventDefault();
      bars[touch.index].scrollLeft = touch.offset + dx;
      sync(touch.index);
    };
    const touchEnd = () => { touch = undefined; };
    node.addEventListener("wheel", wheel, { passive: false });
    node.addEventListener("touchstart", touchStart, { passive: true });
    node.addEventListener("touchmove", touchMove, { passive: false });
    node.addEventListener("touchend", touchEnd);
    node.addEventListener("touchcancel", touchEnd);
    if (!enabled) bars.forEach((bar, index) => { bar.scrollLeft = 0; sync(index); });
    measure();
    bars.forEach((bar, i) => { bar.scrollLeft = enabled ? saved[i] : 0; sync(i); });
    return () => {
      offsets.set(offsetKey, enabled ? [bars[0].scrollLeft, bars[1].scrollLeft] : [0, 0]);
      observer.disconnect(); cancelAnimationFrame(frame);
      ancestors.forEach(parent => parent.removeEventListener("toggle", schedule));
      node.removeEventListener("wheel", wheel);
      node.removeEventListener("touchstart", touchStart);
      node.removeEventListener("touchmove", touchMove);
      node.removeEventListener("touchend", touchEnd);
      node.removeEventListener("touchcancel", touchEnd);
    };
  }, [enabled, children, offsets, offsetKey]);
  return <div ref={block} className={`structured-scroll-block${enabled ? " unwrapped" : ""}`}>
    {children}
    <div className="structured-scrollbars">
      {(["old", "new"] as const).map(side => <div key={side} hidden className={`structured-scrollbar ${side}`} tabIndex={0} role="region" aria-label={`${label}: ${side === "old" ? "Old" : "New"} code horizontal scroll`} onScroll={event => block.current?.style.setProperty(`--split-${side}-offset`, `${-event.currentTarget.scrollLeft}px`)}><div /></div>)}
    </div>
  </div>;
}

const narrowDiff = matchMedia("(max-width: 800px)");
function subscribeToDiffWidth(update: () => void) {
  narrowDiff.addEventListener("change", update);
  return () => narrowDiff.removeEventListener("change", update);
}

// Only a populated side of a changed row gets a deletion or addition tint.
function changeSide(row: Row, side: Selection["side"]) {
  return row.kind === "change" && row[side] ? side : undefined;
}

function DiscussionRow({ row, side, layout, children }: {
  row: Row; side: Selection["side"]; layout: "single" | "unified" | "split"; children: ReactNode;
}) {
  // Narrow split views share the space after the first gutter. Keep the
  // editor mounted when crossing the breakpoint so drafts retain focus.
  const narrow = useSyncExternalStore(subscribeToDiffWidth, () => narrowDiff.matches);
  const split = layout === "split" && !narrow;
  const tint = changeSide(row, side);
  const opposite = changeSide(row, side === "old" ? "new" : "old");
  const emptySide = <>
    <td aria-hidden="true" className="discussion-gutter" data-diff-side={opposite} />
    <td aria-hidden="true" data-diff-side={opposite} />
  </>;
  return <tr className="structured-discussion-row">
    {split && side === "new" && emptySide}
    <td aria-hidden="true" className="discussion-gutter" data-diff-side={tint} colSpan={layout === "unified" ? 2 : 1} />
    <td data-diff-side={tint} colSpan={layout === "split" && narrow ? 3 : 1}>
      <div className={`structured-annotation ${side}`}>{children}</div>
    </td>
    {split && side === "old" && emptySide}
  </tr>;
}

// Keep the server form and its editor, upload and draft listeners alive while
// placing it beside the selected code. Restore it before React removes the row.
function InlineComposer({ node, selection, path, notice }: { node: HTMLDivElement; selection: Selection; path: string; notice: string }) {
  const mount = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const placeholder = document.createElement("span");
    node.before(placeholder);
    mount.current!.append(node);
    node.hidden = false;
    delete node.dataset.inlineDismissed;
    return () => { node.hidden = !!node.dataset.inlineDismissed || (!node.querySelector<HTMLTextAreaElement>('textarea[name=body]')?.value.trim() && !node.hasAttribute('data-inline-recovery')); placeholder.replaceWith(node); };
  }, [node]);
  useLayoutEffect(() => {
    const button = mount.current?.closest("table")?.querySelector<HTMLElement>(`[data-source-side="${selection.side}"][data-source-line="${Math.max(selection.start, selection.end)}"]`);
    button?.scrollIntoView({ block: "center" });
    const body = node.querySelector<HTMLTextAreaElement>('textarea[name=body]');
    if (body && body.dispatchEvent(new Event("markdown-focus", { cancelable: true }))) body.focus({ preventScroll: true });
  }, [node, selection]);
  return <section className="structured-inline-composer inline-editor inline-annotation" aria-label="New code discussion">
    <InlineCommentHeader avatar={node.dataset.avatar} path={path} {...selection} />
    {notice && !/^(old|new) lines /.test(notice) && <p role="status">{notice}</p>}
    <div ref={mount} />
  </section>;
}

// Track gaps in new-file coordinates. A deletion-only hunk has no new
// line, so advance both cursors by the omitted context before consuming it.
function contextGaps(section: Section) {
  const gaps = new Map<number, { start: number; end: number }>();
  if (!section.new || !section.old || !section.hunks.length) return gaps;
  let old = section.old.start, next = section.new.start;
  for (const [index, hunk] of section.hunks.entries()) {
    const first = hunk.rows[0];
    if (!first) continue;
    const skip = first.new ? first.new.number - next : first.old!.number - old;
    if (skip > 0) gaps.set(index, { start: next, end: next + skip - 1 });
    next += skip;
    old += skip;
    for (const row of hunk.rows) {
      if (row.old) old = row.old.number + 1;
      if (row.new) next = row.new.number + 1;
    }
  }
  const end = section.new.start + section.new.length - 1;
  if (next <= end) gaps.set(section.hunks.length, { start: next, end });
  return gaps;
}

// The server returns a larger context for every change. Split merged hunks
// at unrequested gaps, retaining server IDs for inline comment validation.
function visibleSections(sections: Section[], hidden?: Set<number>) {
  if (!hidden?.size) return sections;
  return sections.map(section => ({ ...section, hunks: section.hunks.flatMap(hunk => {
    const pieces: Hunk[] = [];
    let piece: Hunk | undefined;
    for (const row of hunk.rows) {
      if (row.kind === "context" && row.new && hidden.has(row.new.number)) {
        piece = undefined;
        continue;
      }
      if (!piece) {
        piece = { id: hunk.id, rows: [] };
        pieces.push(piece);
      }
      piece.rows.push(row);
    }
    return pieces;
  }) }));
}

function FileView({ navigation, file, loader, initial, unified, wrap, select, threads, annotations, repoUrl, selection, composer, notice, page, context, setContext, onSettled }: { navigation?: AbortSignal; page: number; context: number; setContext: (context: number) => void; onSettled: (loaded: boolean, ignoredOnly: boolean) => void; selection?: Selection; composer?: HTMLDivElement; notice: string; threads: Thread[]; annotations: CiAnnotation[]; repoUrl?: string; file: File; loader: Loader; initial?: FileResult; unified: boolean; wrap: boolean; select: (result: FileResult, hunk: Hunk, side: "old" | "new", line: number, extend: boolean) => void }) {
  const [manual, setManual] = useState<Loader>();
  const [open, setOpen] = useState(true);
  const [attempt, setAttempt] = useState(0);
  // Keep the previous document readable, but only navigate to the result of
  // this request. A new loader can change the comparison for the same file.
  const request = useMemo(() => ({ loader, id: file.id, page, context, attempt }), [loader, file.id, page, context, attempt]);
  const [completed, setCompleted] = useState<{ request: typeof request; result?: FileResult; error?: string } | undefined>(() => {
    if (initial && (initial.document || initial.error) && page === loader.manifest.page && initial.options.mode === loader.options.mode &&
      initial.options.ignore_comments === loader.options.ignore_comments && initial.options.ignore_tests === loader.options.ignore_tests &&
      (initial.options.context_lines ?? defaultContextLines()) === context) {
      return { request, result: initial };
    }
    const cached = !file.path_error ? loader.peek(file.id, page, context) : undefined;
    return cached ? { request, result: cached } : undefined;
  });
  const result = completed?.result;
  const ready = !!file.path_error || completed?.request === request;
  const error = ready ? completed?.error || result?.error : undefined;
  const loading = open && !ready;
  const [colors, setColors] = useState<Map<string, Token[]>>(new Map());
  const details = useRef<HTMLDetailsElement>(null);
  const focusedSource = useRef<string | null>(null);
  const followingSource = useRef(false);
  const subscription = useRef<DiffSubscription<FileResult> | undefined>(undefined);
  const priority = () => {
    if (manual === loader || navigation && !navigation.aborted) return Priority.Action;
    const bounds = details.current!.closest("article")!.getBoundingClientRect();
    return bounds.bottom > 0 && bounds.top < innerHeight ? Priority.Visible : Priority.Preload;
  };
  useLayoutEffect(() => {
    if (file.path_error || !open) return;
    const active = loader.subscribe(file.id, page, context, priority());
    subscription.current = active;
    active.promise.then(result => {
      if (subscription.current === active) {
        setCompleted(previous => previous?.request === request && previous.result === result ? previous : { request, result });
      }
    }, error => {
      if (subscription.current === active && !loader.controller.signal.aborted && error.name !== "AbortError") {
        setCompleted(previous => ({ request, result: previous?.result?.document ? previous.result : undefined, error: String(error.message) }));
      }
    });
    return () => {
      subscription.current = undefined;
      active.release();
    };
  }, [open, file.path_error, request]);
  useLayoutEffect(() => {
    if (!subscription.current) return;
    const update = () => subscription.current?.setPriority(priority());
    update();
    const observer = new IntersectionObserver(update);
    observer.observe(details.current!.closest("article")!);
    return () => observer.disconnect();
  }, [navigation, open, file.path_error, request]);
  useEffect(() => {
    if (!result?.document) return;
    let current = true;
    const lines = result.document.sections.flatMap(s => s.hunks.flatMap(h => h.rows.flatMap(r => [r.old, r.new].filter((l): l is Line => !!l))));
    loader.highlight(lines.map(l => l.segments.map(s => s.text).join("")).join("\n"), file.new_path || file.old_path).then(tokens => {
      if (current) setColors(new Map(lines.map((line, i) => [line.segments.map(s => s.text).join(""), tokens[i] ?? []])));
    });
    return () => { current = false; };
  }, [result, loader, file]);
  useEffect(() => {
    if (!result?.document || location.hash === `#diff-file-${file.id}`) return;
    const targetId = new URL(location.href).searchParams.get("code");
    const thread = threads.find(t => t.id === `discussion-${targetId}` && t.path === (t.side === "old" ? file.old_path : file.new_path));
    if (!targetId || !thread) return;
    const scroll = () => {
      if (!details.current?.isConnected || loader.controller.signal.aborted) return;
      if (new URL(location.href).searchParams.get("code") !== targetId) return;
      const button = details.current.querySelector<HTMLElement>(`[data-source-side="${thread.side}"][data-source-line="${thread.end}"]`);
      if (!button) { details.current.scrollIntoView({ block: "center" }); return; }
      if (focusedSource.current === targetId && (!followingSource.current || document.activeElement !== button)) return;
      for (let parent = button.parentElement; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
      button.scrollIntoView({ block: "center" });
      if (focusedSource.current !== targetId) {
        button.focus({ preventScroll: true });
        focusedSource.current = targetId;
        followingSource.current = true;
      }
    };
    scroll();
    // Earlier directory pages and virtualized bodies can settle over several
    // frames. Keep the linked row visible until the user takes over navigation.
    const observer = new ResizeObserver(() => { if (followingSource.current) scroll(); });
    const column = details.current?.closest(".workspace-code");
    if (column) observer.observe(column);
    const stop = () => { followingSource.current = false; };
    const inputs = ["wheel", "touchstart", "pointerdown", "keydown"];
    inputs.forEach(type => window.addEventListener(type, stop, true));
    // Native fragment positioning and SPA history restoration can run after
    // the source rows mount. Reapply an explicit source link once they finish.
    window.addEventListener("load", scroll);
    document.addEventListener("moonhub:navigated", scroll);
    return () => {
      observer.disconnect();
      inputs.forEach(type => window.removeEventListener(type, stop, true));
      window.removeEventListener("load", scroll); document.removeEventListener("moonhub:navigated", scroll);
    };
  }, [result, threads, file, loader]);
  useLayoutEffect(() => {
    if (ready) onSettled(!!result?.document, !!result?.document?.ignore_reason);
  }, [ready, result, error]);
  const anchor = useRef<{ line: number; top: number } | null>(null);
  useLayoutEffect(() => {
    if (!anchor.current || !details.current || loading) return;
    const { line, top } = anchor.current;
    anchor.current = null;
    const target = details.current.querySelector<HTMLButtonElement>(`[data-source-side=new][data-source-line="${line}"]`);
    if (target && (document.activeElement === document.body || document.activeElement?.closest(".context-gap"))) {
      target.focus({ preventScroll: true });
      window.scrollBy(0, target.getBoundingClientRect().top - top);
    }
  }, [result, loading]);
  const hidden = loader.hiddenLines.get(file.id);
  const doc = useMemo(() => {
    const doc = result?.document;
    if (!doc) return;
    const sections = doc.kind === "top_level"
      ? Array.from(semanticDisplayOrder(doc.sections.map(s => s.kind), doc.old_order, doc.new_order), (i: number) => doc.sections[i])
      : doc.sections;
    return { ...doc, sections: visibleSections(sections, hidden) };
  }, [result, hidden]);
  const fileSide = file.status === "A" ? "new" : file.status === "D" ? "old" : undefined;
  const retry = () => { setManual(loader); setAttempt(a => a + 1); };
  return <details ref={details} open={open} onToggle={event => setOpen(event.currentTarget.open)} className="structured-file-body"
    data-ready={ready || undefined} data-mode={result?.options.mode} data-document-id={result?.document_id}>
    <summary className="sr-only">{fileSide ? file.new_path || file.old_path : <>{file.status} · {file.old_path !== file.new_path ? `${file.old_path || "∅"} → ${file.new_path || "∅"}` : file.new_path}{file.old_mode !== file.new_mode && <small> · Mode: {file.old_mode || "∅"} → {file.new_mode || "∅"}</small>}</>}</summary>
    {!file.path_error && !result && !error && <p role="status">{open ? "Loading changes…" : "Expand to load changes"}</p>}
    {doc?.ignore_reason && <p className="filtered-file" data-change tabIndex={-1}>{doc.ignore_reason === "TestFile" ? "Test changes are hidden. Turn off “Ignore tests” to show them." : "Filters hide these changes. Select Line to see the original comparison."}</p>}
    {file.old_mode !== file.new_mode && !fileSide && <p className="structured-metadata" data-change tabIndex={-1}>Mode: {file.old_mode} → {file.new_mode}</p>}
    {(file.path_error || error) && <p role="alert" tabIndex={-1}>{file.path_error || error} {!file.path_error && <button onClick={retry}>Retry file</button>}</p>}
    {loading && result && <p role="status">Updating this file…</p>}
    {doc && annotations.filter(a => a.line <= 0 || !doc.sections.some(s => s.hunks.some(h => h.rows.some(r => (fileSide === "old" ? r.old?.number : r.new?.number) === a.line)))).length > 0 && <div className="structured-ci-file-diagnostics" aria-label="CI diagnostics outside diff hunks">{annotations.filter(a => a.line <= 0 || !doc.sections.some(s => s.hunks.some(h => h.rows.some(r => (fileSide === "old" ? r.old?.number : r.new?.number) === a.line)))).map((annotation, idx) => <CiAnnotationCard key={`detached-ci-${idx}`} annotation={annotation} repoUrl={repoUrl} />)}</div>}
    {doc && threads.filter(t => !doc.sections.some(s => s.hunks.some(h => h.rows.some(r => r[t.side]?.number === t.end)))).map(thread => <div key={thread.id} className="structured-detached-thread"><p>Location hidden in this view. Saved context:</p><ServerNode node={thread.node} /></div>)}
    {doc && result && <>
      {!fileSide && doc.old_eol !== doc.new_eol && <p>Line endings: {doc.old_eol} → {doc.new_eol}.</p>}
      {!fileSide && doc.old_final_newline !== doc.new_final_newline && <p>Final newline: {String(doc.old_final_newline ?? "absent")} → {String(doc.new_final_newline ?? "absent")}.</p>}
      {doc.reordered && <p data-change tabIndex={-1}>{reorderNotice()}</p>}
      {doc.sections.filter(section => section.hunks.length > 0 || section.fallbacks.length > 0).map(section => {
        const side = fileSide;
        const gaps = contextGaps(section);
        const gapRow = (index: number) => {
          const gap = gaps.get(index);
          if (!gap || side || doc.ignore_reason) return null;
          const { start, end } = gap;
          const count = end - start + 1;
          const control = (direction: "up" | "down" | "all") => {
            const up = direction === "up";
            const label = direction === "all" ? `Expand file from line ${start} to line ${end}`
              : `Expand file ${direction} from line ${up ? end + 1 : start - 1}`;
            return <button type="button" aria-label={label} title={label} disabled={loading} onClick={event => {
              const hidden = new Set(loader.hiddenLines.get(file.id));
              if (!loader.hiddenLines.has(file.id)) {
                for (const section of doc.sections) for (const range of contextGaps(section).values())
                  for (let i = range.start; i <= range.end; i++) hidden.add(i);
              }
              const from = up ? Math.max(start, end - 19) : start;
              const to = direction === "down" ? Math.min(end, start + 19) : end;
              for (let i = from; i <= to; i++) hidden.delete(i);
              loader.expandedDocuments.add(result.document_id);
              loader.hiddenLines.set(file.id, hidden);
              anchor.current = { line: up ? to : from, top: event.currentTarget.getBoundingClientRect().top };
              setManual(loader);
              if (context === maxContextLines()) setAttempt(a => a + 1);
              else setContext(Math.min(maxContextLines(), context + 20));
            }}>{up ? "↑" : direction === "down" ? "↓" : "↕"}</button>;
          };
          return <div className="context-gap">
            {index > 0 && index < section.hunks.length && count <= 20 ? control("all")
              : <>{index > 0 && control("down")}{index < section.hunks.length && control("up")}</>}
            <span>{count} unchanged {count === 1 ? "line" : "lines"}</span>
          </div>;
        };
        const renderHunk = (hunk: Hunk, position: number) => <div key={position}>
          {gapRow(position)}
          <div className="structured-hunk" data-hunk={hunk.id} tabIndex={-1}>
          <table className={side ? `single-side ${side}` : unified ? "unified" : "split"}><tbody>{(unified && !side ? unifiedRows(hunk.rows) : hunk.rows).flatMap((row, index, displayed) => {
            const selected = (side: "old" | "new", line?: Line) => !!line && selection?.file === file.id && (selection.document === result.document_id || loader.expandedDocuments.has(selection.document)) && selection.side === side && line.number >= Math.min(selection.start, selection.end) && line.number <= Math.max(selection.start, selection.end);
            // Unified has two number columns but only one visible change side.
            const unifiedSide = unified ? (row.new ? "new" : "old") : undefined;
            const lineNumber = (side: "old" | "new", line?: Line) => <td data-diff-side={changeSide(row, unifiedSide ?? side)} className={`line-number${selected(side, line) ? " is-selected" : ""}`}>{line && <button data-source-side={side} data-source-line={line.number} aria-pressed={selected(side, line)} aria-label={`${side} line ${line.number}`} onClick={event => select(result, hunk, side, line.number, event.shiftKey)}>{line.number}</button>}</td>;
            const source = (side: "old" | "new", line?: Line, shared = false) => <td data-diff-side={changeSide(row, side)} className={`diff-source ${row.kind} ${side}${selected(side, line) || shared && selected("old", row.old) ? " is-selected" : ""}`}><div>{line && <LineContent line={line} tokens={colors.get(line.segments.map(s => s.text).join(""))} />}</div></td>;
            if (side && !row[side]) return [];
            const change = row.kind === "change" && displayed[index - 1]?.kind !== "change";
            const codeRow = <tr key={index} data-change={change ? "" : undefined} tabIndex={-1}>
              {side ? <>{lineNumber(side, row[side])}{source(side, row[side])}</> : unified ? <>
                {lineNumber("old", row.old)}{lineNumber("new", row.new)}
                {row.new ? source("new", row.new, !!row.old) : source("old", row.old)}
              </> : <>
                {lineNumber("old", row.old)}{source("old", row.old)}
                {lineNumber("new", row.new)}{source("new", row.new)}
              </>}
            </tr>;
            const layout = side ? "single" : unified ? "unified" : "split";
            const inline = threads.filter(t => row[t.side]?.number === t.end && displayed.findIndex(r => r[t.side]?.number === t.end) === index);
            const ciSide: "old" | "new" = fileSide === "old" ? "old" : "new";
            const inlineCi = annotations.filter(a => a.line > 0 && row[ciSide]?.number === a.line && displayed.findIndex(r => r[ciSide]?.number === a.line) === index);
            const oldRows: ReactNode[] = [], newRows: ReactNode[] = [];
            for (const [ciIndex, annotation] of inlineCi.entries()) {
              (ciSide === "old" ? oldRows : newRows).push(<DiscussionRow key={`ci-${annotation.job_id}-${annotation.line}-${ciIndex}`} row={row} layout={layout} side={ciSide}><CiAnnotationCard annotation={annotation} repoUrl={repoUrl} /></DiscussionRow>);
            }
            for (const thread of inline) {
              (thread.side === "old" ? oldRows : newRows).push(<DiscussionRow key={thread.id} row={row} layout={layout} side={thread.side}><ServerNode node={thread.node} /></DiscussionRow>);
            }
            let editor: ReactNode;
            if (composer && selection && selected(selection.side, row[selection.side]) && row[selection.side]!.number === Math.max(selection.start, selection.end)) {
              editor = <DiscussionRow key="composer" row={row} layout={layout} side={selection.side}><InlineComposer node={composer} selection={selection} path={selection.side === "old" ? file.old_path : file.new_path} notice={notice} /></DiscussionRow>;
            }
            return [codeRow, editor, ...oldRows, ...newRows];
          })}</tbody></table>
          </div>
          {position === section.hunks.length - 1 && gapRow(position + 1)}
        </div>;
        const label = `${file.new_path || file.old_path} · ${section.new_context || section.old_context || "Changes"}`;
        const content = <>
          {!side && section.fallbacks.map(reason => <p key={reason}>Fallback: {reason}</p>)}
          {side || unified ? section.hunks.map(renderHunk)
            : section.kind === "whole" ? section.hunks.map((hunk, index) => {
              // Expanding context can renumber hunks. The first change stays
              // stable for each visible piece and anchors a merge to its first block.
              const anchor = hunk.rows.find(row => row.kind === "change") ?? hunk.rows[0];
              const key = JSON.stringify([file.id, section.id, anchor?.old?.number, anchor?.new?.number]);
              return <SplitScrollBlock key={key} offsetKey={key} offsets={loader.scrollOffsets} enabled={!wrap} label={`${label} · Hunk ${index + 1}`}>{renderHunk(hunk, index)}</SplitScrollBlock>;
            })
            : <SplitScrollBlock offsetKey={JSON.stringify([file.id, section.id])} offsets={loader.scrollOffsets} enabled={!wrap} label={label}>{section.hunks.map(renderHunk)}</SplitScrollBlock>}
        </>;
        return side ? <div key={section.id}>{content}</div> : <details open key={section.id} className="structured-declaration">
          <summary>{section.old_context && section.new_context && section.old_context !== section.new_context
            ? `${section.old_context} → ${section.new_context}`
            : section.new_context || section.old_context || "Changes"}</summary>
          {content}
        </details>;
      })}
    </>}
  </details>;
}

// Server nodes retain their Markdown editors, draft keys and upload listeners.
// A placeholder restores ownership before React tears down an annotation row.
function ServerNode({ node, className = "structured-inline-thread" }: { node: HTMLElement; className?: string }) {
  const mount = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const placeholder = document.createElement("span"); node.before(placeholder);
    mount.current!.append(node);
    return () => { placeholder.replaceWith(node); };
  }, [node]);
  return <div className={className} ref={mount} />;
}

function sortReplies(list: Element | null) {
  if (!list) return;
  const items = [...list.children].sort((a, b) => Number(a.querySelector(".discussion-comment")?.id.replace("comment-", "")) - Number(b.querySelector(".discussion-comment")?.id.replace("comment-", "")));
  list.append(...items);
}

type Progress = Record<string, { viewed: boolean; discussions: number | string }>;
type IndexedFile = { file: File; page: number };
function pathOf(file: File) { return file.new_path || file.old_path; }
function dirty(node: Element | null) {
  return !!node && [...node.querySelectorAll<HTMLTextAreaElement>("textarea")].some(field => field.value.trim() || field.dataset.imageUploadPending === "true");
}
function scrollTarget(node: HTMLElement) {
  for (let parent = node.parentElement; parent; parent = parent.parentElement) if (parent instanceof HTMLDetailsElement) parent.open = true;
  node.scrollIntoView({ block: "start" });
}

function directoryCanScroll(target: EventTarget | null, deltaY: number) {
  if (!(target instanceof Element)) return false;
  const list = target.closest(".workspace-files nav");
  if (!list || list.scrollHeight <= list.clientHeight) return false;
  return deltaY < 0 ? list.scrollTop > 0 : list.scrollTop + list.clientHeight < list.scrollHeight;
}

// Each navigation owns one request, even when the same file is chosen twice.
// A file can stay mounted after the reader takes over without owning the scroll.
class FileRequest extends AbortController {
  focused = false;
  constructor(readonly id: string, readonly kind: "file" | "restore" | "change" | "change-error") { super(); }
}

class FileViewport {
  nodes = new Map<string, HTMLElement>();
  files: IndexedFile[] = [];
  active = "";
  private frame?: number;
  private toolbar?: HTMLElement;

  constructor(public request?: FileRequest) {}

  follow(request: FileRequest) {
    this.request?.abort();
    this.request = request;
    this.listenForInput(request);
    this.highlight(request.id);
    this.schedule();
  }

  release = () => {
    if (!this.request) return;
    this.request.abort();
    this.request = undefined;
    this.schedule();
  };

  // Update only the two affected links. Scrolling across a file boundary
  // should not reconcile the entire directory and all its placeholders.
  private highlight(id: string) {
    if (id !== this.active) document.getElementById(`diff-link-${this.active}`)?.removeAttribute("aria-current");
    this.active = id;
    const link = document.getElementById(`diff-link-${id}`);
    if (link && !link.hasAttribute("aria-current")) link.setAttribute("aria-current", "location");
  }

  private align(request: FileRequest, toolbarHeight: number) {
    const file = this.nodes.get(request.id);
    const body = file?.querySelector(".structured-file-body[data-ready]");
    if (!file || !body) return;
    const error = body.querySelector<HTMLElement>(':scope > [role="alert"]');
    if (request.kind === "restore" && location.hash !== `#${file.id}` && !error) {
      const params = new URL(location.href).searchParams;
      if (params.has("code") || file.querySelector(".structured-inline-composer")) return;
      if (params.has("discussion")) {
        const thread = document.getElementById(`discussion-${params.get("discussion")}`);
        if (thread && file.contains(thread)) {
          const comment = document.getElementById(`comment-${params.get("comment")}`);
          scrollTarget(comment && thread.contains(comment) ? comment : thread);
          return;
        }
      }
    }
    // The sticky toolbar moves to top: 0 on the first jump. The browser
    // clamps the scroll naturally for short files at the end of the page.
    const delta = file.getBoundingClientRect().top - toolbarHeight - 8;
    if (Math.abs(delta) > 1) window.scrollBy(0, delta);
    if (!request.focused) {
      request.focused = true;
      (error ?? file.querySelector<HTMLElement>("[data-source-line]") ?? file.querySelector<HTMLElement>(".workspace-file-header"))?.focus({ preventScroll: true });
    }
  }

  private trackReadingPosition(line: number) {
    // Find the first file still readable below the toolbar. In the gap
    // between articles the preceding file has already left the reading area.
    let low = 0, high = this.files.length;
    while (low < high) {
      const mid = (low + high) >>> 1;
      const node = this.nodes.get(this.files[mid].file.id);
      if (node && node.getBoundingClientRect().bottom <= line) low = mid + 1;
      else high = mid;
    }
    this.highlight(this.files[Math.min(low, this.files.length - 1)]?.file.id ?? "");
  }

  schedule = () => {
    if (this.frame !== undefined || !this.toolbar) return;
    this.frame = requestAnimationFrame(() => {
      this.frame = undefined;
      const toolbar = this.toolbar!.getBoundingClientRect();
      const request = this.request;
      if (!request) this.trackReadingPosition(toolbar.bottom + 8);
      else {
        this.highlight(request.id);
        if (request.kind !== "change") this.align(request, toolbar.height);
      }
    });
  };

  private listenForInput(request: FileRequest) {
    const options = { signal: request.signal, capture: true, passive: true };
    const scroll = (target: EventTarget | null, deltaY: number) => {
      if (deltaY && !directoryCanScroll(target, deltaY)) this.release();
    };
    window.addEventListener("wheel", event => scroll(event.target, event.deltaY), options);
    let touchY: number | undefined;
    window.addEventListener("touchstart", event => { touchY = event.touches[0]?.clientY; }, options);
    window.addEventListener("touchmove", event => {
      const y = event.touches[0]?.clientY;
      if (touchY !== undefined && y !== undefined) scroll(event.target, touchY - y);
      touchY = y;
    }, options);
    window.addEventListener("pointerdown", event => {
      if (event.clientX >= document.documentElement.clientWidth || event.button === 1 ||
          request.kind === "restore" && location.hash !== `#diff-file-${request.id}`) this.release();
    }, options);
    window.addEventListener("keydown", event => {
      if (["Tab", "ArrowUp", "ArrowDown", "PageUp", "PageDown", "Home", "End", " "].includes(event.key)) this.release();
    }, options);
    window.addEventListener("popstate", this.release, options);
    window.addEventListener("pagehide", this.release, options);
    window.addEventListener("load", this.schedule, { signal: request.signal });
    document.addEventListener("moonhub:navigated", this.schedule, options);
  }

  observe(toolbar: HTMLElement, column: HTMLElement, host: HTMLElement) {
    this.toolbar = toolbar;
    // The browser scrolls on Tab before newly visible placeholders are
    // replaced. Only protect that focus from layout shifts until more input.
    const events = new AbortController();
    const options = { signal: events.signal, passive: true, capture: true };
    let tabbing = false;
    let tabTarget: HTMLElement | undefined;
    const stop = () => { tabbing = false; tabTarget = undefined; };
    window.addEventListener("keydown", event => { stop(); tabbing = event.key === "Tab"; }, options);
    window.addEventListener("keyup", () => { tabbing = false; }, options);
    for (const type of ["pointerdown", "touchstart", "wheel"]) window.addEventListener(type, stop, options);
    column.addEventListener("focusout", () => { tabTarget = undefined; }, options);
    column.addEventListener("focusin", event => {
      if (tabbing && event.target instanceof HTMLElement) tabTarget = event.target;
    }, options);
    const measure = () => {
      host.style.setProperty("--workspace-toolbar-height", `${toolbar.offsetHeight}px`);
      if (!this.request && tabTarget && tabTarget === document.activeElement) {
        const bounds = tabTarget.getBoundingClientRect();
        if (bounds.top < toolbar.getBoundingClientRect().bottom || bounds.bottom > innerHeight) {
          tabTarget.scrollIntoView({ block: "center" });
        }
      }
      this.schedule();
    };
    measure();
    const observer = new ResizeObserver(measure);
    observer.observe(toolbar, { box: "border-box" });
    observer.observe(column);
    if (this.request) this.listenForInput(this.request);
    window.addEventListener("scroll", () => { if (!this.request) this.schedule(); }, { signal: events.signal, passive: true });
    window.addEventListener("resize", this.schedule, { signal: events.signal });
    return () => {
      events.abort();
      observer.disconnect();
      this.request?.abort();
      if (this.frame !== undefined) cancelAnimationFrame(this.frame);
      this.frame = undefined;
      this.toolbar = undefined;
    };
  }
}

// Navigation waits for the requested document's committed DOM, including files
// remounted from cache. A frame delay alone can skip virtualized destinations.
function waitForFile(host: HTMLElement, id: string, request: Promise<FileResult | undefined>, signal: AbortSignal, isCurrent: () => boolean): Promise<boolean> {
  return new Promise((resolve, reject) => {
    let fetched = false, settled = false;
    let documentId: string | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const mounted = () => {
      const node = host.querySelector<HTMLElement>(`#diff-file-${id}`);
      return fetched && !!node && (!documentId || node.querySelector<HTMLElement>(".structured-file-body")?.dataset.documentId === documentId);
    };
    const cleanup = () => { settled = true; observer.disconnect(); clearTimeout(timer); signal.removeEventListener("abort", abort); };
    const abort = () => { cleanup(); reject(signal.reason); };
    const check = () => { const current = isCurrent(); if (!current || mounted()) { cleanup(); resolve(current); } };
    const observer = new MutationObserver(check);
    observer.observe(host, { childList: true, subtree: true, attributes: true, attributeFilter: ["data-document-id", "data-context-lines"] });
    signal.addEventListener("abort", abort, { once: true });
    // Context changes release the wait even if the old fetch is still pending.
    // Its completion remains handled and may populate the successful body cache.
    request.then(result => {
      if (settled) return;
      fetched = true; documentId = result?.document_id; check();
      if (!settled) timer = setTimeout(() => { cleanup(); reject(new Error("The file did not finish rendering. Retry navigation.")); }, 5000);
    }, error => { if (!settled) { const current = isCurrent(); cleanup(); if (current) reject(error); else resolve(false); } });
    if (signal.aborted) abort(); else check();
  });
}

function reviewedFileURL(repo: string | undefined, manifest: Manifest, file: File) {
  if (!repo || file.path_error || file.old_mode === "160000" || file.new_mode === "160000") return;
  const deleted = file.status === "D";
  const path = deleted ? file.old_path : file.new_path;
  const segments = path.split("/");
  if (path.includes("\\") || segments.some(part => !part || part === "." || part === "..")) return;
  const sha = deleted ? manifest.base_sha : manifest.head_sha;
  return `${repo}/blob/${sha}/${segments.map(encodeURIComponent).join("/")}`;
}

function fileURL(host: HTMLElement, options: Options, item: IndexedFile) {
  const url = optionsURL(host.dataset.pageUrl!, options);
  url.searchParams.set("page", String(item.page)); url.searchParams.set("file_id", item.file.id);
  url.hash = `diff-file-${item.file.id}`;
  return url;
}

function FileTree({ files, link, jump, progress, ciCounts }: { files: IndexedFile[]; link: (item: IndexedFile) => string; jump: (item: IndexedFile) => void; progress: Progress; ciCounts: Map<string, { errors: number; warnings: number; total: number }> }) {
  type Folder = { name: string; children: (Folder | IndexedFile)[] };
  const interfaces: Folder = { name: "Interfaces", children: [] };
  const other: Folder = { name: "Other files", children: [] };
  for (const item of files) {
    const path = pathOf(item.file);
    let parent = path.endsWith(".mbti") ? interfaces : other;
    // A directory occupies a contiguous run in the server's path order.
    // Append files and directories in the same sequence as the code panels.
    for (const name of path.split("/").slice(0, -1)) {
      const last = parent.children.at(-1);
      if (last && "children" in last && last.name === name) {
        parent = last;
      } else {
        const folder: Folder = { name, children: [] };
        parent.children.push(folder);
        parent = folder;
      }
    }
    parent.children.push(item);
  }
  const render = (dir: Folder): ReactNode => <ul>
    {dir.children.map(item => "children" in item
      ? <li key={item.name}><details open className="workspace-directory"><summary>{item.name}/</summary>{render(item)}</details></li>
      : <li key={item.file.id}><a href={link(item)} id={`diff-link-${item.file.id}`} title={item.file.old_path !== item.file.new_path ? `${item.file.old_path} → ${item.file.new_path}` : pathOf(item.file)} onClick={event => {
      if (event.button || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
      event.preventDefault(); jump(item);
    }}><span className={`workspace-file-status status-${item.file.status[0]}`}>{item.file.status[0]}</span><span className="workspace-tree-path">{pathOf(item.file).split("/").at(-1)}</span>{(() => { const ci = ciCounts.get(item.file.id); return ci && ci.total > 0 ? <small className="workspace-ci-badge" data-ci-severity={ci.errors > 0 ? "error" : ci.warnings > 0 ? "warning" : "notice"} aria-label={`${ci.total} CI diagnostics`}>{ci.total}</small> : null; })()}{progress[item.file.id]?.viewed && <span aria-label="Viewed">✓</span>}{Number(progress[item.file.id]?.discussions) > 0 && <small aria-label={`${progress[item.file.id].discussions} discussions`}>{progress[item.file.id].discussions}</small>}</a></li>)}
  </ul>;
  return <nav aria-label="Changed files">
    {[interfaces, other].filter(group => group.children.length).map(group =>
      <div key={group.name}><h3 className="workspace-file-group">{group.name}</h3>{render(group)}</div>)}
  </nav>;
}

// Restored drafts have a directory target and selection but no navigation signal.
type FileTarget = { id: string; signal?: AbortSignal };

function VirtualFile({ item, loader, initial, unified, wrap, select, threads, annotations, repoUrl, selection, composer, notice, progress, viewed, viewedError, viewport, request, context, setContext, onSettled, jump, link, sourceURL, retryStats, belowPending }: {
  sourceURL?: string;
  belowPending?: boolean;
  retryStats: (item: IndexedFile) => Promise<void>; item: IndexedFile; loader: Loader; initial?: FileResult; unified: boolean; wrap: boolean;
  select: (result: FileResult, hunk: Hunk, side: "old" | "new", number: number, extend: boolean) => void;
  threads: Thread[]; annotations: CiAnnotation[]; repoUrl?: string; selection?: Selection; composer?: HTMLDivElement; notice: string;
  progress: Progress; viewed?: (item: IndexedFile, state: boolean) => Promise<void>; viewedError?: string; viewport: FileViewport; request?: FileTarget;
  context: number; setContext: (context: number) => void;
  onSettled: (id: string, loaded: boolean, ignoredOnly: boolean) => void; jump: (item: IndexedFile) => void; link: string;
}) {
  const file = item.file;
  // Subscribe here so cancellation only re-renders the destination.
  const signal = request?.signal;
  const navigation = useSyncExternalStore(
    useCallback((notify: () => void) => {
      signal?.addEventListener("abort", notify);
      return () => signal?.removeEventListener("abort", notify);
    }, [signal]),
    () => signal?.aborted ? undefined : signal,
  );
  const [near, setNear] = useState(!!initial);
  const [open, setOpen] = useState(!progress[file.id]?.viewed || !!request);
  const [pinned, setPinned] = useState(false);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState("");
  const [height, setHeight] = useState(360);
  const node = useRef<HTMLElement>(null);
  const header = useRef<HTMLElement>(null);
  const body = useRef<HTMLDivElement>(null);
  const viewedValue = !!progress[file.id]?.viewed;
  const selected = selection?.file === file.id;
  const mounted = open && (near || !!navigation || pinned || selected);
  useLayoutEffect(() => {
    const current = node.current!; viewport.nodes.set(file.id, current);
    const observer = new IntersectionObserver(entries => { for (const entry of entries) setNear(entry.isIntersecting); }, { rootMargin: "650px" });
    observer.observe(current);
    return () => { observer.disconnect(); viewport.nodes.delete(file.id); };
  }, [file.id, viewport]);
  useLayoutEffect(() => { if (request) setOpen(true); }, [request]);
  const measureBody = useCallback(() => {
    const element = body.current;
    if (!element?.querySelector(":scope > .structured-file-body[data-ready]")) return;
    const measured = element.getBoundingClientRect().height;
    if (measured > 0) setHeight(previous => Math.abs(previous - measured) > 0.01 ? measured : previous);
  }, []);
  useLayoutEffect(() => {
    const element = body.current;
    const heading = header.current;
    if (!mounted || !element || !heading) return;
    const measureHeader = () => element.style.setProperty("--workspace-file-header-height", `${heading.offsetHeight}px`);
    measureHeader();
    measureBody();
    const observer = new ResizeObserver(entries => {
      for (const entry of entries) {
        if (entry.target === heading) measureHeader();
        else if (entry.target === element) measureBody();
      }
      viewport.schedule();
    });
    observer.observe(heading, { box: "border-box" });
    observer.observe(element);
    observer.observe(node.current!, { box: "border-box" });
    return () => observer.disconnect();
  }, [mounted, viewport, measureBody]);
  useEffect(() => {
    const current = node.current!;
    const update = () => setPinned(dirty(current) || current.contains(document.activeElement));
    current.addEventListener("input", update); current.addEventListener("focusin", update); current.addEventListener("focusout", update);
    // Upload completion can happen without a text input event.
    const observer = new MutationObserver(update); observer.observe(current, { attributes: true, subtree: true, attributeFilter: ["data-image-upload-pending"] });
    return () => { current.removeEventListener("input", update); current.removeEventListener("focusin", update); current.removeEventListener("focusout", update); observer.disconnect(); };
  }, []);
  const setViewed = async () => {
    if (!viewed || saving) return;
    const wasOpen = open; const next = !viewedValue;
    if (next && !dirty(node.current)) setOpen(false);
    setSaving(true); setError("");
    try { await viewed(item, next); }
    catch { setOpen(wasOpen); }
    finally { setSaving(false); }
  };
  return <article className={`structured-file${viewedValue ? " is-viewed" : ""}${belowPending ? " is-below-pending" : ""}`} id={`diff-file-${file.id}`} ref={node} data-file-id={file.id} data-context-lines={context}>
    <header ref={header} className="workspace-file-header" data-change={file.path_error || file.stats_status === "binary" || file.status.startsWith("R") || (file.status === "A" || file.status === "D") && file.additions === 0 && file.deletions === 0 ? "" : undefined} tabIndex={-1}>
      <button type="button" className="workspace-collapse" aria-expanded={open} aria-label={`${open ? "Collapse" : "Expand"} ${pathOf(file)}`} onClick={() => { if (!dirty(node.current)) setOpen(value => !value); else setError("Send or discard this draft before collapsing the file."); }}>{open ? "▾" : "▸"}</button>
      <span className={`workspace-file-status status-${file.status[0]}`} title={file.status}>{file.status[0]}</span>
      <a className="workspace-file-path" href={link} onClick={event => { if (!event.button && !event.metaKey && !event.ctrlKey && !event.shiftKey && !event.altKey) { event.preventDefault(); jump(item); } }}>{file.old_path && file.new_path && file.old_path !== file.new_path ? `${file.old_path} → ${file.new_path}` : pathOf(file)}</a>
      <span className="workspace-stats" title="Raw text changes; independent of semantic filters">{file.stats_status === "text" ? <><span className="additions">+{file.additions}</span> <span className="deletions">−{file.deletions}</span></> : file.stats_status === "binary" ? "Binary" : "Stats unavailable"}</span>
      {file.stats_status === "unavailable" && <button type="button" onClick={() => { void retryStats(item); }}>Retry statistics</button>}
      <button type="button" className="workspace-copy" aria-label={`Copy path ${pathOf(file)}`} onClick={() => { void navigator.clipboard?.writeText(pathOf(file)).then(() => setError("Path copied.")).catch(() => setError("Unable to copy path.")); }}>Copy path</button>
      {viewed && <label className="workspace-viewed"><input type="checkbox" checked={viewedValue} disabled={saving} onChange={() => { void setViewed(); }} />Viewed</label>}
      <details className="workspace-file-menu" data-dismissable=""><summary aria-label={`File actions ${pathOf(file)}`}>•••</summary><div>
        {sourceURL && <a href={sourceURL} target="_blank" rel="noopener noreferrer" onClick={event => { event.currentTarget.closest("details")!.open = false; }}>View file</a>}
        <a href={link}>Open file link</a>
        <button type="button" onClick={() => { void navigator.clipboard?.writeText(new URL(link, location.href).href); }}>Copy file link</button></div></details>
    </header>
    {error && <p role="status" className="workspace-file-notice">{error}</p>}
    {viewedError && <p role="status" className="workspace-file-notice">{viewedError}</p>}
    {open && <div ref={body} style={(mounted ? { "--workspace-file-height": `${height}px` } : { height: `${height}px` }) as CSSProperties} className={mounted ? "workspace-file-content" : "workspace-file-placeholder"} aria-label={mounted ? undefined : `Unloaded changes for ${pathOf(file)}`}>
      {mounted && <FileView navigation={navigation} file={file} loader={loader} initial={initial} unified={unified} wrap={wrap} select={select} threads={threads.filter(t => t.path === (t.side === "old" ? file.old_path : file.new_path))} annotations={annotations} repoUrl={repoUrl} selection={selection} composer={composer} notice={notice} page={item.page} context={context} setContext={setContext} onSettled={(loaded, ignoredOnly) => { measureBody(); onSettled(file.id, loaded, ignoredOnly); }} />}
    </div>}
  </article>;
}

type FilterState = {
  status: string;
  hideViewed: boolean;
  hideDocs: boolean;
  hideGenerated: boolean;
  hideIgnoredOnly: boolean;
};

function FileFilters({
  filters,
  canHide,
  semanticMode,
  counts,
  change,
}: {
  filters: FilterState;
  canHide: boolean;
  semanticMode: boolean;
  counts: { docs: number; generated: number; ignoredOnly: number };
  change: (next: FilterState) => void;
}) {
  const [open, setOpen] = useState(false);
  const container = useRef<HTMLDivElement>(null);
  const trigger = useRef<HTMLButtonElement>(null);
  const choices = [["", "All statuses"], ["A", "Added"], ["M", "Modified"], ["D", "Deleted"], ["R", "Renamed"], ["T", "Type changed"]];
  const { status, hideViewed, hideDocs, hideGenerated, hideIgnoredOnly } = filters;
  const count = Number(!!status) + Number(hideViewed) + Number(hideDocs) + Number(hideGenerated) + Number(semanticMode && hideIgnoredOnly);
  const close = () => { setOpen(false); trigger.current?.focus(); };
  useEffect(() => {
    if (!open) return;
    container.current?.querySelector<HTMLInputElement>('input:checked')?.focus();
    const dismiss = (event: PointerEvent) => { if (!container.current?.contains(event.target as Node)) close(); };
    const keyboard = (event: KeyboardEvent) => { if (event.key === "Escape") { event.preventDefault(); event.stopPropagation(); close(); } };
    document.addEventListener("pointerdown", dismiss);
    document.addEventListener("keydown", keyboard, true);
    return () => { document.removeEventListener("pointerdown", dismiss); document.removeEventListener("keydown", keyboard, true); };
  }, [open]);
  const title = [
    choices.find(([value]) => value === status)?.[1],
    hideViewed ? "Hide viewed" : "",
    hideDocs ? "Hide docs" : "",
    hideGenerated ? "Hide generated" : "",
    semanticMode && hideIgnoredOnly ? "Hide filtered-only" : "",
  ].filter(Boolean).join(" · ");
  return <div className="workspace-filter" ref={container}>
    <button type="button" className="workspace-filter-trigger secondary-button" ref={trigger} aria-label={`File filters${count ? ` (${count} active)` : ""}`} aria-expanded={open} aria-haspopup="dialog" title={title} data-active={count > 0 || undefined} onClick={() => setOpen(value => !value)}><span className="ui-icon" data-icon="filter" aria-hidden="true" />{count > 0 && <span>{count}</span>}</button>
    {open && <div className="workspace-filter-popup" role="dialog" aria-label="File filters">
      <fieldset><legend>File status</legend>{choices.map(([value, label]) => <label key={value}><input type="radio" name="workspace-file-status" checked={status === value} onChange={() => change({ ...filters, status: value })} />{label}</label>)}</fieldset>
      {canHide && <label className="workspace-hide-viewed"><input type="checkbox" checked={hideViewed} onChange={event => change({ ...filters, hideViewed: event.target.checked })} />Hide viewed</label>}
      <fieldset className="workspace-noise-filters">
        <legend>Noise reduction</legend>
        <label><input type="checkbox" checked={hideDocs} onChange={event => change({ ...filters, hideDocs: event.target.checked })} />Hide docs{counts.docs > 0 && <span className="workspace-filter-count">{counts.docs}</span>}</label>
        <label><input type="checkbox" checked={hideGenerated} onChange={event => change({ ...filters, hideGenerated: event.target.checked })} />Hide generated &amp; lockfiles{counts.generated > 0 && <span className="workspace-filter-count">{counts.generated}</span>}</label>
        <label><input type="checkbox" checked={semanticMode && hideIgnoredOnly} disabled={!semanticMode} onChange={event => change({ ...filters, hideIgnoredOnly: event.target.checked })} />Hide filtered-only files{semanticMode && counts.ignoredOnly > 0 && <span className="workspace-filter-count">{counts.ignoredOnly}</span>}</label>
      </fieldset>
      <button type="button" className="text-button" onClick={() => change({ status: "", hideViewed: false, hideDocs: false, hideGenerated: false, hideIgnoredOnly: false })}>Reset filters</button>
    </div>}
  </div>;
}

function StructuredDiff({ host, manifest, initial, initialOptions }: { host: HTMLElement; manifest: Manifest; initial?: FileResult; initialOptions: Options }) {
  const [files, setFiles] = useState<IndexedFile[]>(manifest.files.map(file => ({ file, page: manifest.page })));
  const [progress, setProgress] = useState<Progress>(() => JSON.parse(host.dataset.progress || "{}"));
  const [ciAnnotations] = useState<CiAnnotation[]>(() => {
    try { return JSON.parse(host.dataset.ciAnnotations || "[]"); }
    catch { return []; }
  });
  const [savingViewed, setSavingViewed] = useState(new Set<string>());
  const [viewedErrors, setViewedErrors] = useState(new Map<string, { path: string; message: string }>());
  const [complete, setComplete] = useState(!manifest.has_more && manifest.page === 1);
  const [indexError, setIndexError] = useState("");
  const [indexAttempt, setIndexAttempt] = useState(0);
  const [options, setOptions] = useState(initialOptions);
  const [contexts, setContexts] = useState(new Map<string, number>());
  const contextsRef = useRef(contexts);
  useLayoutEffect(() => { contextsRef.current = contexts; }, [contexts]);
  const contextFor = (id: string) => contextsRef.current.get(id) ?? initialOptions.context_lines ?? defaultContextLines();
  const [unified, setUnified] = useState(() => narrowDiff.matches);
  const [wrap, setWrap] = useState(true);
  const [query, setQuery] = useState("");
  const [status, setStatus] = useState("");
  const [hideViewed, setHideViewed] = useState(false);
  const [hideDocs, setHideDocs] = useState(false);
  const [hideGenerated, setHideGenerated] = useState(false);
  const [hideIgnoredOnly, setHideIgnoredOnly] = useState(false);
  const [ignoredOnlyIds, setIgnoredOnlyIds] = useState(() => new Set<string>());
  const [drawer, setDrawer] = useState(false);
  const [viewport] = useState(() => {
    const id = new URL(location.href).searchParams.get("file_id");
    return new FileViewport(id ? new FileRequest(id, "restore") : undefined);
  });
  const [initialRevealDone, setInitialRevealDone] = useState(() => Boolean(viewport.request));
  const initialRevealDoneRef = useRef(initialRevealDone);
  initialRevealDoneRef.current = initialRevealDone;
  const [settledIds, setSettledIds] = useState(() => new Set<string>(initial ? [initial.file.id] : []));
  const [target, setTarget] = useState<FileTarget | undefined>(viewport.request);
  const [notice, setNotice] = useState("");
  const [loader, setLoader] = useState<Loader>();
  const [selection, setSelection] = useState<Selection>();
  const [composerOpen, setComposerOpen] = useState(false);
  const [composer] = useState(() => document.querySelector<HTMLDivElement>("#inline-composer") ?? undefined);
  const [threads, setThreads] = useState<Thread[]>([]);
  const [comparisonControls] = useState(() => [...document.querySelectorAll<HTMLFormElement>(".mr-comparison-form")]);
  const [navigationBusy, setNavigationBusy] = useState(false);
  const personalChanges = useRef(new Set<string>());
  const filePages = useRef(new Map<string, number>());
  const columnRef = useRef<HTMLDivElement>(null);
  const toolbarRef = useRef<HTMLDivElement>(null);
  const treeRef = useRef<HTMLElement>(null);
  const drawerButton = useRef<HTMLButtonElement>(null);
  const fragmentController = useRef<AbortController | null>(null);
  const indexController = useRef<AbortController | null>(null);
  const discussionLoaded = useRef(new Set<string>());
  const discussionRequests = useRef(new Set<string>());
  const changeTarget = useRef<{ file: string; position: number } | null>(null);
  for (const item of files) filePages.current.set(item.file.id, item.page);
  const ordered = useMemo(() => [...files].sort((a, b) => a.page - b.page), [files]);
  const noiseByFile = useMemo(() => {
    const map = new Map<string, "doc" | "generated">();
    let docs = 0, generated = 0;
    for (const { file } of ordered) {
      const kind = classifyDiffNoise(file.old_path, file.new_path);
      if (kind === "doc") { map.set(file.id, kind); docs++; }
      else if (kind === "generated") { map.set(file.id, kind); generated++; }
    }
    return { map, docs, generated };
  }, [ordered]);
  const semanticMode = options.mode !== "line";
  const effectiveHideIgnored = semanticMode && hideIgnoredOnly;
  const lowerQuery = query.toLocaleLowerCase();
  const baseMatching = ordered.filter(({ file }) =>
    (!hideViewed || !progress[file.id]?.viewed) &&
    (!status || file.status.startsWith(status)) &&
    (file.old_path + "\n" + file.new_path).toLocaleLowerCase().includes(lowerQuery));
  const matching = baseMatching.filter(({ file }) => {
    const kind = noiseByFile.map.get(file.id);
    if (hideDocs && kind === "doc") return false;
    if (hideGenerated && kind === "generated") return false;
    if (effectiveHideIgnored && ignoredOnlyIds.has(file.id)) return false;
    return true;
  });
  const noiseHiddenCount = baseMatching.length - matching.length;
  const matchingIds = new Set(matching.map(({ file }) => file.id));
  const ciCounts = useMemo(() => {
    const counts = new Map<string, { errors: number; warnings: number; total: number }>();
    if (!ciAnnotations.length) return counts;
    for (const item of ordered) {
      let errors = 0, warnings = 0, total = 0;
      for (const annotation of ciAnnotations) {
        if (ciAnnotationMatchesFile(annotation, item.file)) {
          total++;
          if (annotation.severity === "error") errors++;
          else if (annotation.severity === "warning") warnings++;
        }
      }
      if (total > 0) counts.set(item.file.id, { errors, warnings, total });
    }
    return counts;
  }, [ordered, ciAnnotations]);
  const currentMatchingIds = useRef(matchingIds);
  const absorbThreads = () => {
    const found: Thread[] = [];
    for (const node of document.querySelectorAll<HTMLElement>("[data-discussion-anchor]")) {
      try {
        const anchor = JSON.parse(node.dataset.anchor!);
        if (anchor.base_sha !== manifest.base_sha || anchor.head_sha !== manifest.head_sha) continue;
        node.setAttribute("data-mounted-thread", "");
        found.push({ id: node.id, path: anchor.side === "old" ? anchor.old_path : anchor.new_path, side: anchor.side, start: Number(anchor.start_line), end: Number(anchor.end_line), context: anchor.context, node });
      } catch { /* Saved contexts remain in their SSR entry. */ }
    }
    found.sort((a, b) => Number(a.id.slice(11)) - Number(b.id.slice(11)));
    setThreads(previous => previous.length === found.length && previous.every((thread, i) => thread.node === found[i].node) ? previous : found);
  };
  useEffect(() => {
    const controller = new AbortController(); indexController.current = controller;
    setIndexError("");
    void (async () => {
      for (let page = 1; !controller.signal.aborted; page++) {
        if (page === manifest.page) {
          if (!manifest.has_more) break;
          continue;
        }
        const url = new URL(host.dataset.endpoint!, location.href); url.pathname += "/files"; url.searchParams.set("page", String(page));
        const response = await fetch(url, { signal: controller.signal, cache: "no-store" });
        if (!response.ok) throw new Error(`Unable to load file directory, page ${page}.`);
        const data: { manifest: Manifest; progress?: Progress } = await response.json();
        if (controller.signal.aborted) return;
        if (data.manifest.protocol !== diffProtocolVersion() || data.manifest.comparison_id !== manifest.comparison_id || data.manifest.page !== page) throw new Error("Comparison changed. Refresh this page.");
        setFiles(previous => [...previous.filter(item => item.page !== page), ...data.manifest.files.map(file => ({ file, page }))]);
        setProgress(previous => {
          const next = { ...previous };
          for (const [id, state] of Object.entries(data.progress ?? {})) if (!personalChanges.current.has(id)) next[id] = state;
          return next;
        });
        if (!data.manifest.has_more) break;
      }
      if (!controller.signal.aborted) setComplete(true);
    })().catch(error => { if (!controller.signal.aborted) setIndexError(error.message); });
    return () => controller.abort();
  }, [host, manifest, indexAttempt]);
  useEffect(() => {
    const next = new Loader(host.dataset.endpoint!, manifest, options); setLoader(next);
    changeTarget.current = null;
    return () => next.dispose();
  }, [host, manifest, options]);
  useLayoutEffect(() => viewport.observe(toolbarRef.current!, columnRef.current!, host), [viewport, host]);
  useEffect(() => {
    if (!drawer) return;
    const previous = document.activeElement;
    treeRef.current?.querySelector<HTMLInputElement>('input[type="search"]')?.focus();
    const key = (event: KeyboardEvent) => {
      if (event.key === "Escape") { event.preventDefault(); setDrawer(false); }
      if (event.key === "Tab") {
        const controls = [...(treeRef.current?.querySelectorAll<HTMLElement>('button,input,select,a[href],summary') ?? [])].filter(node => node.getClientRects().length);
        const first = controls[0], last = controls.at(-1);
        if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
        else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
      }
    };
    document.addEventListener("keydown", key);
    return () => { document.removeEventListener("keydown", key); (previous instanceof HTMLElement ? previous : drawerButton.current)?.focus({ preventScroll: true }); };
  }, [drawer]);
  useEffect(() => {
    const controller = new AbortController(); fragmentController.current = controller;
    return () => controller.abort();
  }, []);
  useEffect(() => {
    absorbThreads();
    const form = composer?.querySelector<HTMLFormElement>("[data-inline-form]");
    if (!form) return;
    const saved = (name: string) => (form.elements.namedItem(name) as HTMLInputElement | null)?.value ?? "";
    if ((saved("body").trim() || composer?.hasAttribute("data-inline-recovery")) && saved("document_id") && saved("file_id")) {
      setComposerOpen(true);
      viewport.release();
      setTarget({ id: saved("file_id") });
      setSelection({ document: saved("document_id"), file: saved("file_id"), hunk: saved("hunk_id"), side: saved("side") === "old" ? "old" : "new", start: Number(saved("start_line")), end: Number(saved("end_line")) });
    }
    const cancel = form.querySelector<HTMLButtonElement>("[data-inline-cancel]");
    const discard = form.querySelector<HTMLButtonElement>("[data-inline-discard]");
    if (cancel) cancel.hidden = false; if (discard) discard.hidden = false;
    const close = () => {
      form.closest("table")?.querySelector<HTMLElement>(`[data-source-side="${CSS.escape(saved("side"))}"][data-source-line="${CSS.escape(saved("end_line"))}"]`)?.focus({ preventScroll: true });
      if (composer) { composer.hidden = true; composer.dataset.inlineDismissed = "true"; }
      setComposerOpen(false);
    };
    const clear = () => {
      const body = form.elements.namedItem("body") as HTMLTextAreaElement | null;
      if (body?.dataset.imageUploadPending === "true") { body.dispatchEvent(new Event("markdown-upload-blocked")); return; }
      for (const name of ["body", "path", "side", "start_line", "end_line", "document_id", "file_id", "hunk_id", "diff_page", "mode", "ignore_comments", "ignore_tests", "context_lines"]) {
        const input = form.elements.namedItem(name) as HTMLInputElement | HTMLTextAreaElement | null; if (input) input.value = "";
      }
      form.querySelector(".draft-notice")?.remove();
      (body ?? form).dispatchEvent(new Event("input", { bubbles: true })); setSelection(undefined); setNotice(""); close();
    };
    cancel?.addEventListener("click", close); discard?.addEventListener("click", clear);
    return () => { cancel?.removeEventListener("click", close); discard?.removeEventListener("click", clear); };
  }, [host, composer, viewport]);
  const loadDiscussions = async (id: string) => {
    if (!host.dataset.viewedUrl || discussionLoaded.current.has(id) || discussionRequests.current.has(id)) return;
    discussionRequests.current.add(id);
    try {
      let cursor = "";
      do {
        const url = new URL(host.dataset.endpoint!, location.href); url.pathname += "/discussions";
        url.searchParams.set("file_id", id); url.searchParams.set("page", String(filePages.current.get(id) ?? manifest.page)); if (cursor) url.searchParams.set("after", cursor);
        const response = await fetch(url, { cache: "no-store", signal: indexController.current?.signal });
        if (!response.ok) throw new Error("Unable to load discussions. Retry discussions.");
        const fragment = document.createElement("template"); fragment.innerHTML = await response.text();
        const page = fragment.content.querySelector<HTMLElement>("[data-discussion-page]");
        if (page?.dataset.comparison !== manifest.comparison_id) throw new Error("Discussion comparison changed.");
        cursor = page.dataset.next ?? "";
        const storage = host.closest(".mr-main")?.querySelector(".inline-discussions");
        for (const thread of page.querySelectorAll<HTMLElement>("[data-discussion-anchor]")) {
          const existing = document.getElementById(thread.id);
          if (!existing) storage?.append(thread);
          else {
            const replies = existing.querySelector(".discussion-replies");
            for (const reply of thread.querySelectorAll<HTMLElement>(".discussion-replies > li")) {
              const id = reply.querySelector("[id]")?.id;
              if (id && !document.getElementById(id)) replies?.append(reply);
            }
            if (replies) {
              sortReplies(replies);
              for (const summary of existing.querySelectorAll(".discussion-content > a, .discussion-content > p")) {
                if (/^View all \d+ replies$|^Showing the latest 3 replies\.$/.test(summary.textContent ?? "")) summary.remove();
              }
            }
            const more = thread.querySelector("[data-replies-more]");
            if (more && !existing.querySelector("[data-replies-more]")) existing.querySelector(".discussion-replies")?.after(more);
          }
        }
      } while (cursor);
      const storage = host.closest(".mr-main")?.querySelector(".inline-discussions");
      if (storage && fragmentController.current) { mountDraftForms(fragmentController.current.signal, storage); mountMarkdownEditors(fragmentController.current.signal, storage); }
      document.dispatchEvent(new Event("moonhub:times-added"));
      discussionLoaded.current.add(id); absorbThreads();
    } catch (error) { if (!indexController.current?.signal.aborted) setNotice(error instanceof Error ? error.message : "Unable to load discussions."); }
    finally { discussionRequests.current.delete(id); }
  };
  useEffect(() => {
    const click = (event: MouseEvent) => {
      const button = event.target instanceof Element ? event.target.closest<HTMLButtonElement>("[data-replies-more]") : null;
      if (!button || !host.contains(button)) return;
      event.preventDefault(); event.stopPropagation();
      const thread = button.closest<HTMLElement>("[data-discussion-anchor]");
      if (!thread || button.disabled) return;
      const anchor = JSON.parse(thread.dataset.anchor!);
      const item = ordered.find(({ file }) => file.old_path === anchor.old_path && file.new_path === anchor.new_path);
      if (!item) return;
      button.disabled = true;
      void (async () => {
        const url = new URL(host.dataset.endpoint!, location.href); url.pathname += "/discussions";
        url.searchParams.set("file_id", item.file.id); url.searchParams.set("page", String(item.page));
        url.searchParams.set("discussion", button.dataset.discussion!); url.searchParams.set("after", button.dataset.after!);
        const response = await fetch(url, { cache: "no-store", signal: fragmentController.current?.signal });
        if (!response.ok) throw new Error("Unable to load replies; retry.");
        const fragment = document.createElement("template"); fragment.innerHTML = await response.text();
        const page = fragment.content.querySelector<HTMLElement>("[data-discussion-page]");
        if (page?.dataset.comparison !== manifest.comparison_id) throw new Error("Discussion comparison changed.");
        const list = thread.querySelector(".discussion-replies");
        for (const reply of page.querySelectorAll<HTMLElement>(".discussion-comment")) {
          if (document.getElementById(reply.id)) continue;
          const li = document.createElement("li"); li.append(reply); list?.append(li);
        }
        sortReplies(list);
        document.dispatchEvent(new Event("moonhub:times-added"));
        if (page.dataset.next) button.dataset.after = page.dataset.next;
        else button.remove();
        if (fragmentController.current) { mountDraftForms(fragmentController.current.signal, thread); mountMarkdownEditors(fragmentController.current.signal, thread); }
      })().catch(error => setNotice(error.message)).finally(() => { button.disabled = false; });
    };
    host.addEventListener("click", click, true);
    return () => host.removeEventListener("click", click, true);
  }, [host, ordered, manifest]);

  const onSettled = (id: string, loaded: boolean, ignoredOnly = false) => {
    if (loaded) void loadDiscussions(id);
    if (!initialRevealDoneRef.current) {
      setSettledIds(prev => {
        if (prev.has(id)) return prev;
        const next = new Set(prev);
        next.add(id);
        return next;
      });
    }
    setIgnoredOnlyIds(prev => {
      const has = prev.has(id);
      if (has === ignoredOnly) return prev;
      const next = new Set(prev);
      if (ignoredOnly) next.add(id);
      else next.delete(id);
      return next;
    });
    viewport.schedule();
  };
  const clearNavigation = () => {
    setInitialRevealDone(true);
    viewport.release();
    setTarget(undefined);
    changeTarget.current = null;
  };
  const changeOptions = (next: Options) => {
    setInitialRevealDone(true);
    const url = optionsURL(location.href, next); url.hash = location.hash;
    const pinned = new URL(host.dataset.pageUrl!, location.href);
    for (const [key, value] of pinned.searchParams) if (!url.searchParams.has(key)) url.searchParams.set(key, value);
    if (!url.searchParams.has("page")) url.searchParams.set("page", String(manifest.page));
    if (host.dispatchEvent(new CustomEvent("moonhub:replace-view-url", { bubbles: true, cancelable: true, detail: { url: url.href } }))) {
      viewport.release();
      setIgnoredOnlyIds(new Set());
      setContexts(new Map()); setOptions(next); setNotice(next.mode === "line" ? "Showing Line comparison; comments and tests are included." : `Showing ${next.mode === "lexical" ? "Token" : next.mode.toUpperCase()} comparison. Filters: comments ${next.ignore_comments ? "ignored" : "included"}, tests ${next.ignore_tests ? "ignored" : "included"}.`);
    }
  };
  const navigate = (id: string, kind: "file" | "change" | "change-error") => {
    setInitialRevealDone(true);
    const request = new FileRequest(id, kind);
    viewport.follow(request);
    setTarget(request);
    setDrawer(false);
    return request;
  };
  const jumpFile = (item: IndexedFile) => {
    const url = fileURL(host, options, item);
    if (!host.dispatchEvent(new CustomEvent("moonhub:replace-view-url", { bubbles: true, cancelable: true, detail: { url: url.href, push: true } }))) return;
    changeTarget.current = null;
    navigate(item.file.id, "file");
  };
  const select = (result: FileResult, hunk: Hunk, side: "old" | "new", number: number, extend: boolean) => {
    const form = document.querySelector<HTMLFormElement>('[data-inline-form]');
    if (!form) return;
    const field = (name: string) => form.elements.namedItem(name) as HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement | null;
    const body = field("body") as HTMLTextAreaElement | null;
    const keepDraft = body?.value.trim() || body?.dataset.imageUploadPending === "true";
    if (keepDraft && composer?.dataset.inlineDismissed) {
      composer.hidden = false;
      delete composer.dataset.inlineDismissed;
    }
    const previous = selection;
    const sameFile = previous?.file === result.file.id;
    const previousDocument = sameFile ? result.document_id : previous && viewport.nodes.get(previous.file)
      ?.querySelector<HTMLElement>(".structured-file-body")?.dataset.documentId;
    // A collapsed file retains its selection without a mounted document.
    const activeSelection = previous && (!previousDocument || previous.document === previousDocument ||
      loader?.expandedDocuments.has(previous.document));
    const continuing = extend && activeSelection && previous.side === side;
    const displayed = new Set(hunk.rows.flatMap(row => row[side] ? [row[side]!.number] : []));
    if (continuing && (!sameFile || !displayed.has(previous.start) || !displayed.has(previous.end))) {
      setNotice("A comment range must stay within one diff hunk.");
      return;
    }
    viewport.release();
    changeTarget.current = null;
    const start = continuing ? previous.start : number;
    const from = Math.min(start, number), end = Math.max(start, number);
    if (end - from >= maxInlineLines() || Array.from({ length: end - from + 1 }, (_, i) => from + i).some(n => !displayed.has(n))) { setNotice("Select 1–" + maxInlineLines() + " consecutive lines on one side and in one hunk."); return; }
    if (keepDraft) {
      // A click inside the existing range reopens a cancelled draft without
      // shortening its anchor. Other locations must not retarget unsent text.
      const sameRange = sameFile && activeSelection && previous.side === side && number >= Math.min(previous.start, previous.end) && number <= Math.max(previous.start, previous.end);
      if (sameRange && !extend) {
        setSelection({ ...previous }); setComposerOpen(true);
        setNotice(`${side} lines ${Math.min(previous.start, previous.end)}–${Math.max(previous.start, previous.end)}.`);
      } else setNotice("Your draft keeps its original comparison and lines. Send or discard it before choosing another location.");
      return;
    }
    const values = { document_id: result.document_id, file_id: result.file.id, hunk_id: hunk.id, diff_page: String(filePages.current.get(result.file.id) ?? manifest.page), mode: result.options.mode, ignore_comments: String(result.options.ignore_comments), ignore_tests: String(result.options.ignore_tests), context_lines: String(result.options.context_lines ?? defaultContextLines()), path: side === "old" ? result.file.old_path : result.file.new_path, side, start_line: String(from), end_line: String(end) };
    for (const [name, value] of Object.entries(values)) { const input = field(name); if (input) input.value = value; }
    setSelection({ document: result.document_id, file: result.file.id, hunk: hunk.id, side, start, end: number });
    setComposerOpen(true);
    setNotice(`${side} lines ${from}–${end}. Shift-click another line to extend the range.`);
    if (composer) { composer.hidden = false; delete composer.dataset.inlineDismissed; }
    form.dispatchEvent(new Event("input", { bubbles: true }));
  };
  const jumpChange = async (direction: number) => {
    if (!loader || navigationBusy || !matching.length) return;
    setNavigationBusy(true);
    try {
      if (changeTarget.current?.file !== viewport.active) changeTarget.current = null;
      let index = ordered.findIndex(item => item.file.id === viewport.active);
      if (index < 0) index = direction > 0 ? 0 : ordered.length - 1;
      for (; index >= 0 && index < ordered.length; index += direction) {
        const item = ordered[index];
        if (!currentMatchingIds.current.has(item.file.id)) continue;
        const position = changeTarget.current?.file === item.file.id
          ? changeTarget.current.position : direction > 0 ? -1 : Number.MAX_SAFE_INTEGER;
        const request = navigate(item.file.id, "change");
        // Expansion can supersede either the fetch or the DOM wait. Restart
        // against the latest context instead of waiting for an obsolete ID.
        while (!request.signal.aborted) {
          const context = contextFor(item.file.id);
          const current = () => context === contextFor(item.file.id) && !request.signal.aborted;
          const subscription = item.file.path_error ? undefined : loader.subscribe(item.file.id, item.page, context, Priority.Action);
          try {
            if (await waitForFile(host, item.file.id, subscription?.promise ?? Promise.resolve(undefined), request.signal, current) && current()) break;
          } catch {
            if (!request.signal.aborted) {
              setNotice("Unable to load the target file. Use Retry file to try again.");
              navigate(item.file.id, "change-error");
            }
            return;
          } finally { subscription?.release(); }
        }
        if (request.signal.aborted || loader.controller.signal.aborted) return;
        const targets = [...(viewport.nodes.get(item.file.id)?.querySelectorAll<HTMLElement>("[data-change]") ?? [])];
        const next = direction > 0 ? position + 1 : Math.min(position - 1, targets.length - 1);
        if (next >= 0 && next < targets.length) {
          changeTarget.current = { file: item.file.id, position: next };
          const target = targets[next]; scrollTarget(target); target.focus({ preventScroll: true });
          return;
        }
      }
      setNotice(!complete ? "The file directory is still loading. Retry navigation when it completes." : direction > 0 ? "Last change reached." : "First change reached.");
    } catch { if (!loader.controller.signal.aborted) setNotice("Unable to load the next change. Retry navigation."); }
    finally { setNavigationBusy(false); }
  };
  useLayoutEffect(() => { if (unified || wrap) loader?.scrollOffsets.clear(); }, [unified, wrap, loader]);
  const markViewed = host.dataset.viewedUrl ? async (item: IndexedFile, state: boolean) => {
    const id = item.file.id;
    personalChanges.current.add(id);
    const previous = progress[id] ?? { viewed: false, discussions: 0 };
    if (hideViewed && state && target?.id === id) clearNavigation();
    setSavingViewed(value => new Set(value).add(id));
    setProgress(value => ({ ...value, [id]: { ...previous, viewed: state } }));
    setViewedErrors(value => {
      if (!value.has(id)) return value;
      const remaining = new Map(value);
      remaining.delete(id);
      return remaining;
    });
    try {
      const data = new URLSearchParams({ csrf_token: host.dataset.csrf!, commit: host.dataset.commit ?? "", page: String(item.page), file_id: item.file.id, viewed: String(state), format: "json" });
      const range = new URL(host.dataset.endpoint!, location.href).searchParams;
      for (const key of ["head_sha", "base_sha", "target", "target_sha"]) {
        const value = range.get(key);
        if (key === "target_sha" && value === null) continue;
        if (!value) throw new Error("Reload the comparison before marking a file viewed.");
        data.set(key, value);
      }
      const response = await fetch(host.dataset.viewedUrl!, { method: "POST", body: data, cache: "no-store", signal: indexController.current?.signal });
      if (!response.ok || !(response.headers.get("content-type") ?? "").includes("application/json")) throw new Error("Unable to save Viewed. Your previous state was restored; retry.");
      const saved: { file_id?: string; viewed?: boolean } = await response.json();
      if (saved.file_id !== item.file.id || saved.viewed !== state) throw new Error("Unable to save Viewed. Your previous state was restored; retry.");
    } catch {
      const message = "Unable to save Viewed. Your previous state was restored; retry.";
      setProgress(value => ({ ...value, [id]: previous }));
      setViewedErrors(value => new Map(value).set(id, { path: pathOf(item.file), message }));
      throw new Error(message);
    } finally {
      setSavingViewed(value => {
        const remaining = new Set(value);
        remaining.delete(id);
        return remaining;
      });
    }
  } : undefined;
  const retryStats = async (item: IndexedFile) => {
    try {
      const url = new URL(host.dataset.endpoint!, location.href); url.pathname += "/files";
      url.searchParams.set("page", String(item.page)); url.searchParams.set("retry_stats", "true");
      const response = await fetch(url, { cache: "no-store", signal: fragmentController.current?.signal });
      if (!response.ok) throw new Error("Unable to load statistics. Retry statistics.");
      const data: { manifest: Manifest } = await response.json();
      if (data.manifest.protocol !== diffProtocolVersion() || data.manifest.comparison_id !== manifest.comparison_id || data.manifest.page !== item.page) throw new Error("Comparison changed. Refresh this page.");
      setFiles(previous => [...previous.filter(file => file.page !== item.page), ...data.manifest.files.map(file => ({ file, page: item.page }))]);
      const summary = data.manifest.summary;
      const header = document.querySelector<HTMLElement>("[data-commit-stats]");
      if (summary && header?.dataset.commitStats === manifest.head_sha) {
        if (summary.additions != null && summary.deletions != null) {
          const added = document.createElement("span"), removed = document.createElement("span");
          added.className = "additions"; added.textContent = "+" + summary.additions;
          removed.className = "deletions"; removed.textContent = "−" + summary.deletions;
          header.replaceChildren(added, " ", removed);
        } else {
          header.textContent = "Stats unavailable";
        }
      }
      setNotice(data.manifest.files.some(file => file.stats_status === "unavailable")
        ? "Some statistics are still unavailable. Retry statistics."
        : "Raw text change statistics refreshed.");
    } catch (error) { if (!fragmentController.current?.signal.aborted) setNotice(error instanceof Error ? error.message : "Unable to load statistics. Retry statistics."); }
  };
  const shown = ordered.filter(({ file }) => matchingIds.has(file.id) || file.id === target?.id || selection?.file === file.id || savingViewed.has(file.id) || dirty(viewport.nodes.get(file.id) ?? null));
  let settledPrefix = shown.length;
  if (!initialRevealDone) {
    settledPrefix = 0;
    while (settledPrefix < shown.length) {
      const file = shown[settledPrefix].file;
      const collapsed = !!progress[file.id]?.viewed && target?.id !== file.id;
      if (settledIds.has(file.id) || collapsed || !!file.path_error) settledPrefix++;
      else break;
    }
  }
  useEffect(() => {
    if (!initialRevealDone && shown.length > 0 && settledPrefix >= shown.length) {
      setInitialRevealDone(true);
    }
  }, [initialRevealDone, shown.length, settledPrefix]);
  useEffect(() => {
    if (initialRevealDone) return;
    const release = () => setInitialRevealDone(true);
    const timer = window.setTimeout(release, 1000);
    const controller = new AbortController();
    const opts = { signal: controller.signal, passive: true, once: true } as const;
    for (const event of ["wheel", "touchstart", "pointerdown", "keydown", "scroll"]) {
      window.addEventListener(event, release, opts);
    }
    return () => {
      window.clearTimeout(timer);
      controller.abort();
    };
  }, [initialRevealDone]);
  const hiddenViewedErrors = [...viewedErrors].flatMap(([id, error]) =>
    shown.some(({ file }) => file.id === id) ? [] : [error.path + ": " + error.message]);
  useLayoutEffect(() => {
    currentMatchingIds.current = matchingIds;
    viewport.files = shown;
    if (target instanceof FileRequest && (target.kind === "change" || target.kind === "change-error") && !matchingIds.has(target.id)) {
      if (viewport.request === target) viewport.release();
      setTarget(undefined);
      changeTarget.current = null;
    }
    viewport.schedule();
  }, [viewport, shown, matchingIds, target]);
  const review = document.getElementById("mr-review-form");
  const canReview = review && (!review.hasAttribute("data-review-stale") || review.hasAttribute("data-draft-restored") || review.hasAttribute("data-review-reopen"));
  return <section className={`structured-diff workspace-diff ${wrap ? "wrap" : "nowrap"}`}>
    <div className="structured-toolbar workspace-toolbar" ref={toolbarRef}>
      {comparisonControls.length > 0 && <div className="workspace-comparison-controls">{comparisonControls.map((form, i) => <ServerNode key={i} node={form} className="workspace-comparison-control" />)}</div>}
      <div className="structured-toolbar-group" role="group" aria-label="Comparison options">
        <div className="structured-segmented" role="group" aria-label="Diff algorithm">{([["line", "Line"], ["lexical", "Token"], ["ast", "AST"]] as const).map(([mode, label]) => <button type="button" key={mode} aria-pressed={options.mode === mode} onClick={() => { if (mode !== options.mode) changeOptions({ ...options, mode }); }}>{label}</button>)}</div>
        <div className="structured-segmented" role="group" aria-label="Diff layout">{([true, false] as const).map(value => <button type="button" key={String(value)} aria-pressed={unified === value} onClick={() => { setUnified(value); setNotice(`${value ? "Unified" : "Split"} layout. ${wrap ? "Lines wrap." : "Lines scroll horizontally."}`); }}>{value ? "Unified" : "Split"}</button>)}</div>
      </div>
      <div className="structured-toolbar-group" role="group" aria-label="Diff display">
        <label><input type="checkbox" checked={options.ignore_comments} disabled={options.mode === "line"} onChange={event => changeOptions({ ...options, ignore_comments: event.target.checked })} />Ignore comments</label>
        <label><input type="checkbox" checked={options.ignore_tests} disabled={options.mode === "line"} onChange={event => changeOptions({ ...options, ignore_tests: event.target.checked })} />Ignore tests</label>
        <label><input type="checkbox" checked={wrap} onChange={event => { setWrap(event.target.checked); setNotice(event.target.checked ? "Lines wrap to fit the view." : "Lines scroll horizontally; Split sides scroll independently."); }} />Wrap lines</label>
      </div>
      <div className="structured-toolbar-group structured-change-navigation" role="group" aria-label="Change navigation">
        {([[-1, "Previous change", "chevron-up"], [1, "Next change", "chevron-down"]] as const).map(([direction, label, icon]) =>
          <button key={direction} type="button" className="secondary-button" aria-label={label} title={label} disabled={navigationBusy || !complete || !matching.length} onClick={() => { void jumpChange(direction); }}>
            <span className="ui-icon" data-icon={icon} aria-hidden="true" />
            <span className="change-label">{label}</span>
          </button>
        )}
      </div>
      <div className="workspace-toolbar-primary">
        <button type="button" ref={drawerButton} className="workspace-drawer-button secondary-button" aria-expanded={drawer} aria-controls="workspace-files" onClick={() => setDrawer(true)}>Files</button>
        {!!host.dataset.viewedUrl && <span className="workspace-progress">{Object.values(progress).filter(value => value.viewed).length} / {manifest.total_files ?? ordered.length} viewed</span>}
        {host.dataset.viewedUrl && canReview && <button className="workspace-review-button" type="button" data-review-open>Review</button>}
      </div>
    </div>
    <p role="status" className="workspace-notice">{[notice, ...hiddenViewedErrors].filter(Boolean).join(" ")}{notice.includes("discussions") && <button type="button" onClick={() => { void loadDiscussions(viewport.active); }}>Retry discussions</button>}</p>
    <div className="workspace-columns">
      {drawer && <button className="workspace-drawer-backdrop" aria-label="Close file drawer" onClick={() => setDrawer(false)} />}
      <aside id="workspace-files" className={`workspace-files${drawer ? " is-open" : ""}`} aria-label="File directory" ref={treeRef} role={drawer ? "dialog" : undefined} aria-modal={drawer || undefined}>
        <div className="workspace-search-row">
          <label className="workspace-search"><span className="ui-icon" data-icon="search" aria-hidden="true" /><input type="search" aria-label="Filter files" value={query} onChange={event => { setQuery(event.target.value); clearNavigation(); }} placeholder="Filter files..." /></label>
          <FileFilters
            filters={{ status, hideViewed, hideDocs, hideGenerated, hideIgnoredOnly }}
            canHide={!!host.dataset.viewedUrl}
            semanticMode={semanticMode}
            counts={{ docs: noiseByFile.docs, generated: noiseByFile.generated, ignoredOnly: ignoredOnlyIds.size }}
            change={next => {
              setStatus(next.status);
              setHideViewed(next.hideViewed);
              setHideDocs(next.hideDocs);
              setHideGenerated(next.hideGenerated);
              setHideIgnoredOnly(next.hideIgnoredOnly);
              clearNavigation();
            }}
          />
          <button type="button" className="workspace-drawer-close" aria-label="Close file drawer" onClick={() => setDrawer(false)}>×</button>
        </div>
        {(noiseByFile.docs > 0 || noiseByFile.generated > 0 || (semanticMode && ignoredOnlyIds.size > 0)) && <div className="workspace-noise-bar" role="group" aria-label="Noise reduction filters">
          {noiseByFile.docs > 0 && <button type="button" className="workspace-noise-pill" aria-pressed={hideDocs} onClick={() => { setHideDocs(value => !value); clearNavigation(); }}>Hide docs ({noiseByFile.docs})</button>}
          {noiseByFile.generated > 0 && <button type="button" className="workspace-noise-pill" aria-pressed={hideGenerated} onClick={() => { setHideGenerated(value => !value); clearNavigation(); }}>Hide generated ({noiseByFile.generated})</button>}
          {semanticMode && ignoredOnlyIds.size > 0 && <button type="button" className="workspace-noise-pill" aria-pressed={hideIgnoredOnly} onClick={() => { setHideIgnoredOnly(value => !value); clearNavigation(); }}>Hide filtered-only ({ignoredOnlyIds.size})</button>}
        </div>}
        {noiseHiddenCount > 0 && <p className="workspace-noise-summary" role="status">{noiseHiddenCount} {noiseHiddenCount === 1 ? "file" : "files"} hidden by noise filters.<button type="button" className="text-button" onClick={() => { setHideDocs(false); setHideGenerated(false); setHideIgnoredOnly(false); clearNavigation(); }}>Show all</button></p>}
        {!complete && <p role="status">Loading directory: {ordered.length} / {manifest.total_files ?? "…"} files</p>}
        {indexError && <p role="alert">{indexError} <button type="button" onClick={() => setIndexAttempt(value => value + 1)}>Retry directory</button></p>}
        {!matching.length && <p>{complete ? "No matching files." : "Searching loaded files; more files are loading…"}</p>}
        <FileTree files={shown} progress={progress} ciCounts={ciCounts} link={item => fileURL(host, options, item).href} jump={jumpFile} />
      </aside>
      <div className="workspace-code" ref={columnRef}>
        {loader && shown.map((item, index) => <VirtualFile key={item.file.id} item={item} loader={loader}
          initial={initial?.file.id === item.file.id ? initial : undefined} unified={unified} wrap={wrap}
          select={select} threads={threads} annotations={ciAnnotations.filter(a => ciAnnotationMatchesFile(a, item.file))} repoUrl={host.dataset.repoUrl} selection={selection} composer={composerOpen ? composer : undefined}
          notice={notice} progress={progress} viewed={markViewed} viewedError={viewedErrors.get(item.file.id)?.message} viewport={viewport} retryStats={retryStats}
          request={target?.id === item.file.id ? target : undefined} context={contexts.get(item.file.id) ?? initialOptions.context_lines ?? defaultContextLines()}
          setContext={context => {
            if (viewport.request?.kind !== "change") viewport.release();
            setContexts(previous => new Map(previous).set(item.file.id, context));
          }}
          sourceURL={reviewedFileURL(host.dataset.repoUrl, manifest, item.file)}
          belowPending={!initialRevealDone && index > settledPrefix}
          onSettled={onSettled} jump={jumpFile} link={fileURL(host, options, item).href} />)}
      </div>
    </div>
  </section>;
}

class MoonhubStructuredDiff extends HTMLElement {
  #root?: Root;
  #mount?: HTMLElement;
  #toolbar?: HTMLElement;
  connectedCallback() {
    queueMicrotask(() => {
      if (!this.isConnected || this.#root) return;
      try {
        const manifest: Manifest = JSON.parse(this.dataset.manifest!);
        if (manifest.protocol !== diffProtocolVersion()) {
          document.documentElement.dataset.diffFallbackActive = "true";
          return;
        }
        delete document.documentElement.dataset.diffFallbackActive;
        const options: Options = JSON.parse(this.dataset.options!);
        const initial: FileResult | undefined = this.dataset.selected ? JSON.parse(this.dataset.selected) : undefined;
        this.#mount = document.createElement("div"); this.append(this.#mount);
        const toolbar = this.dataset.toolbarTarget ? document.getElementById(this.dataset.toolbarTarget) : null;
        if (toolbar) {
          this.#toolbar = toolbar;
          toolbar.hidden = true;
        }
        this.#root = createRoot(this.#mount);
        this.#root.render(<StructuredDiff host={this} manifest={manifest} initial={initial} initialOptions={options} />);
        const fallback = this.querySelector<HTMLElement>("[data-diff-fallback]"); if (fallback) fallback.hidden = true;
      } catch {
        document.documentElement.dataset.diffFallbackActive = "true";
        /* Retain the readable SSR view if initialization fails. */
      }
    });
  }
  disconnectedCallback() {
    this.#root?.unmount(); this.#root = undefined; this.#mount?.remove(); this.#mount = undefined;
    if (this.#toolbar) this.#toolbar.hidden = false;
    this.#toolbar = undefined;
    const fallback = this.querySelector<HTMLElement>("[data-diff-fallback]"); if (fallback) fallback.hidden = false;
  }
}
if (!customElements.get("moonhub-structured-diff")) customElements.define("moonhub-structured-diff", MoonhubStructuredDiff);
