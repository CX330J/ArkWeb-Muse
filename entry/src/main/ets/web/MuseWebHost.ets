/**
 * MuseWebHost.ets — modular ArkWeb host component.
 *
 * Owns the `<Web>` component, cold-start single-load initialization
 * (UA + Client Hints set before the first loadUrl), smoothness/rendering
 * attributes verified against SDK 26 `component/web.d.ts`, scheme routing,
 * renderer-crash recovery, and the error page fallback. Permissions, file
 * chooser, downloads, OAuth sheet and context menu UI are delegated to the
 * parent through callbacks (owned by other workers).
 *
 * Performance additions (API 26 verified):
 * - `cacheMode(CacheMode.Default)` reuses HTTP disk/memory cache for
 *   persistent accounts; the incognito session uses `CacheMode.None`.
 * - `renderMode: RenderMode.SYNC_RENDER` keeps ArkWeb composition aligned
 *   with the native scroll surface without an async frame lag.
 * - `overScrollMode(OverScrollMode.NEVER)` avoids double overscroll with
 *   HarmonyOS edge gestures (the documented default is already NEVER).
 * - `metaViewport` is applied through a device-gated modifier (2in1 ignores
 *   it), keeping the mobile viewport authoritative instead of the 980 px
 *   fallback layout + reflow on every load.
 * - `onRenderProcessNotResponding`/`onRenderProcessResponding` feed
 *   RenderAnrPolicy: one grace period, then a bounded terminate/reload.
 * - Progress state is published to the parent only on 0/25/50/75/100
 *   crossings, not on every onProgressChange sample.
 * - FCP/FMP/LCP callbacks feed WebPerfTracker and log numeric-only timings.
 * - Iteration 24D: the one-shot `[MUSE_PERF]` probe moved from
 *   document-start to document-end (`runJavaScriptOnDocumentEnd`), keeping
 *   its ~4 KB off the critical pre-FCP path. `onFirstScreenPaint` logs
 *   `firstScreenPaint=<ms>ms` as measurement-only telemetry — it never
 *   retires the startup overlay.
 * - The document-start enhancement sheet keeps vertical overscroll inside
 *   the page, so no per-page document-end `runJavaScript` IPC is needed.
 * - Remounts (account / incognito / fingerprint switches) immediately enter a
 *   theme-aware startup loading overlay until FCP or page end, so the empty
 *   controller can never expose a dead white surface (Iteration 9H, D1).
 * - `incognitoMode` is strictly the profile flag and is re-evaluated by the
 *   keyed remount on every switch; the attach marker records the browser-side
 *   truth so a stale renderer teardown log cannot be mistaken for a stuck
 *   flag (D8).
 * - Iteration 25B (M5): a host-initiated HOME load re-arms the full-screen
 *   startup overlay only when the outgoing surface is not a live Muse page
 *   (`shouldArmTransitionOverlay`). Local self-test / error pages → muse.ai
 *   get the cover until FCP; Muse→Muse loads only run the thin top bar.
 * - Iteration 32C: a gate-open navigation (`loadGateTarget()` / the deferred
 *   render recovery / `loadInitialUrl()`) is issued BEFORE any prewarm
 *   socket, and the lean post-gate CDN warm-up runs on a cancellable timer
 *   guarded by `proxyGateReady && gateOpenEpoch === epoch`, so a gate close /
 *   unmount before the delay opens ZERO sockets. The old synchronous
 *   22-socket `prepareForPageLoad` herd starved `onPageBegin` by 1.9–5.7 s
 *   on every cold start (Iteration 32C profiling).
 * - Iteration 40B: the warm-up timer is armed ONLY from the first post-paint
 *   callback (`onFirstContentfulPaint` / `onPageEnd`), never at gate open /
 *   controller attach. Live waterfall profiling (iter38a §1.2/§2.2) proved
 *   the old `loadUrl + 450 ms` arming put 10 cold TLS sockets on the same
 *   2-hop exit while the initial document was still handshaking, producing
 *   `ERR_CONNECTION_CLOSED` / `NetworkTransactionTimeout` stalls of
 *   5.8–6.9 s. A pipelined background route-switch tick additionally reloads
 *   a STILL-STUCK initial load over the verified replacement immediately.
 *
 * Iteration 13C additions (every symbol re-verified in the installed
 * API 26 SDK `.d.ts` before use):
 * - `prefetchMuseUrl()`: bounded same-origin `controller.prefetchPage(url)`
 *   (webview.d.ts since 10) that only runs after the proxy gate is open.
 * - Hot-callback audit: `onTouch` records native gesture authorization
 *   timestamps and drives a coalesced DisplaySync burst (no @State allocation);
 *   `onProgressChange`
 *   updates the local 2vp bar state but parent
 *   publishes stay coalesced at 0/25/50/75/100; the paint callbacks fire once
 *   per load, not per frame.
 *
 * Iteration 16C: `.onScroll` remains absent because per-frame ArkWeb→ArkTS
 *   callbacks compete with native scrolling. ArkWeb owns drag composition;
 *   native touch samples request short 120 Hz windows without a scroll IPC.
 * - `.onPageVisible` feeds `RenderRecoveryPolicy.onPageVisible(true)` so a
 *   renderer-crash reload deferred while the page was hidden replays as soon
 *   as the new page is about to be drawn. It deliberately does NOT retire
 *   `awaitingFirstContent` (Iteration 18B Experiment A): tearing the
 *   LoadingProgress overlay down on the navigation-commit vsync frame
 *   preceded both VizCompositorTh SIGSEGVs. FCP / `onPageEnd` / the local
 *   error page retire the overlay again, as in crash-free v6.
 * - `keyboardAppearance` is theme-matched (`DARK_IMMERSIVE` / `LIGHT_IMMERSIVE`)
 *   so the IME chrome follows light/dark mode with zero flash.
 * - `onProgressChange` coalesces the local `@State` bar repaint through the
 *   pure `shouldUpdateProgressBar()` (0 / 100 / regression / >= 8 % steps),
 *   while parent publishes still key off the RAW sample stream, so the
 *   0/25/50/75/100 boundary contract is unchanged.
 *
 * `enableSmoothDragResize` is NOT declared in API 26 `web.d.ts` (verified),
 * so it is intentionally omitted. `enableHapticFeedback` exists but defaults
 * to true and is not a rendering lever; `enableScrollDirectionalLock`'s
 * documented default (NESTED_SCROLL) is already active, so neither is
 * toggled here. `.enableDrag(false)` (API 26) disables the ArkUI built-in
 * drag recognizer so it never competes with web pan/scroll/tap gestures.
 */
import { StartupLoadingView } from '../ui/shell/StartupLoadingView';
import { webview } from '@kit.ArkWeb';
import { image } from '@kit.ImageKit';
import { FrameCallback } from '@kit.ArkUI';
import { ProxyLatencyTelemetry } from '../proxy/core/ProxyManager';
import { WebEgressGate } from '../proxy/core/WebEgressGate';
import { ColdNavigationHost, coldNavigationWarmup } from '../proxy/core/ColdNavigationWarmup';
import { HandoffNavigation } from './HandoffNavigation';
import {
  HANDOFF_RECOVERY_PROBE_RELOAD,
  buildRetainedPageRecoveryProbeScript,
  buildRetainedPageRecoverySignalScript,
  shouldControlledReloadRetainedPage,
  shouldPreserveDocumentAcrossHandoff,
  shouldReloadOnGateReopen,
  shouldSignalRetainedPageRecovery
} from './HandoffGatePolicy';
import { common } from '@kit.AbilityKit';
import { emitter } from '@kit.BasicServicesKit';
import { MobileUsFingerprint, SecChBrandVersion } from '../contracts/ProfileContracts';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { getPalette } from '../ui/theme/DesignTokens';
import {
  DisplaySync120HzBooster,
  FRAME_BOOST_FLING_MS,
  FRAME_BOOST_REARM_COALESCE_MS,
  TOUCH_KIND_CANCEL,
  TOUCH_KIND_DOWN,
  TOUCH_KIND_MOVE,
  TOUCH_KIND_UP
} from '../core/performance/FrameRateHelper';
import { appLogger } from '../core/logging/SafeLogger';
import { extractStrictMuseHttpsUrl } from '../core/constants/AppConfig';
import {
  APP_FOREGROUND_KEY,
  canReuseNotificationTarget,
  NotificationHostScope,
  NOTIFY_PAYLOAD_SENTINEL
} from '../core/notifications/NotificationModels';
import { buildNotificationForegroundScript } from './WebNotificationContent';
import { isFilePickerActive } from './WebFileChooser';
import { WEB_SHEET_BACK_JS } from './WebSheetNavigation';
import { WEB_DOWNLOAD_BRIDGE_JS } from './WebDownloadService';
import { BLUR_NOTIFICATION_EDITOR_JS } from './WebNotificationKeyboard';
import { IME_HEIGHT_VP } from '../core/constants/StorageKeys';
import { buildImeNavigationStateScript } from './WebImeRecovery';
import { buildArkWebUserAgentMetadata } from '../fingerprint/FingerprintGenerator';
import {
  BlanklessCommitResult,
  BlanklessEligibilityInput,
  BlanklessInfoLike,
  BlanklessPrepareResult,
  BlanklessSessionController,
  clearAllBlanklessCacheSafe,
  enableBlanklessLoadingSafe,
  queryBlanklessInfoSafe,
  normalizeMuseRoute,
  shouldDeferSpinnerForActivatedBlankless
} from './BlanklessLoadingPolicy';
import { StartupPhase, StartupTimelineTracker } from './StartupTimingPolicy';
import {
  buildDefaultEnhancementScripts,
  buildDeferredEnhancementScripts,
  ICON_BOOST_JS
} from './WebEnhancementScripts';
import {
  ANR_GRACE_PERIOD_MS,
  CONTINUITY_CAPTURE_TIMEOUT_MS,
  CONTINUITY_MAX_PIXELS,
  ContinuitySnapshotScope,
  PrewarmTarget,
  canUseContinuitySnapshot,
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  MUSE_PERF_LOG_PREFIX,
  MUSE_BACKGROUND_WEB_MODE_ACTIVE,
  MUSE_BACKGROUND_WEB_MODE_INACTIVE,
  MUSE_BACKGROUND_WEB_MODE_KEY,
  NOTIFY_BRIDGE_METHOD_LIST,
  POST_GATE_PREWARM_DEFER_MS,
  POST_GATE_PREWARM_FALLBACK_MS,
  POST_GATE_PREWARM_TARGETS,
  POST_GATE_REGIONAL_PREWARM_TARGETS,
  RenderAnrPolicy,
  RenderRecoveryPolicy,
  WebPerfSnapshot,
  WebPerfTracker,
  WebStartupLoadState,
  WEB_BACKGROUND_TIMER_ACTIVITY,
  beginPostGatePrewarmEpoch,
  claimPostGatePrewarmEpoch,
  buildAcceptLanguageHeaders,
  buildNotifyBridgePermission,
  configureControllerPerformance,
  formatPerfLog,
  initialStartupLoadState,
  isControllerCallable,
  isMuseOrigin,
  prewarmOrigin,
  resolveIncognitoMode,
  resolveLargestContentfulPaintMs,
  sanitizeMusePerfLine,
  shouldBlockUrlForProxyGate,
  shouldPublishProgress,
  shouldShowStartupOverlay
} from './WebLifecycle';
import {
  SchemeActionKind,
  SchemeDecision,
  dispatchExternalScheme,
  evaluateWebViewLoadIntercept
} from './WebSchemeRouter';

import { FullscreenVideoOverlayModifier, MetaViewportModifier } from './WebAttributeModifiers';
import { MuseWebGateOverlay, MuseWebProgressBar, MuseWebRetainedRetryBar } from './MuseWebOverlays';

// One shared, device-gated instance (see WebAttributeModifiers).
const FULLSCREEN_VIDEO_OVERLAY: FullscreenVideoOverlayModifier = new FullscreenVideoOverlayModifier();
const META_VIEWPORT: MetaViewportModifier = new MetaViewportModifier();

const TAG: string = 'MuseWebHost';
let continuityHostSequence: number = 0;

/**
 * P2-2: AppStorage flag MyAbilityStage publishes after
 * `enableAdvancedSecurityMode({ disableNonProxyUDP, disableServiceWorker })`.
 * It must equal MyAbilityStage's `ADVANCED_SECURITY_UDP_DISABLED_KEY` and the
 * WebEgressGate copy (pinned by tools/test-cold-start-hardening.cjs). The
 * stage module is not imported here because it would pull the AbilityStage
 * and AppCoordinator modules into the web host's import graph.
 */
export const ARKWEB_HARDENING_READY_KEY: string = 'muse_advanced_security_udp_disabled';

/**
 * P2-2: fail closed. Only an explicit `true` proves the engine blocks
 * non-proxy UDP (WebRTC STUN) and Service Workers. A missing value, `false`
 * (the stage's enable call threw) or an AppStorage failure denies the cold
 * first document, which then waits for the gate's normal verified route.
 */
export function isArkWebHardeningReady(): boolean {
  try {
    return AppStorage.get<boolean>(ARKWEB_HARDENING_READY_KEY) === true;
  } catch (err) {
    return false;
  }
}

function isFingerprintSelfTestUrl(url: string): boolean {
  const normalized: string = url.trim().toLowerCase();
  return normalized.indexOf('fp_selftest.html') >= 0 &&
    (normalized.startsWith('resource://rawfile/') || normalized.startsWith('file://'));
}

class ContinuityFrameCallback extends FrameCallback {
  private delivered: boolean = false;
  private readonly task: () => void;
  constructor(task: () => void) {
    super();
    this.task = task;
  }
  onIdle(_timeLeftInNano: number): void {
    if (this.delivered) { return; }
    this.delivered = true;
    this.task();
  }
}
function buildHostDeferredEnhancementScripts(): Array<ScriptItem> {
  return buildDeferredEnhancementScripts();
}
const DEFAULT_IN_APP_HOSTS: Array<string> = ['muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai'];
const HOME_URL: string = 'https://muse.ai';
const INITIAL_GET_RETRY_DELAY_MS: number = 180;
const ERROR_PAGE_RAWFILE: string = 'web_error.html';
/**
 * Sentinel tag used by notifyPayload() so the host can parse JSON.
 *
 * P1-2 / audit-2: exported so AppCoordinator (iter34e) can import the exact
 * shared constant instead of re-declaring the literal and silently drifting.
 */
export { NOTIFY_PAYLOAD_SENTINEL };
// Keep the historical export surface: WebHostLogic tests import the handoff
// predicate from this module, while its implementation stays Kit-free for the
// Node handoff test (web/HandoffGatePolicy.ets).
export { shouldPreserveDocumentAcrossHandoff };
/** Stable permission JSON — built once, reused across every re-render. */
const NOTIFY_BRIDGE_PERMISSION: string = buildNotifyBridgePermission();
const WEB_THEME_EVENT: string = 'museWebTheme';
let museWebThemeEpoch: number = 0;

interface MuseWebThemeReport {
  dark: boolean;
  source: string;
  epoch: number;
}

/** Live pre-reload safety snapshot read from the retained page itself. */
interface RetainedPageLiveSafety {
  hasDraftInput: boolean;
  hasActiveStream: boolean;
  isEditing: boolean;
}

/**
 * Second, synchronous-in-page safety read taken immediately before a retained
 * page is reloaded. The background probe may be seconds old; this confirms the
 * user is not mid-draft, mid-stream or actively editing RIGHT NOW. Returns a
 * compact `"draft,stream,editing"` string of 0/1 flags ("" on failure, which
 * callers treat as unsafe).
 */
export const RETAINED_PAGE_LIVE_SAFETY_PROBE_SCRIPT: string = [
  '(function(){try{',
  'var hasDraftInput=false,hasActiveStream=false,isEditing=false;',
  'var stream="[aria-busy=true],[data-is-streaming=true],[data-streaming=true],[data-status=streaming],[data-message-status=streaming],button[aria-label*=stop i],button[title*=stop i],button[data-testid*=stop i],[role=button][aria-label*=stop i]";',
  'try{if(document.querySelector&&document.querySelector(stream)){hasActiveStream=true;}}catch(e){}',
  'try{var focused=document.activeElement;isEditing=!!(focused&&(focused.isContentEditable===true||(focused.closest&&focused.closest("input,textarea,[contenteditable=true],[role=textbox]"))));}catch(e){}',
  'var inputs=document.querySelectorAll?document.querySelectorAll("textarea,input,[contenteditable=true],[role=textbox]"):[];',
  'for(var i=0;i<inputs.length;i++){',
  'var el=inputs[i];if(!el||el.disabled===true||el.readOnly===true)continue;',
  'var tag=String(el.tagName||"").toUpperCase();',
  'var type=String(el.type||"").toLowerCase();',
  'if(tag==="INPUT"){',
  'if(type==="hidden"||type==="button"||type==="submit"||type==="reset"||type==="checkbox"||type==="radio"||type==="file"||type==="range"||type==="color"||type==="image"){continue;}',
  'if(String(el.value||"").trim().length>0){hasDraftInput=true;break;}',
  '}else if(tag==="TEXTAREA"){',
  'if(String(el.value||"").trim().length>0){hasDraftInput=true;break;}',
  '}else{',
  'if(String(el.textContent||el.value||"").trim().length>0){hasDraftInput=true;break;}',
  '}',
  '}',
  'return (hasDraftInput?1:0)+","+(hasActiveStream?1:0)+","+(isEditing?1:0);',
  '}catch(e){return "";}})();'
].join('');

/** Parse the compact live-safety result; null means "unknown" → fail closed. */
function parseRetainedPageLiveSafety(raw: string): RetainedPageLiveSafety | null {
  let text: string = raw.trim();
  if (text.length >= 2 && text.charAt(0) === '"' && text.charAt(text.length - 1) === '"') {
    text = text.slice(1, text.length - 1);
  }
  const parts: Array<string> = text.split(',');
  if (parts.length !== 3) {
    return null;
  }
  const safety: RetainedPageLiveSafety = {
    hasDraftInput: parts[0].trim() === '1',
    hasActiveStream: parts[1].trim() === '1',
    isEditing: parts[2].trim() === '1'
  };
  return safety;
}

/** Idle window (ms) after the last touch sample that keeps 120 Hz on. */
/** Same-URL prefetch throttle (ms); ArkWeb itself honours one per 500 ms. */
export const PREFETCH_MIN_INTERVAL_MS: number = 500;

/** Shared idle window used by the OAuth sheet interaction policy. */
export const FRAME_BOOST_IDLE_MS: number = 600;

/**
 * Smallest progress step (%) that justifies a local progress-bar repaint.
 * `onProgressChange` fires 20–40 times per load; a 2vp bar that only moves
 * in 8 % steps looks identical while cutting @State re-renders by >70 %.
 */
export const PROGRESS_BAR_MIN_STEP: number = 8;

/**
 * With KeyboardAvoidMode.NONE in EntryAbility, ArkWeb must avoid the IME
 * without resizing the ArkUI root or its Web surface. `RESIZE_VISUAL` keeps
 * the layout viewport full-height and shrinks only the visual viewport around
 * the focused editor, which is the iOS-Safari keyboard contract `muse.ai` is
 * built for. `RESIZE_CONTENT` shrinks the layout viewport instead, lifting
 * `position: fixed; bottom: 0` bottom bars onto the keyboard and compounding
 * with the app's own composer layout and selection scroll-into-view into a
 * double offset (composer flung to the top with a gap above the keyboard).
 */
export const WEB_KEYBOARD_AVOID_MODE: WebKeyboardAvoidMode =
  WebKeyboardAvoidMode.RESIZE_VISUAL;

/**
 * Events evaluated by `retiresStartupOverlay()` for the D1 startup overlay.
 *
 * `PAGE_VISIBLE` is listed explicitly so the crash guard is unit-testable:
 * Iteration 18B Experiment A showed that retiring the overlay inside
 * `.onPageVisible` destroyed a running LoadingProgress
 * `RSRenderPropertyAnimation` on the very vsync frame of navigation commit —
 * the timing shared by both `VizCompositorTh` SIGSEGVs. Only real content
 * may retire the overlay.
 */
export enum StartupOverlayEvent {
  PAGE_VISIBLE = 0,
  FIRST_CONTENTFUL_PAINT = 1,
  PAGE_END = 2,
  ERROR_PAGE = 3
}

