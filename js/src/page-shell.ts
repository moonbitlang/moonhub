export function mountShell(signal: AbortSignal) {
  const intervals: ReturnType<typeof setInterval>[] = [];

  const root = document.documentElement;
  const sidebar = document.querySelector<HTMLElement>("#app-sidebar");
  const main = document.querySelector<HTMLElement>("#main-content");
  const header = document.querySelector<HTMLElement>(".site-header");
  const repositoryTabs = document.querySelector<HTMLElement>(".repository-tabs");
  const globalMenu = document.querySelector<HTMLDetailsElement>('.global-navigation');
  const openButton = document.querySelector<HTMLButtonElement>("[data-sidebar-open]");
  const collapseButton = document.querySelector<HTMLButtonElement>("[data-sidebar-collapse]");
  const scrim = document.querySelector<HTMLButtonElement>(".sidebar-scrim");
  const mobile = matchMedia("(max-width: 900px)");
  let returnFocus: HTMLElement | null = null;

  function syncCollapseButton() {
    if (!collapseButton) return;
    const collapsed = root.dataset.sidebarCollapsed === "true";
    const label = collapsed ? "Expand sidebar" : "Collapse sidebar";
    collapseButton.setAttribute("aria-expanded", String(!collapsed));
    collapseButton.setAttribute("aria-label", label);
    collapseButton.title = label;
    collapseButton.querySelector(".nav-label")!.textContent = label;
  }

  const headerPeers = document.querySelectorAll<HTMLElement>(".site-header__inner > :not(.global-navigation):not([inert])");
  const skipLink = document.querySelector<HTMLElement>(".skip-link");
  function syncNavigation() {
    const globalOpen = !!globalMenu?.open;
    const drawerOpen = root.hasAttribute("data-navigation-open");
    for (const element of [main, repositoryTabs, skipLink]) {
      if (element) element.inert = globalOpen || drawerOpen;
    }
    if (sidebar) sidebar.inert = globalOpen || mobile.matches && !drawerOpen;
    if (header) header.inert = drawerOpen;
    for (const peer of headerPeers) peer.inert = globalOpen;
  }

  function setDrawer(open: boolean, restoreFocus = true) {
    if (!sidebar || !mobile.matches && open) return;
    if (open) returnFocus = document.activeElement instanceof HTMLElement ? document.activeElement : null;
    root.toggleAttribute("data-navigation-open", open);
    openButton?.setAttribute("aria-expanded", String(open));
    if (scrim) scrim.hidden = !open;
    syncNavigation();
    if (open) {
      sidebar.setAttribute("role", "dialog");
      sidebar.setAttribute("aria-modal", "true");
      sidebar.querySelector<HTMLElement>("[data-sidebar-close]")?.focus();
    } else {
      sidebar.removeAttribute("role");
      sidebar.removeAttribute("aria-modal");
      if (restoreFocus) returnFocus?.focus();
    }
  }

  root.setAttribute("data-ui-enhanced", "");
  root.dataset.uiReady = "true";
  if (!collapseButton) root.removeAttribute("data-sidebar-collapsed");
  if (sidebar) {
    if (openButton) { openButton.hidden = false; openButton.inert = false; }
    if (collapseButton) {
      try { root.dataset.sidebarCollapsed = String(localStorage.getItem("moonhub.sidebar") === "collapsed"); } catch { /* Storage can be disabled. */ }
      collapseButton.hidden = false;
      collapseButton.inert = false;
      collapseButton.addEventListener("click", () => {
        const collapsed = root.dataset.sidebarCollapsed !== "true";
        root.dataset.sidebarCollapsed = String(collapsed);
        try { localStorage.setItem("moonhub.sidebar", collapsed ? "collapsed" : "expanded"); } catch { /* Storage can be disabled. */ }
        syncCollapseButton();
      }, { signal });
    }
    syncCollapseButton();
    sidebar.querySelectorAll<HTMLButtonElement>("[data-sidebar-close]").forEach(button => { button.hidden = false; });
    openButton?.addEventListener("click", () => setDrawer(!root.hasAttribute("data-navigation-open")), { signal });
    document.querySelectorAll("[data-sidebar-close]").forEach(button => button.addEventListener("click", () => setDrawer(false), { signal }));
    mobile.addEventListener("change", () => {
      const switchToMobile = mobile.matches && globalMenu?.open;
      if (switchToMobile) globalMenu.open = false;
      setDrawer(false, false);
      if (switchToMobile) openButton?.focus();
    }, { signal });
    sidebar.addEventListener("keydown", event => {
      if (!root.hasAttribute("data-navigation-open") || event.key !== "Tab") return;
      const focusable = [...sidebar.querySelectorAll<HTMLElement>("a[href], button:not([disabled]), summary")]
        .filter(element => element.checkVisibility());
      const first = focusable[0], last = focusable.at(-1);
      if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
      else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
    }, { signal });
  }

  syncNavigation();
  const menus = () => document.querySelectorAll<HTMLDetailsElement>("details[data-dismissable][open]");
  document.addEventListener("keydown", event => {
    if (event.key !== "Escape") return;
    const details = menus()[0];
    if (details) {
      details.open = false;
      details.querySelector("summary")?.focus();
      event.preventDefault();
    } else if (root.hasAttribute("data-navigation-open")) {
      setDrawer(false);
      event.preventDefault();
    }
  }, { signal });
  if (globalMenu) {
    const summary = globalMenu.querySelector('summary')!;
    globalMenu.querySelector('.global-navigation-scrim')!.addEventListener('click', event => {
      event.preventDefault();
      event.stopPropagation();
      globalMenu.open = false;
    }, { signal });
    globalMenu.addEventListener('toggle', () => {
      syncNavigation();
      if (globalMenu.open) globalMenu.querySelector<HTMLElement>('nav a')?.focus();
      else if (summary.checkVisibility()) summary.focus({ preventScroll: true });
    }, { signal });
  }
  globalMenu?.addEventListener('keydown', event => {
    if (!globalMenu.open || event.key !== 'Tab') return;
    const focusable = [...globalMenu.querySelectorAll<HTMLElement>('summary, a[href]')].filter(element => element.checkVisibility());
    const first = focusable[0], last = focusable.at(-1);
    if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
    else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
  }, { signal });

  function revealActiveTabs() {
    for (const strip of document.querySelectorAll<HTMLElement>(".page-tabs, .mr-tabs, .repository-tabs")) {
      if (strip.scrollWidth <= strip.clientWidth) continue;
      const active = strip.querySelector<HTMLElement>("[aria-current]");
      if (!active) continue;
      const style = getComputedStyle(strip);
      const padLeft = parseFloat(style.paddingLeft) || 0;
      const padRight = parseFloat(style.paddingRight) || 0;
      const stripRect = strip.getBoundingClientRect();
      const activeRect = active.getBoundingClientRect();
      const visibleLeft = stripRect.left + padLeft;
      const visibleRight = stripRect.right - padRight;
      let delta = 0;
      if (activeRect.right > visibleRight) {
        delta = Math.ceil(activeRect.right - visibleRight);
      }
      if (activeRect.left - delta < visibleLeft) {
        delta = Math.floor(activeRect.left - visibleLeft);
      }
      if (delta !== 0) {
        strip.scrollLeft += delta;
      }
    }
  }
  revealActiveTabs();
  window.addEventListener("resize", revealActiveTabs, { signal });

  let commentPanel: HTMLElement | null = null;
  function rowMenuPanel(menu: HTMLDetailsElement) {
    return menu.querySelector<HTMLElement>(
      menu.matches(".workspace-file-menu") ? ":scope > div" : ":scope > .row-menu-panel",
    );
  }
  function positionRowMenu(menu: HTMLDetailsElement, keepInView = false) {
    const panel = rowMenuPanel(menu);
    const anchor = menu.querySelector<HTMLElement>(":scope > summary");
    if (!panel || !anchor || menu.matches(".inline-comment-menu")) return;
    if (keepInView) {
      const aRect = anchor.getBoundingClientRect();
      if (aRect.top < 0 || aRect.bottom > innerHeight) {
        anchor.scrollIntoView({ block: "nearest", inline: "nearest" });
      }
    }
    menu.removeAttribute("data-open-up");
    menu.removeAttribute("data-align-left");
    panel.style.removeProperty("--menu-shift-x");
    panel.style.removeProperty("max-height");
    const anchorRect = anchor.getBoundingClientRect();
    const width = document.documentElement.clientWidth;
    const panelHeight = panel.offsetHeight;
    const spaceBelow = innerHeight - anchorRect.bottom - 12;
    const spaceAbove = anchorRect.top - 12;
    const openUp = anchorRect.bottom + 5 + panelHeight > innerHeight - 12 && spaceAbove > spaceBelow;
    menu.toggleAttribute("data-open-up", openUp);
    const available = (openUp ? spaceAbove : spaceBelow) - 5;
    if (available > 0 && panelHeight > available) {
      panel.style.maxHeight = `${Math.floor(available)}px`;
    }
    const rect = panel.getBoundingClientRect();
    if (rect.left < 12) {
      menu.setAttribute("data-align-left", "");
      const leftRect = panel.getBoundingClientRect();
      if (leftRect.right > width - 12) {
        const shift = Math.max(12 - leftRect.left, width - 12 - leftRect.right);
        panel.style.setProperty("--menu-shift-x", `${Math.round(shift)}px`);
      }
    }
    if (keepInView) {
      const finalRect = panel.getBoundingClientRect();
      if (finalRect.top < 12 || finalRect.bottom > innerHeight - 12) {
        panel.scrollIntoView({ block: "nearest", inline: "nearest" });
        positionRowMenu(menu, false);
      }
    }
  }
  // Capture native toggle events so fetched comment menus follow the same
  // dismissal and viewport policy as menus in the initial document.
  document.addEventListener("toggle", event => {
    const menu = event.target;
    if (!(menu instanceof HTMLDetailsElement) || !menu.matches("[data-dismissable]")) return;
    if (commentPanel && (menu.open || menu.contains(commentPanel))) {
      if (commentPanel.matches(":popover-open")) commentPanel.hidePopover();
      commentPanel = null;
    }
    if (!menu.open) {
      const panel = rowMenuPanel(menu);
      panel?.style.removeProperty("--menu-shift-x");
      panel?.style.removeProperty("max-height");
      menu.removeAttribute("data-open-up");
      menu.removeAttribute("data-align-left");
      return;
    }
    for (const other of menus()) if (other !== menu) other.open = false;
    const panel = rowMenuPanel(menu);
    if (!panel) return;
    if (menu.matches(".inline-comment-menu")) {
      panel.popover = "manual";
      panel.showPopover();
      commentPanel = panel;
      positionCommentMenu(panel);
    } else {
      positionRowMenu(menu);
    }
  }, { signal, capture: true });
  document.addEventListener("click", event => {
    if (!(event.target instanceof Node)) return;
    const closer = event.target instanceof Element ? event.target.closest<HTMLElement>("[data-close-details]") : null;
    if (closer) {
      const details = closer.closest<HTMLDetailsElement>("details");
      if (details) {
        details.open = false;
        details.querySelector("summary")?.focus();
      }
      return;
    }
    for (const menu of menus()) if (!menu.contains(event.target)) menu.open = false;
  }, { capture: true, signal });
  function reposition(keepInView = false) {
    if (commentPanel?.isConnected) positionCommentMenu(commentPanel);
    else commentPanel = null;
    for (const menu of menus()) positionRowMenu(menu, keepInView);
  }
  document.addEventListener("scroll", () => reposition(false), { capture: true, signal });
  window.addEventListener("resize", () => reposition(true), { signal });
  signal.addEventListener("abort", () => {
    intervals.forEach(clearInterval);
    if (commentPanel?.matches(":popover-open")) commentPanel.hidePopover();
    for (const menu of menus()) menu.open = false;
    if (root.hasAttribute("data-navigation-open")) setDrawer(false, false);
    syncNavigation();
    root.removeAttribute("data-ui-ready");
  }, { once: true });

  for (const list of document.querySelectorAll<HTMLElement>("[data-filter-list]")) {
    const input = list.querySelector<HTMLInputElement>("[data-list-filter]");
    if (!input) continue;
    const items = [...list.querySelectorAll<HTMLElement>("[data-filter-item]")];
    const total = list.querySelector<HTMLElement>("[data-list-total]");
    const empty = list.querySelector<HTMLElement>("[data-filter-empty]");
    const control = list.querySelector<HTMLElement>("[data-filter-control]");
    if (control) { control.hidden = false; control.inert = false; }
    if (total) { total.setAttribute("role", "status"); total.setAttribute("aria-live", "polite"); }
    input.addEventListener("input", () => {
      const query = input.value.trim().toLocaleLowerCase();
      let count = 0;
      for (const item of items) {
        item.hidden = !(item.dataset.filterText ?? item.textContent ?? "").toLocaleLowerCase().includes(query);
        if (!item.hidden) count++;
      }
      if (total) total.textContent = `${count} ${count === 1 ? "repository" : "repositories"}`;
      if (empty) empty.hidden = count !== 0;
    }, { signal });
  }

  // Native serialization still needs every field and the clicked submitter.
  for (const form of document.querySelectorAll<HTMLFormElement>("form[method=post]")) {
    form.addEventListener("submit", event => {
      if (form.getAttribute("aria-busy") === "true") { event.preventDefault(); return; }
      if (event.defaultPrevented) return;
      form.setAttribute("aria-busy", "true");
      const submitter = (event as SubmitEvent).submitter;
      if (submitter instanceof HTMLButtonElement) {
        submitter.style.width = `${submitter.getBoundingClientRect().width}px`;
        submitter.setAttribute("aria-disabled", "true");
      }
    }, { signal });
  }
  window.addEventListener("pageshow", () => {
    document.querySelectorAll("form[aria-busy]").forEach(form => form.removeAttribute("aria-busy"));
    document.querySelectorAll<HTMLButtonElement>("button[aria-disabled=true]").forEach(button => {
      button.removeAttribute("aria-disabled");
      button.style.removeProperty("width");
    });
  }, { signal });

  const inboxCount = document.querySelector<HTMLElement>("[data-inbox-count]");
  if (inboxCount) {
    let refreshing = false;
    const refreshInbox = async () => {
      if (signal.aborted || document.hidden || refreshing) return;
      refreshing = true;
      try {
        const response = await fetch("/-/notifications/count", {
          credentials: "same-origin", cache: "no-store", redirect: "error",
          signal: AbortSignal.any([signal, AbortSignal.timeout(5000)]),
        });
        if (!response.ok) return;
        const value = (await response.text()).trim();
        if (!/^\d+$/.test(value)) return;
        const count = Number(value);
        inboxCount.textContent = count > 99 ? "99+" : value;
        inboxCount.hidden = count === 0;
        const link = inboxCount.closest("a");
        link?.setAttribute("aria-label", count > 0 ? `Inbox, ${value} unread notifications` : "Inbox");
      } catch { /* The server-rendered inbox link remains usable offline. */ }
      finally { refreshing = false; }
    };
    void refreshInbox();
    intervals.push(setInterval(() => { void refreshInbox(); }, 60000));
    document.addEventListener("visibilitychange", () => { void refreshInbox(); }, { signal });
  }

  // Server-rendered GET navigation remains the no-script fallback.
  for (const form of document.querySelectorAll<HTMLFormElement>('form[data-auto-submit]')) {
    form.dataset.enhanced = 'true';
    form.addEventListener('change', event => { if (event.target instanceof HTMLSelectElement) form.requestSubmit(); }, { signal });
  }
  for (const form of document.querySelectorAll<HTMLFormElement>('form[data-change-guard]')) {
    const select = form.querySelector<HTMLSelectElement>('select[data-initial-value]');
    const submit = form.querySelector<HTMLButtonElement>('button[type="submit"]');
    if (!select || !submit) continue;
    const sync = () => { submit.disabled = select.value === select.dataset.initialValue; };
    select.addEventListener('change', sync, { signal });
    sync();
  }
  for (const form of document.querySelectorAll<HTMLFormElement>('[data-branch-comparison]')) {
    const source = form.querySelector<HTMLSelectElement>('[name=source]')!, target = form.querySelector<HTMLSelectElement>('[name=target]')!;
    const warning = form.querySelector<HTMLElement>('[data-branch-warning]')!;
    const previewUrl = form.dataset.previewUrl;
    const preview = document.getElementById('mr-branch-preview');
    let previewAbort: AbortController | null = null;
    const refreshPreview = () => {
      if (!previewUrl || !preview) return;
      previewAbort?.abort();
      if (source.value === target.value) {
        preview.innerHTML = '<section class="mr-preview-panel" aria-label="Branch changes preview"><div class="mr-preview-header"><h2>Preview changes</h2></div><p class="muted">Choose different source and target branches to preview changes.</p></section>';
        return;
      }
      const controller = new AbortController();
      previewAbort = controller;
      const params = new URLSearchParams({ target: target.value, source: source.value });
      fetch(`${previewUrl}?${params.toString()}`, { signal: controller.signal, credentials: 'same-origin' })
        .then(res => res.ok ? res.text() : null)
        .then(html => {
          if (html !== null && !controller.signal.aborted) preview.innerHTML = html;
        })
        .catch(() => {});
    };
    const validate = (reload: boolean) => {
      const invalid = source.value === target.value;
      source.setCustomValidity(invalid ? 'Choose different source and target branches.' : '');
      warning.hidden = !invalid;
      if (reload) refreshPreview();
    };
    source.addEventListener('change', () => validate(true), { signal });
    target.addEventListener('change', () => validate(true), { signal });
    signal.addEventListener('abort', () => previewAbort?.abort());
    validate(false);
  }
  mountDraftForms(signal);
  mountReviewDialog(signal);
  document.querySelector('.logout-form')?.addEventListener('submit', () => {
    try { for (const key of Object.keys(sessionStorage)) if (key.startsWith('moonhub.draft:')) sessionStorage.removeItem(key); } catch { /* Private browsing may disallow storage. */ }
  }, { signal });

}

