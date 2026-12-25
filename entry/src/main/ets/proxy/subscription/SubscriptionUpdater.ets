/**
 * SubscriptionUpdater.ets — foreground interval-based subscription refresh.
 *
 * Design (carried from the vetted reference, adapted to the DI contract):
 *  - FOREGROUND ONLY: callers (Phase 2 page lifecycle) invoke maybeUpdate()
 *    when returning to foreground / on timers. Background updates fight the
 *    continuous task and kernel rebuilds.
 *  - Persisted 8-HOUR IDLE WINDOW so cold process restarts do not repeat due
 *    checks and fetches on every launch.
 *  - SKIP WHEN BUSY: refreshing the active subscription may restart the
 *    kernel; interleaving with a mode switch or probe batch fails both.
 *  - NEVER auto-updates a subscription that has never been fetched
 *    (updatedAt == 0): adding already fetched it once.
 *  - ANY successful refresh (active or not) triggers the pool-reload
 *    callback: every saved airport contributes to the live merged Mihomo
 *    pool, so a non-active provider update changes the kernel config too.
 */

import { redactUrlSecrets, Subscriptions } from './Subscriptions';
import { SubscriptionRecord } from '../../contracts/ProxyContracts';
import { IPreferencesStore } from '../../contracts/CoreContracts';
import { appLogger } from '../../core/logging/SafeLogger';

/** Default hours when the subscription did not declare an interval. */
const DEFAULT_INTERVAL_HOURS: number = 24;
/** Persisted idle window between automatic due checks (8 hours). */
export const SUBSCRIPTION_CHECK_IDLE_TTL_MS: number = 8 * 60 * 60 * 1000;
const CHECK_THROTTLE_MS: number = SUBSCRIPTION_CHECK_IDLE_TTL_MS;
const CHECK_RETRY_BACKOFF_MS: number = 10 * 60 * 1000;
const LAST_CHECKED_AT_KEY: string = 'subscriptions.autoLastCheckedAt';

export interface UpdateOutcome {
  updated: boolean;
  subscriptionId: string;
  error?: string;
}

/**
 * Optional silent-refresh hooks (all optional so existing call sites and
 * unit-test signatures stay 100 % source compatible).
 */
export interface UpdateHooks {
  /**
   * Signature of the live candidate pool BEFORE the fetch. When the signature
   * after the refresh is identical, `onPoolReload` is skipped entirely: a
   * provider that returns the same node list must never restart the kernel.
   */
  computeSignature?: () => string;
  /** Called only when the pool actually changed (kernel reload / hot reload). */
  onPoolReload?: () => Promise<boolean>;
}

/** Pure due-check (unit-testable): lastFetchAt<=0 means "never fetched". */
export function subscriptionDue(updatedAt: number, intervalHours: number, now: number): boolean {
  if (updatedAt <= 0) {
    return false;
  }
  const hours: number = intervalHours > 0 ? intervalHours : DEFAULT_INTERVAL_HOURS;
  return now - updatedAt >= hours * 3600000;
}

export class SubscriptionUpdater {
  /** Single-flight guard: concurrent triggers share one round. */
  private static inFlight: Promise<UpdateOutcome | null> | null = null;
  private static inFlightOwner: Subscriptions | null = null;
  private static lastCheckAt: number = 0;

  /**
   * Run a throttled check. Fire-and-forget friendly; resolves null when the
   * round was skipped (throttled / busy / nothing due / nothing updated).
   */
  static maybeUpdate(subs: Subscriptions, isBusy: () => boolean,
    onActiveUpdated: () => Promise<boolean>, hooks?: UpdateHooks,
    prefs?: IPreferencesStore): Promise<UpdateOutcome | null> {
    if (SubscriptionUpdater.inFlight !== null) {
      return SubscriptionUpdater.inFlightOwner === subs ? SubscriptionUpdater.inFlight : Promise.resolve(null);
    }
    const now: number = Date.now();
    const persistedCheckAt: number = prefs !== undefined
      ? prefs.getNumber(LAST_CHECKED_AT_KEY, 0) : 0;
    const latestCheckAt: number = Math.max(SubscriptionUpdater.lastCheckAt, persistedCheckAt);
    const throttled: boolean = now - latestCheckAt < CHECK_THROTTLE_MS;
    if (throttled && (!subs.registrySavePending || now - subs.registrySaveFailedAt < CHECK_RETRY_BACKOFF_MS)) {
      return Promise.resolve(null);
    }
    const round: Promise<UpdateOutcome | null> = throttled
      ? subs.retryPendingRegistrySave().then((): null => null)
      : SubscriptionUpdater.run(subs, isBusy, onActiveUpdated, hooks, prefs);
    const task: Promise<UpdateOutcome | null> =
      round.then(
        (value: UpdateOutcome | null): UpdateOutcome | null => {
          SubscriptionUpdater.inFlight = null;
          SubscriptionUpdater.inFlightOwner = null;
          return value;
        },
        (err: Object): null => {
          // Release the single-flight guard BEFORE logging: a throwing logger
          // or a non-serialisable error must never wedge future rounds.
          SubscriptionUpdater.inFlight = null;
          SubscriptionUpdater.inFlightOwner = null;
          try {
            // Redacted: exception text may embed the failing subscription URL.
            appLogger.warn('SubscriptionUpdater', redactUrlSecrets(
              'SubscriptionUpdater: round failed ' + JSON.stringify(err)));
          } catch (ignored) {
            // Best-effort logging only.
          }
          return null;
        });
    SubscriptionUpdater.inFlight = task;
    SubscriptionUpdater.inFlightOwner = subs;
    return task;
  }

