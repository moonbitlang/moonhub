export function mountRetentionControls(signal: AbortSignal) {
  const container = document.querySelector<HTMLElement>('[data-retention-settings]');
  if (!container) return;
  const inputs = Array.from(container.querySelectorAll<HTMLInputElement>('[data-retention-preview-input]'));
  const cleanupForm = container.querySelector<HTMLFormElement>('[data-retention-cleanup-form]');
  const summary = container.querySelector<HTMLElement>('[data-retention-preview-summary]');
  const staleNotice = container.querySelector<HTMLElement>('[data-retention-stale-notice]');
  const confirmBox = container.querySelector<HTMLInputElement>('[data-retention-confirm]');
  const submitButton = container.querySelector<HTMLButtonElement>('[data-retention-cleanup-submit]');
  if (!inputs.length || !cleanupForm || !submitButton) return;

  const sync = () => {
    let dirty = false;
    for (const input of inputs) {
      const key = input.dataset.retentionPreviewInput ?? '';
      const current = input.value.trim();
      const previewed = (input.dataset.previewValue ?? '').trim();
      const hidden = cleanupForm.querySelector<HTMLInputElement>(`[data-retention-cleanup-field="${key}"]`);
      if (hidden) hidden.value = current;
      if (current !== previewed) dirty = true;
    }
    if (summary) {
      if (dirty) summary.dataset.stale = 'true';
      else delete summary.dataset.stale;
    }
    if (staleNotice) staleNotice.hidden = !dirty;
    if (confirmBox) {
      if (dirty) confirmBox.checked = false;
      confirmBox.disabled = dirty;
    }
    submitButton.disabled = dirty || (confirmBox ? !confirmBox.checked : false);
  };

  for (const input of inputs) {
    input.addEventListener('input', sync, { signal });
    input.addEventListener('change', sync, { signal });
  }
  confirmBox?.addEventListener('change', sync, { signal });
  sync();
}
