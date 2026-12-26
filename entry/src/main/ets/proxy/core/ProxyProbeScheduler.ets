export enum ProbePriority {
  RESERVE = 0,
  MANUAL_BATCH = 1,
  ACTIVE = 2,
  AUTO_SELECT = 3,
  HANDOFF_RESERVE = 4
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
  owner?: Set<() => void>;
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
  currentOwners: Map<() => boolean, number> = new Map<() => boolean, number>();
  ownerCleanup: Set<() => void> = new Set<() => void>();
}

interface ProbeRunOwner {
  active: boolean;
  generation: number;
  networkEpoch: number;
  current: (generation: number, networkEpoch: number) => boolean;
  pending?: Set<() => void>;
  cancel: () => void;
}

interface ProbeRunFlight {
  task: Promise<number>;
  pending: Set<() => void>;
  owners: Set<ProbeRunOwner>;
}

/** Single-flight keyspace and bounded priority rounds; stale epochs never publish. */
export class ProxyProbeScheduler {
  private requests: Map<string, Promise<number>> = new Map<string, Promise<number>>();
  private requestOwners: Map<string, Set<ProbeRunOwner>> = new Map<string, Set<ProbeRunOwner>>();
  private requestFlights: Map<string, ProbeRunFlight> = new Map<string, ProbeRunFlight>();
  private cancelledBackgroundGeneration: number = 0;
  private activeRound: Promise<Array<ScheduledProbeResult>> | null = null;
  private activeRoundState: ProbeRoundState | null = null;
  private activePriority: ProbePriority = ProbePriority.RESERVE;
  private cancelRound: (() => void) | null = null;
  private oneHopConcurrency: number = 8;
  private activeRoundKey: string = '';
  private busyRoundDeferred: WeakSet<Promise<Array<ScheduledProbeResult>>> =
    new WeakSet<Promise<Array<ScheduledProbeResult>>>();
  private roundOwnerCancels: Map<Set<() => void>, Set<() => void>> =
    new Map<Set<() => void>, Set<() => void>>();

  probeKey(node: string, url: string, networkEpoch: number,
    priority: ProbePriority = ProbePriority.ACTIVE, timeoutMs: number = 0): string {
    return node + '\u0000' + url + '\u0000' + networkEpoch.toString() +
      '\u0000' + priority.toString() + '\u0000' +
      (timeoutMs > 0 ? Math.ceil(timeoutMs / 250).toString() : 'default');
  }

  run(key: string, generation: number, networkEpoch: number,
    current: (generation: number, networkEpoch: number) => boolean,
    operation: (pending?: Set<() => void>) => Promise<number>, owner?: Set<() => void>): Promise<number> {
    const scopedKey: string = generation.toString() + '|' + networkEpoch.toString() + '|' + key;
    let flight: ProbeRunFlight | undefined = this.requestFlights.get(scopedKey);
    if (flight === undefined) {
      const sharedPending: Set<() => void> = new Set<() => void>();
      let task: Promise<number> = Promise.resolve(-1);
      task = operation(sharedPending)
        .then((value: number): number => value)
        .catch((_err: Error): number => -1)
        .finally((): void => {
          if (this.requestFlights.get(scopedKey)?.task === task) {
            this.requestFlights.delete(scopedKey);
            this.requests.delete(scopedKey);
            this.requestOwners.delete(scopedKey);
          }
        });
      flight = { task: task, pending: sharedPending, owners: new Set<ProbeRunOwner>(),
      };
      this.requestFlights.set(scopedKey, flight);
      this.requests.set(scopedKey, task);
      this.requestOwners.set(scopedKey, flight.owners);
    }
    return this.joinProbeFlight(flight, generation, networkEpoch, current, owner);
  }

