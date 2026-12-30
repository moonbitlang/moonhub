// Lazy custom-element router: keeps Blob / legacy diff code views decoupled
// from the structured MoonDiff workspace so pages only download and parse the
// element implementation they actually render.

let codeViewPromise: Promise<typeof import("./code-view-elements")> | undefined;
function loadCodeView() {
  if (!codeViewPromise) {
    codeViewPromise = import("./code-view-elements").catch((error) => {
      codeViewPromise = undefined;
      throw error;
    });
  }
  return codeViewPromise;
}

let structuredDiffPromise: Promise<unknown> | undefined;
function ensureStructuredDiff() {
  if (
    !structuredDiffPromise &&
    !customElements.get("moonhub-structured-diff") &&
    document.querySelector("moonhub-structured-diff")
  ) {
    structuredDiffPromise = import("./structured-diff").catch((error) => {
      structuredDiffPromise = undefined;
      document.documentElement.dataset.diffFallbackActive = "true";
      console.error("Structured diff unavailable", error);
    });
  }
}

class MoonhubCommitDiffElement extends HTMLElement {
  #dispose?: () => void;
  #token = 0;

  connectedCallback() {
    const token = ++this.#token;
    queueMicrotask(() => {
      if (!this.isConnected || this.#token !== token || this.#dispose) return;
      void loadCodeView()
        .then((mod) => {
          if (!this.isConnected || this.#token !== token || this.#dispose) return;
          this.#dispose = mod.mountCommitDiff(this);
        })
        .catch((error) => {
          console.error("moonhub commit diff failed to load", error);
        });
    });
  }

  disconnectedCallback() {
    this.#token++;
    this.#dispose?.();
    this.#dispose = undefined;
  }
}

class MoonhubFileViewElement extends HTMLElement {
  #dispose?: () => void;
  #token = 0;

  connectedCallback() {
    const token = ++this.#token;
    queueMicrotask(() => {
      if (!this.isConnected || this.#token !== token || this.#dispose) return;
      void loadCodeView()
        .then((mod) => {
          if (!this.isConnected || this.#token !== token || this.#dispose) return;
          this.#dispose = mod.mountFileView(this);
        })
        .catch((error) => {
          console.error("moonhub file view failed to load", error);
        });
    });
  }

  disconnectedCallback() {
    this.#token++;
    this.#dispose?.();
    this.#dispose = undefined;
  }
}

if (!customElements.get("moonhub-commit-diff")) {
  customElements.define("moonhub-commit-diff", MoonhubCommitDiffElement);
}

if (!customElements.get("moonhub-file-view")) {
  customElements.define("moonhub-file-view", MoonhubFileViewElement);
}

ensureStructuredDiff();
document.addEventListener("moonhub:rendered", ensureStructuredDiff);
document.addEventListener("moonhub:navigated", ensureStructuredDiff);

export {};
