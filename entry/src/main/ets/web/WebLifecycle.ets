/**
 * WebLifecycle.ets — renderer-crash recovery, BFCache tuning, engine prewarm,
 * web performance timing, scroll-smoothness hinting and bridge policy.
 *
 * Pure, unit-testable policy logic (RenderRecoveryPolicy, RenderAnrPolicy,
 * WebPerfBudget, progress-publish coalescing) plus thin try/catch-guarded
 * helpers around verified `webview.WebviewController` APIs
 * (`setBackForwardCacheOptions` WV:4651, static
 * `prepareForPageLoad` WV:3843).
 *
 * Everything in this file is UI-free so the local/ohos Hypium suites can
 * exercise it without an ArkUI tree.
 */
import { webview } from '@kit.ArkWeb';
import { MemoryTrimPlan } from '../core/performance/MemoryPressurePolicy';

export const CONTINUITY_SNAPSHOT_TTL_MS: number = 60000;
export const CONTINUITY_CAPTURE_TIMEOUT_MS: number = 1200;
export const CONTINUITY_MAX_PIXELS: number = 4000000;
export const MUSE_BACKGROUND_WEB_MODE_KEY: string = 'muse_background_web_lifecycle_mode';
export const MUSE_BACKGROUND_WEB_MODE_ACTIVE: string = 'active-retained';
export const MUSE_BACKGROUND_WEB_MODE_INACTIVE: string = 'inactive';

export interface WebBackgroundTimerActivitySnapshot {
  streamingKnown: boolean;
  streamingBusy: boolean;
  transferKnown: boolean;
  transferBusy: boolean;
  pickerKnown: boolean;
  pickerBusy: boolean;
  downloadPickerKnown: boolean;
  downloadPickerBusy: boolean;
  retentionKnown: boolean;
  retentionBusy: boolean;
  backgroundWorkKnown: boolean;
  backgroundWorkBusy: boolean;
}

export class WebBackgroundTimerActivitySignal {
  private streamingKnown: boolean = false;
  private streamingBusy: boolean = true;
  private transferKnown: boolean = false;
  private transferBusy: boolean = true;
  private pickerKnown: boolean = false;
  private pickerBusy: boolean = true;
  private downloadPickerKnown: boolean = false;
  private downloadPickerBusy: boolean = true;
  private retentionKnown: boolean = false;
  private retentionBusy: boolean = true;
  private backgroundWorkKnown: boolean = false;
  private backgroundWorkBusy: boolean = true;

  reportStreaming(busy: boolean, known: boolean): void {
    this.streamingKnown = known === true;
    this.streamingBusy = this.streamingKnown ? busy === true : true;
  }

  reportTransfer(busy: boolean, known: boolean): void {
    this.transferKnown = known === true;
    this.transferBusy = this.transferKnown ? busy === true : true;
  }

  reportPicker(busy: boolean, known: boolean): void {
    this.pickerKnown = known === true;
    this.pickerBusy = this.pickerKnown ? busy === true : true;
  }

  reportDownloadPicker(busy: boolean, known: boolean): void {
    this.downloadPickerKnown = known === true;
    this.downloadPickerBusy = this.downloadPickerKnown ? busy === true : true;
  }

  reportRetention(busy: boolean, known: boolean): void {
    this.retentionKnown = known === true;
    this.retentionBusy = this.retentionKnown ? busy === true : true;
  }

  reportBackgroundWork(busy: boolean, known: boolean): void {
    this.backgroundWorkKnown = known === true;
    this.backgroundWorkBusy = this.backgroundWorkKnown ? busy === true : true;
  }

  markStreamingUnknown(): void {
    this.reportStreaming(true, false);
  }

  snapshot(): WebBackgroundTimerActivitySnapshot {
    const state: WebBackgroundTimerActivitySnapshot = {
      streamingKnown: this.streamingKnown,
      streamingBusy: this.streamingBusy,
      transferKnown: this.transferKnown,
      transferBusy: this.transferBusy,
      pickerKnown: this.pickerKnown,
      pickerBusy: this.pickerBusy,
      downloadPickerKnown: this.downloadPickerKnown,
      downloadPickerBusy: this.downloadPickerBusy,
      retentionKnown: this.retentionKnown,
      retentionBusy: this.retentionBusy,
      backgroundWorkKnown: this.backgroundWorkKnown,
      backgroundWorkBusy: this.backgroundWorkBusy
    };
    return state;
  }
}

export const WEB_BACKGROUND_TIMER_ACTIVITY: WebBackgroundTimerActivitySignal =
  new WebBackgroundTimerActivitySignal();

export function shouldPauseAllWebTimers(abilityInBackground: boolean,
  activity: WebBackgroundTimerActivitySnapshot): boolean {
  return abilityInBackground === true &&
    activity.streamingKnown === true && activity.streamingBusy === false &&
    activity.transferKnown === true && activity.transferBusy === false &&
    activity.pickerKnown === true && activity.pickerBusy === false &&
    activity.downloadPickerKnown === true && activity.downloadPickerBusy === false &&
    activity.retentionKnown === true && activity.retentionBusy === false &&
    activity.backgroundWorkKnown === true && activity.backgroundWorkBusy === false;
}

export function pauseAllWebTimersIfIdle(abilityInBackground: boolean,
  activity: WebBackgroundTimerActivitySnapshot, pause: () => void): boolean {
  if (!shouldPauseAllWebTimers(abilityInBackground, activity)) {
    return false;
  }
  pause();
  return true;
}

export function resumeAllWebTimers(resume: () => void): void {
  resume();
}

export interface ContinuitySnapshotScope {
  profileId: string;
  routeEpoch: number;
  capturedAtMs: number;
}

export function canUseContinuitySnapshot(scope: ContinuitySnapshotScope, profileId: string,
  routeEpoch: number, nowMs: number, isIncognito: boolean): boolean {
  const age: number = nowMs - scope.capturedAtMs;
  return !isIncognito && profileId.length > 0 && scope.profileId === profileId &&
    scope.routeEpoch === routeEpoch && Number.isFinite(age) && age >= 0 &&
    age <= CONTINUITY_SNAPSHOT_TTL_MS;
}

/** Why the renderer process exited (mirrors web.d.ts RenderExitReason). */
export type RenderExitReasonKind = 'crash' | 'killed' | 'oom' | 'other';

/** Cap for reloads triggered by real renderer crashes. */
export const MAX_CRASH_RELOADS: number = 5;
/** Cap for reloads triggered by other abnormal renderer exits. */
export const MAX_OTHER_RELOADS: number = 10;

/** Exponential backoff ladder in ms (crash attempt 1..5 / other 1..5+). */
const BACKOFF_LADDER_MS: Array<number> = [300, 600, 1200, 2400, 4000];

/**
 * How long the renderer must stay alive after a successful page end before
 * the reload budget refills. A heavy conversation can finish its document
 * load and only then be OOM-killed while it hydrates or streams; resetting
 * the counters on the page end itself let that cycle reload forever.
 */
export const RENDER_RECOVERY_STABLE_WINDOW_MS: number = 60000;

/**
 * From this OOM exit on (inside one unstable episode) the automatic reload
 * goes to the home page instead of the route that keeps running the
 * renderer out of memory.
 */
export const OOM_HOME_FALLBACK_EXITS: number = 2;

/**
 * Tracks renderer exit counts and decides when/whether the web host may
 * reload the page. Defers reloads while the component is invisible. The
 * counters refill only when the renderer survived
 * `RENDER_RECOVERY_STABLE_WINDOW_MS` after a successful page end, so a page
 * that loads and then dies again keeps spending the same bounded budget.
 */
export class RenderRecoveryPolicy {
  private crashReloads: number = 0;
  private otherReloads: number = 0;
  private oomExits: number = 0;
  /** First successful page end since the last exit; -1 = none yet. */
  private stableSinceMs: number = -1;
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
  onRenderExited(reason: RenderExitReasonKind, nowMs: number = Date.now()): void {
    this.refillIfStable(nowMs);
    this.stableSinceMs = -1;
    this.lastReason = reason;
    if (reason === 'crash' || reason === 'killed') {
      this.crashReloads++;
    } else {
      this.otherReloads++;
    }
    if (reason === 'oom') {
      this.oomExits++;
    }
    if (this.shouldReloadNow()) {
      this.pendingReload = true;
    }
  }

