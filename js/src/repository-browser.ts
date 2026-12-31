type FileResults = {
  files: { path: string; url: string }[];
  total: number;
  truncated: boolean;
  has_next: boolean;
};

type RefResults = {
  refs: { name: string; label: string; url: string }[];
  total: number;
  has_next: boolean;
};

type HistoryRow = { row: number } & (
  { status: 'found'; title: string; url: string; date: string }
  | { status: 'empty' | 'retry' }
);

async function browseJson<T>(url: string | URL, signal: AbortSignal): Promise<T> {
  const response = await fetch(url, { signal, cache: 'no-store', headers: { Accept: 'application/json' } });
  if (!response.ok) throw new Error(`Browse query failed (${response.status})`);
  return response.json() as Promise<T>;
}

function mountFileFinder(finder: HTMLDetailsElement, signal: AbortSignal) {
  const form = finder.querySelector('form')!;
  const query = finder.querySelector<HTMLInputElement>('[data-file-query]')!;
  const status = finder.querySelector<HTMLElement>('[data-file-count]')!;
  const results = finder.querySelector<HTMLElement>('[data-file-results]')!;
  const limit = finder.querySelector<HTMLElement>('[data-file-limit]')!;
  const pages = finder.querySelector<HTMLElement>('[data-file-pages]')!;
  const prev = finder.querySelector<HTMLButtonElement>('[data-file-prev]')!;
  const next = finder.querySelector<HTMLButtonElement>('[data-file-next]')!;
  const submit = form.querySelector<HTMLButtonElement>('button[type=submit]')!;
  let request: AbortController | undefined;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let page = 1;

  function cancel() {
    request?.abort();
    request = undefined;
    clearTimeout(timer);
  }

  async function load(number: number) {
    cancel();
    if (signal.aborted || !finder.open) return;
    const pending = new AbortController();
    request = pending;
    const url = new URL(finder.dataset.fileFinder!, location.href);
    url.searchParams.set('q', query.value);
    url.searchParams.set('page', String(number));
    status.textContent = 'Loading files…';
    results.replaceChildren();
    pages.hidden = true;
    try {
      const data = await browseJson<FileResults>(url, pending.signal);
      if (request !== pending || signal.aborted || !finder.open) return;
      page = number;
      for (const file of data.files) {
        const row = document.createElement('li');
        row.setAttribute('data-file-result', '');
        const link = document.createElement('a');
        link.href = file.url;
        link.textContent = file.path;
        row.append(link);
        results.append(row);
      }
      status.textContent = `${data.total} matching ${data.total === 1 ? 'file' : 'files'}`;
      limit.hidden = !data.truncated;
      prev.disabled = page === 1;
      next.disabled = !data.has_next;
      pages.hidden = prev.disabled && next.disabled;
      submit.hidden = true;
    } catch {
      if (request !== pending || signal.aborted || !finder.open) return;
      status.textContent = 'File search is temporarily unavailable.';
      submit.hidden = false;
    }
  }

  submit.hidden = true;
  signal.addEventListener('abort', cancel, { once: true });
  query.addEventListener('input', () => {
    cancel();
    results.replaceChildren();
    pages.hidden = true;
    status.textContent = 'Loading files…';
    timer = setTimeout(() => void load(1), 120);
  }, { signal });
  form.addEventListener('submit', event => {
    if (!submit.hidden) return;
    event.preventDefault();
    void load(1);
  }, { signal });
  prev.addEventListener('click', () => void load(page - 1), { signal });
  next.addEventListener('click', () => void load(page + 1), { signal });
  finder.addEventListener('toggle', () => {
    if (!finder.open) { cancel(); return; }
    query.focus();
    void load(1);
  }, { signal });
  if (finder.open) void load(1);
  return query;
}

function mountBrowseCount(signal: AbortSignal) {
  const label = document.querySelector<HTMLElement>('[data-browse-count]');
  if (!label) return;
  void browseJson<{ count: string }>(label.dataset.browseCount!, signal).then(({ count }) => {
    if (signal.aborted) return;
    const number = document.createElement('strong');
    number.textContent = count;
    label.replaceChildren(number, count === '1' ? ' commit' : ' commits');
  }).catch(() => {
    if (!signal.aborted) label.textContent = 'Commit history';
  });
}