/**
 * Pure retirement policy for the remount startup overlay: only the first
 * contentful paint, the page end, or the local error page may hide it.
 * Everything else — notably `onPageVisible` — leaves it up (Iteration 18B
 * Experiment A: crash-free v6 timing).
 */
export function retiresStartupOverlay(event: StartupOverlayEvent): boolean {
  return event === StartupOverlayEvent.FIRST_CONTENTFUL_PAINT
    || event === StartupOverlayEvent.PAGE_END
    || event === StartupOverlayEvent.ERROR_PAGE;
}

/** Clamps a progress sample into [0, 100]; non-finite → 0. */
function clampProgressPercent(progress: number): number {
  if (!Number.isFinite(progress) || progress < 0) {
    return 0;
  }
  if (progress > 100) {
    return 100;
  }
  return progress;
}

/**
 * Pure admission predicate for the local 2vp progress bar repaint.
 *
 * The bar always repaints on 0 % (navigation start), 100 % (complete) and
 * on a regression (navigation restart / redirect back to an earlier
 * progress), and otherwise only when the new sample moved at least
 * `PROGRESS_BAR_MIN_STEP` percent — a visually smooth bar at a fraction of
 * the ArkUI rebuilds. Invalid (non-finite) samples never repaint.
 *
 * Parent publishes are deliberately NOT gated by this predicate: they key
 * off the raw sample stream so the 0/25/50/75/100 boundary contract in
 * `shouldPublishProgress` stays exact.
 */
export function shouldUpdateProgressBar(previous: number, next: number): boolean {
  if (!Number.isFinite(next)) {
    return false;
  }
  const nextValue: number = clampProgressPercent(next);
  const previousValue: number = clampProgressPercent(previous);
  if (nextValue === 0 || nextValue === 100) {
    return true;
  }
  if (nextValue < previousValue) {
    return true;
  }
  return nextValue - previousValue >= PROGRESS_BAR_MIN_STEP;
}

/**
 * Pure admission policy for the M5 return-home transition overlay
 * (Iteration 25B).
 *
 * A host-initiated HOME load from the local fingerprint self-test page (or
 * the local error page) replaces a `resource://` document that the engine
 * tears down instantly, while the new muse.ai document needs ~1.7 s to reach
 * first contentful paint — the blank white window reported as M5. For that
 * transition the host re-arms the startup overlay, which is retired again
 * ONLY by the proven crash-free FCP / `onPageEnd` / error-page policy
 * (`retiresStartupOverlay`) — never by a timer.
 *
 * A transition between two Muse SPA URLs never arms the overlay: the live
 * page stays composed until the next document commits, so a full-screen
 * spinner would only flash over working content. Ordinary in-page SPA
 * navigation (pushState / link taps) never reaches this predicate at all —
 * it guards host-initiated loads only.
 *
 * `targetUrl` must be a real http(s) navigation; local `resource://` /
 * `about:` / `data:` targets paint from memory and return false. An empty or
 * unrecognizable PREVIOUS URL fails safe (arms): the controller may not be
 * attached yet or `getUrl()` may have thrown, and covering an unknown
 * surface is always preferable to exposing a blank one.
 */
export function shouldArmTransitionOverlay(previousUrl: string, targetUrl: string): boolean {
  const target: string = targetUrl.trim().toLowerCase();
  if (!target.startsWith('https://') && !target.startsWith('http://')) {
    return false;
  }
  return !isMuseOrigin(previousUrl);
}

/**
 * Pure admission policy for `controller.prefetchPage()`:
 * - proxy gate open (a prefetch opens a real socket through the tunnel),
 * - controller attached (the call needs a live controller),
 * - HTTPS Muse origin only (never warm a third-party host),
 * - same URL throttled to `PREFETCH_MIN_INTERVAL_MS` (engine throttle).
 */
export function shouldPrefetchMuseUrl(rawUrl: string, proxyGateReady: boolean,
  controllerAttached: boolean, lastPrefetchUrl: string, lastPrefetchAtMs: number,
  nowMs: number): boolean {
  if (!proxyGateReady || !controllerAttached) {
    return false;
  }
  const target: string = rawUrl.trim();
  if (!isMuseOrigin(target)) {
    return false;
  }
  const elapsedMs: number = nowMs - lastPrefetchAtMs;
  if (target === lastPrefetchUrl && elapsedMs >= 0 && elapsedMs < PREFETCH_MIN_INTERVAL_MS) {
    return false;
  }
  return true;
}

/**
 * Pure fail-closed admission policy for the deferred post-paint prewarm timer
 * (Iteration 32C; re-anchored after first paint in Iteration 40B).
 *
 * The host issues the primary navigation FIRST and — only once the initial
 * document reported its first contentful paint / page end — arms a
 * cancellable `POST_GATE_PREWARM_DEFER_MS` (450 ms) timer for the lean
 * secondary-origin warm-up. When the timer fires it may only run while BOTH
 * invariants still hold:
 *   - the proxy gate is still open (`proxyGateReady`), so no prewarm socket
 *     can ever leave outside the verified tunnel;
 *   - the gate-open epoch is unchanged, so a close → reopen cycle (or a
 *     remount) cancels the previous window's warm-up instead of replaying it.
 * A gate close / unmount before the delay elapses therefore opens ZERO
 * prewarm sockets (100 % fail-closed). Kept exported with identical
 * behavior — `WebLifecycle.test.ets` / `WebPerformanceTest.test.ets` pin it.
 */
export function shouldRunDeferredPostGatePrewarm(proxyGateReady: boolean,
  currentEpoch: number, scheduledEpoch: number): boolean {
  return proxyGateReady && currentEpoch === scheduledEpoch;
}

/**
 * Pure admission policy for the POST-PAINT secondary-origin prewarm
 * (Iteration 40B).
 *
 * Live waterfall profiling (iter38a §1.2 / §2.2) proved that arming the lean
 * 10-socket `prewarmPostGateOrigins()` pass at `loadUrl + 450 ms` — while the
 * initial document was still performing its cold 2-hop TLS handshake —
 * produced `SSLSocketHandshakeFailed (ERR_CONNECTION_CLOSED)` bursts and
 * `NetworkTransactionTimeout` stalls of 5.8–6.9 s, even though ZERO
 * `auth` / `static` / `content` requests are needed for first paint (97–99 %
 * of resources already come from the HTTP disk cache). The warm-up is
 * therefore armed ONLY after the first `onFirstContentfulPaint` or
 * `onPageEnd` — the primary document connection is established by then, so
 * the secondary-origin sockets no longer compete with it.
 *
 * Invariants:
 *   - the fail-closed gate must still be OPEN (no direct prewarm socket);
 *   - `currentEpoch` must be a real gate-open epoch (> 0);
 *   - each gate-open epoch warms AT MOST ONCE (`lastWarmedEpoch`), so FCP
 *     and `onPageEnd` firing back-to-back never double-warm — while a NEW
 *     gate-open epoch (close → reopen / remount) re-arms normally.
 */
export function shouldSchedulePostPaintPrewarm(proxyGateReady: boolean,
  currentEpoch: number, lastWarmedEpoch: number): boolean {
  return proxyGateReady && currentEpoch > 0 && currentEpoch !== lastWarmedEpoch;
}

/**
 * Pure fail-closed reload policy for a pipelined mid-load route switch
 * (Iteration 40B).
 *
 * `ProxyManager` opens the fail-closed gate on the remembered slot-0 route
 * and re-verifies it gently in the background. When that route dies, the
 * escalated verified race selects a replacement and bumps
 * `ProxySnapshot.pipelinedSwitchTick`. ArkWeb's initial `loadUrl` is then
 * still stuck on the dead route and would only surface its error after the
 * full 15 s `NetworkTransactionTimeout` — this predicate lets the host tear
 * it down and reload over the freshly verified replacement immediately.
 *
 * Reload ONLY while the initial load is genuinely still in flight:
 *   - the switch tick actually advanced (`next > prev`, never on a stale or
 *     repeated parent render);
 *   - the proxy gate is open (the replacement route is verified);
 *   - the controller is attached (a detached one cannot reload);
 *   - the FIRST document never completed (`!firstLoadCompleted`) and the
 *     host is still loading (`isLoading`) — a rendered/settled page must
 *     NEVER be reloaded out from under the user by a background race.
 */
export function shouldReloadStuckInitialLoadOnRouteSwitch(prevSwitchTick: number,
  nextSwitchTick: number, proxyGateReady: boolean, controllerAttached: boolean,
  firstLoadCompleted: boolean, isLoading: boolean): boolean {
  return nextSwitchTick > prevSwitchTick
    && proxyGateReady
    && controllerAttached
    && !firstLoadCompleted
    && isLoading;
}

/**
 * First-screen-paint duration in whole milliseconds, or `-1` when the
 * sample is unusable.
 *
 * `FirstScreenPaint` (component/web.d.ts since 23) documents BOTH
 * `navigationStartTime` and `firstScreenPaintTime` in MILLISECONDS, so the
 * duration is a plain subtraction. Older paint events
 * (`FirstMeaningfulPaint`, `LargestContentfulPaint`,
 * `OnFirstContentfulPaintEvent`) report `navigationStartTime` in
 * MICROSECONDS instead; a mixed-unit sample would subtract to a negative
 * value and is rejected here rather than logged as a bogus duration.
 * Non-finite and negative inputs are rejected the same way. The result is
 * measurement-only telemetry: it never retires the startup overlay.
 */
export function computeFirstScreenPaintMs(navigationStartTime: number,
  firstScreenPaintTime: number): number {
  if (!Number.isFinite(navigationStartTime) || !Number.isFinite(firstScreenPaintTime)) {
    return -1;
  }
  if (navigationStartTime < 0 || firstScreenPaintTime < 0) {
    return -1;
  }
  if (firstScreenPaintTime < navigationStartTime) {
    return -1;
  }
  return Math.round(firstScreenPaintTime - navigationStartTime);
}

/**
 * Content equality for the document-start script lists.
 *
 * The parent re-creates (deep-copies) the `documentStartScripts` array on
 * every AppUiSnapshot publish, so reference identity proves nothing. ArkUI V1
 * object @Props re-notify on EVERY parent prop sync regardless of content;
 * the host therefore compares the CONTENT before treating an incoming list as
 * a real script change. Strings inside `ScriptItem` are shared by the deep
 * copy, so the comparison stays cheap.
 */
export function sameDocumentStartScripts(a: Array<ScriptItem>, b: Array<ScriptItem>): boolean {
  if (a === b) {
    return true;
  }
  if (a.length !== b.length) {
    return false;
  }
  for (let i: number = 0; i < a.length; i++) {
    const left: ScriptItem = a[i];
    const right: ScriptItem = b[i];
    if (left === right) {
      continue;
    }
    if (left.script !== right.script) {
      return false;
    }
    const leftRules: Array<string> = left.scriptRules;
    const rightRules: Array<string> = right.scriptRules;
    if (leftRules === rightRules) {
      continue;
    }
    if (leftRules.length !== rightRules.length) {
      return false;
    }
    for (let j: number = 0; j < leftRules.length; j++) {
      if (leftRules[j] !== rightRules[j]) {
        return false;
      }
    }
  }
  return true;
}

/**
 * Bridge object exposed to the page as `window.museNotifyBridge`.
 *
 * Legacy `notify(title, body, tag)` is unchanged for WEB_NOTIFICATION_BRIDGE_JS
 * and existing `onWebNotificationCallback` consumers. Worker 2 / AppCoordinator
 * can additionally call `notifyPayload(json)`, which arrives through the same
 * callback as `(json, '', '__payload__')` — no signature break.
 */
export class MuseNotifyBridge {
  onNotify: (title: string, body: string, tag: string) => void =
    (title: string, body: string, tag: string): void => {
    };
  onCancel: (tag: string) => void = (tag: string): void => {
  };
  /** Parent-provided capability probes; defaults preserve legacy behavior. */
  isEnabledProvider: () => boolean = (): boolean => true;
  isForegroundProvider: () => boolean = (): boolean => true;
  onNotificationInputIntent: () => void = (): void => {};
  notificationKeyboardDeferred: () => boolean = (): boolean => false;
  onSheetChange: (open: boolean) => void = (open: boolean): void => {};
  onWebActivityState: (busy: boolean, known: boolean) => void = (busy: boolean, known: boolean): void => {};
  onWebDownloadActivity: (busy: boolean, known: boolean) => void = (busy: boolean, known: boolean): void => {};

  setSheetOpen(open: boolean): void {
    this.onSheetChange(open === true);
  }

  reportWebActivityState(busy: boolean, known: boolean): void {
    this.onWebActivityState(busy === true, known === true);
  }

  reportWebDownloadActivity(busy: boolean, known: boolean): void {
    this.onWebDownloadActivity(busy === true, known === true);
  }

  notify(title: string, body: string, tag: string): void {
    this.onNotify(title, body, tag);
  }

  /** Structured notification payload → `(payloadJson, '', '__payload__')`. */
  notifyPayload(payloadJson: string): void {
    this.onNotify(payloadJson, '', NOTIFY_PAYLOAD_SENTINEL);
  }

  /** Whether native notifications are currently permitted. */
  isEnabled(): boolean {
    return this.isEnabledProvider();
  }

  /** Whether the host app is currently in the foreground. */
  isForeground(): boolean {
    return this.isForegroundProvider();
  }

  allowNotificationKeyboard(): void {
    this.onNotificationInputIntent();
  }

  isNotificationKeyboardDeferred(): boolean {
    return this.notificationKeyboardDeferred();
  }

  /** Cancel/withdraw a tagged notification. */
  cancel(tag: string): void {
    this.onCancel(tag);
  }

  /** Forward page theme reports through the single registered ArkWeb proxy. */
  report(themeJson: string): void {
    try {
      const report: MuseWebThemeReport = JSON.parse(themeJson);
      if (typeof report.dark !== 'boolean' ||
        (report.source !== 'attribute' && report.source !== 'background' && report.source !== 'system')) {
        return;
      }
      report.epoch = ++museWebThemeEpoch;
      emitter.emit(WEB_THEME_EVENT, { data: JSON.stringify(report) });
    } catch (err) {
      appLogger.warn(TAG, 'web theme event dispatch failed');
    }
  }
}

@Component
export struct MuseWebHost {
  /** Account profile id backing this web view (isolation bookkeeping). */
  @Prop @Watch('clearContinuitySnapshot') profileId: string = '';
  @Prop hostMountKey: string = '';
  @StorageProp(APP_FOREGROUND_KEY) @Watch('onNativeForegroundChanged')
  private nativeForeground: boolean = true;
  @StorageProp(MUSE_BACKGROUND_WEB_MODE_KEY) @Watch('onBackgroundWebModeChanged')
  private backgroundWebMode: string = MUSE_BACKGROUND_WEB_MODE_INACTIVE;
  @StorageProp('muse_continuity_snapshot_evict_tick') @Watch('clearContinuitySnapshot')
  private snapshotEvictionTick: number = 0;
  @StorageProp(IME_HEIGHT_VP) @Watch('onWebImeHeightChanged')
  private webImeHeightVp: number = 0;
  private notificationScope: NotificationHostScope = new NotificationHostScope('', '');
  /** Incognito mode for the underlying ArkWeb profile. */
  @Prop @Watch('clearContinuitySnapshot') isIncognito: boolean = false;
  /** Mobile-US fingerprint driving UA / Client Hints / Accept-Language. */
  @Prop fingerprint: MobileUsFingerprint = defaultFingerprint();
  /** First URL to load (deferred until controller attach, see below). */
  @Prop initialUrl: string = HOME_URL;
  /**
   * Document-start scripts passed by the parent (fingerprint bootstrap etc.).
   *
   * @Watch is mandatory: the parent hands over a freshly deep-copied array on
   * every AppUiSnapshot publish, and ArkUI V1 object @Props re-notify on
   * EVERY parent prop sync regardless of content. The host therefore never
   * reads this @Prop from the <Web> build closure — `onDocumentStartScriptsChanged`
   * compares CONTENT and only advances `documentStartScriptsRevision` when
   * the applied script set really changed (see applyDocumentStartScripts).
   */
  @Prop @Watch('onDocumentStartScriptsChanged') documentStartScripts: Array<ScriptItem> = [];
  onWebDownloadStart: (url: string) => void = (url: string): void => {};
  private readonly downloadScripts: Array<ScriptItem> = [{
    script: WEB_DOWNLOAD_BRIDGE_JS,
    scriptRules: ['https://muse.ai', 'https://www.muse.ai', 'https://app.muse.ai']
  }];
  /** Safe-area insets for the top bar layout. */
  @Prop topInsetVp: number = 0;
  @Prop bottomInsetVp: number = 0;
  /** Dark mode — drives the Web surface color (no white flash on load). */
  @Prop @Watch('onDarkModeChanged') isDark: boolean = false;
  /** In-app host allowlist (defaults to Muse origins). */
  @Prop inAppHosts: Array<string> = DEFAULT_IN_APP_HOSTS;
  /** Disable all speculative origin sockets in local performance bench mode. */
  @Prop benchMode: boolean = false;

  // ---- Iter 39: API 26 Blankless perceived-loading (privacy-scoped) ----
  /** Master switch; false disables every Blankless SDK call for this host. */
  @Prop blanklessEnabled: boolean = true;
  /** Per-profile session epoch (0 = first-ever session, ineligible). */
  @Prop blanklessSessionEpoch: number = 0;
  /** Fingerprint/locale visual revision hashed into the opaque key. */
  @Prop blanklessVisualRevision: string = '';
  /**
   * Monotonic transition tick from AppCoordinator. Any change cancels an
   * in-flight enable and drops the pending key immediately (account switch /
   * incognito / logout / wipe / delete / theme / fingerprint).
   */
  @Prop @Watch('onBlanklessTransition') blanklessTransitionTick: number = 0;
  /**
   * Shared monotonic startup timeline (plain member, not state). The host
   * marks LOAD_DISPATCH / PAGE_BEGIN / FCP / OVERLAY_RETIRED / PAGE_END; the
   * coordinator owns and logs it once per cold start.
   */
  startupTimeline: StartupTimelineTracker | null = null;

  /**
   * Fail-closed proxy gate. Defaults to `false` (CLOSED) so a caller that
   * forgets to wire it can never leak a direct connection; ShellPanels always
   * passes the live AppCoordinator value. While `false`, every http(s) load is
   * hard-blocked and a native gate overlay replaces the web surface.
   */
  @Prop @Watch('onProxyGateChanged') proxyGateReady: boolean = false;
  /** Localized status line shown while the gate is acquiring a proxy. */
  @Prop proxyGateStatusText: string = '正在建立安全代理链路…';
  /** Non-empty = gate failed; the overlay switches to the error variant. */
  @Prop proxyGateError: string = '';
  /** Overlay action: retry proxy acquisition. */
  onRetryProxyGate?: () => void;
  /** Overlay action: open native proxy settings. */
  onOpenProxySettings?: () => void;

  /**
   * Imperative navigation command tick from the parent UI.
   *
   * ORDER MATTERS: @Prop values are synchronized in declaration order, so
   * `pendingNavCommand` MUST be declared before the watched tick. Otherwise
   * the @Watch callback can observe the stale default (RELOAD) — the bug
   * that made 指纹自检 / OPEN_FP_TEST load the current page instead of the
   * self-test page. `onCommandTick` additionally defers one microtask so
   * every parent @Prop update in the same render has settled.
   */
  @Prop pendingNavCommand: WebNavCommand = WebNavCommand.RELOAD;
  @Prop @Watch('onCommandTick') navCommandTick: number = 0;

  /**
   * Iter 40B: monotonic pipelined-background route-switch tick
   * (`ProxySnapshot.pipelinedSwitchTick`). A change means the remembered
   * slot-0 route died and a VERIFIED replacement is already selected; if the
   * initial document is still stuck loading on the dead route the host tears
   * it down and reloads over the replacement instead of waiting out ArkWeb's
   * 15 s NetworkTransactionTimeout. Declared AFTER every navigation prop so
   * the ordering-sensitive command sync above is untouched.
   */
  @Prop @Watch('onPipelinedSwitchTick') pipelinedSwitchTick: number = 0;