  /**
   * Refill the budget only when the renderer stayed up for the whole stable
   * window after a page end. A backwards clock (negative age) never refills:
   * the caps keep bounding the loop.
   */
  private refillIfStable(nowMs: number): void {
    if (this.stableSinceMs < 0 || !Number.isFinite(nowMs)) {
      return;
    }
    const aliveMs: number = nowMs - this.stableSinceMs;
    if (aliveMs >= RENDER_RECOVERY_STABLE_WINDOW_MS) {
      this.crashReloads = 0;
      this.otherReloads = 0;
      this.oomExits = 0;
    }
  }

  /**
   * True when the granted reload should load the home page instead of the
   * current route: the renderer was OOM-killed at least
   * `OOM_HOME_FALLBACK_EXITS` times without surviving the stable window.
   */
  shouldRecoverToHome(): boolean {
    return this.oomExits >= OOM_HOME_FALLBACK_EXITS;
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

  /**
   * A successful page end drops any pending reload and starts the stable
   * window. It does NOT refill the counters: that happens on the next exit,
   * and only if the renderer survived `RENDER_RECOVERY_STABLE_WINDOW_MS`
   * since the first page end after the previous exit.
   */
  onSuccessfulPageEnd(nowMs: number = Date.now()): void {
    this.pendingReload = false;
    this.lastReason = 'other';
    if (this.stableSinceMs < 0 && Number.isFinite(nowMs)) {
      this.stableSinceMs = nowMs;
    }
  }

  /** Current crash-cap counter (test hook). */
  getCrashReloadCount(): number {
    return this.crashReloads;
  }

  /** Current other-exit counter (test hook). */
  getOtherReloadCount(): number {
    return this.otherReloads;
  }

  /** OOM exits since the renderer last survived the stable window (test hook). */
  getOomExitCount(): number {
    return this.oomExits;
  }

  /** Whether the caps are exhausted (no more automatic reloads). */
  isRecoveryExhausted(): boolean {
    return this.crashReloads > MAX_CRASH_RELOADS || this.otherReloads > MAX_OTHER_RELOADS;
  }
}

// ---------------------------------------------------------------------------
// Renderer ANR (not-responding) policy
// ---------------------------------------------------------------------------

/**
 * Grace period granted to a renderer that reported "not responding" before
 * the host terminates it. The engine fires `onRenderProcessNotResponding`
 * when an input event or a navigation commit already timed out, so a short
 * additional wait lets transient jank recover on its own.
 */
export const ANR_GRACE_PERIOD_MS: number = 15000;
/** Minimum gap between two renderer recoveries (anti-thrash). */
export const ANR_RECOVERY_COOLDOWN_MS: number = 30000;
/** Sliding window for the recovery cap. */
export const ANR_RECOVERY_WINDOW_MS: number = 300000;
/** Maximum renderer recoveries inside one sliding window. */
export const ANR_MAX_RECOVERIES_PER_WINDOW: number = 3;

/**
 * Pure policy for `onRenderProcessNotResponding` /
 * `onRenderProcessResponding` (web.d.ts, @since 12).
 *
 * Flow: the engine reports an unresponsive renderer → the host arms one
 * grace timer → if `onRenderProcessResponding` arrives first the episode is
 * cancelled; otherwise the host terminates the renderer once (the existing
 * `onRenderExited` backoff then reloads). Recoveries are bounded by a
 * cooldown and a sliding-window cap, so a page that reliably hangs cannot
 * thrash the app with terminate/reload cycles.
 *
 * No timers live in this class: the host owns `setTimeout` and calls
 * `onGraceElapsed`, which keeps every branch unit-testable.
 */
export class RenderAnrPolicy {
  private awaitingResponse: boolean = false;
  private graceDeadlineMs: number = -1;
  private recoveries: Array<number> = [];
  private lastReason: number = -1;

  /**
   * Feed `onRenderProcessNotResponding`. Returns true when the host should
   * arm the one-shot grace timer. The engine may fire this callback
   * repeatedly while the renderer stays stuck; only the first report of an
   * episode arms a timer.
   */
  onNotResponding(reason: number, nowMs: number = Date.now()): boolean {
    this.lastReason = reason;
    if (this.awaitingResponse) {
      return false;
    }
    this.awaitingResponse = true;
    this.graceDeadlineMs = nowMs + ANR_GRACE_PERIOD_MS;
    return true;
  }

  /**
   * Feed `onRenderProcessResponding`. Returns true when this cancelled a
   * pending episode (the renderer recovered on its own before the grace
   * timer fired).
   */
  onResponding(_nowMs: number = Date.now()): boolean {
    const cancelled: boolean = this.awaitingResponse;
    this.awaitingResponse = false;
    this.graceDeadlineMs = -1;
    return cancelled;
  }

  /**
   * Grace timer fired. True → the host should terminate the stuck renderer
   * now. False → the renderer responded first, the timer fired early for a
   * newer episode, or the cooldown/window cap currently forbids recovery.
   */
  onGraceElapsed(nowMs: number = Date.now()): boolean {
    if (!this.awaitingResponse) {
      return false;
    }
    if (nowMs < this.graceDeadlineMs) {
      return false;
    }
    this.awaitingResponse = false;
    this.graceDeadlineMs = -1;
    return this.canRecoverNow(nowMs);
  }

  /** Record a recovery the host actually performed (terminate succeeded). */
  onRecoveryPerformed(nowMs: number = Date.now()): void {
    this.pruneRecoveryWindow(nowMs);
    this.recoveries.push(nowMs);
  }

  /** True when the cooldown and the sliding-window cap both allow recovery. */
  canRecoverNow(nowMs: number): boolean {
    this.pruneRecoveryWindow(nowMs);
    if (this.recoveries.length >= ANR_MAX_RECOVERIES_PER_WINDOW) {
      return false;
    }
    if (this.recoveries.length > 0) {
      const last: number = this.recoveries[this.recoveries.length - 1];
      if (nowMs >= last && (nowMs - last) < ANR_RECOVERY_COOLDOWN_MS) {
        return false;
      }
    }
    return true;
  }

  /** Whether an ANR episode is waiting for its grace timer / response. */
  isAwaitingResponse(): boolean {
    return this.awaitingResponse;
  }

  /** Recovery timestamps still inside the sliding window (test hook). */
  getRecoveryCount(): number {
    return this.recoveries.length;
  }

  /** Last `RenderProcessNotRespondingReason` value reported (test hook). */
  getLastReason(): number {
    return this.lastReason;
  }

