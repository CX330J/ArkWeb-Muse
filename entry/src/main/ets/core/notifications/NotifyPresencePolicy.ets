/**
 * Event-driven foreground / local-receiver presence leases for cloud notify.
 *
 * The gateway suppresses Huawei Push only while a device holds an unexpired
 * lease. This helper has no timers and no I/O: callers invoke
 * `buildNotifyPresencePatch` (or `state.next`) on foreground, background and
 * local-receiver transitions, and opportunistically from an existing heartbeat
 * while a lease must outlive a long session. Repeated observations after the
 * initial sync return null, and an active lease is renewed only when less than
 * 30 seconds remain.
 *
 * Renewal requires those occasional heartbeat calls; transitions alone cannot
 * keep a lease alive. The defaults stay one second inside the server maxima
 * (299s foreground, 119s local-ready) so the repository's 30-second presence
 * heartbeat reaches each renewal tick with 29 seconds remaining. With exact
 * 300s/120s leases, a tick landing at 270s/90s would see exactly 30 seconds
 * left, skip the strict <30s renewal, and let the lease expire before the next
 * tick. Any non-aligned or faster heartbeat works as well.
 *
 * If a PATCH request fails, call `markUnsynced()` so the next invocation
 * re-emits the current desired leases, including a clearing `{0, 0}` patch.
 */
export const NOTIFY_FOREGROUND_TTL_SECONDS: number = 299;
export const NOTIFY_LOCAL_READY_TTL_SECONDS: number = 119;
export const NOTIFY_PRESENCE_RENEWAL_MARGIN_SECONDS: number = 30;

export interface NotifyPresencePatch {
  foregroundTtlSeconds: number;
  localReadyTtlSeconds: number;
}

export class NotifyPresenceState {
  foregroundLeaseActive: boolean = false;
  localReadyLeaseActive: boolean = false;
  foregroundUntilMs: number = 0;
  localReadyUntilMs: number = 0;
  syncRequired: boolean = false;

  /**
   * Return the PATCH body to send, or null when the server already has
   * sufficient leases for the current state. State advances only when a PATCH
   * is emitted; the initial state is treated as background with no local
   * receiver, so no zero lease is sent until a transition, reset or
   * markUnsynced requires it.
   */
  public next(foreground: boolean, localReady: boolean, nowMs: number = Date.now()): NotifyPresencePatch | null {
    const safeNow: number = Number.isFinite(nowMs) ? Math.floor(nowMs) : Date.now();
    const wantForeground: boolean = foreground === true;
    // Foreground handling already covers the user; only background processes
    // advertise a local web-receiver lease.
    const wantLocalReady: boolean = !wantForeground && localReady === true;
    const foregroundChanged: boolean = wantForeground !== this.foregroundLeaseActive;
    const localReadyChanged: boolean = wantLocalReady !== this.localReadyLeaseActive;
    const renewalMarginMs: number = NOTIFY_PRESENCE_RENEWAL_MARGIN_SECONDS * 1000;
    const foregroundNeedsRenewal: boolean = wantForeground &&
      this.foregroundUntilMs - safeNow < renewalMarginMs;
    const localReadyNeedsRenewal: boolean = wantLocalReady &&
      this.localReadyUntilMs - safeNow < renewalMarginMs;
    if (!this.syncRequired && !foregroundChanged && !localReadyChanged &&
      !foregroundNeedsRenewal && !localReadyNeedsRenewal) {
      return null;
    }
    const foregroundTtlSeconds: number = wantForeground ? NOTIFY_FOREGROUND_TTL_SECONDS : 0;
    const localReadyTtlSeconds: number = wantLocalReady ? NOTIFY_LOCAL_READY_TTL_SECONDS : 0;
    this.foregroundLeaseActive = wantForeground;
    this.localReadyLeaseActive = wantLocalReady;
    this.foregroundUntilMs = foregroundTtlSeconds > 0 ? safeNow + foregroundTtlSeconds * 1000 : 0;
    this.localReadyUntilMs = localReadyTtlSeconds > 0 ? safeNow + localReadyTtlSeconds * 1000 : 0;
    this.syncRequired = false;
    const patch: NotifyPresencePatch = {
      foregroundTtlSeconds: foregroundTtlSeconds,
      localReadyTtlSeconds: localReadyTtlSeconds
    };
    return patch;
  }

  public update(foreground: boolean, localReady: boolean, nowMs: number = Date.now()): NotifyPresencePatch | null {
    return this.next(foreground, localReady, nowMs);
  }

  /** Re-emit the current desired leases on the next invocation after a failed PATCH. */
  public markUnsynced(): void {
    this.syncRequired = true;
  }

  /** Forget sent leases after logout, account switch or binding replacement. */
  public reset(): void {
    this.foregroundLeaseActive = false;
    this.localReadyLeaseActive = false;
    this.foregroundUntilMs = 0;
    this.localReadyUntilMs = 0;
    // Force the next observation to re-sync, including a clearing {0, 0}.
    this.syncRequired = true;
  }
}

/** Stateful convenience wrapper for callers that keep a NotifyPresenceState. */
export function buildNotifyPresencePatch(state: NotifyPresenceState, foreground: boolean,
  localReady: boolean, nowMs: number = Date.now()): NotifyPresencePatch | null {
  return state.next(foreground, localReady, nowMs);
}