  /** Parent callbacks — permissions / file chooser / new window / menu UI. */
  onControllerReady?: (controller: webview.WebviewController, navigate: (url: string) => boolean,
    resumeInitialLoad: () => void, deferNotificationKeyboard: () => void) => void;
  onLoadStateChange?: (state: WebLoadState) => void;
  onWebSheetChange?: (open: boolean) => void;
  onShowFileSelectorCallback?: (event: OnShowFileSelectorEvent) => boolean;
  onPermissionRequestCallback?: (event: OnPermissionRequestEvent) => void;
  onWindowNewCallback?: (targetUrl: string, isUserTrigger: boolean, handler: ControllerHandler) => void;
  onContextMenuShowCallback?: (event: OnContextMenuShowEvent) => boolean;
  onTitleChange?: (title: string, scope: NotificationHostScope) => void;
  /** Web `window.Notification` events forwarded through the JS bridge. */
  onWebNotificationCallback?: (title: string, body: string, tag: string,
    scope: NotificationHostScope) => void;
  /** Optional bridge capability probes (Worker 2 / AppCoordinator wiring). */
  isNotificationEnabledProvider?: () => boolean;
  isAppForegroundProvider?: () => boolean;
  /** Optional cancel/withdraw sink for `museNotifyBridge.cancel(tag)`. */
  onWebNotificationCancel?: (tag: string, scope: NotificationHostScope) => void;

  hasReservedNavigation?: () => boolean;
  onNavigationReady?: () => void;

  private controller: webview.WebviewController = new webview.WebviewController();
  private frameBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  private lastUserGestureMs: number = 0;
  /** Deduplicates repeated native Down/Up bridge samples without state churn. */
  private lastUserGestureKind: number = -1;
  private recoveryPolicy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
  private anrPolicy: RenderAnrPolicy = new RenderAnrPolicy();
  private perfTracker: WebPerfTracker = new WebPerfTracker();
  @State private dispatchFailed: boolean = false;
  private retriedInitialGet: boolean = false;
  private firstLoadDone: boolean = false;
  /** True once the FIRST document finished loading (onPageEnd). */
  private firstLoadCompleted: boolean = false;
  private navigation: HandoffNavigation = new HandoffNavigation();
  private pendingHandoffHome: boolean = false;
  /** Gate closed after a load: the page must be reloaded when it reopens. */
  private needsReloadOnGateOpen: boolean = false;
  @State private retainedNetworkDocument: boolean = false;
  /** Retained-page recovery bookkeeping, gated to ONE action per gate epoch. */
  private lastRetainedRecoverySignalEpoch: number = -1;
  private retainedRecoveryProbeEpoch: number = -1;
  private controlledReloadEpoch: number = -1;
  /** Explicit transition/account-switch teardown markers for ERR_ABORTED (-3). */
  private navigationSuperseded: boolean = false;
  private supersededAborted: boolean = false;
  private supersededAbortCount: number = 0;
  /** A renderer-crash reload was granted but deferred by a closed gate. */
  private deferredRenderRecovery: boolean = false;
  private renderRecoveryNotBeforeMs: number = 0;
  /** Last REAL Muse URL seen — never about:blank / web_error.html. */
  private lastRealUrl: string = '';
  private controllerAttached: boolean = false;
  private coldNavigationTicket: number = 0;
  private coldNavigationEnded: boolean = false;
  private coldNavigationPainted: boolean = false;
  private coldHardeningDenialLogged: boolean = false;
  private releaseColdNavigation: (() => void) | null = null;

  private coldTransportAvailable(): boolean {
    // P2-2: the speculative document is admitted only in a hardened engine.
    return this.coldNavigationTicket > 0 && coldNavigationWarmup.owns(this.coldNavigationTicket) && WebEgressGate.isColdNavigation() &&
      this.canTouchController() && isArkWebHardeningReady();
  }

  /** P2-2: cold-start readiness gate; logs a fixed marker once per host. */
  private coldNavigationHardened(): boolean {
    if (isArkWebHardeningReady()) { return true; }
    if (!this.coldHardeningDenialLogged) {
      this.coldHardeningDenialLogged = true;
      appLogger.warn(TAG, 'cold navigation denied: ArkWeb security hardening unavailable');
    }
    return false;
  }

  private registerColdNavigation(): void {
    const host: ColdNavigationHost = {
      // P2-2: the readiness check runs FIRST. When it fails the broker reports
      // unavailable, so ProxyManager never stages the cold route and the first
      // document waits for WebEgressGate.open(), which applies the same check.
      available: (): boolean => this.coldNavigationHardened() && this.canTouchController() &&
        this.nativeForeground && !this.firstLoadDone &&
        !this.proxyGateReady && this.hasReservedNavigation?.() !== true &&
        this.isRetryableDocument(this.initialUrl),
      start: (ticket: number): boolean => {
        if (!this.coldNavigationHardened() || !this.canTouchController() || this.firstLoadDone ||
          !WebEgressGate.isColdNavigation()) { return false; }
        this.coldNavigationTicket = ticket;
        this.coldNavigationEnded = false;
        this.coldNavigationPainted = false;
        this.firstLoadDone = true;
        this.firstLoadCompleted = false;
        this.needsReloadOnGateOpen = false;
        this.markLoadStarted();
        if (this.startupTimeline !== null) { this.startupTimeline.mark(StartupPhase.LOAD_DISPATCH, Date.now()); }
        this.navigation.request(this.initialUrl, WebEgressGate.generation(), undefined, true);
        const headers: Array<Header> = buildAcceptLanguageHeaders(this.fingerprint.acceptLanguage);
        // Keep the browser's validated document cache available for the
        // initial paint. The independent native HTTPS proof still controls
        // route readiness, and all network requests remain behind the selected
        // proxy ingress.
        this.controller.loadUrl(this.initialUrl, headers);
        appLogger.info(TAG, 'cold navigation dispatched through selected proxy');
        return true;
      },
      cancel: (ticket: number): void => {
        if (ticket !== this.coldNavigationTicket) { return; }
        this.coldNavigationTicket = 0;
        this.coldNavigationEnded = false;
        this.coldNavigationPainted = false;
        this.firstLoadDone = false;
        this.firstLoadCompleted = false;
        this.needsReloadOnGateOpen = true;
        this.navigation.clear();
        if (WebEgressGate.isColdNavigation()) { WebEgressGate.block(); }
        if (this.canTouchController()) {
          try { this.controller.stop(); this.controller.loadUrl('about:blank'); } catch (_) {}
        }
      }
    };
    this.releaseColdNavigation = coldNavigationWarmup.register(host);
  }

  private webMarkedInactive: boolean = false;
  private notificationForegroundPending: boolean = true;
  private readonly continuityComponentId: string = 'muse-continuity-' + (++continuityHostSequence).toString();
  @State private continuityFrame: image.PixelMap | undefined = undefined;
  @State private continuityRecovering: boolean = false;
  private continuityRecoveryPainted: boolean = false;
  private continuityScope: ContinuitySnapshotScope = { profileId: '', routeEpoch: -1, capturedAtMs: 0 };
  private continuityRoute: string = '';
  private continuityRouteIdentity: string = '';
  private continuityRouteEpoch: number = 0;
  private continuityCaptureEpoch: number = 0;
  private continuityCapturePending: boolean = false;
  private continuityCaptureTimer: number = -1;
  private lastTitle: string = '';
  private loadStateUrl: string = '';
  private loadStateCanGoBack: boolean = false;
  private loadStateCanGoForward: boolean = false;
  /**
   * Current proxy-gate-open epoch. A fresh epoch is allocated on every
   * false→true transition (and on mount while the gate is already open), so
   * the multi-origin preconnect runs exactly once per gate-open window and
   * never on ordinary state publishes.
   */
  private gateOpenEpoch: number = 0;
  private readonly notifyBridge: MuseNotifyBridge = new MuseNotifyBridge();
  private notificationKeyboardDeferred: boolean = false;
  /**
   * Coalesced progress-bar value (the only per-sample @State write left):
   * repaints at 0/100, on regressions and on >= 8 % steps, see
   * `shouldUpdateProgressBar`.
   */
  @State lastProgress: number = 0;
  /**
   * Raw last `onProgressChange` sample. Plain field on purpose: it feeds the
   * 0/25/50/75/100 parent-publish policy and `publishState`, so boundary
   * crossings stay exact even when the bar repaint is coalesced.
   */
  private lastProgressSample: number = 0;
  @State isLoading: boolean = false;
  /**
   * True from a fresh host mount/remount until the first contentful paint or
   * page end. Drives the startup overlay (D1) so an account/incognito switch
   * never exposes an unpainted white surface for 4–8 s.
   */
  @State awaitingFirstContent: boolean = true;
  /**
   * Set once the component leaves the tree. The host is remounted per
   * `webMountKey` (account/incognito/fingerprint switch), so a stale host's
   * pending timers must never fire `terminateRenderProcess()` or reload a
   * detached controller.
   */
  private disposed: boolean = false;
  /** Pending ANR grace timer (`handleRenderNotResponding`). */
  private anrTimerId: number = -1;
  /** Pending renderer-exit backoff reload timer. */
  private reloadTimerId: number = -1;
  /** Pending first-GET retry timer (kept separate from renderer backoff). */
  private initialRetryTimerId: number = -1;
  private pendingInitialRetryTarget: string = '';
  private pendingInitialRetryEpoch: number = -1;
  private pendingInitialRetryRevision: number = -1;
  /**
   * Pending deferred post-paint prewarm timer (Iteration 32C; anchored to
   * first paint / page end in Iteration 40B). Cancelled on unmount and the
   * instant `proxyGateReady` flips false, so the lean CDN warm-up can never
   * open a socket after the gate closes.
   */
  private postGatePrewarmTimerId: number = -1;
  private postGatePrewarmFallbackTimerId: number = -1;
  /**
   * Iteration 40B: gate-open epoch whose secondary-origin warm-up was already
   * ARMED. Set at schedule time (not at fire time) so FCP + `onPageEnd` firing
   * back-to-back arms exactly ONE pass per epoch; a close → reopen / remount
   * allocates a fresh epoch and re-arms normally.
   */
  private postGatePrewarmArmedEpoch: number = -1;
  private postGatePrewarmStep: number = 0;
  /**
   * Iteration 40B: last observed `pipelinedSwitchTick`. The @Watch compares
   * against it so only a genuinely ADVANCING tick can trigger the stuck-load
   * reload (a repeated parent render with an unchanged tick never can).
   */
  private lastPipelinedSwitchTick: number = 0;

  /**
   * Iter 39 Blankless session (generation-guarded get-before-load /
   * set-after-load). A remount creates a fresh controller, so a stale
   * generation can never enable a frame for the previous account.
   */
  private blanklessSession: BlanklessSessionController = new BlanklessSessionController();
  /** True once the initial isDark assignment was observed (theme watch). */
  private themeSeen: boolean = false;
  private webSurfaceVisible: boolean = true;

  // ---- bounded prefetch bookkeeping ----
  private lastPrefetchUrl: string = '';
  private lastPrefetchAtMs: number = 0;
  /**
   * Cached enhancement script sets: the <Web> attribute closure can re-run on
   * a theme flip, an incognito change or a genuine document-start script
   * change, so rebuilding the nine ScriptItem wrappers and rule slices per
   * re-evaluation is pure allocation churn.
   */
  private readonly defaultEnhancementScripts: Array<ScriptItem> =
    buildDefaultEnhancementScripts();
  private readonly deferredEnhancementScripts: Array<ScriptItem> =
    buildHostDeferredEnhancementScripts();
  /**
   * Applied document-start script set — the ONLY script list the <Web>
   * attribute closure may read. Plain field on purpose: the @Prop above is a
   * deep-copied object that re-notifies on EVERY parent snapshot publish and
   * must never be a build-time dependency of the Web element (reading it in
   * build() used to re-run the whole attribute chain — onPageVisible /
   * onFirstScreenPaint / javaScriptProxy / runJavaScriptOnDocumentStart —
   * on every progress tick, title/status update and traffic publish).
   */
  private appliedDocumentStartScripts: Array<ScriptItem> = [];
  /**
   * Primitive @State the <Web> closure actually depends on. Advanced only by
   * `applyDocumentStartScripts` when the applied script CONTENT changed
   * (initial mount / storage-restore drop after the first Muse page end), so
   * identical parent re-syncs never dirty the Web element.
   */
  @State private documentStartScriptsRevision: number = 0;
  private cachedDocumentStartRevision: number = -1;
  private cachedDocumentStartSource: Array<ScriptItem> | null = null;
  private cachedDocumentStartLoadScripts: Array<ScriptItem> = [];
  private iconBoostDispatched: boolean = false;

  /**
   * `documentStartScripts` @Watch. Fires on every parent prop sync (object
   * @Props always notify), so it must stay idempotent and allocation-light:
   * identical content is ignored; only a real change advances the revision.
   */
  private onDocumentStartScriptsChanged(): void {
    this.applyDocumentStartScripts(this.documentStartScripts);
  }

  /**
   * Commit a new applied script set only when its CONTENT differs from the
   * one already applied. The stored list is a plain shallow clone so it never
   * aliases the parent's deep-copied @Prop local proxy.
   */
  private applyDocumentStartScripts(next: Array<ScriptItem>): void {
    if (sameDocumentStartScripts(this.appliedDocumentStartScripts, next)) {
      return;
    }
    const committed: Array<ScriptItem> = [];
    for (let i: number = 0; i < next.length; i++) {
      committed.push(next[i]);
    }
    this.appliedDocumentStartScripts = committed;
    this.documentStartScriptsRevision = this.documentStartScriptsRevision + 1;
    this.cachedDocumentStartRevision = -1;
    this.cachedDocumentStartSource = null;
    this.cachedDocumentStartLoadScripts = [];
  }

  private documentStartScriptsForLoad(): Array<ScriptItem> {
    // Reading documentStartScriptsRevision is the sole reactive dependency of
    // the <Web> closure on document-start scripts. It advances only when the
    // applied content really changed, so a parent snapshot publish (fresh
    // deep-copied documentStartScripts @Prop + unconditional V1 object-@Prop
    // notify) cannot re-run the Web attribute chain.
    if (this.cachedDocumentStartRevision !== this.documentStartScriptsRevision) {
      this.cachedDocumentStartRevision = this.documentStartScriptsRevision;
      this.cachedDocumentStartSource = null;
      this.cachedDocumentStartLoadScripts = [];
    }
    const source: Array<ScriptItem> = this.appliedDocumentStartScripts.length > 0
      ? this.appliedDocumentStartScripts : this.defaultEnhancementScripts;
    if (this.cachedDocumentStartSource === source) {
      return this.cachedDocumentStartLoadScripts;
    }
    const result: Array<ScriptItem> = [];
    for (let i: number = 0; i < source.length; i++) {
      if (source[i].script !== ICON_BOOST_JS) {
        result.push(source[i]);
      }
    }
    for (let i: number = 0; i < this.downloadScripts.length; i++) {
      result.push(this.downloadScripts[i]);
    }
    this.cachedDocumentStartSource = source;
    this.cachedDocumentStartLoadScripts = result;
    return this.cachedDocumentStartLoadScripts;
  }

  private dispatchIconBoostAfterPaint(): void {
    if (this.iconBoostDispatched || this.disposed || !this.canTouchController() ||
      !isMuseOrigin(this.currentUrlSafe())) {
      return;
    }
    this.iconBoostDispatched = true;
    this.controller.runJavaScript(ICON_BOOST_JS).catch((): void => {
      if (!this.disposed) {
        this.iconBoostDispatched = false;
      }
    });
  }

  aboutToAppear(): void {
    // Iter 51: a recycled instance may re-appear after a teardown. A
    // `WebviewController` that was bound to the previous `<Web>` must NEVER
    // be attached to a new one (ArkWeb crashes on a re-bound controller), so
    // a re-appearing host gets a brand-new controller; a fresh host already
    // owns its field-initialized one.
    const wasDisposed: boolean = this.disposed;
    if (wasDisposed) {
      this.frameBooster = new DisplaySync120HzBooster();
    }
    this.retriedInitialGet = false;
    this.navigation.clear();
    this.pendingHandoffHome = false;
    this.retainedNetworkDocument = false;
    this.lastRetainedRecoverySignalEpoch = -1;
    this.retainedRecoveryProbeEpoch = -1;
    this.controlledReloadEpoch = -1;
    this.navigationSuperseded = false;
    this.supersededAborted = false;
    this.supersededAbortCount = 0;
    this.firstLoadDone = false;
    this.firstLoadCompleted = false;
    this.iconBoostDispatched = false;
    this.needsReloadOnGateOpen = false;
    this.deferredRenderRecovery = false;
    this.renderRecoveryNotBeforeMs = 0;
    if (this.reloadTimerId >= 0) { clearTimeout(this.reloadTimerId); this.reloadTimerId = -1; }
    this.dismissContinuityRecovery();
    this.webMarkedInactive = false;
    this.notificationForegroundPending = true;
    this.disposed = false;
    this.controllerAttached = false;
    WEB_BACKGROUND_TIMER_ACTIVITY.markStreamingUnknown();
    WEB_BACKGROUND_TIMER_ACTIVITY.reportDownloadPicker(false, true);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportRetention(
      this.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_ACTIVE, true);
    this.loadStateUrl = '';
    this.loadStateCanGoBack = false;
    this.loadStateCanGoForward = false;
    this.onWebSheetChange?.(false);
    if (wasDisposed) {
      this.controller = new webview.WebviewController();
      this.blanklessSession = new BlanklessSessionController();
      this.themeSeen = false;
    }
    // D1: a keyed remount (account switch / incognito switch / fingerprint
    // edit) creates a brand-new host with an EMPTY controller. Reset the
    // load state to "loading, 0 %, awaiting first paint" immediately — the
    // overlay renders from the very first frame, before the controller even
    // attaches, instead of waiting for onPageBegin of the eventual load.
    const startup: WebStartupLoadState = initialStartupLoadState();
    this.lastProgress = startup.progress;
    this.lastProgressSample = startup.progress;
    this.isLoading = startup.isLoading;
    this.awaitingFirstContent = startup.awaitingFirstContent;
    // Seed the applied document-start script set from the mount-time @Prop.
    // The @Prop itself keeps re-syncing (deep-copied) on every parent
    // snapshot publish; the <Web> closure only depends on the deduped
    // revision advanced here / from onDocumentStartScriptsChanged.
    this.applyDocumentStartScripts(this.documentStartScripts);
    // Engine-level BFCache flags live in MyAbilityStage (app-global); the
    // controller-scoped sizing happens after attach via applyControllerBfCache.
    // Startup prewarm is shared/debounced with AbilityStage, so mounting a
    // tab does not spam prepareForPageLoad.
    this.perfTracker.markColdStart();
    if (isMuseOrigin(this.initialUrl)) {
      this.lastRealUrl = this.initialUrl;
    }
    // Preconnect ONLY once the proxy gate is confirmed: a prewarm while the
    // gate is closed would open a direct socket to muse.ai and leak the IP.
    // A mount while the gate is already open is a NEW epoch, so a remount
    // can still warm later; ordinary state publishes never do. Iteration 40B:
    // the warm-up is anchored to the POST-PAINT callbacks (first FCP /
    // onPageEnd), never armed here or on gate open — the initial document
    // must own the freshly verified 2-hop exit exclusively until it paints.
    if (this.proxyGateReady) {
      const epoch: number = beginPostGatePrewarmEpoch();
      this.gateOpenEpoch = epoch;
    }
    // A tick already carried over from a previous mount is history, not a
    // live route switch: seed the watch baseline so it can never reload.
    this.lastPipelinedSwitchTick = this.pipelinedSwitchTick;
    const scope: NotificationHostScope = new NotificationHostScope(this.profileId, this.hostMountKey);
    this.notificationScope = scope;
    this.trackContinuityRoute(this.initialUrl);
    appLogger.info(TAG, 'background web mode=' +
      (this.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_INACTIVE ? 'inactive' : 'active-retained'));
    this.notifyBridge.onNotify = (title: string, body: string, tag: string): void => {
      if (this.isTrustedBridgePage() && this.onWebNotificationCallback) {
        this.onWebNotificationCallback(title, body, tag, scope);
      }
    };
    this.notifyBridge.onWebActivityState = (busy: boolean, known: boolean): void => {
      if (this.disposed || !this.isTrustedBridgePage()) {
        WEB_BACKGROUND_TIMER_ACTIVITY.reportStreaming(true, false);
        return;
      }
      WEB_BACKGROUND_TIMER_ACTIVITY.reportStreaming(busy, known);
    };
    this.notifyBridge.onWebDownloadActivity = (busy: boolean, known: boolean): void => {
      if (this.disposed || !this.isTrustedBridgePage()) {
        WEB_BACKGROUND_TIMER_ACTIVITY.reportDownloadPicker(true, false);
        return;
      }
      WEB_BACKGROUND_TIMER_ACTIVITY.reportDownloadPicker(busy, known);
    };
    this.notifyBridge.onCancel = (tag: string): void => {
      if (this.isTrustedBridgePage() && this.onWebNotificationCancel) {
        this.onWebNotificationCancel(tag, scope);
      }
    };
    this.notifyBridge.onSheetChange = (open: boolean): void => {
      if (this.isTrustedBridgePage()) {
        this.onWebSheetChange?.(open);
      }
    };
    this.notifyBridge.isEnabledProvider = (): boolean => {
      if (!this.isTrustedBridgePage()) {
        return false;
      }
      return this.isNotificationEnabledProvider ? this.isNotificationEnabledProvider() : true;
    };
    this.notifyBridge.isForegroundProvider = (): boolean => {
      if (!this.isTrustedBridgePage()) {
        return false;
      }
      return this.isAppForegroundProvider ? this.isAppForegroundProvider() : true;
    };
    // Iter 39: the initial isDark value is not a theme transition.
    this.themeSeen = true;
  }