  /** Drop recoveries that fell out of the sliding window. */
  private pruneRecoveryWindow(nowMs: number): void {
    const kept: Array<number> = [];
    for (let i = 0; i < this.recoveries.length; i++) {
      const at: number = this.recoveries[i];
      // Future timestamps (clock moved backwards) stay: the cap still
      // bounds them, and dropping them would allow an unbounded storm.
      if (nowMs < at || (nowMs - at) < ANR_RECOVERY_WINDOW_MS) {
        kept.push(at);
      }
    }
    this.recoveries = kept;
  }
}

// ---------------------------------------------------------------------------
// Back/forward cache policy (verified against API 26 @ohos.web.webview.d.ts)
// ---------------------------------------------------------------------------

/** Default pages kept alive in the back/forward cache (d.ts max is 50). */
export const BF_CACHE_DEFAULT_SIZE: number = 6;
/** Default back/forward cache lifetime in seconds. */
export const BF_CACHE_DEFAULT_TTL_SEC: number = 600;
/** BackForwardCacheOptions.size valid range (d.ts: default 1, max 50). */
export const BF_CACHE_MIN_SIZE: number = 1;
export const BF_CACHE_MAX_SIZE: number = 50;
/** Conservative TTL bounds: 1 second .. 7 days. */
export const BF_CACHE_MIN_TTL_SEC: number = 1;
export const BF_CACHE_MAX_TTL_SEC: number = 604800;

/** Sanitized BackForwardCacheOptions payload (pure, unit-testable). */
export interface BfCacheSettings {
  size: number;
  timeToLive: number;
}

/** Clamp a requested page count into the engine-supported range. */
export function clampBfCacheSize(size: number): number {
  if (!Number.isFinite(size)) {
    return BF_CACHE_DEFAULT_SIZE;
  }
  const floored: number = Math.floor(size);
  if (floored < BF_CACHE_MIN_SIZE) {
    return BF_CACHE_MIN_SIZE;
  }
  if (floored > BF_CACHE_MAX_SIZE) {
    return BF_CACHE_MAX_SIZE;
  }
  return floored;
}

/** Clamp a requested cache lifetime into a safe range. */
export function clampBfCacheTtlSec(ttlSec: number): number {
  if (!Number.isFinite(ttlSec)) {
    return BF_CACHE_DEFAULT_TTL_SEC;
  }
  const floored: number = Math.floor(ttlSec);
  if (floored < BF_CACHE_MIN_TTL_SEC) {
    return BF_CACHE_MIN_TTL_SEC;
  }
  if (floored > BF_CACHE_MAX_TTL_SEC) {
    return BF_CACHE_MAX_TTL_SEC;
  }
  return floored;
}

/** Resolve a requested size/TTL pair into engine-safe values. */
export function resolveBfCacheSettings(size: number, ttlSec: number): BfCacheSettings {
  const settings: BfCacheSettings = {
    size: clampBfCacheSize(size),
    timeToLive: clampBfCacheTtlSec(ttlSec)
  };
  return settings;
}

/**
 * Pure ArkWeb controller-call guard (Iter 51 account-switch crash hardening).
 *
 * A `webview.WebviewController` may be touched ONLY while its owning host is
 * alive AND the engine has bound it to a live `<Web>` component. Calling any
 * controller method before `onControllerAttached`, after `aboutToDisappear`,
 * or on a controller whose `<Web>` was destroyed by a keyed remount throws the
 * native BusinessError `17100001` ("The WebviewController must be associated
 * with a Web component") and, for a few APIs, can tear down the native bridge.
 *
 * Every controller call in `MuseWebHost` is therefore gated by this single
 * predicate. It is pure so the truth table is pinned by unit tests.
 */
export function isControllerCallable(disposed: boolean, controllerAttached: boolean): boolean {
  return disposed !== true && controllerAttached === true;
}

/**
 * Apply back/forward cache options to the controller safely. Missing
 * back-forward cache support (older engine) throws BusinessError; the
 * helper swallows it — smoothness tuning must never break page load.
 * Defaults: 6 pages / 600 s (API 26 defaults are 1 page / 600 s).
 *
 * A `null` controller (no `<Web>` mounted yet / already torn down) is a
 * no-op: a detached controller would throw `17100001` here.
 */
export function configureControllerPerformance(
  controller: webview.WebviewController | null,
  bfCacheSize: number = BF_CACHE_DEFAULT_SIZE,
  bfCacheTtlSec: number = BF_CACHE_DEFAULT_TTL_SEC
): void {
  if (controller === null || controller === undefined) {
    return;
  }
  try {
    const settings: BfCacheSettings = resolveBfCacheSettings(bfCacheSize, bfCacheTtlSec);
    const options: webview.BackForwardCacheOptions = new webview.BackForwardCacheOptions();
    options.size = settings.size;
    options.timeToLive = settings.timeToLive;
    controller.setBackForwardCacheOptions(options);
  } catch (err) {
    // BackForwardCache unavailable or parameters rejected — non-fatal.
  }
}

// ---------------------------------------------------------------------------
// Memory-pressure → ArkWeb trim bridge
// (static `trimMemoryByPressureLevel` @since 14, PressureLevel MODERATE=1 /
// CRITICAL=2 — verified in API 26 @ohos.web.webview.d.ts)
// ---------------------------------------------------------------------------

/** High-pressure BFCache sizing: at most one page for 30 seconds. */
export const BF_CACHE_PRESSURE_SIZE: number = 1;
export const BF_CACHE_PRESSURE_TTL_SEC: number = 30;

/**
 * Pure mapping from an evaluated memory trim plan to ArkWeb's PressureLevel:
 *   purgeInactiveWebCaches       → CRITICAL (free all possible engine memory)
 *   trimWebBackForwardCache only → MODERATE (cheap buffers only)
 *   no web work                  → null, so no engine call is made at all.
 */
export function resolveWebPressureLevel(plan: MemoryTrimPlan): webview.PressureLevel | null {
  if (plan.purgeInactiveWebCaches) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL;
  }
  if (plan.trimWebBackForwardCache) {
    return webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE;
  }
  return null;
}

/**
 * `removeCache(clearRom)` argument used by the pressure trim: RAM ONLY.
 * `false` clears the engine's in-memory cache while leaving the persistent
 * disk (ROM) cache, cookies and localStorage 100% untouched — never flip
 * this to `true` on a memory-pressure path.
 */
export const WEB_RAM_CACHE_CLEAR_ROM: boolean = false;

/**
 * True when the plan grants the RAM-only ArkWeb cache flush
 * (`WebviewController.removeCache(false)`, WV:3610, @since 9).
 *
 * The flush is granted exactly for CRITICAL-class plans (`clearRamCache`,
 * i.e. the same plans that purge inactive engine caches) and never for
 * MODERATE / LOW / UI_HIDDEN / BACKGROUND_MODERATE.
 */
export function shouldClearWebRamCache(plan: MemoryTrimPlan): boolean {
  return plan.clearRamCache;
}

/**
 * Apply one evaluated memory trim plan to ArkWeb.
 *
 * - `trimMemoryByPressureLevel` is a STATIC engine-wide call: it trims the
 *   engine's inactive caches only — never the live document, never cookies.
 * - When `trimWebBackForwardCache` is set, the live controller's BFCache is
 *   additionally tightened to one page / 30 s; the coordinator restores the
 *   defaults after the pressure window.
 * - When `shouldClearWebRamCache` grants it, the live controller's RAM-only
 *   cache is flushed via `removeCache(false)`: heavy multi-page image/JS
 *   cache spikes are reclaimed immediately while the persistent disk cache,
 *   cookies and login state survive. MODERATE / LOW plans never reach this
 *   branch.
 * - Every call is individually guarded: a trim must never crash the app.
 */