  private joinProbeFlight(flight: ProbeRunFlight, generation: number, networkEpoch: number,
    current: (generation: number, networkEpoch: number) => boolean,
    pending?: Set<() => void>): Promise<number> {
    return new Promise<number>((resolve): void => {
      let settled: boolean = false;
      const owner: ProbeRunOwner = {
        active: true, generation: generation, networkEpoch: networkEpoch,
        current: current, pending: pending, cancel: (): void => {}
      };
      const finish = (value: number): void => {
        if (settled) { return; }
        settled = true;
        owner.active = false;
        pending?.delete(owner.cancel);
        flight.owners.delete(owner);
        resolve(value);
      };
      owner.cancel = (): void => {
        if (!owner.active) { return; }
        finish(-2);
        let anotherCurrentOwner: boolean = false;
        for (const other of flight.owners) {
          if (other.active && other.current(other.generation, other.networkEpoch)) {
            anotherCurrentOwner = true;
            break;
          }
        }
        if (!anotherCurrentOwner) {
          flight.pending.forEach((cancel: () => void): void => cancel());
          flight.pending.clear();
        }
      };
      flight.owners.add(owner);
      pending?.add(owner.cancel);
      flight.task.then((value: number): void => {
        if (!owner.active) { return; }
        finish(owner.current(generation, networkEpoch) ? value : -2);
      });
    });
  }

  cancelBackgroundReserves(): number {
    this.cancelledBackgroundGeneration++;
    if (this.activePriority === ProbePriority.RESERVE) { this.cancelRound?.(); }
    return this.cancelledBackgroundGeneration;
  }

  /**
   * Cancel every in-flight round and probe flight immediately. Used on a
   * network epoch change so a stale Wi-Fi probe can never block or publish
   * into the new bearer's round.
   */
  cancelAll(): void {
    this.cancelledBackgroundGeneration++;
    this.closeRoundOnState();
    this.activeRound = null;
    this.activeRoundState = null;
    this.activeRoundKey = '';
    this.cancelRound = null;
    const flights: Array<ProbeRunFlight> = Array.from(this.requestFlights.values());
    for (const flight of flights) {
      flight.pending.forEach((cancel: () => void): void => cancel());
      flight.pending.clear();
      Array.from(flight.owners).forEach((owner: ProbeRunOwner): void => owner.cancel());
    }
    this.requestFlights.clear();
    this.requests.clear();
    this.requestOwners.clear();
  }

  private closeRoundOnState(): void {
    if (this.activeRoundState !== null) {
      this.closeRound(this.activeRoundState);
    } else {
      this.cancelRound?.();
    }
  }

  cancelPriority(priority: ProbePriority): void {
    if (this.activeRound !== null && this.activePriority === priority) { this.cancelRound?.(); }
  }

  backgroundGeneration(): number {
    return this.cancelledBackgroundGeneration;
  }

  pendingCount(): number {
    return this.requestFlights.size;
  }

  wasBusyRoundDeferred(round: Promise<Array<ScheduledProbeResult>>): boolean {
    return this.busyRoundDeferred.delete(round);
  }

  cancelRoundOwner(owner: Set<() => void>): void {
    const cancels: Set<() => void> | undefined = this.roundOwnerCancels.get(owner);
    if (cancels === undefined) { return; }
    Array.from(cancels).forEach((cancel: () => void): void => cancel());
  }