function mountBrowseHistory(signal: AbortSignal) {
  const table = document.querySelector<HTMLElement>('[data-browse-history]');
  if (!table) return;
  const rows = new Map([...table.querySelectorAll<HTMLElement>('[data-history-row]')]
    .map(row => [Number(row.dataset.historyRow), row]));
  if (!rows.size) return;
  const visible = new Set<number>();
  let running = false;

  function show(id: number, result?: HistoryRow) {
    const placeholder = rows.get(id);
    if (!placeholder) return;
    observer.unobserve(placeholder);
    rows.delete(id);
    visible.delete(id);
    if (result?.status === 'found') {
      const commit = document.createElement('div');
      commit.className = 'file-row-commit';
      const title = document.createElement('a');
      title.className = 'file-row-commit-title';
      title.href = result.url;
      title.title = title.textContent = result.title;
      const time = document.createElement('time');
      time.dateTime = time.title = time.textContent = result.date;
      time.setAttribute('data-local-time', '');
      time.setAttribute('data-relative-time', '');
      commit.append(title, time);
      placeholder.replaceWith(commit);
    } else if (result?.status === 'empty') {
      placeholder.textContent = 'No history';
    } else {
      const fallback = document.createElement('a');
      const url = new URL(table!.dataset.browseHistory!, location.href);
      url.searchParams.set('view', 'page');
      url.searchParams.set('page', String(Math.floor(id / 64) + 1));
      fallback.href = url.href;
      fallback.textContent = 'View history';
      placeholder.replaceWith(fallback);
    }
  }

  async function loadVisible() {
    if (running || signal.aborted || !visible.size) return;
    running = true;
    const batch = [...visible].slice(0, 64);
    const url = new URL(table!.dataset.browseHistory!, location.href);
    for (const id of batch) url.searchParams.append('row', String(id));
    try {
      const data = await browseJson<{ rows: HistoryRow[] }>(url, signal);
      if (signal.aborted) return;
      const results = new Map(data.rows.map(row => [row.row, row]));
      for (const id of batch) show(id, results.get(id));
      document.dispatchEvent(new Event('moonhub:times-added'));
    } catch {
      if (!signal.aborted) for (const id of batch) show(id);
    } finally {
      running = false;
      void loadVisible();
    }
  }

  const observer = new IntersectionObserver(entries => {
    for (const entry of entries) {
      const id = Number((entry.target as HTMLElement).dataset.historyRow);
      if (!rows.has(id)) continue;
      if (entry.isIntersecting) visible.add(id);
      else visible.delete(id);
    }
    void loadVisible();
  });
  for (const row of rows.values()) observer.observe(row);
  signal.addEventListener('abort', () => observer.disconnect(), { once: true });
}