  private onNativeForegroundChanged(): void {
    if (!this.nativeForeground) {
      this.frameBooster.stop();
      if (this.coldNavigationTicket > 0) { coldNavigationWarmup.abort(); }
      this.cancelContinuityCapture();
      this.clearInitialRetryTimer();
      if (this.reloadTimerId >= 0) { clearTimeout(this.reloadTimerId); this.reloadTimerId = -1; }
    } else {
      this.resumeInitialRetry();
      this.onWebImeHeightChanged();
    }
    // EntryAbility publishes foreground only AFTER the coordinator has
    // synchronously reconciled the gate. Do not await network proof to draw.
    this.syncWebActivity();
    this.syncNotificationForeground();
    if (this.nativeForeground && this.proxyGateReady && WebEgressGate.isOpen() && this.canTouchController() &&
      this.navigation !== undefined &&
      this.navigation?.failedDocument() === true && this.navigation?.awaitingRecovery() === true &&
      !this.dispatchFailed && this.hasReservedNavigation?.() !== true) {
      this.loadGateTarget();
    }
    this.resumeDeferredRenderRecovery();
    if (this.continuityRecoveryPainted) { this.retireContinuityRecoveryAfterPaint(); }
    if (this.nativeForeground) { this.scheduleGatePresentationMark(); }
  }

  private releaseContinuityFrame(frame: image.PixelMap): void {
    try {
      frame.release().catch((): void => { appLogger.warn(TAG, 'continuity release unavailable'); });
    } catch (err) {
      appLogger.warn(TAG, 'continuity release unavailable');
    }
  }

  private cancelContinuityCapture(): void {
    this.continuityCaptureEpoch++;
    this.continuityCapturePending = false;
    if (this.continuityCaptureTimer >= 0) { clearTimeout(this.continuityCaptureTimer); }
    this.continuityCaptureTimer = -1;
  }

  private clearContinuitySnapshot(): void {
    this.cancelContinuityCapture();
    const frame: image.PixelMap | undefined = this.continuityFrame;
    this.continuityFrame = undefined;
    this.continuityScope = { profileId: '', routeEpoch: -1, capturedAtMs: 0 };
    if (frame !== undefined) { this.releaseContinuityFrame(frame); }
  }

  private trackContinuityRoute(rawUrl: string): void {
    const route: string = normalizeMuseRoute(rawUrl);
    if (route === this.continuityRoute && rawUrl === this.continuityRouteIdentity && route.length > 0) { return; }
    this.continuityRoute = route;
    this.continuityRouteIdentity = route.length > 0 ? rawUrl : '';
    this.continuityRouteEpoch++;
    this.continuityRecoveryPainted = false;
    this.clearContinuitySnapshot();
  }

  private showContinuityRecovery(): void {
    this.cancelContinuityCapture();
    this.continuityRecoveryPainted = false;
    if (this.continuityFrame !== undefined &&
      !canUseContinuitySnapshot(this.continuityScope, this.profileId,
        this.continuityRouteEpoch, Date.now(), this.isIncognito)) {
      this.clearContinuitySnapshot();
    }
    this.continuityRecovering = true;
  }

  private dismissContinuityRecovery(): void {
    this.continuityRecovering = false;
    this.continuityRecoveryPainted = false;
    this.clearContinuitySnapshot();
  }

  private retryContinuityRecovery(): void {
    if (this.disposed || !this.nativeForeground) { return; }
    if (!this.proxyGateReady || !WebEgressGate.isOpen()) { this.onRetryProxyGate?.(); return; }
    if (!this.canTouchController()) { return; }
    // An explicit retry supersedes the automatic backoff, including when
    // its crash budget is exhausted. Never dispatch both reloads.
    this.deferredRenderRecovery = false;
    if (this.reloadTimerId >= 0) { clearTimeout(this.reloadTimerId); this.reloadTimerId = -1; }
    this.loadGateTarget();
  }

  private retireContinuityRecoveryAfterPaint(): void {
    if (!this.continuityRecovering || this.disposed ||
      !this.proxyGateReady || !this.navigation.hasContent || this.navigation.failedDocument()) { return; }
    this.continuityRecoveryPainted = true;
    if (!this.nativeForeground || !this.webSurfaceVisible) { return; }
    const captureEpoch: number = this.continuityCaptureEpoch;
    const routeEpoch: number = this.continuityRouteEpoch;
    const profile: string = this.profileId;
    try {
      this.getUIContext().postFrameCallback(new ContinuityFrameCallback((): void => {
        if (captureEpoch !== this.continuityCaptureEpoch || this.disposed || !this.nativeForeground ||
          !this.proxyGateReady || !this.webSurfaceVisible || profile !== this.profileId ||
          routeEpoch !== this.continuityRouteEpoch || this.navigation.failedDocument()) { return; }
        // FCP/End can uncover a live frame even on engines that omit FMP.
        // Only the FMP path below may capture a replacement PixelMap.
        this.continuityRecovering = false;
      }));
    } catch (err) {
      appLogger.info(TAG, 'continuity recovery frame callback unavailable');
    }
  }

  private scheduleGatePresentationMark(): void {
    if (this.disposed || !this.nativeForeground || !this.proxyGateReady ||
      !this.navigation.hasContent) { return; }
    const generation: number = WebEgressGate.generation();
    try {
      this.getUIContext().postFrameCallback(new ContinuityFrameCallback((): void => {
        if (!this.disposed && this.nativeForeground && this.proxyGateReady &&
          generation === WebEgressGate.generation()) {
          // ArkUI post-frame idle is a presentation boundary proxy, not an RS Present trace.
          ProxyLatencyTelemetry.present(generation);
        }
      }));
    } catch (err) {
      appLogger.info(TAG, 'continuity frame callback unavailable');
    }
  }

  private captureContinuityAfterMeaningfulPaint(): void {
    if (this.disposed || !this.nativeForeground || this.continuityCapturePending ||
      !this.proxyGateReady || !this.navigation.hasContent || this.navigation.failedDocument()) { return; }
    const routeEpoch: number = this.continuityRouteEpoch;
    const profile: string = this.profileId;
    const captureEpoch: number = ++this.continuityCaptureEpoch;
    try {
      this.getUIContext().postFrameCallback(new ContinuityFrameCallback((): void => {
        if (captureEpoch !== this.continuityCaptureEpoch || this.disposed ||
          !this.nativeForeground || profile !== this.profileId || routeEpoch !== this.continuityRouteEpoch) { return; }
        // The recovery image intercepts input only until the new meaningful frame.
        this.continuityRecovering = false;
        this.clearContinuitySnapshot();
        if (this.isIncognito || !this.webSurfaceVisible || this.continuityRoute.length === 0 ||
          /\/(logout|signout|login|signin)(\/|$)/i.test(this.continuityRoute) ||
          this.continuityRoute.startsWith('https://auth.muse.ai/')) { return; }
        const requestEpoch: number = this.continuityCaptureEpoch;
        this.continuityCapturePending = true;
        this.continuityCaptureTimer = setTimeout((): void => {
          this.continuityCaptureTimer = -1;
          if (requestEpoch === this.continuityCaptureEpoch) {
            this.continuityCaptureEpoch++;
            this.continuityCapturePending = false;
          }
        }, CONTINUITY_CAPTURE_TIMEOUT_MS);
        this.getUIContext().getComponentSnapshot().get(this.continuityComponentId, { scale: 0.5 })
          .then((frame: image.PixelMap): void => {
            if (requestEpoch !== this.continuityCaptureEpoch || this.disposed ||
              !this.nativeForeground || this.isIncognito || profile !== this.profileId ||
              routeEpoch !== this.continuityRouteEpoch) {
              this.releaseContinuityFrame(frame);
              return;
            }
            this.continuityCapturePending = false;
            clearTimeout(this.continuityCaptureTimer);
            this.continuityCaptureTimer = -1;
            let usable: boolean = false;
            try {
              const info: image.ImageInfo = frame.getImageInfoSync();
              const pixels: number = info.size.width * info.size.height;
              usable = Number.isFinite(pixels) && pixels > 0 && pixels <= CONTINUITY_MAX_PIXELS;
            } catch (err) {
              appLogger.info(TAG, 'continuity image metadata unavailable');
            }
            if (!usable) {
              this.releaseContinuityFrame(frame);
              return;
            }
            this.continuityScope = { profileId: profile, routeEpoch: routeEpoch, capturedAtMs: Date.now() };
            this.continuityFrame = frame;
          }).catch((): void => {
            if (requestEpoch === this.continuityCaptureEpoch) {
              this.continuityCapturePending = false;
              clearTimeout(this.continuityCaptureTimer);
              this.continuityCaptureTimer = -1;
            }
            appLogger.info(TAG, 'continuity capture unavailable');
          });
      }));
    } catch (err) {
      appLogger.info(TAG, 'continuity capture unavailable');
    }
  }

  private onBackgroundWebModeChanged(): void {
    this.syncWebActivity();
    appLogger.info(TAG, 'background web mode=' +
      (this.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_INACTIVE ? 'inactive' : 'active-retained'));
  }

  private syncWebActivity(): void {
    const keepActive: boolean = !this.nativeForeground &&
      this.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_ACTIVE;
    WEB_BACKGROUND_TIMER_ACTIVITY.reportRetention(
      this.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_ACTIVE, true);
    if (!this.canTouchController()) {
      return;
    }
    if (!this.nativeForeground && !keepActive && !this.webMarkedInactive && !isFilePickerActive()) {
      try {
        this.controller.onInactive();
        this.webMarkedInactive = true;
        appLogger.info(TAG, 'web lifecycle inactive mode=inactive');
      } catch (err) {
        appLogger.warn(TAG, 'web lifecycle inactive unavailable');
      }
      return;
    }
    if ((this.nativeForeground || keepActive) && this.webMarkedInactive &&
      this.proxyGateReady && WebEgressGate.isOpen()) {
      try {
        this.controller.onActive();
        this.webMarkedInactive = false;
        appLogger.info(TAG, 'web lifecycle active mode=inactive');
      } catch (err) {
        appLogger.warn(TAG, 'web lifecycle active unavailable');
      }
    }
  }

  private onWebSurfaceVisibilityChanged(_isExpanding: boolean, currentRatio: number): void {
    this.webSurfaceVisible = currentRatio > 0;
    if (currentRatio <= 0) {
      this.frameBooster.stop();
      this.clearInitialRetryTimer();
      return;
    }
    this.resumeInitialRetry();
    this.resumeDeferredRenderRecovery();
    if (this.continuityRecoveryPainted) { this.retireContinuityRecoveryAfterPaint(); }
  }

  private syncNotificationForeground(): void {
    if (!this.nativeForeground) {
      this.notificationForegroundPending = true;
      return;
    }
    if (!this.canTouchController() || !this.proxyGateReady || !WebEgressGate.isOpen()) {
      return;
    }
    if (this.webMarkedInactive || isFilePickerActive()) {
      // System pickers may mark the WebView inactive while its compositor is
      // still the live surface. Re-activate it without remounting on return.
      try {
        this.controller.onActive();
        this.webMarkedInactive = false;
      } catch (err) {
        appLogger.warn(TAG, 'picker compositor reactivation unavailable');
        return;
      }
    }
    if (!this.notificationForegroundPending) {
      return;
    }
    this.notificationForegroundPending = false;
    this.controller.runJavaScript(buildNotificationForegroundScript(true))
      .catch((): void => {
        if (!this.disposed) {
          this.notificationForegroundPending = true;
          appLogger.warn(TAG, 'notification lifecycle state delivery failed');
        }
      });
  }

  /** Cancel the pending deferred post-gate prewarm timer, if any. */
  private clearPostGatePrewarmTimer(): void {
    if (this.postGatePrewarmTimerId >= 0) {
      clearTimeout(this.postGatePrewarmTimerId);
      this.postGatePrewarmTimerId = -1;
    }
    if (this.postGatePrewarmFallbackTimerId >= 0) {
      clearTimeout(this.postGatePrewarmFallbackTimerId);
      this.postGatePrewarmFallbackTimerId = -1;
    }
  }

  /** Arm a bounded fallback only when the page reports FCP but no later LCP/end. */
  private armPostPaintPrewarmFallback(): void {
    const epoch: number = this.gateOpenEpoch;
    if (this.disposed || this.benchMode || !this.proxyGateReady || !WebEgressGate.isOpen() ||
      epoch <= 0 || this.postGatePrewarmArmedEpoch === epoch ||
      this.postGatePrewarmFallbackTimerId >= 0) { return; }
    const timer: number = setTimeout((): void => {
      if (this.postGatePrewarmFallbackTimerId !== timer) { return; }
      this.postGatePrewarmFallbackTimerId = -1;
      if (this.disposed || this.benchMode || !this.proxyGateReady || !WebEgressGate.isOpen() ||
        this.gateOpenEpoch !== epoch) { return; }
      this.schedulePostPaintPrewarm();
    }, POST_GATE_PREWARM_FALLBACK_MS);
    this.postGatePrewarmFallbackTimerId = timer;
  }

  private clearInitialRetryTimer(): void {
    if (this.initialRetryTimerId >= 0) {
      clearTimeout(this.initialRetryTimerId);
      this.initialRetryTimerId = -1;
    }
  }

  private resetInitialRetryState(): void {
    this.clearInitialRetryTimer();
    this.pendingInitialRetryTarget = '';
    this.pendingInitialRetryEpoch = -1;
    this.pendingInitialRetryRevision = -1;
  }

  private armInitialRetry(target: string, epoch: number, revision: number): void {
    this.resetInitialRetryState();
    this.pendingInitialRetryTarget = target;
    this.pendingInitialRetryEpoch = epoch;
    this.pendingInitialRetryRevision = revision;
    this.resumeInitialRetry();
  }

  private resumeInitialRetry(): void {
    if (this.disposed || !this.nativeForeground || !this.webSurfaceVisible ||
      this.initialRetryTimerId >= 0 || this.pendingInitialRetryTarget.length === 0) { return; }
    const target: string = this.pendingInitialRetryTarget;
    const epoch: number = this.pendingInitialRetryEpoch;
    const revision: number = this.pendingInitialRetryRevision;
    if (!this.navigation.ownsRetry(target, epoch, revision)) {
      this.resetInitialRetryState();
      return;
    }
    const timer: number = setTimeout((): void => {
      if (this.initialRetryTimerId !== timer || this.disposed) { return; }
      this.initialRetryTimerId = -1;
      if (!this.nativeForeground || !this.webSurfaceVisible) { return; }
      this.resetInitialRetryState();
      if (!this.canTouchController() || !this.proxyGateReady || !WebEgressGate.isOpen() ||
        WebEgressGate.generation() !== epoch || !this.navigation.ownsRetry(target, epoch, revision)) { return; }
      appLogger.info(TAG, 'host retry epoch=' + epoch.toString());
      this.markLoadStarted();
      this.dispatchBlanklessLoad(target);
    }, INITIAL_GET_RETRY_DELAY_MS);
    this.initialRetryTimerId = timer;
  }

  /**
   * Arm the ONE deferred POST-PAINT secondary-origin prewarm pass for the
   * current gate-open epoch (Iteration 32C timer, re-anchored in 40B).
   *
   * Called after LCP or page end fallback, followed by idle and staggered
   * per-origin calls. Each socket is guarded independently so a gate close
   * or epoch change stops the remaining warm-up immediately.
   * The old FCP + 450 ms arming produced the 5.8–6.9 s
   * `ERR_CONNECTION_CLOSED` cold-start storm — iter38a §1.2 / §2.2).
   *
   * `shouldSchedulePostPaintPrewarm` admits the pass only while the gate is
   * open and at most ONCE per gate-open epoch (FCP + `onPageEnd` both call
   * here). The timer callback re-checks `shouldRunDeferredPostGatePrewarm`
   * (gate still open + same epoch) and `disposed`, so a gate close, a newer
   * gate-open window or a host unmount before the delay elapses opens ZERO
   * prewarm sockets.
   */
  private schedulePostPaintPrewarm(): void {
    if (this.disposed || this.benchMode) {
      return;
    }
    const epoch: number = this.gateOpenEpoch;
    if (!shouldSchedulePostPaintPrewarm(this.proxyGateReady, epoch,
      this.postGatePrewarmArmedEpoch) || !WebEgressGate.isOpen() ||
      !claimPostGatePrewarmEpoch(epoch)) {
      return;
    }
    // Armed at schedule time: a second post-paint callback in this same
    // epoch (FCP then onPageEnd) must not arm a second timer.
    this.postGatePrewarmArmedEpoch = epoch;
    this.clearPostGatePrewarmTimer();
    this.postGatePrewarmStep = 0;
    this.postGatePrewarmTimerId = setTimeout(() => {
      this.postGatePrewarmTimerId = -1;
      this.runNextPostGatePrewarm(epoch);
    }, POST_GATE_PREWARM_DEFER_MS);
  }

  private runNextPostGatePrewarm(epoch: number): void {
    if (this.disposed || this.benchMode || !this.proxyGateReady || !WebEgressGate.isOpen() ||
      !shouldRunDeferredPostGatePrewarm(this.proxyGateReady, this.gateOpenEpoch, epoch)) { return; }
    const total: number = POST_GATE_PREWARM_TARGETS.length + POST_GATE_REGIONAL_PREWARM_TARGETS.length;
    if (this.postGatePrewarmStep >= total) { return; }
    const index: number = this.postGatePrewarmStep++;
    const target: PrewarmTarget = index < POST_GATE_PREWARM_TARGETS.length
      ? POST_GATE_PREWARM_TARGETS[index] : POST_GATE_REGIONAL_PREWARM_TARGETS[index - POST_GATE_PREWARM_TARGETS.length];
    // Recheck every guard immediately before every individual socket request.
    if (this.disposed || this.benchMode || !this.proxyGateReady || !WebEgressGate.isOpen() ||
      this.gateOpenEpoch !== epoch) { return; }
    prewarmOrigin(target.url, target.sockets);
    const timer: number = setTimeout((): void => {
      if (this.postGatePrewarmTimerId !== timer) { return; }
      this.postGatePrewarmTimerId = -1;
      this.runNextPostGatePrewarm(epoch);
    }, 120);
    this.postGatePrewarmTimerId = timer;
  }

