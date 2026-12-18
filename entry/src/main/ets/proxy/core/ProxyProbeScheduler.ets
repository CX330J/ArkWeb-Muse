export enum ProbePriority {
  RESERVE = 0,
  MANUAL_BATCH = 1,
  ACTIVE = 2,
  AUTO_SELECT = 3
}

export interface ProbeRoundOptions {
  generation: number;
  networkEpoch: number;
  deadlineAt: number;
  chained: boolean;
  priority: ProbePriority;
  url: string;
  probeTimeoutMs: number;
  maxConcurrency?: number;
  current: () => boolean;
  probe: (node: string, url: string, budgetMs: number, pending: Set<() => void>) => Promise<number>;
  publish?: (rows: Array<ScheduledProbeResult>) => void;
}

export interface ScheduledProbeResult {
  name: string;
  delay: number;
  measuredAt: number;
  networkEpoch: number;
  url: string;
  status: string;
}

class ProbeRoundState {
  cursor: number = 0;
  closed: boolean = false;
  cancelled: boolean = false;
  rows: Array<ScheduledProbeResult> = [];
  pending: Set<() => void> = new Set<() => void>();
  publishTimer: number = -1;
  firstSuccess: boolean = false;
  release: (() => void) | null = null;
}

/** Single-flight keyspace and bounded priority rounds; stale epochs never publish. */
export class ProxyProbeScheduler {
  private requests: Map<string, Promise<number>> = new Map<string, Promise<number>>();
  private requestOwners: Map<string, Set<() => void>> = new Map<string, Set<() => void>>();
  private cancelledBackgroundGeneration: number = 0;
  private activeRound: Promise<Array<ScheduledProbeResult>> | null = null;
  private activePriority: ProbePriority = ProbePriority.RESERVE;
  private cancelRound: (() => void) | null = null;
  private oneHopConcurrency: number = 8;
  private activeRoundKey: string = '';
  private busyRoundDeferred: boolean = false;

  probeKey(node: string, url: string, networkEpoch: number,
    priority: ProbePriority = ProbePriority.ACTIVE, timeoutMs: number = 0): string {
    return node + '\u0000' + url + '\u0000' + networkEpoch.toString() +
      '\u0000' + priority.toString() + '\u0000' +
      (timeoutMs > 0 ? Math.ceil(timeoutMs / 250).toString() : 'default');
  }

  run(key: string, generation: number, networkEpoch: number,
    current: (generation: number, networkEpoch: number) => boolean,
    operation: () => Promise<number>, owner?: Set<() => void>): Promise<number> {
    const scopedKey: string = generation.toString() + '|' + key;
    const existing: Promise<number> | undefined = this.requests.get(scopedKey);
    if (existing !== undefined) { return existing; }
    let task: Promise<number> = Promise.resolve(-1);
    task = operation().then((value: number): number => {
      return current(generation, networkEpoch) ? value : -2;
    }).catch((_err: Error): number => -1).finally((): void => {
      if (this.requests.get(scopedKey) === task) { this.requests.delete(scopedKey); this.requestOwners.delete(scopedKey); }
    });
    this.requests.set(scopedKey, task);
    if (owner !== undefined) { this.requestOwners.set(scopedKey, owner); }
    return task;
  }

  cancelBackgroundReserves(): number {
    this.cancelledBackgroundGeneration++;
    if (this.activePriority === ProbePriority.RESERVE) { this.cancelRound?.(); }
    return this.cancelledBackgroundGeneration;
  }

  cancelPriority(priority: ProbePriority): void {
    if (this.activeRound !== null && this.activePriority === priority) { this.cancelRound?.(); }
  }

  backgroundGeneration(): number {
    return this.cancelledBackgroundGeneration;
  }

  pendingCount(): number {
    return this.requests.size;
  }

  wasBusyRoundDeferred(): boolean {
    const value: boolean = this.busyRoundDeferred;
    this.busyRoundDeferred = false;
    return value;
  }