// A top-layer panel escapes the hunk's scroll clip without moving its forms
// out of the discussion or breaking their delegated event handlers.
function positionCommentMenu(panel: HTMLElement) {
  const menu = panel.closest('details')!;
  const anchor = menu.querySelector('summary')!.getBoundingClientRect();
  const hunk = menu.closest('.structured-hunk')?.getBoundingClientRect();
  const { clientWidth: width, clientHeight: height } = document.documentElement;
  if (anchor.bottom <= Math.max(0, hunk?.top ?? 0) || anchor.top >= Math.min(height, hunk?.bottom ?? height) ||
      anchor.right <= Math.max(0, hunk?.left ?? 0) || anchor.left >= Math.min(width, hunk?.right ?? width)) {
    menu.open = false;
    return;
  }
  const below = height - anchor.bottom - 17;
  const above = anchor.top - 17;
  const up = panel.scrollHeight > below && above > below;
  panel.style.maxHeight = `${Math.max(0, up ? above : below)}px`;
  panel.style.top = `${up ? anchor.top - panel.offsetHeight - 5 : anchor.bottom + 5}px`;
  panel.style.left = `${Math.max(12, Math.min(anchor.right - panel.offsetWidth, width - panel.offsetWidth - 12))}px`;
}

export function mountDraftForms(signal: AbortSignal, root: ParentNode = document) {
  const actor = document.querySelector('.account-identity span')?.textContent ?? '';
  for (const form of root.querySelectorAll<HTMLFormElement>('.mr-form:not([data-no-draft]), form[data-release-draft]')) {
    if (form.dataset.draftMounted) continue;
    form.dataset.draftMounted = 'true';
    signal.addEventListener('abort', () => { delete form.dataset.draftMounted; }, { once: true });
    const cancelReply = form.querySelector<HTMLButtonElement>('[data-reply-cancel]');
    const reply = form.closest<HTMLDetailsElement>('.discussion-reply');
    if (cancelReply && reply) {
      cancelReply.hidden = false;
      cancelReply.addEventListener('click', () => {
        reply.open = false;
        reply.querySelector('summary')?.focus();
      }, { signal });
      reply.addEventListener('toggle', () => {
        if (!reply.open) return;
        const textarea = form.querySelector<HTMLTextAreaElement>('textarea[name=body]');
        if (textarea && textarea.dispatchEvent(new Event('markdown-focus', { cancelable: true }))) textarea.focus({ preventScroll: true });
      }, { signal });
    }
    const releaseDraft = form.hasAttribute('data-release-draft');
    const contentFields = [...form.querySelectorAll<HTMLInputElement | HTMLTextAreaElement>('input[name=tag], input[name=title], textarea[name=description], textarea[name=body]')];
    const fields: (HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement)[] = [...contentFields, ...(form.hasAttribute('data-inline-form') ? form.querySelectorAll<HTMLInputElement | HTMLSelectElement>('input[name=path], input[name=start_line], input[name=end_line], input[name=side], input[name=document_id], input[name=file_id], input[name=hunk_id], input[name=diff_page], input[name=mode], input[name=ignore_comments], input[name=ignore_tests], input[name=ignore_whitespace], input[name=context_lines]') : [])];
    if (form.matches('.mr-review-form')) fields.push(...form.querySelectorAll<HTMLSelectElement>('select[name=decision]'));
    const target = releaseDraft ? form.querySelector<HTMLInputElement>('input[name=target]') : null;
    if (target) fields.push(target);
    if (!actor || !fields.length) continue;
    const workspace = document.querySelector<HTMLElement>('[data-draft-actor]');
    const action = new URL(form.action || location.href);
    const fieldValue = (name: string) => form.querySelector<HTMLInputElement>(`input[name="${name}"]`)?.value;
    const discussion = fieldValue('discussion');
    const inline = form.hasAttribute('data-inline-form');
    const comment = Boolean(form.closest('.review-composer'));
    const suffix = (discussion ? `:discussion:${discussion}` : '') + (comment ? ':comment' : '') + (inline ? ':commit:' + (fieldValue('commit') ?? '') : '');
    // Conversation drafts were saved under /review before comments got a separate endpoint.
    const path = action.origin + (comment ? action.pathname.replace(/\/comment$/, '/review') : action.pathname);
    const keys = ['base_sha', 'head_sha', 'target'];
    const comparison = new URLSearchParams(workspace?.dataset.draftRange?.slice(1));
    const coordinates = keys.map(name => fieldValue(name) ?? action.searchParams.get(name) ?? comparison.get(name) ?? '');
    const draftKey = workspace
      ? 'moonhub.draft:' + JSON.stringify([workspace.dataset.draftActor, path, ...coordinates, suffix])
      : `moonhub.draft:${actor}:${form.action || location.pathname}:${suffix}`;
    let canStore = true, dirty = false;
    try {
      const raw = sessionStorage.getItem(draftKey);
      if (raw) {
        const draft = JSON.parse(raw) as { at: number; fields: Record<string, string>; pending: boolean; generation?: string };
        if (Date.now() - draft.at > 86400000 || !workspace && draft.pending && contentFields.every(field => !field.value)) sessionStorage.removeItem(draftKey);
        else if (contentFields.every(field => !field.value)) {
          // A retarget and return can resolve to identical coordinates.
          // Preserve the text, but ask for a new decision in the new context.
          const reconfirm = draft.fields.decision && draft.fields.decision !== 'comment' &&
            draft.generation !== fieldValue('check_generation');
          for (const field of fields) {
            if (field.name === 'decision' && reconfirm) {
              field.value = 'comment';
              continue;
            }
            const value = draft.fields[field.name] ?? '';
            if (field instanceof HTMLSelectElement && field.name === 'decision' && value && ![...field.options].some(option => option.value === value)) {
              const option = new Option(`${value} (unavailable)`, value); option.disabled = true; field.add(option);
            }
            field.value = value;
          }
          if (form.closest('dialog')) form.closest('dialog')!.setAttribute('data-draft-restored', '');
          const comment = form.closest<HTMLElement>('.review-composer');
          if (comment) comment.hidden = false;
          const composer = form.closest<HTMLDetailsElement>('details.discussion-reply');
          if (composer) {
            composer.hidden = false;
            composer.open = true;
            const discussion = composer.closest<HTMLDetailsElement>('details.mr-discussion');
            if (discussion) discussion.open = true;
          }
          const notice = document.createElement('p');
          notice.className = 'draft-notice muted';
          notice.setAttribute('role', 'status');
          notice.textContent = reconfirm ? 'Review context changed. Your draft was restored. Choose a new decision before submitting.' :
            releaseDraft ? 'Unsent release draft restored.' : 'Unsent draft restored.';
          form.prepend(notice);
        }
      }
    } catch { canStore = false; }
    if (form.hasAttribute('data-inline-form')) {
      const composer = form.closest<HTMLElement>('#inline-composer');
      const body = form.querySelector<HTMLTextAreaElement>('textarea[name=body]');
      let location = composer?.querySelector<HTMLElement>('.inline-recovery-location');
      if (!location && composer) { location = document.createElement('p'); location.className = 'inline-recovery-location muted'; composer.prepend(location); }
      const describe = () => {
        const value = (name: string) => (form.elements.namedItem(name) as HTMLInputElement | null)?.value ?? '';
        if (location) { location.hidden = !value('path'); location.textContent = `Saved location: ${value('path')} · ${value('side')} lines ${value('start_line')}–${value('end_line')}.`; }
      };
      describe();
      form.addEventListener('input', describe, { signal });
      if (composer && (body?.value.trim() || composer.hasAttribute('data-inline-recovery'))) composer.hidden = false;
    }
    const decision = form.querySelector<HTMLSelectElement>('select[name=decision]');
    if (form.matches('.mr-review-form') && decision) {
      const validate = () => decision.setCustomValidity(decision.selectedOptions[0]?.disabled ? 'Choose a currently available review decision.' : '');
      validate();
      decision.addEventListener('change', validate, { signal });
    }
    const save = (pending = false) => {
      try { sessionStorage.setItem(draftKey, JSON.stringify({ at: Date.now(), pending, generation: fieldValue('check_generation'), fields: Object.fromEntries(fields.map(field => [field.name, field.value])) })); }
      catch { canStore = false; }
    };
    // Do not discard a draft on an ambiguous response, navigation or validation error.
    if (workspace) {
      form.addEventListener('moonhub:submission-accepted', () => {
        try { sessionStorage.removeItem(draftKey); } catch { /* Storage disabled. */ }
      }, { signal });
      // The previous client keyed drafts by the actor name and version. Only
      // migrate unambiguous coordinates resolved by a same-repository redirect.
      const prefix = `moonhub.draft:${actor}:${path}`;
      try {
        for (const key of Object.keys(sessionStorage)) {
          if (!key.startsWith(prefix) || !key.endsWith(suffix)) continue;
          const old = key.slice(prefix.length, key.length - suffix.length);
          const match = /^(?:\?[^:]*)?:(\d+)$/.exec(old);
          if (!match) continue;
          const raw = sessionStorage.getItem(key);
          if (!raw) continue;
          const draft = JSON.parse(raw) as { fields?: { body?: string } };
          const body = draft.fields?.body;
          if (typeof body !== 'string' || !body.trim()) continue;
          const legacy = new URL(path.slice(0, path.lastIndexOf('/')));
          legacy.searchParams.set('version', match[1]);
          void (async () => {
            try {
              const response = await fetch(legacy, { credentials: 'same-origin', cache: 'no-store', signal });
              const fixed = new URL(response.url);
              if (response.ok && response.redirected && fixed.origin === legacy.origin && fixed.pathname === legacy.pathname &&
                  keys.every((name, i) => coordinates[i] && fixed.searchParams.get(name) === coordinates[i]) &&
                  !sessionStorage.getItem(draftKey) && sessionStorage.getItem(key) === raw) {
                sessionStorage.setItem(draftKey, raw);
                sessionStorage.removeItem(key);
              }
            } catch { /* Keep the original text available when resolution fails. */ }
            if (signal.aborted || !form.isConnected) return;
            const recovery = document.createElement('details');
            recovery.className = 'draft-notice';
            const summary = document.createElement('summary');
            summary.textContent = 'Unsent draft from an earlier comparison. Review the text and choose a location.';
            const text = document.createElement('pre');
            text.textContent = body;
            recovery.append(summary, text);
            workspace.prepend(recovery);
          })();
        }
      } catch { /* Never remove malformed or inaccessible legacy drafts. */ }
    }
    // Preserve server-rendered recovery drafts across navigation after a native POST.
    if ((form.hasAttribute('data-recovered-review-draft') || form.closest('[data-inline-recovery]')) && contentFields.some(field => field.value)) {
      dirty = true;
      save();
    }
    form.addEventListener('input', () => { dirty = true; save(); }, { signal });
    form.addEventListener('change', () => { dirty = true; save(); }, { signal });
    form.addEventListener('submit', event => { if (!event.defaultPrevented && form.checkValidity()) { save(true); dirty = false; } }, { signal });
    form.addEventListener('moonhub:submission-rejected', () => { save(); dirty = true; }, { signal });
    document.addEventListener('moonhub:before-navigate', event => {
      if (!dirty || canStore) return;
      if (event instanceof CustomEvent && event.detail?.confirmUnstoredDraft) event.detail.hasUnstoredDraft = true;
      else event.preventDefault();
    }, { signal });
    window.addEventListener('beforeunload', event => { if (dirty && !canStore) { event.preventDefault(); event.returnValue = ''; } }, { signal });
  }
}