  /**
   * @Watch handler for `proxyGateReady`.
   *
   * Opening the gate (false → true): the primary navigation goes FIRST —
   * `loadGateTarget()` / the deferred render recovery — with ZERO prewarm
   * sockets competing for the freshly verified proxy exit. A fresh gate-open
   * epoch is allocated, and the LEAN post-gate CDN warm-up is armed only
   * later, from the first post-paint callback (FCP / `onPageEnd`): Iteration
   * 40B restricts it to the moment the initial document connection is
   * already established (the old `loadUrl + 450 ms` arming caused the
   * 5.8–6.9 s `ERR_CONNECTION_CLOSED` cold-start storm). The timer callback
   * re-checks the gate and the epoch, so a gate close / remount before the
   * delay elapses opens zero sockets.
   *
   * Closing a protected, loaded page preserves its DOM: the native ingress
   * has already shut down transport. Cold/unprotected documents retain the
   * destructive stop/about:blank fallback.
   */
  onProxyGateChanged(): void {
    // Iter 51: a @Watch can fire while the host is being torn down by a keyed
    // remount; a disposed host owns no controller and must not load.
    if (this.disposed) {
      return;
    }
    if (this.proxyGateReady) {
      // A document retained across the handoff resumes in place: never issue
      // loadGateTarget() / reload() / refresh() for it. Capture the flag
      // BEFORE the retained marker is cleared for the next transition.
      const provenColdDocument: boolean = this.coldNavigationTicket > 0 && WebEgressGate.isOpen() &&
        coldNavigationWarmup.commit(this.coldNavigationTicket);
      const retained: boolean = this.retainedNetworkDocument || provenColdDocument;
      this.coldNavigationTicket = 0;
      if (provenColdDocument && (this.coldNavigationEnded || this.coldNavigationPainted)) {
        if (this.coldNavigationEnded) {
          this.firstLoadCompleted = true;
          this.isLoading = false;
          this.recoveryPolicy.onSuccessfulPageEnd();
        }
        this.navigation.presentForCurrentGate(this.currentUrlSafe(), WebEgressGate.generation(), true);
        this.retireStartupOverlay(this.coldNavigationPainted ? StartupOverlayEvent.FIRST_CONTENTFUL_PAINT :
          StartupOverlayEvent.PAGE_END);
        this.logPerf();
        this.armPostPaintPrewarmFallback();
      }
      this.coldNavigationEnded = false;
      this.coldNavigationPainted = false;
      if (retained && this.canTouchController()) {
        try {
          this.controller.setNetworkAvailable(true);
          appLogger.info(TAG, 'handoff resumed without reload');
        } catch (err) {
          appLogger.warn(TAG, 'could not publish restored web network state');
        }
        const gateEpoch: number = WebEgressGate.generation();
        if (!this.navigation.failedDocument()) {
          this.navigation.refreshForGateOpen(gateEpoch, WebEgressGate.isOpen());
          this.signalRetainedPageRecovery(retained, gateEpoch);
          this.probeRetainedPageRecovery(retained, gateEpoch);
        }
      }
      this.retainedNetworkDocument = false;
      // 1) PRIMARY NAVIGATION FIRST: nothing may open a socket ahead of it.
      this.onNavigationReady?.();
      const reserved: boolean = this.hasReservedNavigation?.() === true;
      const homeRequested: boolean = this.pendingHandoffHome;
      this.pendingHandoffHome = false;
      const shouldLoad: boolean = shouldReloadOnGateReopen(retained, this.firstLoadDone,
        this.needsReloadOnGateOpen);
      this.needsReloadOnGateOpen = false;
      if (!reserved && this.deferredRenderRecovery) {
        // A renderer recovery was granted while the gate was closed: it owns
        // the reload (same target), so do not issue a second load.
        this.resumeDeferredRenderRecovery();
      } else if (!reserved && this.canTouchController() && (shouldLoad || homeRequested) &&
        (homeRequested || !this.navigation.failedDocument() || this.navigation.awaitingRecovery())) {
        if (homeRequested) {
          this.navigateHome();
        } else {
          this.loadGateTarget();
        }
      }
      // 2) Fresh epoch for THIS gate-open window (dedupe + cancellation).
      //    3) The lean secondary-origin warm-up is deliberately NOT armed
      //    here (Iteration 40B): it waits for the first FCP / onPageEnd so
      //    the initial document owns the freshly verified 2-hop exit with
      //    100 % priority during its cold TLS+HTTP/2 handshake.
      this.gateOpenEpoch = beginPostGatePrewarmEpoch();
      this.syncWebActivity();
      this.syncNotificationForeground();
      this.scheduleGatePresentationMark();
      return;
    }
    if (this.coldNavigationTicket > 0 && this.coldTransportAvailable()) { return; }
    // The newly verified route takes ownership from any pending GET timer.
    this.resetInitialRetryState();
    this.clearPostGatePrewarmTimer();
    // A closed gate invalidates this window's arm: the next open allocates a
    // fresh epoch, and even a same-epoch re-arm (should never happen) is
    // refused until the gate has really reopened.
    this.postGatePrewarmArmedEpoch = -1;
    // Iter 39: a closed gate cancels any pending/in-flight Blankless enable
    // (generation bump, no cache clear — the kill switch is not a privacy
    // boundary). The frame may never be painted outside the verified tunnel.
    this.invalidateBlankless('gate_closed', false);
    const retain: boolean = shouldPreserveDocumentAcrossHandoff(
      this.navigation.hasContent || this.firstLoadCompleted, WebEgressGate.isProtected());
    this.retainedNetworkDocument = retain;
    this.needsReloadOnGateOpen = !retain;
    if (retain) {
      appLogger.info(TAG, 'handoff document retained');
      if (!WebEgressGate.isWaitingForRoute() && this.canTouchController()) {
        try {
          // Online/offline events help the site's own reconnect logic. The
          // native ingress, not this JS-facing flag, enforces the barrier.
          this.controller.setNetworkAvailable(false);
        } catch (err) {
          appLogger.warn(TAG, 'could not publish suspended web network state');
        }
      }
      return;
    }
    if (!this.navigation.failedDocument() && this.navigation.requestedUrl().length > 0) {
      const safeGet: boolean = this.navigation.canReplay() && this.isRetryableDocument(this.navigation.requestedUrl());
      this.navigation.failDocument(safeGet, safeGet);
      if (!safeGet) { this.dispatchFailed = true; }
    }
    if (!this.firstLoadCompleted) {
      // The initial load never finished: re-issue it when the gate reopens.
      this.firstLoadDone = false;
    }
    if (this.canTouchController()) {
      try {
        this.controller.stop();
      } catch (err) {
        // Controller detached or already idle — nothing to halt.
      }
      if (WebEgressGate.isProtected()) {
        // The native cut already terminated the incomplete navigation.
        // An about:blank commit here can arrive after the replacement load.
        return;
      }
      try {
        // Kill-switch: unload the document so live sockets and JS timers die.
        this.controller.loadUrl('about:blank');
      } catch (err) {
        // Controller detached — the remount path reloads anyway.
      }
    }
  }

  /**
   * Page-side recovery signal for a retained document: one browser `online`
   * dispatch plus a namespaced gate-open epoch hint per reopened gate epoch.
   * Never dispatches a navigation or request.
   */
  private signalRetainedPageRecovery(retained: boolean, epoch: number): void {
    if (this.disposed || !this.canTouchController() ||
      !shouldSignalRetainedPageRecovery(retained, WebEgressGate.isOpen(), epoch,
        this.lastRetainedRecoverySignalEpoch)) {
      return;
    }
    this.lastRetainedRecoverySignalEpoch = epoch;
    appLogger.info(TAG, 'handoff recovery signal epoch=' + epoch.toString());
    try {
      this.controller.runJavaScript(buildRetainedPageRecoverySignalScript(epoch)).catch((): void => {
        appLogger.debug(TAG, 'retained page recovery signal skipped');
      });
    } catch (err) {
      appLogger.debug(TAG, 'retained page recovery signal skipped');
    }
  }

  /**
   * Read-only probe after a gate reopen. Only a fatal chunk/network marker on
   * a safe GET Muse document with no unsaved input and no active stream may
   * trigger ONE controlled reload for this epoch.
   */
  private probeRetainedPageRecovery(retained: boolean, epoch: number): void {
    if (this.disposed || !this.canTouchController() || !retained || !WebEgressGate.isOpen()) {
      return;
    }
    if (this.retainedRecoveryProbeEpoch === epoch) {
      return;
    }
    this.retainedRecoveryProbeEpoch = epoch;
    try {
      this.controller.runJavaScript(buildRetainedPageRecoveryProbeScript()).then((result: string): void => {
        const normalized: string = result.trim().replace(/^"|"$/g, '');
        if (normalized !== HANDOFF_RECOVERY_PROBE_RELOAD) {
          return;
        }
        this.recheckRetainedPageLiveSafety(epoch);
      }).catch((): void => {
        appLogger.debug(TAG, 'retained page recovery probe skipped');
      });
    } catch (err) {
      appLogger.debug(TAG, 'retained page recovery probe skipped');
    }
  }

  /**
   * Re-read live draft/stream/edit state from the retained page before the
   * controlled reload fires. The earlier probe can be stale; hardcoding the
   * safety flags would reload over an unsent draft or an active stream.
   */
  private recheckRetainedPageLiveSafety(epoch: number): void {
    if (this.disposed || !this.canTouchController() || !WebEgressGate.isOpen() ||
      WebEgressGate.generation() !== epoch) {
      return;
    }
    try {
      this.controller.runJavaScript(RETAINED_PAGE_LIVE_SAFETY_PROBE_SCRIPT)
        .then((result: string): void => {
          const safety: RetainedPageLiveSafety | null = parseRetainedPageLiveSafety(result);
          if (safety === null) {
            // Unknown safety is unsafe: never reload without a live clean read.
            appLogger.debug(TAG, 'retained page live safety unavailable');
            return;
          }
          this.controlledReloadRetainedPage(epoch, safety);
        }).catch((): void => {
          appLogger.debug(TAG, 'retained page live safety probe skipped');
        });
    } catch (err) {
      appLogger.debug(TAG, 'retained page live safety probe skipped');
    }
  }

  /**
   * Single controlled reload of a retained page after a fatal chunk/network
   * failure. Hard-gated by live gate state, same epoch, safe GET Muse URL and
   * foreground visibility; never replays POST/OAuth/API navigations.
   */
  private controlledReloadRetainedPage(epoch: number, liveSafety?: RetainedPageLiveSafety): void {
    if (this.disposed || !this.nativeForeground || !this.webSurfaceVisible || isFilePickerActive() ||
      !this.proxyGateReady || !WebEgressGate.isOpen() || !this.canTouchController()) {
      return;
    }
    const currentEpoch: number = WebEgressGate.generation();
    if (currentEpoch !== epoch) {
      return;
    }
    const current: string = this.currentUrlSafe();
    const safeGetUrl: boolean = isMuseOrigin(current) && this.isRetryableDocument(current) &&
      this.navigation.hasSafeReloadMethod();
    const unsavedInput: boolean = liveSafety !== undefined && liveSafety.hasDraftInput;
    const activeStream: boolean = liveSafety !== undefined && liveSafety.hasActiveStream;
    const editing: boolean = liveSafety !== undefined && liveSafety.isEditing;
    if (!shouldControlledReloadRetainedPage(true, WebEgressGate.isOpen(), true, safeGetUrl,
      unsavedInput || editing, activeStream, epoch, this.controlledReloadEpoch)) {
      return;
    }
    this.controlledReloadEpoch = epoch;
    this.lastRealUrl = current;
    this.firstLoadDone = true;
    this.firstLoadCompleted = false;
    this.needsReloadOnGateOpen = false;
    this.invalidateBlankless('retained_reload', false);
    this.markLoadStarted();
    appLogger.info(TAG, 'handoff controlled reload epoch=' + epoch.toString());
    this.dispatchBlanklessLoad(current);
  }

  /**
   * Iteration 40B @Watch: the pipelined background verification replaced the
   * dead remembered route with a verified one (`pipelinedSwitchTick`
   * advanced). If — and ONLY if — the initial document is still stuck in
   * flight on the dead route, tear it down and reload over the replacement
   * immediately instead of waiting out ArkWeb's 15 s
   * `NetworkTransactionTimeout`. A settled / painted page is never reloaded
   * (see `shouldReloadStuckInitialLoadOnRouteSwitch`).
   */
  onPipelinedSwitchTick(): void {
    if (this.disposed) {
      return;
    }
    const previousTick: number = this.lastPipelinedSwitchTick;
    this.lastPipelinedSwitchTick = this.pipelinedSwitchTick;
    if (this.navigation.failedDocument() && !this.navigation.awaitingRecovery()) { return; }
    if (this.navigation.hasContent || !shouldReloadStuckInitialLoadOnRouteSwitch(previousTick, this.pipelinedSwitchTick,
      this.proxyGateReady, this.controllerAttached, this.firstLoadCompleted, this.isLoading || !this.firstLoadDone)) {
      return;
    }
    // Numeric-only marker: never a node name, URL or secret.
    appLogger.info(TAG, 'pipelined route switch reload tick='
      + this.pipelinedSwitchTick.toString());
    if (this.canTouchController()) {
      try {
        this.controller.stop();
      } catch (err) {
        // Controller detached / already idle — the reload below still runs.
      }
    }
    this.loadGateTarget();
  }

  /** Per-controller back/forward cache sizing (after attach). */
  private applyControllerBfCache(): void {
    if (!this.canTouchController()) {
      return;
    }
    configureControllerPerformance(this.controller, BF_CACHE_DEFAULT_SIZE, BF_CACHE_DEFAULT_TTL_SEC);
  }

  /**
   * Iter 51 crash hardening: the ONE gate every `WebviewController` call must
   * pass. `false` while the host is disposed (keyed remount) or before
   * `onControllerAttached` — both states make ArkWeb throw the native
   * `17100001` BusinessError, and a few controller APIs can take the native
   * WebView bridge down with them.
   */
  private canTouchController(): boolean {
    return isControllerCallable(this.disposed, this.controllerAttached);
  }

  /**
   * Defensive bridge gate. The ArkWeb `javaScriptProxy.permission` JSON is
   * the primary origin restriction, but every native bridge callback also
   * verifies that the live document is still an HTTPS Muse origin before
   * touching notification or sheet state. Fails closed when disposed,
   * detached, or showing about:blank / an error page / a third-party origin.
   */
  private isTrustedBridgePage(): boolean {
    return !this.disposed && isMuseOrigin(this.currentUrlSafe());
  }

  /**
   * IME navigation guard injection must still reach a retained muse.ai page
   * when `controller.getUrl()` transiently reports an empty/about:blank URL
   * (early load, handoff resume, keyed remount). Any live non-Muse document
   * (third-party OAuth/SSO, local error page) still fails closed.
   */
  private isImeGuardMusePage(): boolean {
    if (this.disposed) {
      return false;
    }
    const current: string = this.currentUrlSafe();
    if (isMuseOrigin(current)) {
      return true;
    }
    if (current.length > 0 && current !== 'about:blank') {
      return false;
    }
    if (isMuseOrigin(this.navigation.requestedUrl())) {
      return true;
    }
    if (this.lastRealUrl.length > 0 && isMuseOrigin(this.lastRealUrl)) {
      return true;
    }
    return isMuseOrigin(this.initialUrl);
  }

  /**
   * Guarded `loadUrl` with Accept-Language headers. Returns false (and does
   * NOTHING) when the controller is detached/disposed, so a late timer,
   * microtask or engine callback can never issue a load on a dead `<Web>`.
   * The engine call itself is individually try/caught: a renderer restart
   * race must never surface as an uncaught exception.
   */
  private safeLoadUrl(target: string): boolean {
    const canonicalUrl: string = extractStrictMuseHttpsUrl(target);
    if (canonicalUrl.length === 0 || !this.canTouchController()) {
      return false;
    }
    try {
      this.dispatchFailed = false;
      this.navigation.request(canonicalUrl, WebEgressGate.generation(), undefined, true);
      appLogger.info(TAG, 'host dispatch epoch=' + WebEgressGate.generation().toString());
      this.controller.loadUrl(canonicalUrl,
        buildAcceptLanguageHeaders(this.fingerprint.acceptLanguage));
      return true;
    } catch (err) {
      this.navigation.clear();
      this.firstLoadDone = false;
      this.firstLoadCompleted = false;
      this.dispatchFailed = true;
      this.isLoading = false;
      this.dismissContinuityRecovery();
      return false;
    }
  }

  /**
   * Iter 39 @Watch: a transition tick from AppCoordinator is an account /
   * incognito / logout / wipe / delete / theme / fingerprint boundary. Bump
   * the generation so a stale `commitAfterLoad` can never enable the old
   * frame, and clear the GLOBAL snapshot cache (old pixels must not survive).
   */
  onBlanklessTransition(): void {
    if (this.coldNavigationTicket > 0) { coldNavigationWarmup.abort(); }
    this.clearContinuitySnapshot();
    if (this.disposed) {
      return;
    }
    // A transition tick (account switch / incognito / wipe) precedes the
    // coordinator's explicit controller.stop(). Mark this navigation
    // superseded so the resulting ERR_ABORTED (-3) is counted separately and
    // its trailing onPageEnd cannot look like a healthy load.
    this.navigationSuperseded = true;
    this.supersededAborted = false;
    const result = this.blanklessSession.invalidateOnTransition('host_transition',
      (): void => {
        clearAllBlanklessCacheSafe();
      });
    appLogger.info(TAG, 'blankless tick=' + this.blanklessTransitionTick.toString()
      + ' gen=' + result.generation.toString()
      + ' cleared=' + (result.cleared ? '1' : '0'));
  }

  /**
   * Iter 39 theme boundary. The Blankless key carries a theme bit, so an old
   * light/dark frame can never match; the global clear still drops its pixels.
   * The initial assignment is ignored (themeSeen is set in aboutToAppear).
   */
  onDarkModeChanged(): void {
    if (this.disposed) {
      return;
    }
    if (!this.themeSeen) {
      this.themeSeen = true;
      return;
    }
    this.clearContinuitySnapshot();
    this.invalidateBlankless('theme', true);
  }

  /**
   * Cancel the current Blankless generation. `clearCache` is true only at a
   * privacy/visual boundary; a gate close or plain unmount only needs the
   * generation bump so a stale commit cannot fire.
   */
  private invalidateBlankless(reason: string, clearCache: boolean): void {
    const generation: number = this.blanklessSession.invalidateOnTransition(reason,
      (): void => {
        if (clearCache) {
          clearAllBlanklessCacheSafe();
        }
      }).generation;
    appLogger.info(TAG, 'blankless invalidate reason=' + reason
      + ' gen=' + generation.toString());
  }

  /**
   * Start a host-initiated navigation WITHOUT the full-screen startup
   * overlay: the thin top progress bar tracks the load while the still
   * composed document stays visible. `awaitingFirstContent` is deliberately
   * left untouched, so a Muse→Muse transition never flashes the spinner
   * (Iteration 25B / M5).
   */
  private markNavigationStarted(): void {
    const startup: WebStartupLoadState = initialStartupLoadState();
    this.lastProgress = startup.progress;
    this.lastProgressSample = startup.progress;
    this.isLoading = startup.isLoading;
  }

  /**
   * Enter the loading state BEFORE issuing a host-initiated load that has no
   * live surface to keep on screen (first load, gate reopen, renderer crash,
   * local self-test page). onPageBegin normally does this, but a fresh
   * controller can take seconds to reach it; the overlay must already be up
   * during that gap (D1). Also used by the renderer-crash reload path, where
   * the old document is already gone.
   */
  private markLoadStarted(): void {
    this.retainedNetworkDocument = false;
    this.resetInitialRetryState();
    this.navigation.clear();
    const startup: WebStartupLoadState = initialStartupLoadState();
    this.markNavigationStarted();
    this.awaitingFirstContent = startup.awaitingFirstContent;
  }

  /**
   * The URL a gate-open reload must use: the last REAL Muse URL, else the
   * configured initial URL, else the home page. Never about:blank or the
   * local error page (loading those as "home" would brick the session).
   */
  private targetUrlAfterGateOpen(): string {
    if (this.navigation.failedDocument()) {
      return this.navigation.canReplay() ? this.navigation.requestedUrl() : HOME_URL;
    }
    if (this.lastRealUrl.length > 0 && isMuseOrigin(this.lastRealUrl)) {
      return this.lastRealUrl;
    }
    const initial: string = this.initialUrl.trim();
    if (initial.length > 0 && initial !== 'about:blank'
      && initial.indexOf(ERROR_PAGE_RAWFILE) < 0
      && (initial.startsWith('https://') || initial.startsWith('http://'))) {
      return initial;
    }
    return HOME_URL;
  }

