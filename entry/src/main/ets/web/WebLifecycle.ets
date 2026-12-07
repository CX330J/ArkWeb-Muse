/**
 * WebLifecycle.ets — renderer-crash recovery, BFCache tuning, engine prewarm.
 *
 * Pure, unit-testable policy logic (RenderRecoveryPolicy) plus thin
 * try/catch-guarded helpers around verified `webview.WebviewController`
 * APIs (`setBackForwardCacheOptions` WV:4651, static
 * `prepareForPageLoad` WV:3843, static `enableBackForwardCache` WV:4641).
 */
import { webview } from '@kit.ArkWeb';

/** Why the renderer process exited (mirrors web.d.ts RenderExitReason). */
export type RenderExitReasonKind = 'crash' | 'killed' | 'oom' | 'other';

/** Cap for reloads triggered by real renderer crashes. */
export const MAX_CRASH_RELOADS: number = 5;
/** Cap for reloads triggered by other abnormal renderer exits. */
export const MAX_OTHER_RELOADS: number = 10;

/** Exponential backoff ladder in ms (crash attempt 1..5 / other 1..5+). */
const BACKOFF_LADDER_MS: Array<number> = [300, 600, 1200, 2400, 4000];

/**
 * Tracks renderer exit counts and decides when/whether the web host may
 * reload the page. Defers reloads while the component is invisible and
 * resets all counters on a successful page end.
 */
export class RenderRecoveryPolicy {
  private crashReloads: number = 0;
  private otherReloads: number = 0;
  private pageVisible: boolean = true;
  private pendingReload: boolean = false;
  private lastReason: RenderExitReasonKind = 'other';

  /**
   * Feed a renderer-exit event in. `reason` maps from
   * `web.d.ts` RenderExitReason: ProcessCrashed/ProcessAbnormalTermination →
   * 'crash', ProcessWasKilled → 'killed', ProcessOom → 'oom',
   * ProcessExitUnknown → 'other'. 'killed' counts against the crash cap
   * (SIGKILL of the renderer is still a renderer loss), 'oom'/'other'
   * against the softer cap.
   */
  onRenderExited(reason: RenderExitReasonKind): void {
    this.lastReason = reason;
    if (reason === 'crash' || reason === 'killed') {
      this.crashReloads++;
    } else {
      this.otherReloads++;
    }
    if (this.shouldReloadNow()) {
      this.pendingReload = true;
    }
  }

  /** Map a `RenderExitReason` enum value onto the policy reason kind. */
  static reasonFromEnum(renderExitReason: number): RenderExitReasonKind {
    // web.d.ts RenderExitReason: 0 ProcessAbnormalTermination, 1 ProcessWasKilled,
    // 2 ProcessCrashed, 3 ProcessOom, 4 ProcessExitUnknown.
    if (renderExitReason === 0 || renderExitReason === 2) {
      return 'crash';
    }
    if (renderExitReason === 1) {
      return 'killed';
    }
    if (renderExitReason === 3) {
      return 'oom';
    }
    return 'other';
  }

  /** True when a reload is currently permitted (cap not exceeded). */
  private shouldReloadNow(): boolean {
    if (this.lastReason === 'crash' || this.lastReason === 'killed') {
      return this.crashReloads <= MAX_CRASH_RELOADS;
    }
    return this.otherReloads <= MAX_OTHER_RELOADS;
  }

  /** Backoff delay in ms for the just-recorded exit (0 = reload now). */
  getBackoffDelayMs(): number {
    const attempt: number = this.lastReason === 'crash' || this.lastReason === 'killed'
      ? this.crashReloads
      : this.otherReloads;
    if (attempt <= 0) {
      return 0;
    }
    if (attempt > BACKOFF_LADDER_MS.length) {
      return BACKOFF_LADDER_MS[BACKOFF_LADDER_MS.length - 1];
    }
    return BACKOFF_LADDER_MS[attempt - 1];
  }

  /**
   * Whether the host should reload right now: a reload was granted, the
   * caps were not exceeded, and the component is visible. When the page is
   * invisible the reload is deferred (`isReloadPending()` stays true) until
   * `onPageVisible(true)` is called.
   */
  shouldReloadNow2(): boolean {
    if (!this.pendingReload) {
      return false;
    }
    return this.pageVisible;
  }

  /** Called from `onVisibleAreaChange` / visibility observers. */
  onPageVisible(visible: boolean): void {
    this.pageVisible = visible;
  }

  /** True while a deferred reload is waiting for the page to become visible. */
  isReloadPending(): boolean {
    return this.pendingReload && !this.pageVisible;
  }

  /** Consume the granted reload (host performs it after the backoff delay). */
  consumeReload(): boolean {
    if (!this.pendingReload || !this.pageVisible) {
      return false;
    }
    this.pendingReload = false;
    return true;
  }

  /** Reset all counters and state after a successful page end. */
  onSuccessfulPageEnd(): void {
    this.crashReloads = 0;
    this.otherReloads = 0;
    this.pendingReload = false;
    this.lastReason = 'other';
  }

  /** Current crash-cap counter (test hook). */
  getCrashReloadCount(): number {
    return this.crashReloads;
  }

  /** Current other-exit counter (test hook). */
  getOtherReloadCount(): number {
    return this.otherReloads;
  }

  /** Whether the caps are exhausted (no more automatic reloads). */
  isRecoveryExhausted(): boolean {
    return this.crashReloads > MAX_CRASH_RELOADS || this.otherReloads > MAX_OTHER_RELOADS;
  }
}

/**
 * Apply back/forward cache options to the controller safely. Missing
 * back-forward cache support (older engine) throws BusinessError; the
 * helper swallows it — smoothness tuning must never break page load.
 */
export function configureControllerPerformance(
  controller: webview.WebviewController,
  bfCacheSize: number,
  bfCacheTtlSec: number
): void {
  try {
    const options: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
    options.size = bfCacheSize;
    options.timeToLive = bfCacheTtlSec;
    controller.setBackForwardCacheOptions(options);
  } catch (err) {
    // BackForwardCache unavailable or parameters rejected — non-fatal.
  }
}

/**
 * Enable the engine-level back/forward cache feature flags safely
 * (static, app-global, WV:4641). Call once at web engine setup.
 */
export function enableEngineBackForwardCache(
  nativeEmbed: boolean,
  mediaTakeOver: boolean
): void {
  try {
    const features: webview.BackForwardCacheSupportedFeatures =
      new webview.BackForwardCacheSupportedFeatures();
    features.nativeEmbed = nativeEmbed;
    features.mediaTakeOver = mediaTakeOver;
    webview.WebviewController.enableBackForwardCache(features);
  } catch (err) {
    // Feature flag rejected — non-fatal.
  }
}

/**
 * Prewarm (DNS + TLS preconnect) the origin safely through the static
 * `prepareForPageLoad` API. Invalid URLs / socket counts throw
 * BusinessError (17100002 / 17100013) — swallowed by design.
 */
export function prewarmOrigin(url: string, sockets: number): void {
  try {
    webview.WebviewController.prepareForPageLoad(url, true, sockets);
  } catch (err) {
    // Invalid URL or socket count — prewarm is best-effort only.
  }
}