// Native modal dialogs provide focus containment, Escape and inert background.
function mountReviewDialog(signal: AbortSignal) {
  const dialog = document.querySelector<HTMLDialogElement>('dialog#mr-review-form');
  if (!dialog) return;
  let trigger: HTMLElement | null = null;
  const open = (source?: HTMLElement) => {
    trigger = source ?? document.querySelector<HTMLElement>('[data-review-open]');
    if (!dialog.open) dialog.showModal();
    const body = dialog.querySelector<HTMLTextAreaElement>('textarea');
    if (body?.dispatchEvent(new Event('markdown-focus', { cancelable: true }))) body.focus();
  };
  document.addEventListener('click', event => {
    const target = event.target instanceof Element ? event.target.closest<HTMLElement>('[data-review-open], [data-review-close]') : null;
    if (target?.hasAttribute('data-review-open')) open(target);
    if (target?.hasAttribute('data-review-close')) dialog.close();
  }, { signal });
  dialog.addEventListener('keydown', event => {
    if (event.key !== 'Tab') return;
    const controls = [...dialog.querySelectorAll<HTMLElement>('a[href], button:not([disabled]), input:not([type=hidden]):not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])')].filter(element => element.checkVisibility());
    const first = controls[0], last = controls.at(-1);
    if (event.shiftKey && document.activeElement === first) { event.preventDefault(); last?.focus(); }
    else if (!event.shiftKey && document.activeElement === last) { event.preventDefault(); first?.focus(); }
  }, { signal });
  dialog.addEventListener('close', () => {
    const destination = trigger?.isConnected && trigger.checkVisibility() ? trigger : [...document.querySelectorAll<HTMLElement>('[data-review-open]')].find(element => element.checkVisibility());
    destination?.focus({ preventScroll: true });
  }, { signal });
  signal.addEventListener('abort', () => { if (dialog.open) dialog.close(); }, { once: true });
  if (dialog.hasAttribute('data-review-reopen') || dialog.hasAttribute('data-draft-restored')) queueMicrotask(() => { if (!signal.aborted) open(); });
}
