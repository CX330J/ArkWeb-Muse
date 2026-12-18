/** One generation/network-bound heartbeat timer with an in-flight single flight. */
export class HeartbeatScheduler {
  private timerId: number = -1;
  private dueAtMs: number = 0;
  private generation: number = 0;
  private networkEpoch: number = -1;
  private inFlight: Promise<void> | null = null;
  private paused: boolean = false;
  private onTimer: ((timerId: number, dueAt: number) => void) | null = null;
  private currentCheck: ((generation: number, networkEpoch: number) => boolean) | null = null;
  private runCallback: (() => Promise<void>) | null = null;
  private onStale: (() => void) | null = null;

  nextDueAt(): number { return this.dueAtMs; }
  currentNetworkEpoch(): number { return this.networkEpoch; }
  isRunning(): boolean { return this.inFlight !== null; }

  schedule(delayMs: number, generation: number, networkEpoch: number,
    current: (generation: number, networkEpoch: number) => boolean,
    run: () => Promise<void>, onTimer?: (timerId: number, dueAt: number) => void,
    onStale?: () => void): number {
    this.onTimer = onTimer ?? null;
    this.onStale = onStale ?? null;
    this.generation = generation;
    this.networkEpoch = networkEpoch;
    this.currentCheck = current;
    this.runCallback = run;
    this.dueAtMs = Date.now() + Math.max(0, delayMs);
    this.paused = false;
    if (this.timerId !== -1) { clearTimeout(this.timerId); this.timerId = -1; }
    if (this.inFlight !== null) { return -1; }
    return this.arm(current, run);
  }

  pause(): void {
    this.paused = true;
    if (this.timerId !== -1) { clearTimeout(this.timerId); this.timerId = -1; }
  }

  resume(networkEpoch: number, current: (generation: number, networkEpoch: number) => boolean,
    run: () => Promise<void>): void {
    this.paused = false;
    this.currentCheck = current;
    this.runCallback = run;
    if (networkEpoch !== this.networkEpoch) { this.dueAtMs = Date.now(); }
    this.networkEpoch = networkEpoch;
    if (this.inFlight === null && this.timerId === -1) { this.arm(current, run); }
  }

  stop(): void {
    this.generation++;
    this.dueAtMs = 0;
    this.paused = true;
    if (this.timerId !== -1) { clearTimeout(this.timerId); this.timerId = -1; }
  }

  private arm(current: (generation: number, networkEpoch: number) => boolean,
    run: () => Promise<void>): number {
    if (this.paused || this.dueAtMs <= 0 || this.inFlight !== null) { return -1; }
    const waitMs: number = Math.max(0, this.dueAtMs - Date.now());
    const generation: number = this.generation;
    const epoch: number = this.networkEpoch;
    this.timerId = setTimeout((): void => {
      this.timerId = -1;
      if (this.paused) { return; }
      if (!current(generation, epoch)) {
        this.onStale?.();
        return;
      }
      this.dueAtMs = 0;
      let task: Promise<void> = Promise.resolve();
      task = run().catch((_err: Error): void => {}).finally((): void => {
        if (this.inFlight === task) {
          this.inFlight = null;
          if (this.currentCheck !== null && this.runCallback !== null) {
            this.arm(this.currentCheck, this.runCallback);
          }
        }
      });
      this.inFlight = task;
    }, waitMs);
    this.onTimer?.(this.timerId, this.dueAtMs);
    return this.timerId;
  }
}