  /** Loads the gate-open target through the verified proxy. */
  private loadGateTarget(): void {
    // Iter 51: a @Watch / timer that races the keyed remount must not load.
    if (this.disposed) {
      return;
    }
    const target: string = this.targetUrlAfterGateOpen();
    if (target.length === 0) {
      return;
    }
    this.firstLoadDone = true;
    this.firstLoadCompleted = false;
    this.markLoadStarted();
    this.dispatchBlanklessLoad(target);
  }

  /** Issue the deferred first load with the fingerprint Accept-Language. */
  private loadInitialUrl(): void {
    if (this.disposed || this.firstLoadDone || this.initialUrl.length === 0) {
      return;
    }
    this.firstLoadDone = true;
    this.firstLoadCompleted = false;
    this.needsReloadOnGateOpen = false;
    if (isMuseOrigin(this.initialUrl)) {
      this.lastRealUrl = this.initialUrl;
    }
    this.markLoadStarted();
    this.dispatchBlanklessLoad(this.initialUrl);
  }

  private resumeInitialLoad(): void {
    if (this.proxyGateReady && this.canTouchController() && this.hasReservedNavigation?.() !== true) {
      this.loadInitialUrl();
    }
  }

  private deferNotificationKeyboard(): void {
    this.notificationKeyboardDeferred = true;
    this.blurNotificationEditor();
  }

  private blurNotificationEditor(): void {
    if (this.notificationKeyboardDeferred && this.canTouchController() && isMuseOrigin(this.currentUrlSafe())) {
      try {
        this.controller.runJavaScript(BLUR_NOTIFICATION_EDITOR_JS).catch((): void => {
          appLogger.debug(TAG, 'notice editor focus was already replaced');
        });
      } catch (err) {
        appLogger.debug(TAG, 'notice editor focus was already replaced');
      }
    }
  }

  private interceptNotificationKeyboard(): WebKeyboardOptions {
    const defer: boolean = this.notificationKeyboardDeferred && isMuseOrigin(this.navigation.requestedUrl());
    if (defer) {
      // Let the renderer return from its synchronous input-method callback before blurring.
      Promise.resolve().then((): void => { this.blurNotificationEditor(); });
    }
    return { useSystemKeyboard: !defer };
  }

  private onWebImeHeightChanged(): void {
    if (!this.nativeForeground || !this.canTouchController() || !this.isImeGuardMusePage()) {
      return;
    }
    this.controller.runJavaScript(buildImeNavigationStateScript(this.webImeHeightVp > 0)).catch((): void => {
      appLogger.debug(TAG, 'IME navigation state update skipped');
    });
  }

  private navigateNotificationTarget(target: string): boolean {
    const canonicalUrl: string = extractStrictMuseHttpsUrl(target);
    if (canonicalUrl.length === 0 || !this.proxyGateReady || !WebEgressGate.isOpen() ||
      WebEgressGate.isWaitingForRoute() || !this.canTouchController()) {
      return false;
    }
    const rendererReady: boolean = !this.deferredRenderRecovery && this.reloadTimerId < 0;
    if (rendererReady && canReuseNotificationTarget(canonicalUrl, this.currentUrlSafe(), this.navigation.requestedUrl(),
      this.navigation.hasContent, this.isLoading)) {
      appLogger.info(TAG, 'notification navigation reused existing target');
      return true;
    }
    const firstLoad: boolean = !this.firstLoadDone;
    if (firstLoad) {
      this.markLoadStarted();
    }
    const started: boolean = firstLoad ? this.dispatchBlanklessLoad(canonicalUrl) : this.safeLoadUrl(canonicalUrl);
    if (!started) {
      return false;
    }
    this.firstLoadDone = true;
    this.isLoading = true;
    this.needsReloadOnGateOpen = false;
    this.deferredRenderRecovery = false;
    this.pendingHandoffHome = false;
    if (this.reloadTimerId >= 0) {
      clearTimeout(this.reloadTimerId);
      this.reloadTimerId = -1;
    }
    this.resetInitialRetryState();
    appLogger.info(TAG, 'notification navigation dispatched target');
    return true;
  }

  /**
   * Iter 39: the documented two-phase Blankless contract around ONE load.
   *
   *   1. `getBlanklessInfoWithKey(key)` BEFORE `loadUrl` — this both records
   *      snapshot detection for future loads and reports the LAGGING
   *      similarity of the historical frame;
   *   2. `LOAD_DISPATCH` numeric timeline mark + `loadDispatch=<ms>ms` log;
   *   3. `loadUrl(target, Accept-Language)`;
   *   4. `setBlanklessLoadingWithKey(key, isStart)` AFTER `loadUrl` — the
   *      mandatory paired set whenever `get` succeeded: `true` for a frame
   *      with similarity >= 0.35, `false` otherwise (completes snapshot
   *      detection/capture without painting an unverified frame).
   *
   * The prepare/commit calls are generation-guarded, so a gate close or a
   * transition tick between steps 1 and 4 cancels the stale enable. Nothing
   * here ever logs the opaque key or the target URL.
   */
  private dispatchBlanklessLoad(target: string): boolean {
    // Iter 51: a stale timer / microtask must never dispatch a load (or a
    // Blankless `get`) on a controller that is detached or disposed.
    if (target.length === 0 || !this.canTouchController()) {
      return false;
    }
    let prepared: BlanklessPrepareResult | null = null;
    if (this.proxyGateReady) {
      const input: BlanklessEligibilityInput = {
        enabledByFeatureFlag: this.blanklessEnabled,
        isIncognito: this.isIncognito,
        proxyGateReady: this.proxyGateReady,
        profileId: this.profileId,
        sessionEpoch: this.blanklessSessionEpoch,
        targetUrl: target,
        isDark: this.isDark,
        visualRevision: this.blanklessVisualRevision
      };
      prepared = this.blanklessSession.prepareBeforeLoad(input,
        (key: string): BlanklessInfoLike => queryBlanklessInfoSafe(this.controller, key));
    }
    const dispatchAtMs: number = Date.now();
    if (this.startupTimeline !== null) {
      this.startupTimeline.mark(StartupPhase.LOAD_DISPATCH, dispatchAtMs);
    }
    appLogger.info(TAG, 'loadDispatch=' + dispatchAtMs.toString() + 'ms');
    if (!this.safeLoadUrl(target)) {
      // Controller died between the guard and the load (renderer restart /
      // remount race). Drop the prepared key: a `set` without a live load
      // would throw native errors.
      return false;
    }
    if (prepared !== null) {
      this.commitBlanklessLoad(prepared);
    }
    return true;
  }

  /**
   * Post-load Blankless phase. When the engine ACTIVATED the transition
   * frame, ArkWeb is already painting the historical first screen inside the
   * `<Web>` surface, so the opaque ArkUI spinner is dropped right here (never
   * in onPageVisible) — otherwise the user would stare at `正在加载…` while a
   * perfectly good frame sits underneath. Every other outcome keeps
   * `awaitingFirstContent === true`, preserving the crash-safe FCP /
   * page-end / error-page retirement policy exactly.
   */
  private commitBlanklessLoad(prepared: BlanklessPrepareResult): void {
    if (!prepared.prepared) {
      appLogger.info(TAG, 'blankless prep=' + prepared.reason
        + ' sim=0 commit=none err=0');
      return;
    }
    // Iter 51: the `set` phase is paired to a live load on a live controller.
    // A disposed/detached host must never reach the SDK again.
    if (!this.canTouchController()) {
      appLogger.info(TAG, 'blankless prep=' + prepared.reason + ' commit=detached');
      return;
    }
    // The activator forwards `isStart` unchanged: `true` activates a similar
    // frame, `false` completes Huawei's paired get+set capture contract for a
    // low-similarity load (never defers the D1 spinner — activated stays false).
    const commit: BlanklessCommitResult = this.blanklessSession.commitAfterLoad(
      prepared.generation,
      (key: string, isStart: boolean): number =>
        enableBlanklessLoadingSafe(this.controller, key, isStart));
    const similarityPercent: number = Math.round(prepared.info.similarity * 100);
    appLogger.info(TAG, 'blankless prep=' + prepared.reason
      + ' sim=' + similarityPercent.toString()
      + ' commit=' + commit.reason
      + ' err=' + commit.errorCode.toString());
    if (shouldDeferSpinnerForActivatedBlankless(commit.activated, this.isIncognito,
      this.proxyGateReady) && this.awaitingFirstContent) {
      this.awaitingFirstContent = false;
      if (this.startupTimeline !== null) {
        this.startupTimeline.mark(StartupPhase.OVERLAY_RETIRED, Date.now());
      }
    }
  }

  private publishState(hasError: boolean, errorDescription: string, progressOnly: boolean = false, routeUrl: string = ''): void {
    // Iter 51: a detached host must never publish into a disposed parent
    // binding (keyed remount race), and controller reads below are gated.
    if (this.disposed) {
      return;
    }
    // Progress updates change only the progress bar. Navigation, title and
    // command callbacks refresh the URL and both history buttons.
    if (!progressOnly || this.loadStateUrl.length === 0) {
      this.loadStateUrl = routeUrl.length > 0 ? routeUrl : this.currentUrlSafe();
      this.loadStateCanGoBack = false;
      this.loadStateCanGoForward = false;
      if (this.canTouchController()) {
        try {
          this.loadStateCanGoBack = this.controller.accessBackward();
          this.loadStateCanGoForward = this.controller.accessForward();
        } catch (err) {
          // The controller can detach between navigation and this callback.
        }
      }
    }
    const state: WebLoadState = {
      currentUrl: this.loadStateUrl, title: this.lastTitle, progress: this.lastProgressSample,
      isLoading: this.isLoading, canGoBack: this.loadStateCanGoBack, canGoForward: this.loadStateCanGoForward,
      hasError: hasError, errorDescription: errorDescription
    };
    if (this.onLoadStateChange) {
      this.onLoadStateChange(state);
    }
  }

  private currentUrlSafe(): string {
    if (!this.canTouchController()) {
      return '';
    }
    try {
      return this.controller.getUrl();
    } catch (err) {
      return '';
    }
  }

  /**
   * @Watch handler for `navCommandTick`. Defers one microtask so every
   * parent @Prop assignment in the same render (notably pendingNavCommand)
   * is applied before the command is read. The captured tick also drops
   * stale microtasks when several ticks arrive in one batch — the latest
   * command wins.
   */
  onCommandTick(): void {
    if (this.disposed) {
      return;
    }
    const observedTick: number = this.navCommandTick;
    Promise.resolve().then((): void => {
      // Iter 51: the microtask can outlive a keyed remount. A disposed host
      // must never execute a navigation on its dead controller.
      if (this.disposed || observedTick !== this.navCommandTick) {
        return;
      }
      this.executePendingNavCommand();
    });
  }

  private requestWebSheetBack(): void {
    const commandTick: number = this.navCommandTick;
    if (!isMuseOrigin(this.currentUrlSafe())) {
      this.fallbackWebSheetBack(commandTick);
      return;
    }
    try {
      this.controller.runJavaScript(WEB_SHEET_BACK_JS).then((result: string): void => {
        if (result === 'true') { return; }
        this.fallbackWebSheetBack(commandTick);
      }).catch((): void => {
        this.fallbackWebSheetBack(commandTick);
      });
    } catch (_) {
      this.fallbackWebSheetBack(commandTick);
    }
  }

  private navigateBack(): void {
    if (this.controller.accessStep(-1)) {
      if (isFingerprintSelfTestUrl(this.currentUrlSafe())) {
        this.markLoadStarted();
      }
      this.controller.backward();
    }
  }

  private fallbackWebSheetBack(commandTick: number): void {
    if (this.disposed || commandTick !== this.navCommandTick) { return; }
    this.onWebSheetChange?.(false);
    if (!this.canTouchController()) { return; }
    try {
      this.navigateBack();
    } catch (_) {
      appLogger.warn(TAG, 'web sheet back fallback unavailable');
    }
  }

  /** Execute the settled navigation command (post-@Prop-sync). */
  private executePendingNavCommand(): void {
    if (!this.canTouchController()) {
      return;
    }
    try {
      switch (this.pendingNavCommand) {
        case WebNavCommand.RELOAD:
          // Gate closed: never refresh an external page (it would issue a
          // direct request outside the proxy tunnel).
          if (!this.proxyGateReady || !WebEgressGate.isOpen()) {
            break;
          }
          if (this.navigation.failedDocument() || this.dispatchFailed ||
            this.currentUrlSafe().indexOf(ERROR_PAGE_RAWFILE) >= 0) {
            this.retriedInitialGet = false;
            this.loadGateTarget();
          } else { this.controller.refresh(); }
          break;
        case WebNavCommand.BACK:
          this.navigateBack();
          break;
        case WebNavCommand.BACK_WEB_SHEET:
          this.requestWebSheetBack();
          break;
        case WebNavCommand.FORWARD:
          if (this.controller.accessStep(1)) {
            this.controller.forward();
          }
          break;
        case WebNavCommand.HOME: {
          if (WebEgressGate.isWaitingForRoute()) {
            this.pendingHandoffHome = true;
          } else if (this.proxyGateReady && WebEgressGate.isOpen()) {
            this.navigateHome();
          }
          break;
        }
        case WebNavCommand.OPEN_FP_TEST:
          this.markLoadStarted();
          try {
            this.controller.loadUrl($rawfile('fp_selftest.html'));
          } catch (err) {
            // Detached between the guard and the call — non-fatal.
          }
          break;
        default:
          break;
      }
      this.publishState(false, '');
    } catch (err) {
      // accessStep / navigation before attach — swallowed by design.
    }
  }

  private navigateHome(): void {
    this.firstLoadDone = true;
    if (shouldArmTransitionOverlay(this.currentUrlSafe(), HOME_URL)) {
      this.markLoadStarted();
    } else {
      this.markNavigationStarted();
    }
    this.safeLoadUrl(HOME_URL);
  }

  /** Log one numeric-only perf line (never contains URLs or page text). */
  private logPerf(): void {
    const snapshot: WebPerfSnapshot = this.perfTracker.snapshot();
    const line: string = formatPerfLog(snapshot);
    appLogger.info(TAG, this.supersededAbortCount > 0
      ? line + ' supersededAborts=' + this.supersededAbortCount.toString() : line);
  }

  /**
   * `<Web>` touch sampling is limited to native Down/Up timestamps for
   * external-scheme authorization. ArkWeb owns scrolling and composition.
   */
  private onWebTouch(event: TouchEvent): void {
    if (this.disposed) { return; }
    const kind: number = event.type;
    if (kind === TOUCH_KIND_DOWN) {
      if (kind !== this.lastUserGestureKind) {
        this.lastUserGestureKind = kind;
        this.lastUserGestureMs = Date.now();
      }
      this.frameBooster.coalescedBoostFor(FRAME_BOOST_IDLE_MS, 0);
      return;
    }
    if (kind === TOUCH_KIND_MOVE) {
      this.frameBooster.coalescedBoostFor(FRAME_BOOST_IDLE_MS, FRAME_BOOST_REARM_COALESCE_MS);
      return;
    }
    if (kind === TOUCH_KIND_UP || kind === TOUCH_KIND_CANCEL) {
      if (kind === TOUCH_KIND_UP && kind !== this.lastUserGestureKind) {
        this.lastUserGestureKind = kind;
        this.lastUserGestureMs = Date.now();
      }
      this.frameBooster.coalescedBoostFor(FRAME_BOOST_FLING_MS, 0);
    }
  }

  /**
   * Bounded, same-origin, post-gate page prefetch.
   *
   * Exposed for the shell/coordinator to warm a KNOWN next Muse URL (e.g. a
   * tapped conversation) so the document and its subresources come from
   * ArkWeb's ~5-minute prefetch cache. Safety is enforced by
   * `shouldPrefetchMuseUrl`: closed gate / detached controller / non-Muse
   * origin / same-URL inside the 500 ms engine throttle are all refused.
   * Best-effort by design: prefetch failures are invisible and non-fatal.
   */
  prefetchMuseUrl(url: string): void {
    if (this.disposed) {
      return;
    }
    const target: string = url.trim();
    const nowMs: number = Date.now();
    if (!shouldPrefetchMuseUrl(target, this.proxyGateReady, this.controllerAttached,
      this.lastPrefetchUrl, this.lastPrefetchAtMs, nowMs)) {
      return;
    }
    if (!this.canTouchController()) {
      return;
    }
    this.lastPrefetchUrl = target;
    this.lastPrefetchAtMs = nowMs;
    try {
      this.controller.prefetchPage(target);
    } catch (err) {
      // Invalid URL / detached controller — best-effort by design.
    }
  }

  /**
   * Renderer ANR handling (`onRenderProcessNotResponding`, web.d.ts @since 12):
   * grant exactly one grace period, then terminate the stuck renderer. The
   * existing `onRenderExited` handler owns the reload/backoff, so recovery
   * never double-loads. RenderAnrPolicy bounds repeated recoveries with a
   * cooldown and a sliding-window cap, so a page that reliably hangs cannot
   * thrash the app; the ANR callback itself repeats while the renderer stays
   * stuck, which is what re-arms the grace timer after a blocked attempt.
   */
  private handleRenderNotResponding(reason: number): void {
    if (!this.nativeForeground || isFilePickerActive()) {
      return;
    }
    if (!this.anrPolicy.onNotResponding(reason)) {
      return;
    }
    // Repeated ANR callbacks must maintain one grace timer, not accumulate a
    // queue of renderer-termination attempts.
    if (this.anrTimerId >= 0) {
      clearTimeout(this.anrTimerId);
    }
    this.anrTimerId = setTimeout(() => {
      this.anrTimerId = -1;
      if (this.disposed) {
        return;
      }
      // Hidden pages and system-picker hops keep the renderer alive; do not
      // terminate it or turn a transient compositor pause into a reload.
      if (!this.nativeForeground || isFilePickerActive()) {
        this.anrPolicy.onResponding();
        return;
      }
      if (!this.anrPolicy.onGraceElapsed()) {
        return;
      }
      // Iter 51: a detached controller cannot terminate a renderer (17100001).
      if (!this.canTouchController()) {
        return;
      }
      let terminated: boolean = false;
      try {
        terminated = this.controller.terminateRenderProcess();
      } catch (err) {
        // Controller detached or renderer already gone — nothing to do.
      }
      if (terminated) {
        this.anrPolicy.onRecoveryPerformed();
      }
    }, ANR_GRACE_PERIOD_MS);
  }

  /**
   * Clear every pending host timer on unmount. A keyed remount creates a new
   * host; the old one must not terminate or reload a detached renderer.
   */
  aboutToDisappear(): void {
    this.frameBooster.dispose();
    this.dismissContinuityRecovery();
    // Dispatch document-owned receiver cleanup while the old controller is live.
    // Background visibility changes keep the receiver alive and never use this path.
    if (this.releaseColdNavigation !== null) { this.releaseColdNavigation(); this.releaseColdNavigation = null; }
    this.disposeSideReceivers();
    // Iter 51: order matters. Flip BOTH flags before other teardown so any callback that
    // re-enters during teardown (engine events, pending microtasks) sees a
    // disposed host and refuses every controller call.
    this.disposed = true;
    this.controllerAttached = false;
    this.notifyBridge.onNotify = (title: string, body: string, tag: string): void => {};
    this.notifyBridge.onCancel = (tag: string): void => {};
    this.notifyBridge.onSheetChange = (open: boolean): void => {};
    this.notifyBridge.isEnabledProvider = (): boolean => false;
    this.notifyBridge.isForegroundProvider = (): boolean => false;
    this.notifyBridge.onNotificationInputIntent = (): void => {};
    this.notifyBridge.notificationKeyboardDeferred = (): boolean => false;
    // Iter 39: a detached host's generation must never enable a frame later.
    this.blanklessSession.invalidateOnTransition('unmount', (): void => {
    });
    if (this.anrTimerId >= 0) {
      clearTimeout(this.anrTimerId);
      this.anrTimerId = -1;
    }
    if (this.reloadTimerId >= 0) {
      clearTimeout(this.reloadTimerId);
      this.reloadTimerId = -1;
    }
    this.resetInitialRetryState();
    // Iteration 32C: a detached host must never open prewarm sockets.
    this.clearPostGatePrewarmTimer();
  }

  private disposeSideReceivers(): void {
    if (!this.canTouchController()) { return; }
    try {
      this.controller.runJavaScript(
        'if(typeof window.__museDisposeSideReceivers==="function"){window.__museDisposeSideReceivers();}')
        .catch((): void => {
          appLogger.warn(TAG, 'side receiver teardown request failed');
        });
    } catch (err) {
      appLogger.warn(TAG, 'side receiver teardown controller unavailable');
    }
  }