function bindBranchPickerKeys(picker: HTMLDetailsElement, query: HTMLInputElement, getMatches: () => HTMLAnchorElement[], submitEmptyEnter: boolean, signal: AbortSignal) {
  picker.addEventListener('keydown', event => {
    if (event.isComposing || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
    const matches = getMatches();
    const index = matches.findIndex(link => link === event.target);
    if (event.target !== query && index === -1) return;
    if (event.key === 'ArrowDown') { event.preventDefault(); matches[index + 1]?.focus(); }
    else if (event.key === 'ArrowUp') { event.preventDefault(); (index === -1 ? matches.at(-1) : matches[index - 1] ?? query)?.focus(); }
    else if (event.key === 'Enter' && event.target === query && (!submitEmptyEnter || matches.length > 0)) { event.preventDefault(); matches[0]?.click(); }
  }, { signal });
}

function mountRemoteBranchPicker(picker: HTMLDetailsElement, endpoint: string, signal: AbortSignal) {
  const form = picker.querySelector<HTMLFormElement>('form');
  const query = picker.querySelector<HTMLInputElement>('.branch-picker-query');
  const status = picker.querySelector<HTMLElement>('.branch-picker-status');
  const results = picker.querySelector<HTMLElement>('[data-branch-results]');
  if (!query || !status || !results) return;
  const pages = picker.querySelector<HTMLElement>('[data-branch-pages]');
  const prev = picker.querySelector<HTMLButtonElement>('[data-branch-prev]');
  const next = picker.querySelector<HTMLButtonElement>('[data-branch-next]');
  const submit = form?.querySelector<HTMLButtonElement>('button[type=submit]');
  let matches: HTMLAnchorElement[] = [], request: AbortController | undefined, timer: ReturnType<typeof setTimeout> | undefined, page = 1;
  const cancel = () => { request?.abort(); request = undefined; clearTimeout(timer); };
  const reset = () => { cancel(); results.replaceChildren(); matches = []; if (pages) pages.hidden = true; status.textContent = 'Loading branches and tags…'; };

  async function load(number: number) {
    reset();
    if (signal.aborted || !picker.open) return;
    const pending = request = new AbortController();
    const url = new URL(endpoint, location.href);
    url.searchParams.set('q', query!.value);
    url.searchParams.set('page', String(number));
    try {
      const data = await browseJson<RefResults>(url, pending.signal);
      if (request !== pending || signal.aborted || !picker.open) return;
      page = number;
      for (const ref of data.refs) {
        const link = Object.assign(document.createElement('a'), { href: ref.url, textContent: ref.label });
        link.dataset.branchChoice = ref.name;
        results!.append(link);
        matches.push(link);
      }
      const noun = data.total === 1 ? 'branch or tag' : 'branches and tags';
      status!.textContent = data.total === 0 ? 'No matching branches or tags.' : query!.value.trim() ? `${data.total} matching ${noun}` : `${data.total} ${noun}`;
      if (prev && next && pages) { prev.disabled = page === 1; next.disabled = !data.has_next; pages.hidden = prev.disabled && next.disabled; }
      if (submit) submit.hidden = true;
    } catch {
      if (request !== pending || signal.aborted || !picker.open) return;
      status!.textContent = 'Branch and tag search is temporarily unavailable.';
      if (submit) submit.hidden = false;
    }
  }

  if (submit) submit.hidden = true;
  signal.addEventListener('abort', cancel, { once: true });
  query.addEventListener('input', () => { reset(); timer = setTimeout(() => void load(1), 120); }, { signal });
  form?.addEventListener('submit', event => { if (!submit || submit.hidden) { event.preventDefault(); void load(1); } }, { signal });
  prev?.addEventListener('click', () => void load(page - 1), { signal });
  next?.addEventListener('click', () => void load(page + 1), { signal });
  picker.querySelector('summary')!.addEventListener('click', () => { if (!picker.open && query.value) query.value = ''; }, { signal });
  picker.addEventListener('toggle', () => { if (!picker.open) cancel(); else { query.focus(); void load(1); } }, { signal });
  bindBranchPickerKeys(picker, query, () => matches, true, signal);
  if (picker.open) void load(1);
}

function mountBranchPicker(picker: HTMLDetailsElement, signal: AbortSignal) {
  const endpoint = picker.dataset.branchPicker;
  if (endpoint) {
    mountRemoteBranchPicker(picker, endpoint, signal);
    return;
  }
  const query = picker.querySelector<HTMLInputElement>('.branch-picker-query');
  if (!query) return;
  const status = picker.querySelector<HTMLElement>('.branch-picker-status')!;
  const choices = [...picker.querySelectorAll<HTMLAnchorElement>('[data-branch-choice]')]
    .map(link => ({ link, name: link.dataset.branchChoice!.toLowerCase() }));
  let matches = choices.map(({ link }) => link);

  function filterChoices(term: string) {
    const needle = term.trim().toLowerCase();
    matches = [];
    for (const { link, name } of choices) {
      link.hidden = !name.includes(needle);
      if (!link.hidden) matches.push(link);
    }
    status.textContent = matches.length ? '' : 'No matching branches or tags.';
  }

  query.hidden = false;
  query.value = '';
  query.addEventListener('input', () => filterChoices(query.value), { signal });
  // Reset before the summary opens the picker. The queued toggle can arrive
  // after the user has already started typing.
  picker.querySelector('summary')!.addEventListener('click', () => {
    if (!picker.open && query.value) {
      query.value = '';
      filterChoices('');
    }
  }, { signal });
  picker.addEventListener('toggle', () => {
    if (picker.open) query.focus();
  }, { signal });
  bindBranchPickerKeys(picker, query, () => matches, false, signal);
}

// Each navigation supplies a fresh AbortSignal through the existing page lifetime.
export function mountRepositoryBrowser(signal: AbortSignal) {
  for (const picker of document.querySelectorAll<HTMLDetailsElement>('.branch-picker')) {
    mountBranchPicker(picker, signal);
  }
  const finder = document.querySelector<HTMLDetailsElement>('[data-file-finder]');
  const query = finder ? mountFileFinder(finder, signal) : undefined;
  mountBrowseCount(signal);
  mountBrowseHistory(signal);

  document.addEventListener('keydown', event => {
    const target = event.composedPath()[0];
    if (event.defaultPrevented || event.ctrlKey || event.metaKey || event.altKey ||
      target instanceof HTMLElement && (target.isContentEditable || target.closest('input, textarea, select, [contenteditable], .CodeMirror, .EasyMDEContainer, [role=textbox]'))) return;
    if (event.key === '/' && !event.shiftKey) {
      const search = [...document.querySelectorAll<HTMLInputElement>('main input[type=search], main [data-list-filter], main input[name=branch]')]
        .find(input => input.checkVisibility());
      if (search) { event.preventDefault(); search.focus(); search.select(); }
    }
    if (event.key === 't' && finder) { event.preventDefault(); finder.open = true; query?.focus(); }
  }, { signal });

  for (const button of document.querySelectorAll<HTMLButtonElement>('[data-copy-sha], [data-copy-branch]')) {
    const branch = button.dataset.copyBranch;
    button.hidden = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    signal.addEventListener('abort', () => clearTimeout(timer), { once: true });
    button.addEventListener('click', async () => {
      const status = button.parentElement?.querySelector<HTMLElement>('[role=status]');
      clearTimeout(timer);
      try {
        await navigator.clipboard.writeText(branch ?? button.dataset.copySha!);
        if (signal.aborted) return;
        if (status) status.textContent = 'Copied!';
      } catch {
        if (signal.aborted) return;
        if (status) status.textContent = branch === undefined ? 'Copy failed. Copy the SHA from the link.' : 'Copy failed. Select the branch name and copy it manually.';
      }
      timer = setTimeout(() => { if (status) status.textContent = ''; }, 4000);
    }, { signal });
  }

  const source = document.querySelector<HTMLElement>('[data-file-source]')?.textContent ?? '';
  const path = document.querySelector<HTMLElement>('[data-file-name]')?.textContent ?? '';
  for (const button of document.querySelectorAll<HTMLButtonElement>('[data-copy-file], [data-copy-path], [data-copy-reference]')) {
    button.addEventListener('click', async () => {
      const status = document.querySelector<HTMLElement>('[data-copy-status]');
      try {
        await navigator.clipboard.writeText(button.dataset.copyReference ?? (button.hasAttribute('data-copy-file') ? source : path));
        if (!signal.aborted && status) status.textContent = 'Copied.';
      } catch {
        if (!signal.aborted && status) status.textContent = 'Clipboard unavailable. Select the text and copy it manually.';
      }
    }, { signal });
    button.disabled = false;
    button.hidden = false;
  }
  const preview = document.querySelector<HTMLElement>('[data-file-preview]');
  const code = document.querySelector<HTMLElement>('[data-file-code]');
  const tabs = [...document.querySelectorAll<HTMLButtonElement>('[data-file-tab]')];
  if (preview && code) {
    const container = document.querySelector<HTMLElement>('.file-preview-tabs');
    if (container) container.hidden = false;
    const show = (view: string) => {
      preview.hidden = view !== 'preview'; code.hidden = view !== 'code';
      for (const tab of tabs) tab.setAttribute('aria-pressed', String(tab.dataset.fileTab === view));
      if (view === 'code') window.dispatchEvent(new Event('resize'));
    };
    show(/^#L\d+/.test(location.hash) ? 'code' : 'preview');
    tabs.forEach(tab => tab.addEventListener('click', () => show(tab.dataset.fileTab!), { signal }));
    window.addEventListener('hashchange', () => { if (/^#L\d+/.test(location.hash)) show('code'); }, { signal });
  }
}
