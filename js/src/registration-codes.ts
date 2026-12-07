export function mountRegistrationCodeCopy(signal: AbortSignal) {
  for (const button of document.querySelectorAll<HTMLButtonElement>('[data-registration-code-copy]')) {
    const code = document.getElementById(button.getAttribute('commandfor') ?? '');
    const status = button.nextElementSibling;
    const icon = button.querySelector<HTMLElement>('[data-icon]');
    if (!code || !status || !icon) continue;

    let revision = 0;
    let reset: ReturnType<typeof setTimeout> | undefined;
    signal.addEventListener('abort', () => clearTimeout(reset), { once: true });
    button.hidden = false;

    async function copy(target: HTMLElement, feedback: Element, glyph: HTMLElement) {
      clearTimeout(reset);
      const current = ++revision;
      feedback.textContent = '';
      glyph.dataset.icon = 'copy';
      try {
        await navigator.clipboard.writeText(target.textContent ?? '');
        if (signal.aborted || current !== revision) return;
        glyph.dataset.icon = 'check';
        feedback.textContent = 'Copied';
      } catch {
        if (signal.aborted || current !== revision) return;
        const selection = window.getSelection();
        if (selection) {
          const range = document.createRange();
          range.selectNodeContents(target);
          selection.removeAllRanges();
          selection.addRange(range);
        }
        feedback.textContent = 'Copy unavailable. Select and copy the code.';
      }
      reset = setTimeout(() => {
        glyph.dataset.icon = 'copy';
        feedback.textContent = '';
      }, 2500);
    }

    const invoke = () => void copy(code, status, icon);
    if ('CommandEvent' in window) {
      code.addEventListener('command', invoke, { signal });
    } else {
      button.addEventListener('click', invoke, { signal });
    }
  }
}
