export enum Priority { Action, Visible, Preload }

export interface DiffSubscription<T> {
  promise: Promise<T>;
  setPriority(priority: Priority): void;
  release(): void;
}

class Task<T> {
  consumers = new Map<symbol, Priority>();
  controller = new AbortController();
  timeout?: number;
  cancellation?: number;
  resolve!: (value: T) => void;
  reject!: (error: unknown) => void;
  promise = new Promise<T>((resolve, reject) => { this.resolve = resolve; this.reject = reject; });

  constructor(readonly key: string, readonly load: (signal: AbortSignal) => Promise<T>) {}

  get priority(): Priority {
    return Math.min(Priority.Preload, ...this.consumers.values());
  }
}

export class DiffScheduler<T> {
  private tasks = new Map<string, Task<T>>();
  private running = new Set<Task<T>>();
  private scheduled = false;

  subscribe(key: string, priority: Priority, load: (signal: AbortSignal) => Promise<T>): DiffSubscription<T> {
    const task = this.tasks.get(key) ?? new Task(key, load);
    this.tasks.set(key, task);
    clearTimeout(task.cancellation);
    const consumer = Symbol();
    task.consumers.set(consumer, priority);
    this.schedule();
    return {
      promise: task.promise,
      setPriority: next => {
        if (!task.consumers.has(consumer) || task.consumers.get(consumer) === next) return;
        task.consumers.set(consumer, next);
        this.schedule();
      },
      release: () => {
        if (!task.consumers.delete(consumer)) return;
        if (!task.consumers.size) {
          if (!this.running.has(task)) this.cancel(task);
          else task.cancellation = window.setTimeout(() => this.cancel(task), 200);
        }
        this.schedule();
      },
    };
  }

  dispose() {
    for (const task of this.tasks.values()) this.cancel(task);
  }

  // Batch priority changes from the same render before assigning slots.
  private schedule() {
    if (this.scheduled) return;
    this.scheduled = true;
    queueMicrotask(() => {
      this.scheduled = false;
      this.drain();
    });
  }

  private drain() {
    // Map iteration preserves arrival order within each priority.
    const queue = [...this.tasks.values()].filter(task => !this.running.has(task))
      .sort((a, b) => a.priority - b.priority);
    for (const task of queue) {
      if (this.running.size >= 2) {
        if (task.priority !== Priority.Action) return;
        const abandoned = [...this.running].find(active => !active.consumers.size);
        if (!abandoned) return;
        this.cancel(abandoned);
      }
      if (task.priority === Priority.Preload && [...this.running].some(active => active.priority === Priority.Preload)) return;
      this.running.add(task);
      task.timeout = window.setTimeout(() => this.cancel(task, new Error("File loading timed out. Retry this file.")), 15000);
      task.load(task.controller.signal).then(
        value => { if (this.remove(task)) task.resolve(value); },
        error => { if (this.remove(task)) task.reject(error); },
      );
    }
  }

  private cancel(task: Task<T>, error?: Error) {
    if (!this.remove(task)) return;
    task.controller.abort();
    task.reject(error ?? task.controller.signal.reason);
  }

  private remove(task: Task<T>) {
    if (this.tasks.get(task.key) !== task) return false;
    clearTimeout(task.timeout);
    clearTimeout(task.cancellation);
    task.consumers.clear();
    this.tasks.delete(task.key);
    if (this.running.delete(task)) this.schedule();
    return true;
  }
}