export function applyWebMemoryTrim(plan: MemoryTrimPlan,
  controller: webview.WebviewController | null): void {
  const pressure: webview.PressureLevel | null = resolveWebPressureLevel(plan);
  if (pressure !== null) {
    try {
      webview.WebviewController.trimMemoryByPressureLevel(pressure);
    } catch (err) {
      // Engine without the API or not initialized — non-fatal.
    }
  }
  if (plan.trimWebBackForwardCache && controller !== null) {
    configureControllerPerformance(controller, BF_CACHE_PRESSURE_SIZE, BF_CACHE_PRESSURE_TTL_SEC);
  }
  if (shouldClearWebRamCache(plan) && controller !== null) {
    try {
      // RAM only: disk cache, cookies and localStorage stay intact.
      controller.removeCache(WEB_RAM_CACHE_CLEAR_ROM);
    } catch (err) {
      // Controller not attached to a Web component (17100001) — non-fatal.
    }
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

// ---------------------------------------------------------------------------
// Muse origin prewarm with debounce
// ---------------------------------------------------------------------------

/** One origin preconnect target. */
export interface PrewarmTarget {
  url: string;
  sockets: number;
}

/**
 * Origins preconnected before the first <Web> mount. Socket counts are
 * deliberately modest (HTTP/2 multiplexes the rest) and mirror the
 * prepareForPageLoad recommendation in the ArkWeb performance guide.
 */
export const MUSE_PREWARM_TARGETS: Array<PrewarmTarget> = [
  { url: 'https://muse.ai', sockets: 4 },
  { url: 'https://auth.muse.ai', sockets: 2 }
];

/** Meta static CDN serving muse.ai's JS/CSS/icon/font bundles. */
export const FB_STATIC_CDN_ORIGIN: string = 'https://static.xx.fbcdn.net';
/** Meta content CDN serving muse.ai's icon/image/avatar payloads. */
export const FB_CONTENT_CDN_ORIGIN: string = 'https://scontent.xx.fbcdn.net';
/**
 * Exact Ashburn (iad6) regional Meta content CDN observed serving the first
 * reward / video open on the Pura 80 (Iteration 30C): the cold TCP+TLS
 * connect to this host alone cost 1,180.5 ms. Regional `scontent-*` hosts
 * are assigned per client exit, so this is the observed US-East member of
 * the family; the injected session learner in WebEnhancementScripts covers
 * any later metro drift (iad3 / dfw / ord / sjc).
 */
export const FB_REGIONAL_CONTENT_CDN_ORIGIN: string = 'https://scontent-iad6-1.xx.fbcdn.net';

/**
 * Post-gate warm-up set (Iteration 12C, expanded from 8B). Once the proxy
 * exit is VERIFIED, every origin the first paint touches is preconnected:
 * the app shell, the marketing site, the SSO origin and the two Meta CDNs
 * that serve muse.ai's fixed UI assets (static JS/CSS/icon/font bundles and
 * the icon/image/avatar payloads behind the bottom tab bar, sidebar menu and
 * reward button).
 *
 * Iteration 32C — LEAN HTTP/2-SIZED SOCKET COUNTS. Cold-start profiling on
 * the Pura 80 proved the old 22-socket table (6/4/6/4/2 plus the regional
 * 2) opened 22 simultaneous 2-hop TLS handshakes right as the main document
 * navigation needed the freshly verified residential exit: `gate open →
 * onPageBegin` alone cost 1,863–5,728 ms (median 2,126). HTTP/2 multiplexes
 * 100+ concurrent streams over ONE TLS socket, so 2 sockets per high-traffic
 * origin (1 elsewhere) is ample while leaving the navigation full priority.
 * Keep the total across BOTH post-gate tables within
 * `POST_GATE_PREWARM_SOCKET_BUDGET` (12).
 *
 * These targets are ONLY warmed through `prewarmPostGateOrigins()`, i.e.
 * never before the fail-closed proxy gate opens, so every socket travels
 * through the verified proxy exit (ZERO direct leak).
 */
export const POST_GATE_PREWARM_TARGETS: Array<PrewarmTarget> = [
  { url: 'https://muse.ai', sockets: 2 },
  { url: 'https://www.muse.ai', sockets: 1 },
  { url: FB_STATIC_CDN_ORIGIN, sockets: 2 },
  { url: FB_CONTENT_CDN_ORIGIN, sockets: 2 },
  { url: 'https://auth.muse.ai', sockets: 1 }
];

/**
 * Delay (ms) between the gate-open navigation (`loadGateTarget()` /
 * `loadInitialUrl()` / the deferred render recovery) and the secondary
 * post-gate CDN warm-up pass (Iteration 32C).
 *
 * The main `https://muse.ai` HTML document gets 100 % priority on the newly
 * verified 2-hop chain for the first 450 ms; by then the document request is
 * already streaming and the lean secondary-origin sockets warm while the
 * HTML parses. The host arms this through a cancellable timer guarded by
 * `proxyGateReady && gateOpenEpoch === epoch`, so a gate close / unmount
 * before the delay elapses opens ZERO prewarm sockets (100 % fail-closed).
 */
export const POST_GATE_PREWARM_DEFER_MS: number = 450;
/** Bounded post-FCP fallback if neither LCP nor onPageEnd is reported. */
export const POST_GATE_PREWARM_FALLBACK_MS: number = 2500;

/**
 * Hard cap on simultaneous TLS sockets across every post-gate target table.
 * Cold-start profiling (Iteration 32C) showed 22 sockets starve the main
 * navigation on a 2-hop residential exit; the lean tables use 10. HTTP/2
 * multiplexes the rest of the streams over these few sockets.
 */
export const POST_GATE_PREWARM_SOCKET_BUDGET: number = 12;

/**
 * Regional content-CDN targets added by Iteration 31A P0-2. Kept in a
 * separate table so the pinned Iteration 12C five-target contract
 * (`POST_GATE_PREWARM_TARGETS`) stays byte-identical while the observed
 * Ashburn host still warms in the SAME post-gate pass. Every entry here is
 * warmed ONLY through `prewarmPostGateOrigins()`, i.e. strictly after the
 * fail-closed proxy gate opens — never on a direct socket.
 */
export const POST_GATE_REGIONAL_PREWARM_TARGETS: Array<PrewarmTarget> = [
  { url: FB_REGIONAL_CONTENT_CDN_ORIGIN, sockets: 2 }
];

/**
 * Canonical string view of every origin warmed after the proxy gate opens:
 * the five pinned targets plus the observed regional content CDN. The
 * pre-gate `MUSE_PREWARM_TARGETS` set stays free of every Meta CDN, so the
 * regional host can only ever see a socket through the verified proxy exit.
 */
export const POST_GATE_PREWARM_ORIGINS: Array<string> = [
  'https://muse.ai',
  'https://www.muse.ai',
  FB_STATIC_CDN_ORIGIN,
  FB_CONTENT_CDN_ORIGIN,
  FB_REGIONAL_CONTENT_CDN_ORIGIN,
  'https://auth.muse.ai'
];

/**
 * Sum of sockets requested by ONE post-gate warm pass across both target
 * tables (Iteration 32C budget audit: 10 today, hard cap 12). The lean total
 * keeps the main document navigation from competing with a TLS herd on the
 * 2-hop residential exit.
 */
export function postGatePrewarmTotalSockets(): number {
  let total: number = 0;
  for (let i = 0; i < POST_GATE_PREWARM_TARGETS.length; i++) {
    total += POST_GATE_PREWARM_TARGETS[i].sockets;
  }
  for (let i = 0; i < POST_GATE_REGIONAL_PREWARM_TARGETS.length; i++) {
    total += POST_GATE_REGIONAL_PREWARM_TARGETS[i].sockets;
  }
  return total;
}

/** Monotonic gate-open epoch allocator (module-wide). */
let postGateEpochCounter: number = 0;
/** Last gate-open epoch whose origins were already warmed. */
let lastPrewarmedPostGateEpoch: number = -1;

/**
 * Allocate a fresh gate-open epoch. Called exactly once per false→true gate
 * transition and once per web-host mount while the gate is already open.
 * Every other state publish keeps the current epoch, so it never re-warms.
 */
export function beginPostGatePrewarmEpoch(): number {
  postGateEpochCounter++;
  return postGateEpochCounter;
}

/**
 * Warm every post-gate origin ONCE per gate-open epoch. Repeated state
 * publishes while the gate stays open are deduplicated here, so ArkWeb never
 * spams `prepareForPageLoad`. The shared debounce clock is advanced too, so
 * the generic onPageEnd re-warm cannot immediately duplicate the pass.
 * Returns true when a pass actually ran. Never throws.
 *
 * Iteration 32C: the host never calls this synchronously on gate open — the
 * primary navigation is issued FIRST and this pass runs from a cancellable
 * `POST_GATE_PREWARM_DEFER_MS` timer guarded by
 * `proxyGateReady && gateOpenEpoch === epoch`, so a gate close / unmount
 * before the delay elapses opens zero prewarm sockets.
 */
export function prewarmPostGateOrigins(epoch: number, nowMs: number = Date.now()): boolean {
  if (epoch === lastPrewarmedPostGateEpoch) {
    return false;
  }
  lastPrewarmedPostGateEpoch = epoch;
  lastPrewarmAtMs = nowMs;
  for (let i = 0; i < POST_GATE_PREWARM_TARGETS.length; i++) {
    const target: PrewarmTarget = POST_GATE_PREWARM_TARGETS[i];
    prewarmOrigin(target.url, target.sockets);
  }
  // Iteration 31A P0-2: the observed regional media CDN warms in the same
  // verified-exit pass, so the first reward/video open skips the measured
  // 1,180.5 ms cold TCP+TLS connect. Still strictly post-gate only.
  for (let i = 0; i < POST_GATE_REGIONAL_PREWARM_TARGETS.length; i++) {
    const regionalTarget: PrewarmTarget = POST_GATE_REGIONAL_PREWARM_TARGETS[i];
    prewarmOrigin(regionalTarget.url, regionalTarget.sockets);
  }
  return true;
}

/** Claim a post-gate warm pass before scheduling its staggered host calls. */
export function claimPostGatePrewarmEpoch(epoch: number, nowMs: number = Date.now()): boolean {
  if (epoch <= 0 || epoch === lastPrewarmedPostGateEpoch) { return false; }
  lastPrewarmedPostGateEpoch = epoch;
  lastPrewarmAtMs = nowMs;
  return true;
}

/** Test hook: forget the warmed epoch so the next call always runs. */
export function resetPostGatePrewarmEpoch(): void {
  lastPrewarmedPostGateEpoch = -1;
}

/** Minimum gap between full re-warm passes (tab switches, page ends). */
export const PREWARM_DEBOUNCE_MS: number = 15000;

/** Module-level debounce state (shared by AbilityStage and every Web host). */
let lastPrewarmAtMs: number = 0;

/**
 * Pure debounce predicate. A zero/negative last-run timestamp (never warmed
 * or explicitly reset) or a backwards clock always permits a re-warm.
 */
export function shouldPrewarm(nowMs: number, lastPrewarmMs: number): boolean {
  if (lastPrewarmMs <= 0) {
    return true;
  }
  if (nowMs < lastPrewarmMs) {
    return true;
  }
  return (nowMs - lastPrewarmMs) >= PREWARM_DEBOUNCE_MS;
}

/**
 * Preconnect every Muse origin unless a pass ran within the debounce window.
 * Returns true when a pass actually ran. Never throws.
 */
export function prewarmMuseOrigins(nowMs: number = Date.now()): boolean {
  if (!shouldPrewarm(nowMs, lastPrewarmAtMs)) {
    return false;
  }
  lastPrewarmAtMs = nowMs;
  for (let i = 0; i < MUSE_PREWARM_TARGETS.length; i++) {
    const target: PrewarmTarget = MUSE_PREWARM_TARGETS[i];
    prewarmOrigin(target.url, target.sockets);
  }
  return true;
}

/** Test hook: forget the last prewarm so the next call always runs. */
export function resetPrewarmDebounce(): void {
  lastPrewarmAtMs = 0;
}

// ---------------------------------------------------------------------------
// Fail-closed proxy gate URL policy
// ---------------------------------------------------------------------------

/** Schemes served locally by the engine — no network socket is opened. */
const PROXY_GATE_INTERNAL_SCHEMES: Array<string> = [
  'resource://', 'about:', 'data:', 'blob:', 'file://'
];

/**
 * Pure fail-closed gate decision for `<Web>.onLoadIntercept`.
 *
 * While `proxyGateReady === false`, ANY `http://` / `https://` navigation
 * (case-insensitive, trimmed) must be aborted so ArkWeb cannot open a
 * socket outside the proxy tunnel and leak the real IP. Local/internal
 * schemes (`resource://`, `about:`, `data:`, `blob:`, `file://` rawfile)
 * never touch the network and stay allowed here — this is what keeps
 * `$rawfile('fp_selftest.html')`, `about:blank` and inline data subresources
 * working while the gate is closed. Top-level `data:` / `file:`
 * navigations are still refused afterwards by `evaluateWebViewLoadIntercept`.
 *
 * Non-web schemes (tel:/mailto:/javascript:/...) return false here and are
 * classified afterwards by `evaluateWebViewLoadIntercept`
 * (`javascript:` is still blocked there).
 */
export function shouldBlockUrlForProxyGate(rawUrl: string, proxyGateReady: boolean): boolean {
  if (proxyGateReady) {
    return false;
  }
  const trimmed: string = rawUrl.trim().toLowerCase();
  if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
    return true;
  }
  for (let i = 0; i < PROXY_GATE_INTERNAL_SCHEMES.length; i++) {
    if (trimmed.startsWith(PROXY_GATE_INTERNAL_SCHEMES[i])) {
      return false;
    }
  }
  // Unknown/non-web schemes open no direct HTTP socket; the scheme router
  // decides their fate (dispatch or BLOCK_UNSAFE).
  return false;
}

/** HTTP status of a request blocked by the closed proxy gate. */
export const PROXY_GATE_BLOCKED_STATUS: number = 403;

/**
 * Synthesized empty 403 for `<Web>.onInterceptRequest` while the fail-closed
 * proxy gate is closed (P0-APP-2).
 *
 * `onLoadIntercept` only covers NAVIGATIONS; a loaded page can still issue
 * `fetch` / XHR / `<script>` / image subresource requests. Returning this
 * response with `responseIsReady = true` makes ArkWeb consume a local 403
 * body and NEVER opens a socket for the request.
 */
export function buildProxyGateBlockedResponse(): WebResourceResponse {
  const response: WebResourceResponse = new WebResourceResponse();
  response.setResponseCode(PROXY_GATE_BLOCKED_STATUS);
  response.setReasonMessage('Forbidden');
  response.setResponseMimeType('text/plain');
  response.setResponseEncoding('utf-8');
  response.setResponseData('');
  const headers: Array<Header> = [
    { headerKey: 'Cache-Control', headerValue: 'no-store' },
    { headerKey: 'Content-Length', headerValue: '0' }
  ];
  response.setResponseHeader(headers);
  response.setResponseIsReady(true);
  return response;
}

/**
 * ArkWeb's documented pass-through sentinel is a NULL return ("If the
 * response value is null, the Web will continue to load the resources"),
 * but the d.ts callback type has no null union. The generic assertion keeps
 * the runtime contract without weakening the callback signature.
 */
function passthroughResponse<T>(): T {
  return null as T;
}

export function continueResourceRequest(): WebResourceResponse {
  return passthroughResponse<WebResourceResponse>();
}

// ---------------------------------------------------------------------------
// Muse origin guard + OAuth-popup scroll-smoothness hint
// ---------------------------------------------------------------------------

/** ASCII digits only (port validation). */
function isDigitsOnly(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

/** Strict DNS-label validation for a lowercased host under muse.ai. */
function isValidMuseHost(host: string): boolean {
  if (host.length === 0 || host.length > 253) {
    return false;
  }
  if (host !== 'muse.ai' && !host.endsWith('.muse.ai')) {
    return false;
  }
  const labels: Array<string> = host.split('.');
  for (const label of labels) {
    if (label.length === 0 || label.length > 63) {
      return false;
    }
    for (let i = 0; i < label.length; i++) {
      const code: number = label.charCodeAt(i);
      const isLower: boolean = code >= 97 && code <= 122;
      const isDigit: boolean = code >= 48 && code <= 57;
      const isHyphen: boolean = code === 45;
      if (!isLower && !isDigit && !isHyphen) {
        return false;
      }
    }
    if (label.startsWith('-') || label.endsWith('-')) {
      return false;
    }
  }
  return true;
}

/**
 * True for `https://muse.ai` and any HTTPS subdomain (www/app/auth/...).
 * Rejects plain HTTP, lookalike domains (muse.ai.evil.com, notmuse.ai),
 * embedded userinfo, malformed ports, malformed hosts and every non-web
 * scheme.
 */
export function isMuseOrigin(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim().toLowerCase();
  const schemePrefix: string = 'https://';
  if (!trimmed.startsWith(schemePrefix)) {
    return false;
  }
  let authority: string = trimmed.substring(schemePrefix.length);
  const slash: number = authority.indexOf('/');
  if (slash >= 0) {
    authority = authority.substring(0, slash);
  }
  const query: number = authority.indexOf('?');
  if (query >= 0) {
    authority = authority.substring(0, query);
  }
  const hash: number = authority.indexOf('#');
  if (hash >= 0) {
    authority = authority.substring(0, hash);
  }
  if (authority.length === 0 || authority.indexOf('@') >= 0) {
    return false;
  }
  const portColon: number = authority.lastIndexOf(':');
  if (portColon >= 0) {
    const port: string = authority.substring(portColon + 1);
    if (!isDigitsOnly(port)) {
      return false;
    }
    authority = authority.substring(0, portColon);
  }
  return isValidMuseHost(authority);
}

/** Idempotency marker for the injected scroll-smoothness style element. */
export const SCROLL_SMOOTHNESS_STYLE_ID: string = '__muse_scroll_opt';

/**
 * Lightweight document-end CSS hint kept for third-party OAuth popups.
 *
 * Muse origins no longer call this per page (Iteration 20C): the
 * document-start `HOVER_FIX_JS` sheet in WebEnhancementScripts already
 * applies the same overscroll containment at frame 0, so the main host
 * saves an ArkTS→JS IPC round trip on every load. `WebOAuthSheet` still
 * injects this script on `onPageEnd` for `accounts.google.com` & co.,
 * which never receive the document-start sheet.
 *
 * `overscroll-behavior-y: contain` stops the page from chaining vertical
 * overscroll into HarmonyOS edge gestures (back/home), which otherwise
 * competes with the web scroller and produces visible fling jank. It does
 * NOT alter layout, sticky headers, virtualizers or the bottom nav.
 * `-webkit-tap-highlight-color: transparent` removes the grey tap flash
 * that otherwise repaints a tapped row before its own pressed state runs.
 * The `<style id="__muse_scroll_opt">` guard makes repeated injections
 * idempotent (never duplicates DOM nodes). The IIFE swallows its own
 * errors.
 */
export function buildScrollSmoothnessScript(): string {
  return '(function(){try{' +
    'if(document.getElementById("' + SCROLL_SMOOTHNESS_STYLE_ID + '")){return "present";}' +
    'var s=document.createElement("style");' +
    's.id="' + SCROLL_SMOOTHNESS_STYLE_ID + '";' +
    's.textContent="html,body{overscroll-behavior-y:contain;-webkit-tap-highlight-color:transparent;}";' +
    '(document.head||document.documentElement).appendChild(s);' +
    'return "applied";' +
    '}catch(e){return "error";}})();';
}

// ---------------------------------------------------------------------------
// Progress publish coalescing
// ---------------------------------------------------------------------------

/** Boundaries at which the host republishes load state to its parent. */
export const PROGRESS_PUBLISH_THRESHOLDS: Array<number> = [25, 50, 75, 100];

/**
 * Map a progress sample into its publish bucket: 0 (0–24), 1 (25–49),
 * 2 (50–74), 3 (75–99), 4 (100). Invalid samples clamp into range
 * instead of throwing.
 */
export function progressBucket(progress: number): number {
  let value: number = progress;
  if (!Number.isFinite(value)) {
    value = 0;
  }
  if (value < 0) {
    value = 0;
  }
  if (value > 100) {
    value = 100;
  }
  for (let i = 0; i < PROGRESS_PUBLISH_THRESHOLDS.length; i++) {
    if (value < PROGRESS_PUBLISH_THRESHOLDS[i]) {
      return i;
    }
  }
  return PROGRESS_PUBLISH_THRESHOLDS.length;
}

/**
 * True only when progress crosses a 0/25/50/75/100 boundary. The host
 * keeps its local @State progress bar live on every sample but forwards
 * state to the parent only on these transitions (plus onPageBegin /
 * onPageEnd), cutting parent ArkUI state churn by ~80 % per page load.
 */
export function shouldPublishProgress(previousProgress: number, nextProgress: number): boolean {
  return progressBucket(previousProgress) !== progressBucket(nextProgress);
}

// ---------------------------------------------------------------------------
// Web-host remount / first-paint loading state (Iteration 9H, D1)
// ---------------------------------------------------------------------------

/**
 * Minimal load-state snapshot used by the remount loading indicator.
 *
 * `awaitingFirstContent` is distinct from `isLoading`: every ordinary
 * navigation sets `isLoading`, but only a FRESH host mount (account switch,
 * incognito switch, fingerprint edit → keyed remount) starts with no painted
 * content at all. That is exactly the window where the user used to stare at
 * a dead white surface for 4–8 s on the Pura 80.
 */
export interface WebStartupLoadState {
  progress: number;
  isLoading: boolean;
  awaitingFirstContent: boolean;
}

/**
 * State applied the instant a `<Web>` host mounts or is remounted, BEFORE
 * the controller attaches and before the first `loadUrl`. The host renders a
 * lightweight theme-aware spinner/`正在加载…` overlay from this state until
 * `onFirstContentfulPaint` or `onPageEnd`, so a remount can never expose an
 * unpainted white surface.
 */
export function initialStartupLoadState(): WebStartupLoadState {
  const state: WebStartupLoadState = {
    progress: 0,
    isLoading: true,
    awaitingFirstContent: true
  };
  return state;
}

/**
 * True while the host must cover the (still empty) web surface with the
 * startup loading indicator.
 *
 * The fail-closed proxy gate overlay already owns the whole surface while
 * `proxyGateReady === false`, so the startup overlay stays hidden then and
 * appears the moment the gate opens (the state is still awaiting content).
 * Once the first contentful paint / page end arrives the flag is cleared and
 * ordinary navigations fall back to the thin top progress bar only.
 */
export function shouldShowStartupLoading(
  state: WebStartupLoadState,
  proxyGateReady: boolean
): boolean {
  return shouldShowStartupOverlay(state.isLoading, state.awaitingFirstContent, proxyGateReady);
}

/**
 * Flag-only form of {@link shouldShowStartupLoading} for hot overlay
 * conditions. `WebStartupLoadState.progress` is never consulted by the policy,
 * so an overlay `if` must not read the progress tick just to build a state
 * object for this check — that would make the condition re-evaluate on every
 * `onProgressChange` sample.
 */
export function shouldShowStartupOverlay(
  isLoading: boolean,
  awaitingFirstContent: boolean,
  proxyGateReady: boolean
): boolean {
  if (!proxyGateReady) {
    return false;
  }
  return isLoading && awaitingFirstContent;
}

// ---------------------------------------------------------------------------
// Accept-Language header policy (Iteration 9H)
// ---------------------------------------------------------------------------

/** Fallback value matching the closed mobile-US persona. */
export const DEFAULT_ACCEPT_LANGUAGE: string = 'en-US,en;q=0.9';
/** Defensive bound; real Accept-Language values are far shorter. */
const MAX_ACCEPT_LANGUAGE_LENGTH: number = 128;

/**
 * Sanitize a profile `acceptLanguage` into a single safe header value.
 *
 * ArkWeb exposes `loadUrl(url, headers)` for top-level GET navigations only;
 * there is no engine-wide Accept-Language API (verified against the API 26
 * `@ohos.web.webview.d.ts`). That makes the profile value a header VALUE, so
 * CR/LF must never survive (header injection): CR, LF and TAB are folded to
 * spaces, other control/non-ASCII bytes are dropped, whitespace is collapsed,
 * and empty/overlong input falls back to the US default.
 */
export function sanitizeAcceptLanguage(raw: string): string {
  let out: string = '';
  for (let i = 0; i < raw.length; i++) {
    const code: number = raw.charCodeAt(i);
    if (code === 0x0D || code === 0x0A || code === 0x09) {
      out += ' ';
      continue;
    }
    if (code < 0x20 || code > 0x7E) {
      continue;
    }
    out += raw.charAt(i);
  }
  let collapsed: string = '';
  let pendingSpace: boolean = false;
  for (let i = 0; i < out.length; i++) {
    const ch: string = out.charAt(i);
    if (ch === ' ') {
      pendingSpace = collapsed.length > 0;
      continue;
    }
    if (pendingSpace) {
      collapsed += ' ';
      pendingSpace = false;
    }
    collapsed += ch;
  }
  // Drop trailing separators left behind by stripped non-ASCII bytes, then
  // require at least one ASCII letter so a punctuation-only value can never
  // reach the wire.
  let end: number = collapsed.length;
  while (end > 0) {
    const last: string = collapsed.charAt(end - 1);
    if (last === ',' || last === ';' || last === ' ') {
      end--;
    } else {
      break;
    }
  }
  collapsed = collapsed.substring(0, end);
  let hasLetter: boolean = false;
  for (let i = 0; i < collapsed.length; i++) {
    const code: number = collapsed.charCodeAt(i);
    if ((code >= 0x41 && code <= 0x5A) || (code >= 0x61 && code <= 0x7A)) {
      hasLetter = true;
      break;
    }
  }
  if (!hasLetter || collapsed.length > MAX_ACCEPT_LANGUAGE_LENGTH) {
    return DEFAULT_ACCEPT_LANGUAGE;
  }
  return collapsed;
}

/**
 * Build the `loadUrl` header array for a safe top-level GET navigation.
 *
 * Applied ONLY to `loadUrl` calls the host initiates itself (first load,
 * gate-open reload, HOME). It is deliberately NOT applied to `refresh()`,
 * `backward()`/`forward()` or page-initiated POST/OAuth redirects: those have
 * no header parameter in ArkWeb, and re-issuing them as a GET would break
 * auth flows and history semantics. Chromium carries the extra header across
 * redirects of the SAME GET navigation, so muse.ai → auth.muse.ai SSO keeps
 * the persona value without touching form submissions.
 */
export function buildAcceptLanguageHeaders(rawAcceptLanguage: string): Array<Header> {
  const headers: Array<Header> = [
    { headerKey: 'Accept-Language', headerValue: sanitizeAcceptLanguage(rawAcceptLanguage) }
  ];
  return headers;
}

// ---------------------------------------------------------------------------
// ArkWeb incognito flag policy (Iteration 9H, D8)
// ---------------------------------------------------------------------------

/**
 * Strictly normalize a profile incognito flag.
 *
 * `<Web>.incognitoMode` is read by ArkWeb when the Web component is CREATED,
 * so AppCoordinator keys and remounts the host on every account/incognito
 * switch. The new component receives the new profile's flag: `true` only for
 * the ephemeral 无痕 session, `false` for every persistent account (M1, M2…).
 * ArkWeb treats `undefined` / `null` as false; mirroring that here means a
 * stale/partial snapshot can never silently enable incognito for a normal
 * account. (A renderer-side `isIncognito:1` observed while the browser side
 * reports 0 comes from the OLD incognito renderer still emitting during
 * teardown — renderer logs and browser-process logs are not one timeline.)
 */
export function resolveIncognitoMode(isIncognito: boolean): boolean {
  return isIncognito === true;
}

// ---------------------------------------------------------------------------
// Notification bridge policy (shared with MuseWebHost)
// ---------------------------------------------------------------------------

/** Methods exposed on `window.museNotifyBridge` (must match the class). */
export const NOTIFY_BRIDGE_METHOD_LIST: Array<string> = [
  'notify', 'notifyPayload', 'isEnabled', 'isForeground', 'cancel',
  'allowNotificationKeyboard', 'isNotificationKeyboardDeferred', 'setSheetOpen', 'report'
];

/**
 * Hosts allowed to call the notification bridge. ArkWeb's documented
 * `javascriptProxyPermission` matcher compares scheme and host exactly
 * (no wildcard support is documented), so every known Muse subdomain is
 * listed explicitly. The `*.muse.ai` entry records intent and becomes
 * effective if a future engine adds wildcard matching.
 */
export const NOTIFY_BRIDGE_HOSTS: Array<string> = [
  'muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai', '*.muse.ai'
];

/**
 * Build the `javaScriptProxy.permission` JSON string. Object-level rules
 * grant every bridge method to the listed Muse origins and nothing else.
 * Empty port/path mean "any port" / "any path" per the documented schema.
 */
export function buildNotifyBridgePermission(): string {
  let rules: string = '';
  for (let i = 0; i < NOTIFY_BRIDGE_HOSTS.length; i++) {
    if (i > 0) {
      rules += ',';
    }
    rules += '{"scheme":"https","host":"' + NOTIFY_BRIDGE_HOSTS[i] + '","port":"","path":""}';
  }
  return '{"javascriptProxyPermission":{"urlPermissionList":[' + rules + ']}}';
}

// ---------------------------------------------------------------------------
// Web performance timing — millisecond counters only.
// URLs, query strings, titles and page text are NEVER accepted or logged.
// ---------------------------------------------------------------------------

/** One immutable timing sample for the current (or last) page load. */
export interface WebPerfSnapshot {
  /** 1-based page-load index; 0 before the first onPageBegin. */
  loadIndex: number;
  /** True for the first load after cold start. */
  isColdLoad: boolean;
  /** Tracker start → onControllerAttached. */
  coldStartMs: number;
  /** onControllerAttached → onPageBegin. */
  attachToPageBeginMs: number;
  /** Engine-reported first contentful paint (ms after nav start). */
  firstContentfulPaintMs: number;
  /** Engine-reported first meaningful paint (ms after nav start). */
  firstMeaningfulPaintMs: number;
  /** Engine-reported largest contentful paint (ms after nav start). */
  largestContentfulPaintMs: number;
  /** onPageBegin → onPageEnd. */
  pageLoadMs: number;
  /** Cold: tracker start → onPageEnd. Warm: onPageBegin → onPageEnd. */
  totalMs: number;
}

/** Sentinel for "metric not reported / not applicable". */
export const PERF_UNAVAILABLE_MS: number = -1;
/** Sanity cap: anything above 24 h is treated as a bogus clock sample. */
const PERF_MAX_DURATION_MS: number = 86400000;

/**
 * Sanitize an engine/wall-clock duration: NaN/negative → -1 (unavailable),
 * fractional → rounded, absurd values → 24 h cap.
 */
export function sanitizeDurationMs(value: number): number {
  if (!Number.isFinite(value) || value < 0) {
    return PERF_UNAVAILABLE_MS;
  }
  if (value > PERF_MAX_DURATION_MS) {
    return PERF_MAX_DURATION_MS;
  }
  return Math.round(value);
}

/** Absolute timestamps keep their epoch value; only invalid input is -1. */
function sanitizeTimestampMs(value: number): number {
  if (!Number.isFinite(value) || value < 0) {
    return PERF_UNAVAILABLE_MS;
  }
  return Math.round(value);
}

/**
 * Pure timing budget for one `<Web>` host: cold start → controller attach →
 * page begin → FCP/FMP/LCP → page end. Reused across navigations so warm
 * loads are measured too. No strings are stored, so no page data can leak.
 */
export class WebPerfBudget {
  private startedAtMs: number;
  private attachedAtMs: number = PERF_UNAVAILABLE_MS;
  private pageBeginAtMs: number = PERF_UNAVAILABLE_MS;
  private pageEndAtMs: number = PERF_UNAVAILABLE_MS;
  private fcpMs: number = PERF_UNAVAILABLE_MS;
  private fmpMs: number = PERF_UNAVAILABLE_MS;
  private lcpMs: number = PERF_UNAVAILABLE_MS;
  private loadCount: number = 0;

  constructor(startedAtMs: number = Date.now()) {
    this.startedAtMs = sanitizeTimestampMs(startedAtMs);
  }

  /** Restart the cold-start clock (fresh component instance). */
  markColdStart(nowMs: number = Date.now()): void {
    this.startedAtMs = sanitizeTimestampMs(nowMs);
    this.attachedAtMs = PERF_UNAVAILABLE_MS;
    this.pageBeginAtMs = PERF_UNAVAILABLE_MS;
    this.pageEndAtMs = PERF_UNAVAILABLE_MS;
    this.loadCount = 0;
    this.resetPaintMetrics();
  }

  markControllerAttached(nowMs: number = Date.now()): void {
    this.attachedAtMs = sanitizeTimestampMs(nowMs);
  }

  /** Start a new load; paint metrics reset per navigation. */
  markPageBegin(nowMs: number = Date.now()): void {
    this.loadCount++;
    this.pageBeginAtMs = sanitizeTimestampMs(nowMs);
    this.pageEndAtMs = PERF_UNAVAILABLE_MS;
    this.resetPaintMetrics();
  }

  markFirstContentfulPaint(metricMs: number): void {
    this.fcpMs = sanitizeDurationMs(metricMs);
  }

  markFirstMeaningfulPaint(metricMs: number): void {
    this.fmpMs = sanitizeDurationMs(metricMs);
  }

  markLargestContentfulPaint(metricMs: number): void {
    this.lcpMs = sanitizeDurationMs(metricMs);
  }

  markPageEnd(nowMs: number = Date.now()): void {
    this.pageEndAtMs = sanitizeTimestampMs(nowMs);
  }

  /** Current immutable sample (numbers only). */
  snapshot(): WebPerfSnapshot {
    const isCold: boolean = this.loadCount <= 1;
    const totalStartMs: number = isCold ? this.startedAtMs : this.pageBeginAtMs;
    const result: WebPerfSnapshot = {
      loadIndex: this.loadCount,
      isColdLoad: isCold,
      coldStartMs: this.durationBetween(this.startedAtMs, this.attachedAtMs),
      attachToPageBeginMs: this.durationBetween(this.attachedAtMs, this.pageBeginAtMs),
      firstContentfulPaintMs: this.fcpMs,
      firstMeaningfulPaintMs: this.fmpMs,
      largestContentfulPaintMs: this.lcpMs,
      pageLoadMs: this.durationBetween(this.pageBeginAtMs, this.pageEndAtMs),
      totalMs: this.durationBetween(totalStartMs, this.pageEndAtMs)
    };
    return result;
  }

  private resetPaintMetrics(): void {
    this.fcpMs = PERF_UNAVAILABLE_MS;
    this.fmpMs = PERF_UNAVAILABLE_MS;
    this.lcpMs = PERF_UNAVAILABLE_MS;
  }

  private durationBetween(startMs: number, endMs: number): number {
    if (startMs < 0 || endMs < 0 || endMs < startMs) {
      return PERF_UNAVAILABLE_MS;
    }
    return sanitizeDurationMs(endMs - startMs);
  }
}

/** Host-facing name for the timing budget (used by MuseWebHost). */
export class WebPerfTracker extends WebPerfBudget {
  constructor(startedAtMs: number = Date.now()) {
    super(startedAtMs);
  }
}

/** Pick the LCP metric from the optional image/text paint timestamps. */
export function resolveLargestContentfulPaintMs(imageMs?: number, textMs?: number): number {
  const image: number = imageMs === undefined ? PERF_UNAVAILABLE_MS : sanitizeDurationMs(imageMs);
  const text: number = textMs === undefined ? PERF_UNAVAILABLE_MS : sanitizeDurationMs(textMs);
  if (image < 0) {
    return text;
  }
  if (text < 0) {
    return image;
  }
  return Math.max(image, text);
}

/**
 * Compact hilog line: numeric counters only, never a URL, query or title.
 * Format: `perf load=1 cold coldStart=250ms attachToBegin=50ms fcp=...`.
 */
export function formatPerfLog(snapshot: WebPerfSnapshot): string {
  return 'perf load=' + snapshot.loadIndex.toString() +
    (snapshot.isColdLoad ? ' cold' : ' warm') +
    ' coldStart=' + snapshot.coldStartMs.toString() + 'ms' +
    ' attachToBegin=' + snapshot.attachToPageBeginMs.toString() + 'ms' +
    ' fcp=' + snapshot.firstContentfulPaintMs.toString() + 'ms' +
    ' fmp=' + snapshot.firstMeaningfulPaintMs.toString() + 'ms' +
    ' lcp=' + snapshot.largestContentfulPaintMs.toString() + 'ms' +
    ' pageLoad=' + snapshot.pageLoadMs.toString() + 'ms' +
    ' total=' + snapshot.totalMs.toString() + 'ms';
}

/**
 * Prefix of the in-page, numeric-only performance telemetry lines. Shared by
 * the injected probe script and the native `onConsole` sanitizer. Accepted
 * payload shapes (prefix excluded):
 *   legacy one-shot   `imgs=<n> broken=<n> fcp=<ms> lcp=<ms>`
 *   extended one-shot `... svgs=<n> nudged=<n>`
 *   hydration hold    `... svgs=<n> nudged=<n> holds=<n> shots=<n>`
 *                     (Iteration 50: `holds` counts #__museNavGlyphHold
 *                      mounts, `shots` the stored snapshot size)
 *   tap latency       `tap=<ms> maxTap=<ms> taps=<n>`
 */
export const MUSE_PERF_LOG_PREFIX: string = '[MUSE_PERF] ';

/**
 * Exact numeric shapes of the accepted `[MUSE_PERF]` payloads (prefix
 * excluded). Iteration 15A's 4-field line stays valid verbatim; Iteration
 * 16A adds the 6-field inline-SVG counters and the tap-latency line.
 */
const MUSE_PERF_LEGACY_BODY_PATTERN: RegExp =
  new RegExp('^imgs=\\d{1,9} broken=\\d{1,9} fcp=-?\\d{1,9} lcp=-?\\d{1,9}$');
const MUSE_PERF_SVG_BODY_PATTERN: RegExp =
  new RegExp('^imgs=\\d{1,9} broken=\\d{1,9} fcp=-?\\d{1,9} lcp=-?\\d{1,9}' +
    ' svgs=\\d{1,9} nudged=\\d{1,9}$');
/** Iteration 50: extended shape carrying the hydration-hold proof counters. */
const MUSE_PERF_HOLD_BODY_PATTERN: RegExp =
  new RegExp('^imgs=\\d{1,9} broken=\\d{1,9} fcp=-?\\d{1,9} lcp=-?\\d{1,9}' +
    ' svgs=\\d{1,9} nudged=\\d{1,9} holds=\\d{1,9} shots=\\d{1,9}$');
const MUSE_PERF_TAP_BODY_PATTERN: RegExp =
  new RegExp('^tap=\\d{1,6} maxTap=\\d{1,6} taps=\\d{1,9}$');

/** Longest accepted console line (the widest real payload is ~104 chars). */
const MUSE_PERF_MAX_LINE_LENGTH: number = 128;

/**
 * Strict numeric-only sanitizer for the in-page `[MUSE_PERF]` probe lines.
 *
 * Returns the canonical numeric payload (prefix stripped) or '' when the
 * console line is anything else. Exactly four shapes are accepted:
 *   1. legacy 4-field `imgs= broken= fcp= lcp=` (100% backward compatible),
 *   2. extended 6-field `... svgs= nudged=` (Iteration 16A),
 *   3. extended 8-field `... svgs= nudged= holds= shots=` (Iteration 50),
 *   4. tap latency `tap= maxTap= taps=` (Iteration 16A).
 * The exact-shape match means a page can NEVER smuggle a URL, title, prompt,
 * script text or arbitrary token into hilog through this channel; a line
 * with extra fields, reordered fields, non-numeric values, out-of-range
 * digits or an embedded newline is rejected outright. Paint metrics use
 * `-1` when unavailable.
 */
export function sanitizeMusePerfLine(raw: string): string {
  if (raw.length === 0 || raw.length > MUSE_PERF_MAX_LINE_LENGTH) {
    return '';
  }
  const trimmed: string = raw.trim();
  if (!trimmed.startsWith(MUSE_PERF_LOG_PREFIX)) {
    return '';
  }
  const body: string = trimmed.substring(MUSE_PERF_LOG_PREFIX.length);
  // `$` in JS also matches before a final line terminator; an embedded
  // newline would otherwise let a second forged line ride along.
  if (body.indexOf('\n') >= 0 || body.indexOf('\r') >= 0) {
    return '';
  }
  if (MUSE_PERF_LEGACY_BODY_PATTERN.test(body)) {
    return body;
  }
  if (MUSE_PERF_SVG_BODY_PATTERN.test(body)) {
    return body;
  }
  if (MUSE_PERF_HOLD_BODY_PATTERN.test(body)) {
    return body;
  }
  return MUSE_PERF_TAP_BODY_PATTERN.test(body) ? body : '';
}
