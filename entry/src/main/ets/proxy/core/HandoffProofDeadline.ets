/**
 * The short deadline only applies when another eligible route has a fresh
 * delay sample. Selection writes and controller readbacks stay ordered, but
 * every request consumes the same absolute budget. Network changes cancel
 * probes separately and never cancel these route mutations out of order.
 */
export class HandoffProofDeadline {
  private readonly started: number;
  private readonly withReserveMs: number;
  private readonly hardMs: number;
  private timer: number = -1;
  private revision: number = 0;
  private reserveReady: boolean = false;
  private cancels: Set<() => void> = new Set<() => void>();
  private closed: boolean = false;
  expired: boolean = false;

  constructor(started: number, withReserveMs: number, hardMs: number) {
    this.started = started;
    this.withReserveMs = Math.min(withReserveMs, hardMs);
    this.hardMs = hardMs;
  }

  attach(cancel: () => void): void {
    if (this.closed) { return; }
    this.cancels.add(cancel);
    this.arm();
  }

  detach(cancel: () => void): void {
    if (!this.cancels.delete(cancel)) { return; }
    if (this.cancels.size === 0) { this.clearTimer(); }
  }

  markReserveReady(): void {
    if (this.closed || this.reserveReady) { return; }
    this.reserveReady = true;
    this.arm();
  }

  finish(): void {
    const budget: number = this.reserveReady ? this.withReserveMs : this.hardMs;
    const wasExpired: boolean = this.expired ||
      (!this.closed && Date.now() >= this.started + budget);
    this.closed = true;
    this.cancels.clear();
    this.clearTimer();
    this.expired = wasExpired;
  }

  /** True once the deadline elapsed, even if no cancel was attached at the time. */
  isExpired(): boolean {
    return this.expired;
  }

  remainingMs(): number {
    if (this.closed || this.expired) { return 0; }
    const budget: number = this.reserveReady ? this.withReserveMs : this.hardMs;
    const remaining: number = Math.min(budget, this.started + budget - Date.now());
    if (remaining <= 0) {
      this.expired = true;
      return 0;
    }
    return remaining;
  }

  private clearTimer(): void {
    this.revision++;
    if (this.timer !== -1) { clearTimeout(this.timer); this.timer = -1; }
  }

  private arm(): void {
    if (this.cancels.size === 0) { return; }
    this.clearTimer();
    const revision: number = this.revision;
    const remaining: number = this.remainingMs();
    if (remaining <= 0) { this.expire(); return; }
    this.timer = setTimeout((): void => {
      if (this.closed || this.revision !== revision) { return; }
      this.timer = -1;
      this.expire();
    }, remaining);
  }

  private expire(): void {
    // Expiration is a property of time, not of how many probes happened to be
    // attached when the timer fired. Record it unconditionally so finish() or a
    // late attach() can never observe a live deadline after expiry.
    this.expired = true;
    if (this.closed) { return; }
    if (this.cancels.size === 0) {
      this.clearTimer();
      return;
    }
    const pending: Array<() => void> = [];
    this.cancels.forEach((cancel: () => void): void => { pending.push(cancel); });
    this.finish();
    pending.forEach((cancel: () => void): void => { cancel(); });
  }
}