  private static async run(subs: Subscriptions, isBusy: () => boolean,
    onActiveUpdated: () => Promise<boolean>, hooks?: UpdateHooks,
    prefs?: IPreferencesStore): Promise<UpdateOutcome | null> {
    await subs.init();
    const now: number = Date.now();
    if (subs.registrySavePending) {
      await subs.retryPendingRegistrySave();
    }
    const signatureHook: (() => string) | undefined =
      hooks !== undefined ? hooks.computeSignature : undefined;
    const signatureBefore: string = signatureHook !== undefined ? signatureHook() : '';
    const records: Array<SubscriptionRecord> = subs.list();
    const due: Array<SubscriptionRecord> = [];
    for (let i = 0; i < records.length; i++) {
      const s: SubscriptionRecord = records[i];
      // Paste-only subscriptions and unrecoverable redacted-only records have
      // no fetchable source: attempting them every interval would only log a
      // failure and poison the round outcome, so they are never "due".
      if (subs.hasRefreshableSource(s.id) &&
        subscriptionDue(s.updatedAt, s.updateIntervalHours, now)) {
        due.push(s);
      }
    }
    if (due.length === 0) {
      await SubscriptionUpdater.recordLastCheck(now, !subs.registrySavePending, prefs);
      return null;
    }
    // Kernel busy (switching / probing): do not interleave. The throttle is
    // deliberately NOT advanced: a foreground return that lands during a mode
    // switch must not postpone the next attempt by the full idle window.
    if (isBusy()) {
      return null;
    }
    let freshAny: boolean = false;
    try {
      const activeId: string = subs.getActiveId();
      let updatedAny: boolean = false;
      let errorText: string = '';
      for (let i = 0; i < due.length; i++) {
        const sub: SubscriptionRecord = due[i];
        const result = await subs.refreshSubscription(sub.id);
        if (result.poolChanged === true) { updatedAny = true; }
        if (result.ok) {
          // Cache fallback is usable data, but it is not a pool update and
          // must never restart the kernel or report a successful refresh.
          if (result.fromCache !== true) { updatedAny = true; }
          if (result.fromCache !== true && result.memoryOnly !== true && result.registrySaveFailed !== true &&
            result.error === undefined) {
            freshAny = true;
          }
          if (result.registrySaveFailed === true) {
            errorText = '节点缓存已更新，订阅信息保存失败';
            appLogger.warn('SubscriptionUpdater', errorText);
          } else if (result.error !== undefined) {
            errorText = result.error;
            // Fetch failed but the last-known-good cache was kept: surface it
            // (redacted) without failing the round.
            appLogger.warn('SubscriptionUpdater', redactUrlSecrets('SubscriptionUpdater: [' + sub.name + '] ' + result.error));
          }
        } else {
          errorText = result.error !== undefined ? result.error : 'subscription update failed';
          appLogger.warn('SubscriptionUpdater', redactUrlSecrets('SubscriptionUpdater: [' + sub.name + '] ' + errorText));
        }
      }
      // EVERY saved airport feeds the live merged pool, so a successful update
      // of ANY subscription (not just the active one) needs a kernel reload —
      // but ONLY when the real candidate pool actually changed. An identical
      // node list skips the reload entirely (zero disconnect).
      if (updatedAny) {
        const signatureAfter: string = signatureHook !== undefined ? signatureHook() : '';
        const unchanged: boolean = signatureHook !== undefined && signatureBefore === signatureAfter;
        if (unchanged) {
          return {
            updated: true,
            subscriptionId: activeId,
            error: errorText.length > 0 ? errorText : undefined
          };
        }
        const reload: () => Promise<boolean> = hooks !== undefined && hooks.onPoolReload !== undefined
          ? hooks.onPoolReload : onActiveUpdated;
        const restarted: boolean = await reload();
        if (!restarted) {
          errorText = errorText.length > 0 ? errorText : 'kernel reload after update failed';
        }
      }
      return {
        updated: updatedAny,
        subscriptionId: activeId,
        error: errorText.length > 0 ? errorText : undefined
      };
    } finally {
      await SubscriptionUpdater.recordLastCheck(now, freshAny && !subs.registrySavePending, prefs);
    }
  }

  private static async recordLastCheck(now: number, complete: boolean, prefs?: IPreferencesStore): Promise<void> {
    const checkAt: number = complete ? now : now - CHECK_THROTTLE_MS + CHECK_RETRY_BACKOFF_MS;
    SubscriptionUpdater.lastCheckAt = checkAt;
    if (prefs === undefined) { return; }
    try {
      await prefs.putNumber(LAST_CHECKED_AT_KEY, checkAt);
    } catch (err) {
      // Throttling is best-effort; a storage fault must not hide a due refresh.
      appLogger.warn('SubscriptionUpdater', 'last-check timestamp could not be persisted');
    }
  }
}
