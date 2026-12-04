export function mountRepoClone(signal: AbortSignal) {
  for (const details of document.querySelectorAll<HTMLDetailsElement>("details.repo-clone")) {
    const summary = details.querySelector<HTMLElement>("summary")!;
    const status = details.querySelector<HTMLElement>("[data-clone-status]");
    let copyAttempt = 0;
    for (const address of details.querySelectorAll<HTMLElement>("[data-clone-address]")) {
      const input = address.querySelector<HTMLInputElement>("[data-clone-url]")!;
      const copy = address.querySelector<HTMLButtonElement>("[data-clone-copy]")!;
      const copyIcon = copy.querySelector<HTMLElement>("[data-clone-icon]")!;
      const copyTitle = copy.title;
      let reset: ReturnType<typeof setTimeout> | undefined;
      signal.addEventListener("abort", () => clearTimeout(reset), { once: true });
      copy.disabled = false;
      input.addEventListener("click", () => input.select(), { signal });
      async function copyAddress() {
        if (!status) return;
        clearTimeout(reset);
        const attempt = ++copyAttempt;
        copyIcon.dataset.icon = "copy";
        copy.title = copyTitle;
        status.textContent = "";
        try {
          if (!navigator.clipboard?.writeText) throw new Error("Clipboard unavailable");
          await navigator.clipboard.writeText(input.value);
          if (signal.aborted || copyAttempt !== attempt) return;
          copyIcon.dataset.icon = "check";
          copy.title = "Copied";
          status.textContent = `${address.dataset.cloneAddress} URL copied.`;
        } catch {
          if (signal.aborted || copyAttempt !== attempt) return;
          input.focus();
          input.select();
          status.textContent = "Clipboard unavailable. Address selected.";
        }
        reset = setTimeout(() => {
          copyIcon.dataset.icon = "copy";
          copy.title = copyTitle;
          if (attempt === copyAttempt) status.textContent = "";
        }, 2500);
      }
      if ("CommandEvent" in window) {
        input.addEventListener("command", copyAddress, { signal });
      } else {
        copy.addEventListener("click", copyAddress, { signal });
      }
    }
    document.addEventListener("click", event => {
      if (details.open && event.target instanceof Node && !details.contains(event.target)) details.open = false;
    }, { signal });
    document.addEventListener("keydown", event => {
      if (event.key === "Escape" && details.open) {
        details.open = false;
        summary.focus();
        event.preventDefault();
      }
    }, { signal });
  }

  for (const form of document.querySelectorAll<HTMLFormElement>("[data-ssh-address-form]")) {
    const host = form.elements.namedItem("host") as HTMLInputElement;
    const port = form.elements.namedItem("port") as HTMLInputElement;
    const preview = form.querySelector<HTMLOutputElement>("[data-ssh-address-preview]")!;
    form.addEventListener("input", () => {
      const value = host.value.trim();
      if (!value) { preview.textContent = "Not configured"; return; }
      try {
        if (/[\s/@?#%\\]/.test(value) || !/^\d{1,5}$/.test(port.value) || +port.value < 1 || +port.value > 65535) throw new Error();
        const authority = value.includes(":") && !value.startsWith("[") ? `[${value}]` : value;
        const url = new URL(`ssh://git@${authority}:${port.value}/team/repository.git`);
        preview.textContent = url.href;
      } catch { preview.textContent = "Invalid SSH endpoint"; }
    }, { signal });
  }

}