  /** A caller never queues an unbounded second scan behind another owner. */
  runRound(names: Array<string>, options: ProbeRoundOptions): Promise<Array<ScheduledProbeResult>> {
    const key: string = options.generation.toString() + '|' + options.networkEpoch.toString() + '|' +
      options.priority.toString() + '|' + options.deadlineAt.toString() + '|' +
      options.probeTimeoutMs.toString() + '|' + (options.maxConcurrency ?? 0).toString() + '|' +
      (options.chained ? '1' : '0') + '|' + options.url + '|' + names.join('\u0000');
    if (this.activeRound !== null) {
      if (this.activeRoundKey === key) { return this.activeRound; }
      if (options.priority <= this.activePriority) {
        // Preserve the historical empty-row result for callers that only
        // render completed rows, but expose the reason so a manual scan never
        // translates a preemption/busy result into controller-offline (-2).
        this.busyRoundDeferred = true;
        return Promise.resolve([]);
      }
      this.cancelRound?.();
    }
    const state: ProbeRoundState = new ProbeRoundState();
    const unique: Array<string> = Array.from(new Set<string>(names));
    let task: Promise<Array<ScheduledProbeResult>> = Promise.resolve([]);
    task = this.executeRound(unique, options, state).finally((): void => {
      if (this.activeRound === task) { this.activeRound = null; this.cancelRound = null; }
    });
    this.activeRound = task;
    this.activeRoundKey = key;
    this.activePriority = options.priority;
    this.cancelRound = (): void => this.closeRound(state);
    return task;
  }

  private closeRound(state: ProbeRoundState, cancelled: boolean = true): void {
    state.closed = true;
    state.cancelled = state.cancelled || cancelled;
    if (state.publishTimer !== -1) { clearTimeout(state.publishTimer); state.publishTimer = -1; }
    // Remove canceled requests before a higher-priority round starts; its probes
    // must not inherit a canceled reserve's not-yet-settled promise.
    this.requestOwners.forEach((owner: Set<() => void>, key: string): void => {
      if (owner === state.pending) { this.requests.delete(key); this.requestOwners.delete(key); }
    });
    state.pending.forEach((cancel: () => void): void => cancel());
    state.pending.clear();
    state.release?.();
  }

  private async executeRound(names: Array<string>, options: ProbeRoundOptions,
    state: ProbeRoundState): Promise<Array<ScheduledProbeResult>> {
    let deadlineTimer: number = -1;
    const end: Promise<void> = new Promise<void>((resolve: () => void): void => {
      state.release = resolve;
      deadlineTimer = setTimeout((): void => { this.closeRound(state, false); resolve(); },
        Math.max(0, options.deadlineAt - Date.now()));
    });
    const workers: Array<Promise<void>> = [];
    const cap: number = options.chained ? 4 : this.oneHopConcurrency;
    const width: number = options.maxConcurrency !== undefined
      ? Math.max(1, Math.min(cap, options.maxConcurrency)) : cap;
    for (let i = 0; i < Math.min(width, names.length); i++) {
      workers.push(this.roundWorker(names, options, state));
    }
    try {
      await Promise.race([Promise.all(workers), end]);
      if (state.cancelled || !options.current()) { return []; }
      const successes: number = state.rows.filter((row: ScheduledProbeResult): boolean => row.delay > 0).length;
      if (!options.chained && state.rows.length >= 8) {
        this.oneHopConcurrency = successes / state.rows.length >= 0.85
          ? Math.min(12, this.oneHopConcurrency + 2) : Math.max(8, this.oneHopConcurrency - 2);
      }
      options.publish?.(state.rows.slice());
      return state.rows.slice();
    } finally {
      clearTimeout(deadlineTimer);
      this.closeRound(state, false);
    }
  }

  private async roundWorker(names: Array<string>, options: ProbeRoundOptions,
    state: ProbeRoundState): Promise<void> {
    while (!state.closed && options.current() && state.cursor < names.length) {
      const left: number = options.deadlineAt - Date.now();
      if (left <= 0) { return; }
      const name: string = names[state.cursor++];
      let delay: number = -1;
      try {
        delay = await options.probe(name, options.url, Math.min(left, options.probeTimeoutMs), state.pending);
      } catch (err) { delay = -1; }
      if (state.closed || !options.current() || Date.now() >= options.deadlineAt) { return; }
      const row: ScheduledProbeResult = { name: name, delay: delay, measuredAt: Date.now(),
        url: options.url, networkEpoch: options.networkEpoch, status: 'fresh' };
      state.rows.push(row);
      if (options.publish !== undefined) {
        if (delay > 0 && !state.firstSuccess) {
          state.firstSuccess = true;
          options.publish(state.rows.slice());
        } else if (state.publishTimer === -1) {
          state.publishTimer = setTimeout((): void => {
            state.publishTimer = -1;
            if (!state.closed && options.current()) { options.publish?.(state.rows.slice()); }
          }, 120);
        }
      }
    }
  }
}