  /** A caller never queues an unbounded second scan behind another owner. */
  runRound(names: Array<string>, options: ProbeRoundOptions): Promise<Array<ScheduledProbeResult>> {
    const key: string = options.generation.toString() + '|' + options.networkEpoch.toString() + '|' +
      options.priority.toString() + '|' + options.deadlineAt.toString() + '|' +
      options.probeTimeoutMs.toString() + '|' + (options.maxConcurrency ?? 0).toString() + '|' +
      (options.chained ? '1' : '0') + '|' + options.url + '|' + names.join('\u0000');
    if (this.activeRound !== null) {
      if (this.activeRoundKey === key) {
        const state: ProbeRoundState | null = this.activeRoundState;
        if (state !== null) {
          this.addRoundOwner(state, options.current, options.owner);
        }
        const shared: Promise<Array<ScheduledProbeResult>> = this.activeRound;
        return shared.then((rows: Array<ScheduledProbeResult>): Array<ScheduledProbeResult> =>
          options.current() ? rows : []);
      }
      if (options.priority <= this.activePriority) {
        // Preserve the historical empty-row result for callers that only
        // render completed rows, but expose the reason so a manual scan never
        // translates a preemption/busy result into controller-offline (-2).
        const deferred: Promise<Array<ScheduledProbeResult>> = Promise.resolve([]);
        this.busyRoundDeferred.add(deferred);
        return deferred;
      }
      this.cancelRound?.();
    }
    const state: ProbeRoundState = new ProbeRoundState();
    this.addRoundOwner(state, options.current, options.owner);
    const unique: Array<string> = Array.from(new Set<string>(names));
    let task: Promise<Array<ScheduledProbeResult>> = Promise.resolve([]);
    task = this.executeRound(unique, options, state).finally((): void => {
      if (this.activeRound === task) {
        this.activeRound = null;
        this.activeRoundState = null;
        this.cancelRound = null;
      }
    });
    this.activeRound = task;
    this.activeRoundState = state;
    this.activeRoundKey = key;
    this.activePriority = options.priority;
    this.cancelRound = (): void => this.closeRound(state);
    return task.then((rows: Array<ScheduledProbeResult>): Array<ScheduledProbeResult> =>
      options.current() ? rows : []);
  }

  private addRoundOwner(state: ProbeRoundState, current: () => boolean,
    owner?: Set<() => void>): void {
    const previous: number = state.currentOwners.get(current) ?? 0;
    state.currentOwners.set(current, previous + 1);
    if (owner === undefined) { return; }
    let cancels: Set<() => void> | undefined = this.roundOwnerCancels.get(owner);
    if (cancels === undefined) {
      cancels = new Set<() => void>();
      this.roundOwnerCancels.set(owner, cancels);
    }
    const ownedCancels: Set<() => void> = cancels;
    let active: boolean = true;
    let cancel: () => void = (): void => {};
    let cleanup: () => void = (): void => {};
    const release = (): boolean => {
      if (!active) { return false; }
      active = false;
      const count: number = state.currentOwners.get(current) ?? 0;
      if (count <= 1) { state.currentOwners.delete(current); }
      else { state.currentOwners.set(current, count - 1); }
      owner.delete(cancel);
      ownedCancels.delete(cancel);
      state.ownerCleanup.delete(cleanup);
      if (ownedCancels.size === 0) { this.roundOwnerCancels.delete(owner); }
      return true;
    };
    cancel = (): void => {
      if (release() && !this.roundCurrent(state)) { this.closeRound(state); }
    };
    cleanup = (): void => { release(); };
    ownedCancels.add(cancel);
    state.ownerCleanup.add(cleanup);
    owner.add(cancel);
  }

  private closeRound(state: ProbeRoundState, cancelled: boolean = true): void {
    state.closed = true;
    state.cancelled = state.cancelled || cancelled;
    if (state.publishTimer !== -1) { clearTimeout(state.publishTimer); state.publishTimer = -1; }
    state.ownerCleanup.forEach((cleanup: () => void): void => cleanup());
    state.ownerCleanup.clear();
    // Remove canceled requests before a higher-priority round starts; its probes
    // must not inherit a canceled reserve's not-yet-settled promise.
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
      if (state.cancelled || !this.roundCurrent(state)) { return []; }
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
    while (!state.closed && this.roundCurrent(state) && state.cursor < names.length) {
      const left: number = options.deadlineAt - Date.now();
      if (left <= 0) { return; }
      const name: string = names[state.cursor++];
      let delay: number = -1;
      try {
        delay = await options.probe(name, options.url, Math.min(left, options.probeTimeoutMs), state.pending);
      } catch (err) { delay = -1; }
      if (state.closed || !this.roundCurrent(state) || Date.now() >= options.deadlineAt) { return; }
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
            if (!state.closed && this.roundCurrent(state)) { options.publish?.(state.rows.slice()); }
          }, 120);
        }
      }
    }
  }

  private roundCurrent(state: ProbeRoundState): boolean {
    if (state.currentOwners.size === 0) { return false; }
    for (const current of state.currentOwners.keys()) {
      if (current()) { return true; }
    }
    return false;
  }
}