  /**
   * Reloads after a renderer crash. The current URL is used only when it is
   * a REAL Muse origin; about:blank (gate kill switch) and the local error
   * page fall back to the gate-open target so recovery never "restores" a
   * blank or error document (P2-APP-12).
   *
   * `toHome` (repeated OOM kills, RenderRecoveryPolicy.shouldRecoverToHome)
   * loads HOME_URL instead of the route that keeps exhausting the renderer's
   * memory, and forgets that route so a gate reopen or a manual retry does
   * not walk straight back into it.
   */
  private performRenderReload(toHome: boolean = false): void {
    if (!this.canTouchController() || (this.navigation.failedDocument() && !this.navigation.awaitingRecovery())) {
      return;
    }
    let target: string = HOME_URL;
    if (toHome) {
      this.lastRealUrl = HOME_URL;
      appLogger.warn(TAG, 'render recovery oom fallback=home');
    } else {
      const url: string = this.currentUrlSafe();
      target = !this.navigation.failedDocument() && this.isRetryableDocument(url)
        ? url : this.targetUrlAfterGateOpen();
    }
    this.markLoadStarted();
    // safeLoadUrl is itself try/caught: a renderer restart race is non-fatal
    // and the next onRenderExited retries.
    this.safeLoadUrl(target.length > 0 ? target : HOME_URL);
  }

  private resumeDeferredRenderRecovery(): void {
    if (!this.deferredRenderRecovery || this.disposed || !this.nativeForeground ||
      !this.webSurfaceVisible || isFilePickerActive() || !this.proxyGateReady ||
      !WebEgressGate.isOpen() || !this.canTouchController() || this.reloadTimerId >= 0) { return; }
    const delayMs: number = Math.max(0, this.renderRecoveryNotBeforeMs - Date.now());
    this.reloadTimerId = setTimeout((): void => {
      this.reloadTimerId = -1;
      if (this.disposed || !this.nativeForeground || !this.webSurfaceVisible ||
        isFilePickerActive() || !this.proxyGateReady || !WebEgressGate.isOpen() ||
        !this.canTouchController()) { return; }
      this.deferredRenderRecovery = false;
      this.performRenderReload(this.recoveryPolicy.shouldRecoverToHome());
    }, delayMs);
  }

  /**
   * Web engine error codes that are normal traffic, never a real failure:
   * - -3  (net::ERR_ABORTED): fired routinely on HTTP 302 redirects and
   *   script-driven navigations. Rendering the error page here caused the
   *   blank screen after the muse.ai → auth.muse.ai redirect.
   * - -400 (net::ERR_CACHE_MISS): transient cache miss on revalidation.
   */
  private isTransientWebError(code: number): boolean {
    return code === -3 || code === -400;
  }

  private isRetryableDocument(target: string): boolean {
    // Asset origins, user submissions and one-time login exchanges are not
    // navigation targets that can be safely reconstructed by loadUrl.
    return /^https:\/\/(www\.)?muse\.ai(:443)?([/?#]|$)/i.test(target) &&
      !/\/(auth|oauth|oauth2|callback|logout|signin|signout|login)([/?#]|$)|[?&#](code|token|access_token|id_token|refresh_token|ticket|assertion)=/i.test(target);
  }

  private handleMainFrameError(request: WebResourceRequest, description: string, code: number): boolean {
    if (this.disposed) { return false; }
    if (!request.isMainFrame() || !this.canTouchController()) { return false; }
    const epoch: number = WebEgressGate.generation();
    const target: string = request.getRequestUrl();
    const active: boolean = this.proxyGateReady && WebEgressGate.isOpen() &&
      this.navigation.acceptsError(target, epoch, request);
    appLogger.info(TAG, 'host error epoch=' + epoch.toString() + ' code=' + code.toString()
      + ' current=' + (active ? '1' : '0'));
    if (!active) { return false; }
    let method: string = '';
    try { method = request.getRequestMethod().toUpperCase(); } catch (_err) {}
    const safeGet: boolean = method === 'GET' && this.navigation.canReplay() && this.isRetryableDocument(target);
    const transient: boolean = code === -100 || code === -101 || code === -21 || code === -118 || code === -324;
    const retry: boolean = safeGet && transient && !this.retriedInitialGet && !this.firstLoadCompleted &&
      !this.navigation.hasContent;
    const revision: number = this.navigation.revision();
    this.navigation.failDocument(safeGet, retry, request);
    if (retry) {
      this.retriedInitialGet = true;
      this.armInitialRetry(target, epoch, revision);
      return true;
    }
    this.resetInitialRetryState();
    this.firstLoadDone = false;
    this.firstLoadCompleted = false;
    this.isLoading = false;
    // A terminal failure hands control to the local error page / native
    // failed-load action; a stale recovery frame must not hide either.
    this.dismissContinuityRecovery();
    try {
      this.controller.loadUrl($rawfile(ERROR_PAGE_RAWFILE));
      this.retireStartupOverlay(StartupOverlayEvent.ERROR_PAGE);
    } catch (_err) {
      this.dispatchFailed = true;
    }
    this.publishState(true, description);
    return true;
  }

  private recentUserGesture(): boolean {
    const elapsed: number = Date.now() - this.lastUserGestureMs;
    return this.lastUserGestureMs > 0 && elapsed >= 0 && elapsed <= 1000;
  }

  private handleSchemeDecision(decision: SchemeDecision, request: WebResourceRequest): boolean {
    if (decision.action === SchemeActionKind.BLOCK_UNSAFE) {
      return true; // swallow javascript: & friends
    }
    if (decision.action === SchemeActionKind.ALLOW_IN_WEB) {
      return false; // let ArkWeb proceed
    }
    if (!request.isMainFrame() || !this.recentUserGesture()) {
      return true;
    }
    // OPEN_EXTERNAL_WANT / DIAL_PHONE need a UIAbility context.
    const context: common.UIAbilityContext | undefined = this.resolveContext();
    if (context === undefined) {
      return true; // no context — refuse silently rather than leak out
    }
    this.lastUserGestureMs = 0;
    this.lastUserGestureKind = -1;
    dispatchExternalScheme(context, decision);
    return true;
  }

  private resolveContext(): common.UIAbilityContext | undefined {
    try {
      const ctx: common.Context | undefined = this.getUIContext().getHostContext();
      // Official documented idiom (JsEtsAPIReference topic 0000002583499628):
      // `getHostContext() as common.UIAbilityContext` — UIAbilityContext is a
      // type alias, so instanceof narrowing is not expressible here.
      return (ctx === undefined) ? undefined : (ctx as common.UIAbilityContext);
    } catch (err) {
      return undefined;
    }
  }

  /**
   * Single retirement point for the D1 startup overlay. Every callback that
   * may hide it routes through the pure `retiresStartupOverlay()` policy, so
   * `onPageVisible` can never retire it again (Iteration 18B Experiment A:
   * destroying the LoadingProgress animation on the navigation-commit vsync
   * frame preceded both VizCompositorTh SIGSEGVs).
   */
  private retireStartupOverlay(event: StartupOverlayEvent): void {
    if (retiresStartupOverlay(event) && this.awaitingFirstContent) {
      this.awaitingFirstContent = false;
      if (this.startupTimeline !== null) {
        this.startupTimeline.mark(StartupPhase.OVERLAY_RETIRED, Date.now());
      }
    }
  }

  /**
   * True while the remount startup overlay must cover the empty web surface.
   * Uses the flag-only policy so the overlay `if` closure never registers a
   * dependency on `lastProgress` (the policy ignores progress entirely).
   */
  private showStartupLoading(): boolean {
    return shouldShowStartupOverlay(this.isLoading, this.awaitingFirstContent, this.proxyGateReady);
  }

  private logNavigationGuard(reason: string): void {
    appLogger.info(TAG, 'guard=' + reason + ' epoch=' + WebEgressGate.generation().toString());
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        // Physical status-bar spacer: a real layout node pushes the web
        // surface below the camera cutout / Dynamic Island, so muse.ai's
        // top header never renders underneath the system status bar.
        if (this.topInsetVp > 0) {
          Row()
            .width('100%')
            .height(this.topInsetVp)
            .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
        }

        Web({
          src: '',
          controller: this.controller,
          // D8: the flag is strictly the active profile's `isIncognito`
          // (true only for the ephemeral 无痕 session, false for every normal
          // account such as M1). ArkWeb reads this option at Web CREATION,
          // which is why AppCoordinator keys and remounts the host on every
          // account/incognito switch — the new component always starts from
          // the new profile flag, never a stale `true` left by the previous
          // incognito mount. The attach marker below logs the browser-side
          // truth; a renderer-side `isIncognito:1` seen during an M1 load is
          // the OLD incognito renderer finishing teardown, not this controller.
          incognitoMode: resolveIncognitoMode(this.isIncognito),
          renderMode: RenderMode.SYNC_RENDER
        })
          .width('100%')
          .layoutWeight(1)
          // Match the theme surface so cold loads never flash white in dark mode.
          .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
          // NOTE: no padding on <Web> itself — ArkWeb ignores padding on the
          // component node, which is exactly why the physical spacer above is
          // required. Bottom stays flush: the bottom bar already looks clean.
          // --- core access switches ---
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .onlineImageAccess(true)
          .imageAccess(true)
          // Sandbox isolation: no app file-system access from loaded pages.
          // `$rawfile()` pages (fp_selftest.html / web_error.html) are served
          // from resources/resfile and are explicitly unaffected by this
          // switch (verified in API 26 component/web.d.ts).
          .fileAccess(false)
          // P2-20: strict mixed content — an HTTPS page must never load a
          // cleartext HTTP subresource that a MITM could tamper with.
          .mixedMode(MixedMode.None)
          // Tap-latency audit: leave zoomAccess at the SDK default (true) so
          // pinch-zoom stays available; TOUCH_RESPONSE_CSS removes the
          // double-tap wait on controls without disabling the Web-level zoom
          // recognizer for the whole page.
          // Smooth pinch-zoom composition (API 9+): pinch gestures are
          // animated by the compositor instead of reflowing on the UI thread.
          .pinchSmooth(true)
          // Disable ArkUI's built-in drag recognizer so it never competes
          // with the web page's own pan/scroll/tap gestures (API 26).
          .enableDrag(false)
          .gestureFocusMode(GestureFocusMode.DEFAULT)
          .geolocationAccess(false)
          // Parse the page's <meta name="viewport"> even when a UA ever lacks
          // the Mobile token: the mobile layout is used immediately instead
          // of laying out at 980 px and reflowing (visible zoom/scroll lag).
          // 2in1-conditional attribute: applied via modifier (phone/tablet only).
          .attributeModifier(META_VIEWPORT)
          // --- rendering / smoothness (verified web.d.ts names) ---
          // Persistent accounts reuse the HTTP disk + memory cache for JS
          // bundles, avatars and images instead of re-downloading on every
          // navigation/tab switch. Cookie and localStorage isolation stays
          // per-profile (SessionIsolator). The incognito session matches
          // WebOAuthSheet and ArkWeb-Gemini (`CacheMode.None`); its storage
          // scope comes from `incognitoMode` above, not from this attribute.
          .cacheMode(this.isIncognito ? CacheMode.None : CacheMode.Default)
          .darkMode(WebDarkMode.Auto)
          .horizontalScrollBarAccess(false)
          .verticalScrollBarAccess(false)
          // NEVER (the documented default): the web page owns its overscroll,
          // so HarmonyOS edge effects cannot double-apply during a fling.
          .overScrollMode(OverScrollMode.NEVER)
          .runJavaScriptOnDocumentStart(this.documentStartScriptsForLoad())
          // Iteration 24D (iter23b §2.1): the one-shot [MUSE_PERF] probe is
          // non-FCP telemetry, so it is injected after the document has
          // been parsed instead of on the critical pre-FCP path. Its
          // buffered PerformanceObservers still recover every earlier
          // paint/LCP entry, and it stays on the Muse-only script rules.
          .runJavaScriptOnDocumentEnd(this.deferredEnhancementScripts)
          // window.Notification shim target (WEB_NOTIFICATION_BRIDGE_JS).
          // The permission JSON restricts every method to Muse HTTPS hosts;
          // notifyPayload() carries structured JSON with the legacy callback
          // signature untouched.
          .javaScriptProxy({
            object: this.notifyBridge,
            name: 'museNotifyBridge',
            methodList: NOTIFY_BRIDGE_METHOD_LIST.concat(['reportWebActivityState', 'reportWebDownloadActivity']),
            controller: this.controller,
            permission: NOTIFY_BRIDGE_PERMISSION
          })
          .optimizeParserBudget(true)
          // Keep the engine's default VSync scheduling. API 26 emulator
          // crashes resolve to OnSetBypassVsyncCondition during frame-sink
          // replacement, so do not send this optional compositor override.
          .enableFollowSystemFontWeight(true)
          // 2in1-conditional attribute: applied via modifier (phone/tablet only).
          .attributeModifier(FULLSCREEN_VIDEO_OVERLAY)
          .enableMediaNetworkProxy(true)
          // Theme-matched immersive IME chrome (web.d.ts since 26): the
          // keyboard skin follows light/dark mode exactly, so switching the
          // app theme never flashes the opposite-mode keyboard.
          .keyboardAppearance(this.isDark
            ? WebKeyboardAppearanceMode.DARK_IMMERSIVE
            : WebKeyboardAppearanceMode.LIGHT_IMMERSIVE)
          .keyboardAvoidMode(WEB_KEYBOARD_AVOID_MODE)
          .onInterceptKeyboardAttach((): WebKeyboardOptions => this.interceptNotificationKeyboard())
          // --- multi window ---
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          // --- lifecycle wiring ---
          .onControllerAttached(() => {
            // Iter 51: a late attach event from a host that was already
            // remounted must never re-enable controller calls or issue a load.
            if (this.disposed) {
              return;
            }
            this.clearInitialRetryTimer();
            this.controllerAttached = true;
            WEB_BACKGROUND_TIMER_ACTIVITY.markStreamingUnknown();
            this.syncWebActivity();
            this.notifyBridge.onNotificationInputIntent = (): void => {
              if (this.isTrustedBridgePage()) {
                this.notificationKeyboardDeferred = false;
              }
            };
            this.notifyBridge.notificationKeyboardDeferred = (): boolean => {
              return this.isTrustedBridgePage() && this.notificationKeyboardDeferred;
            };
            try {
              // A foreground transition can precede the notification Want.
              this.controller.setSoftKeyboardBehaviorMode(
                webview.WebSoftKeyboardBehaviorMode.DISABLE_AUTO_KEYBOARD_ON_ACTIVE);
            } catch (err) {
              appLogger.warn(TAG, 'Web keyboard resume policy unavailable');
            }
            this.syncNotificationForeground();
            // Numeric-only marker (D8): the browser-side truth for the
            // incognito state actually bound to this controller. A stale
            // renderer-side `isIncognito:1` after leaving incognito is then
            // distinguishable from a real profile-state bug.
            appLogger.info(TAG, 'attach incognito=' + (resolveIncognitoMode(this.isIncognito) ? '1' : '0'));
            try {
              this.controller.setCustomUserAgent(this.fingerprint.userAgent);
              // Single-source UA-CH builder shared with the OAuth popup
              // (ShellPanels) so Sec-CH-UA-* can never diverge between the
              // main web host and popup windows.
              this.controller.setUserAgentMetadata(this.fingerprint.userAgent,
                buildArkWebUserAgentMetadata(this.fingerprint));
              webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
            } catch (err) {
              // UA setup failure is non-fatal; load proceeds with defaults.
              // Fixed marker only — never echo the UA string into the log.
              appLogger.warn(TAG, 'UA setup failed');
            }
            this.perfTracker.markControllerAttached();
            this.logPerf();
            this.applyControllerBfCache();
            // Register the download delegate and bridge before the first load.
            this.onControllerReady?.(this.controller,
              (target: string): boolean => this.navigateNotificationTarget(target),
              (): void => { this.resumeInitialLoad(); },
              (): void => { this.deferNotificationKeyboard(); });
            this.registerColdNavigation();
            // Normal loads wait for a verified route. The optional first
            // document overlaps native proof only through the selected proxy.
            // It cannot grant readiness or bypass this protected ingress.
            if (this.proxyGateReady) {
              // Iteration 32C: the first load owns the proxy exit. The lean
              // post-gate CDN warm-up is (re)anchored to THIS load, so it
              // can never race it even when the gate opened before attach;
              // the epoch guard still dedupes an already-warmed window.
              // P1-2: a coordinator-issued cold-start navigation wins over
              // the configured initial URL (notification deep link).
              this.resumeInitialLoad();
              // P2-17 / Iteration 40B: NO prewarm of ANY kind here — no
              // synchronous prewarmMuseOrigins(), no post-gate timer. The
              // lean secondary-origin warm-up is armed from the first
              // post-paint callback (FCP / onPageEnd) so the primary document
              // keeps the freshly verified proxy exit exclusively during
              // cold start.
            }
          })
          .onDownloadStart((event: OnDownloadStartEvent): void => {
            if (!this.disposed) {
              WEB_BACKGROUND_TIMER_ACTIVITY.reportDownloadPicker(true, true);
              this.onWebDownloadStart(event.url);
            }
          })
          .onConsole((event: OnConsoleEvent): boolean => {
            // [MUSE_PERF] is the in-page, numeric-only post-load probe
            // (WEB_PERF_PROBE_JS). The strict sanitizer rejects every URL,
            // page text, prompt or arbitrary string, so a compromised page
            // can never smuggle content into hilog through this channel.
            // Returning true marks our line as consumed (no duplicate print);
            // every other console message keeps the engine default.
            try {
              const line: string = sanitizeMusePerfLine(event.message.getMessage());
              if (line.length === 0) {
                return false;
              }
              appLogger.info(TAG, MUSE_PERF_LOG_PREFIX + line);
              return true;
            } catch (err) {
              return false;
            }
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            try {
              const requestUrl: string = event.data.getRequestUrl();
              // FAIL-CLOSED PROXY GATE (checked FIRST, before any routing):
              // while the proxy is not confirmed, abort every http(s)
              // navigation so ArkWeb can never open a direct socket outside
              // the proxy tunnel. Local resource:/about:/blob: pages still
              // load so the fingerprint self-test keeps working; top-level
              // data: navigations are refused by evaluateWebViewLoadIntercept.
              if (shouldBlockUrlForProxyGate(requestUrl,
                (this.proxyGateReady && WebEgressGate.isOpen()) || this.coldTransportAvailable())) {
                return true;
              }
              // NEVER abort http(s) once the gate is open: server redirects
              // (muse.ai → auth.muse.ai → SSO hosts) must render in place.
              // Only non-web schemes are dispatched or blocked here.
              const decision: SchemeDecision =
                evaluateWebViewLoadIntercept(requestUrl);
              if (decision.action === SchemeActionKind.ALLOW_IN_WEB && event.data.isMainFrame() &&
                (requestUrl.startsWith('https://') || requestUrl.startsWith('http://'))) {
                this.trackContinuityRoute(requestUrl);
                this.navigation.request(requestUrl, WebEgressGate.generation(), event.data);
              }
              return this.handleSchemeDecision(decision, event.data);
            } catch (err) {
              // P2-16: fail CLOSED. An introspection failure must never turn
              // into an allowed navigation (a direct-IP leak vector). Fixed
              // marker only — the error payload may embed the failing URL.
              appLogger.warn(TAG, 'onLoadIntercept failed; blocking navigation');
              return true;
            }
          })
          .onProgressChange((event: OnProgressChangeEvent) => {
            // Iter 51: an engine event that races the keyed remount must not
            // write @State on a destroyed component.
            if (this.disposed) {
              return;
            }
            // Two independent coalescers, both keyed off the RAW sample:
            // 1. the local 2vp bar @State repaints only on 0/100, a
            //    regression or an >= 8 % step (cuts local ArkUI rebuilds by
            //    >70 % per load while looking identical on a 2vp bar);
            // 2. the parent only hears about 0/25/50/75/100 crossings
            //    (plus begin/end), cutting parent state churn by ~80 %.
            const previousSample: number = this.lastProgressSample;
            this.lastProgressSample = event.newProgress;
            if (shouldUpdateProgressBar(this.lastProgress, event.newProgress)) {
              this.lastProgress = event.newProgress;
            }
            if (shouldPublishProgress(previousSample, event.newProgress)) {
              this.publishState(false, '', true);
            }
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            if (this.disposed) {
              return;
            }
            WEB_BACKGROUND_TIMER_ACTIVITY.markStreamingUnknown();
            this.iconBoostDispatched = false;
            this.onWebSheetChange?.(false);
            if (event.url === 'about:blank' ||
              ((!this.proxyGateReady || !WebEgressGate.isOpen()) && !this.coldTransportAvailable())) {
              return;
            }
            if (!this.navigation.matches(event.url) && event.url === this.currentUrlSafe()) {
              this.navigation.request(event.url, WebEgressGate.generation());
            }
            if (event.url.startsWith('http') && !this.navigation.begin(event.url, WebEgressGate.generation())) { return; }
            if (this.navigation.failedDocument()) { return; }
            this.navigationSuperseded = false;
            this.supersededAborted = false;
            this.trackContinuityRoute(event.url);
            this.resetInitialRetryState();
            appLogger.info(TAG, 'host begin epoch=' + WebEgressGate.generation().toString());
            this.perfTracker.markPageBegin();
            if (this.startupTimeline !== null) {
              this.startupTimeline.mark(StartupPhase.PAGE_BEGIN, Date.now());
            }
            if (!this.isLoading) {
              this.isLoading = true;
            }
            // Remember only REAL Muse URLs: about:blank (gate kill switch)
            // and resource:// error pages must never become the "home".
            if (event.url && isMuseOrigin(event.url)) {
              this.lastRealUrl = event.url;
            }
            // Reset the bar for the new navigation (previous page may have
            // ended at 100 and the bar must not start stale).
            if (this.lastProgress !== 0) {
              this.lastProgress = 0;
            }
            this.lastProgressSample = 0;
            this.publishState(false, '');
          })
          .onRefreshAccessedHistory((event: OnRefreshAccessedHistoryEvent): void => {
            if (this.disposed || !event || !isMuseOrigin(event.url)) { return; }
            this.trackContinuityRoute(event.url);
            this.lastRealUrl = event.url;
            this.publishState(false, '', false, event.url);
          })
          .onPageEnd((event: OnPageEndEvent) => {
            if (this.disposed) {
              return;
            }
            if (this.navigationSuperseded && this.supersededAborted) {
              this.navigationSuperseded = false;
              this.supersededAborted = false;
              appLogger.info(TAG, 'host superseded end ignored');
              return;
            }
            if (this.coldTransportAvailable() && this.navigation.matches(event.url)) {
              this.coldNavigationEnded = true;
              this.perfTracker.markPageEnd();
              if (this.startupTimeline !== null) { this.startupTimeline.mark(StartupPhase.PAGE_END, Date.now()); }
              this.dispatchIconBoostAfterPaint();
            }
            if (event.url === 'about:blank' ||
              (event.url.startsWith('http') && !this.navigation.matches(event.url))) {
              if (event.url.startsWith('http') && !this.navigation.matches(event.url)) {
                this.logNavigationGuard?.('url');
              }
              return;
            }
            if (event.url.indexOf(ERROR_PAGE_RAWFILE) >= 0 && !event.url.startsWith('http')) {
              this.dismissContinuityRecovery();
              if (this.isLoading) {
                this.isLoading = false;
              }
              this.retireStartupOverlay(StartupOverlayEvent.ERROR_PAGE);
              return;
            }
            if (this.navigation.failedDocument()) { this.logNavigationGuard?.('failed'); return; }
            if (event.url.startsWith('http')) {
              if (!this.proxyGateReady || !WebEgressGate.isOpen()) {
                this.logNavigationGuard?.('gate');
                return;
              }
              if (!this.navigation.presentForCurrentGate(event.url, WebEgressGate.generation(), true)) {
                this.logNavigationGuard?.('present');
                return;
              }
            }
            appLogger.info(TAG, 'host end epoch=' + WebEgressGate.generation().toString()
              + ' visible=' + (this.navigation.hasContent ? '1' : '0'));
            this.perfTracker.markPageEnd();
            this.syncNotificationForeground();
            if (this.startupTimeline !== null) {
              this.startupTimeline.mark(StartupPhase.PAGE_END, Date.now());
            }
            this.logPerf();
            if (this.isLoading) {
              this.isLoading = false;
            }
            this.retireStartupOverlay(StartupOverlayEvent.PAGE_END);
            this.firstLoadCompleted = true;
            this.retireContinuityRecoveryAfterPaint();
            this.recoveryPolicy.onSuccessfulPageEnd();
            this.resetInitialRetryState();
            // Page end is the fallback when LCP is not reported.
            this.schedulePostPaintPrewarm();
            this.dispatchIconBoostAfterPaint();
            if (event.url && isMuseOrigin(event.url)) {
              this.lastRealUrl = event.url;
            }
            this.navigationSuperseded = false;
            this.supersededAborted = false;
            // No document-end scroll-hint IPC here (Iteration 20C): the
            // HOVER_FIX_JS sheet injected by runJavaScriptOnDocumentStart
            // already applies the overscroll containment on Muse origins at
            // frame 0. buildScrollSmoothnessScript() stays exported for the
            // third-party OAuth popup (WebOAuthSheet), which receives no
            // document-start sheet.
            this.publishState(false, '');
          })
          .onPageVisible((event: OnPageVisibleEvent) => {
            if (this.disposed) {
              return;
            }
            // The old page is no longer drawn and the new one is about to be
            // visible: a renderer-crash reload deferred while the page was
            // hidden (RenderRecoveryPolicy.isReloadPending) may proceed now.
            // Iteration 18B Experiment A: `awaitingFirstContent` is NOT
            // retired here. Doing so destroyed the LoadingProgress overlay
            // (a running RSRenderPropertyAnimation) on the very vsync frame
            // after OnPageBegin — the exact timing of both VizCompositorTh
            // SIGSEGVs. FCP / onPageEnd / the error page retire it again, as
            // in crash-free v6.
            // Visibility can precede a main resource error. Wait for an
            // actual paint or a successful End to retain this document.
            if (this.navigation.failedDocument()) { return; }
            this.recoveryPolicy.onPageVisible(true);
          })
          .onFirstContentfulPaint((event: OnFirstContentfulPaintEvent) => {
            if (this.disposed) {
              return;
            }
            if (this.coldTransportAvailable() && this.navigation.matches(this.currentUrlSafe())) {
              // Remember native paint timing while readiness is still false.
              // It cannot approve the proxy or retire the startup overlay.
              this.coldNavigationPainted = true;
              this.perfTracker.markFirstContentfulPaint(event.firstContentfulPaintMs);
              if (this.startupTimeline !== null) { this.startupTimeline.markFcpRelative(event.firstContentfulPaintMs); }
              appLogger.info(TAG, 'cold navigation painted ready=0');
              this.dispatchIconBoostAfterPaint();
              return;
            }
            // D1: first real paint — retire the startup overlay immediately
            // (onPageEnd is the fallback for pages that never report FCP).
            if (this.navigation.failedDocument()) { this.logNavigationGuard?.('failed'); return; }
            if (this.navigation.requestedUrl().length > 0) {
              if (!this.proxyGateReady || !WebEgressGate.isOpen()) {
                this.logNavigationGuard?.('gate');
                return;
              }
              if (!this.navigation.presentForCurrentGate(this.currentUrlSafe(), WebEgressGate.generation(), true)) {
                this.logNavigationGuard?.('present');
                return;
              }
            }
            appLogger.info(TAG, 'host paint epoch=' + WebEgressGate.generation().toString()
              + ' visible=' + (this.navigation.hasContent ? '1' : '0'));
            this.retireStartupOverlay(StartupOverlayEvent.FIRST_CONTENTFUL_PAINT);
            this.retireContinuityRecoveryAfterPaint();
            if (this.startupTimeline !== null) {
              this.startupTimeline.markFcpRelative(event.firstContentfulPaintMs);
            }
            this.perfTracker.markFirstContentfulPaint(event.firstContentfulPaintMs);
            this.dispatchIconBoostAfterPaint();
            this.logPerf();
            this.armPostPaintPrewarmFallback();
          })
          .onFirstMeaningfulPaint((event: FirstMeaningfulPaint) => {
            if (this.disposed) { return; }
            if (this.navigation.failedDocument()) { this.logNavigationGuard?.('failed'); return; }
            if (this.navigation.requestedUrl().length > 0) {
              if (!this.proxyGateReady || !WebEgressGate.isOpen()) {
                this.logNavigationGuard?.('gate');
                return;
              }
              if (!this.navigation.presentForCurrentGate(this.currentUrlSafe(), WebEgressGate.generation(), true)) {
                this.logNavigationGuard?.('present');
                return;
              }
            }
            const metric: number | undefined = event.firstMeaningfulPaintTime;
            this.perfTracker.markFirstMeaningfulPaint(metric === undefined ? -1 : metric);
            this.logPerf();
            this.scheduleGatePresentationMark();
            this.captureContinuityAfterMeaningfulPaint();
          })
          .onLargestContentfulPaint((event: LargestContentfulPaint) => {
            if (this.disposed || this.benchMode || !this.nativeForeground || !this.webSurfaceVisible) {
              return;
            }
            if (this.navigation.failedDocument()) { this.logNavigationGuard?.('failed'); return; }
            if (this.navigation.requestedUrl().length > 0) {
              if (!this.proxyGateReady || !WebEgressGate.isOpen()) {
                this.logNavigationGuard?.('gate');
                return;
              }
              if (!this.navigation.presentForCurrentGate(this.currentUrlSafe(), WebEgressGate.generation(), true)) {
                this.logNavigationGuard?.('present');
                return;
              }
            }
            const metric: number = resolveLargestContentfulPaintMs(
              event.largestImagePaintTime, event.largestTextPaintTime);
            this.perfTracker.markLargestContentfulPaint(metric);
            this.logPerf();
            this.schedulePostPaintPrewarm();
          })
          .onFirstScreenPaint((event: FirstScreenPaint) => {
            // Iteration 24D telemetry ONLY. Deliberately does NOT call
            // retireStartupOverlay()/markFirstContentReady(): overlay
            // retirement stays on the crash-free FCP / onPageEnd /
            // error-page policy (Iteration 18B Experiment A). Logs a
            // numeric duration only — never event.url or page identity.
            const durationMs: number = computeFirstScreenPaintMs(
              event.navigationStartTime, event.firstScreenPaintTime);
            if (durationMs >= 0) {
              appLogger.info(TAG, 'firstScreenPaint=' + durationMs + 'ms');
            }
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            if (this.disposed) {
              return;
            }
            if (this.lastTitle === event.title) {
              return;
            }
            this.lastTitle = event.title;
            if (this.onTitleChange) {
              this.onTitleChange(event.title, this.notificationScope);
            }
            this.publishState(false, '');
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            if (this.disposed) {
              return;
            }
            const code: number = event.error.getErrorCode();
            if (code === -3 && this.navigationSuperseded && event.request.isMainFrame()) {
              this.supersededAborted = true;
              this.supersededAbortCount++;
              appLogger.info(TAG, 'host superseded abort code=-3 count='
                + this.supersededAbortCount.toString());
              return;
            }
            if (this.isTransientWebError(code)) {
              // ERR_ABORTED / ERR_CACHE_MISS: normal redirect & JS navigation
              // noise — never replace the live page with web_error.html.
              return;
            }
            if (this.coldTransportAvailable() && event.request.isMainFrame()) {
              coldNavigationWarmup.abort();
              return;
            }
            const description: string = event.error.getErrorInfo();
            this.handleMainFrameError(event.request, description, code);
          })
          .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
            if (this.disposed) {
              return;
            }
            if (!event.request.isMainFrame()) {
              return;
            }
            const code: number = event.response.getResponseCode();
            if (this.coldTransportAvailable() && code >= 400) {
              coldNavigationWarmup.abort();
              return;
            }
            if (code >= 500) {
              this.handleMainFrameError(event.request, 'HTTP ' + code, code);
            }
          })
          .onRenderExited((event: OnRenderExitedEvent) => {
            if (this.coldNavigationTicket > 0) { coldNavigationWarmup.abort(); }
            if (this.disposed) {
              return;
            }
            this.showContinuityRecovery();
            this.deferredRenderRecovery = false;
            if (this.reloadTimerId >= 0) {
              clearTimeout(this.reloadTimerId);
              this.reloadTimerId = -1;
            }
            this.recoveryPolicy.onRenderExited(RenderRecoveryPolicy.reasonFromEnum(event.renderExitReason));
            if (this.recoveryPolicy.shouldReloadNow2()) {
              this.renderRecoveryNotBeforeMs = Date.now() + this.recoveryPolicy.getBackoffDelayMs();
              this.recoveryPolicy.consumeReload();
              this.deferredRenderRecovery = true;
              this.resumeDeferredRenderRecovery();
            }
          })
          .onRenderProcessNotResponding((data: RenderProcessNotRespondingData) => {
            if (this.disposed) {
              return;
            }
            this.handleRenderNotResponding(data.reason);
          })
          .onRenderProcessResponding(() => {
            if (this.anrTimerId >= 0) {
              clearTimeout(this.anrTimerId);
              this.anrTimerId = -1;
            }
            if (this.disposed) {
              return;
            }
            // The renderer recovered on its own before the grace timer:
            // cancel the pending termination.
            this.anrPolicy.onResponding();
          })
          .onWindowNew((event: OnWindowNewEvent) => {
            if (this.onWindowNewCallback) {
              this.onWindowNewCallback(event.targetUrl, event.isUserTrigger, event.handler);
            } else {
              try {
                event.handler.setWebController(null);
              } catch (releaseErr) {
              }
            }
          })
          .onShowFileSelector((event: OnShowFileSelectorEvent) => {
            WEB_BACKGROUND_TIMER_ACTIVITY.reportPicker(true, true);
            if (this.onShowFileSelectorCallback) {
              const handled: boolean = this.onShowFileSelectorCallback(event);
              WEB_BACKGROUND_TIMER_ACTIVITY.reportPicker(isFilePickerActive(), true);
              return handled;
            }
            WEB_BACKGROUND_TIMER_ACTIVITY.reportPicker(false, true);
            return false;
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            if (this.onPermissionRequestCallback) {
              this.onPermissionRequestCallback(event);
            } else {
              event.request.deny();
            }
          })
          .onContextMenuShow((event: OnContextMenuShowEvent) => {
            if (this.onContextMenuShowCallback) {
              return this.onContextMenuShowCallback(event);
            }
            return false;
          })
          // --- 120 Hz interaction window (zero-IPC, touch-driven) ---
          // `.onScroll` is deliberately NOT wired: OnScrollEvent crosses the
          // ArkWeb C++→ArkTS bridge on EVERY scroll frame, and each sample
          // used to cancel + recreate the booster's idle setTimeout. The
          // window is derived from touch samples instead:
          //   Down          → immediately request a 600 ms interaction window,
          //   Move          → extend it at most once per 250 ms,
          //   Up / Cancel   → extend through the 1600 ms fling tail.
          // No @State write, no allocation on the hot path; the engine
          // clamps the 120 Hz request to the panel's real capability.
          .onTouch((event: TouchEvent): void => {
            this.onWebTouch(event);
          })
          .onVisibleAreaChange([0.0], (isExpanding: boolean, currentRatio: number): void => {
            this.onWebSurfaceVisibilityChanged(isExpanding, currentRatio);
          })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
      .id(this.continuityComponentId)

      // A retained document stays in place during a normal handoff. Show a
      // retry affordance only after the gate reports a real error, and keep it
      // in the Stack overlay so it cannot change the Web viewport geometry.
      // Volatile overlay UI lives in lightweight child components
      // (MuseWebOverlays.ets), so progress ticks and gate status changes only
      // repaint those children and never re-run the <Web> attribute closure.
      if (!this.proxyGateReady && this.retainedNetworkDocument && this.proxyGateError.length > 0) {
        MuseWebRetainedRetryBar({
          dark: this.isDark,
          onRetry: (): void => { this.onRetryProxyGate?.(); }
        })
      }

      // Crash recovery keeps its inline overlay: it renders the native
      // PixelMap frame captured before the renderer died (a native object that
      // must not round-trip through an object @Prop deep copy) and toggles
      // only on renderer crashes, never on load-progress / status updates.
      if (this.continuityRecovering) {
        Stack() {
          if (this.continuityFrame !== undefined) {
            Image(this.continuityFrame).width('100%').height('100%').objectFit(ImageFit.Fill)
          } else {
            Text('正在恢复页面…').fontSize(14).fontColor(getPalette(this.isDark).textPrimary)
          }
          Button('重试恢复')
            .height(32).fontSize(13)
            .accessibilityText('重试恢复页面')
            .position({ right: 12, top: this.topInsetVp + 8 })
            .onClick((): void => { this.retryContinuityRecovery(); })
        }
        .width('100%').height('100%')
        .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
        .hitTestBehavior(HitTestMode.Default)
        .accessibilityGroup(false)
      }

      // Thin top progress bar (2vp) while loading — below the status bar.
      // Isolated in MuseWebProgressBar so a coalesced progress tick repaints
      // only that tiny child, never the <Web> attribute chain.
      if (this.isLoading && this.lastProgress < 100) {
        MuseWebProgressBar({
          progress: this.lastProgress,
          dark: this.isDark,
          topInset: this.topInsetVp
        })
      }

      // Remount / first-paint overlay (D1). A keyed remount (account switch,
      // incognito switch, fingerprint edit) starts with an EMPTY controller;
      // until the new document paints, cover the web surface with a light
      // theme-aware spinner so the user never sees a dead white screen.
      // Hidden while the fail-closed gate overlay owns the surface.
      if (this.proxyGateReady && !this.continuityRecovering &&
        (this.dispatchFailed || this.showStartupLoading())) {
        StartupLoadingView({ dark: this.isDark, topInset: this.topInsetVp, failed: this.dispatchFailed,
          onRetry: (): void => { this.loadGateTarget(); } })
      }

      // Handoff retention (Wi-Fi <-> cellular): a loaded document stays
      // completely visible and unobscured. The full-screen opaque
      // StartupLoadingView({ connecting: true }) mask must NEVER render in
      // this state — no full-screen mask at all. The only retained-mode
      // affordance is a compact retry button. This does not consult isWaitingForRoute():
      // the coordinator now keeps a live handoff PAUSED (never hard-blocked).
      // Gate overlay content is isolated in MuseWebGateOverlay (string/number
      // /boolean @Props only) so status/error updates stay in that child.
      if (!this.proxyGateReady && !this.retainedNetworkDocument && !this.continuityRecovering) {
        MuseWebGateOverlay({
          dark: this.isDark,
          topInset: this.topInsetVp,
          errorText: this.proxyGateError,
          onRetryProxyGate: (): void => { this.onRetryProxyGate?.(); },
          onOpenProxySettings: (): void => { this.onOpenProxySettings?.(); }
        })
      }
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.TopStart)
    .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
  }
}

/** Fallback fingerprint so the component stays constructible in previews. */
function defaultFingerprint(): MobileUsFingerprint {
  const fullVer: string = '131.0.6778.81';
  const chromiumBrand: SecChBrandVersion = { brand: 'Chromium', majorVersion: '131', fullVersion: fullVer };
  const chromeBrand: SecChBrandVersion = { brand: 'Google Chrome', majorVersion: '131', fullVersion: fullVer };
  const brands: Array<SecChBrandVersion> = [chromiumBrand, chromeBrand];
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01', deviceLabel: 'Pixel 8 (US)', deviceModel: 'Pixel 8',
    androidVersion: '14', buildId: 'UD1A.230803.024', chromeMajor: 131, chromeFullVersion: fullVer,
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands, platform: 'Android', platformVersion: '14.0.0',
    screenWidth: 1080, screenHeight: 2400, devicePixelRatio: 2.625,
    hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5,
    webglVendor: 'Qualcomm', webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York', timezoneOffsetMinutes: 300,
    locale: 'en-US', languages: ['en-US', 'en'], acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789, fingerprintHash: 'deadbeef',
    canvasNoiseEnabled: true, webglNoiseEnabled: true, audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true, webrtcProtectionEnabled: true, hideWebViewArtifacts: true
  };
  return fp;
}
