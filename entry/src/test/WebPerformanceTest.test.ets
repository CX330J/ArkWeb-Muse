/**
 * WebPerformanceTest.test.ets — local Hypium coverage for the ArkWeb
 * performance and notification-bridge policy.
 *
 * Covers:
 *  - WebPerfTracker cold/warm stage timing and numeric sanitization.
 *  - configureControllerPerformance / resolveBfCacheSettings clamping.
 *  - buildScrollSmoothnessScript (idempotent `__muse_scroll_opt` style) +
 *    isMuseOrigin guard.
 *  - RenderAnrPolicy grace period, responding reset, cooldown and
 *    sliding-window recovery cap.
 *  - Progress-publish coalescing at 0/25/50/75/100 boundaries.
 *  - Touch-driven 120 Hz window (zero-IPC): Down/Up/Cancel arm immediately,
 *    Move is coalesced to one arm per 250 ms, the release fling budget is
 *    1600 ms, and a 120 Hz drag stream arms >95 % less often. Plus the
 *    booster-level coalescedBoostFor() contract.
 *  - Local progress-bar repaint coalescing: 0/100, regressions and >= 8 %
 *    steps only, with the parent publish boundaries untouched.
 *  - IME single-avoidance contract (Iteration 18B Exp. C): the ability sets
 *    KeyboardAvoidMode.RESIZE and ArkWeb follows the UIContext
 *    (RETURN_TO_UICONTEXT) instead of resizing its own viewport again.
 *  - Startup-overlay retirement (Iteration 18B Exp. A): only FCP, page end
 *    and the local error page may hide it — never onPageVisible (the
 *    LoadingProgress teardown that preceded both VizCompositorTh SIGSEGVs).
 *  - [MUSE_PERF] numeric-only in-page probe script + strict sanitizer.
 *  - Iteration 24D: the probe is injected at document-END
 *    (buildDeferredEnhancementScripts), never on the document-start path.
 *  - Iteration 40A (iter38a Variant B): ICON_BOOST is CSS-only — ONE
 *    document-start `<style id="__museSvgSafeRaster">svg{filter:opacity(0.999);}</style>`
 *    (no !important, specificity 0,0,1) plus a direct-childList
 *    `<head>`/`<html>` guard that re-appends it; ZERO inline page-node
 *    filter/display writes and ZERO display-list resets remain. The
 *    non-mutating `#__museNavGlyphHold` layer clones the bottom-nav glyphs
 *    during a <= 20 s cold window and covers the page-owned hydration
 *    teardown (6 -> 0 -> 6) with a fixed, non-interactive overlay until
 *    recovery / a 3,500 ms failsafe / a >= 40 px resize / document.hidden.
 *    Meta CDN preconnects are deferred to load + 1000 ms; the regional
 *    `scontent-*.fbcdn.net` learner starts in that deferred pass and the
 *    idle Next.js chunk prewarm is unchanged.
 *  - computeFirstScreenPaintMs: valid/zero/reversed/non-finite handling.
 *  - MuseNotifyBridge legacy notify(), structured notifyPayload(),
 *    isEnabled()/isForeground() probes and cancel() forwarding.
 *  - javaScriptProxy permission JSON restricted to Muse HTTPS hosts.
 *
 * Mirrored pair: entry/src/test/WebPerformanceTest.test.ets and
 * entry/src/ohosTest/ets/test/WebPerformanceTest.test.ets — keep both in
 * sync; only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import { webview } from '@kit.ArkWeb';
import { KeyboardAvoidMode } from '@kit.ArkUI';
import {
  ANR_GRACE_PERIOD_MS,
  ANR_MAX_RECOVERIES_PER_WINDOW,
  ANR_RECOVERY_COOLDOWN_MS,
  ANR_RECOVERY_WINDOW_MS,
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  BF_CACHE_MAX_SIZE,
  BF_CACHE_MAX_TTL_SEC,
  BfCacheSettings,
  FB_CONTENT_CDN_ORIGIN,
  FB_REGIONAL_CONTENT_CDN_ORIGIN,
  FB_STATIC_CDN_ORIGIN,
  MUSE_PERF_LOG_PREFIX,
  MUSE_PREWARM_TARGETS,
  NOTIFY_BRIDGE_METHOD_LIST,
  PERF_UNAVAILABLE_MS,
  POST_GATE_PREWARM_DEFER_MS,
  POST_GATE_PREWARM_ORIGINS,
  POST_GATE_PREWARM_SOCKET_BUDGET,
  POST_GATE_PREWARM_TARGETS,
  POST_GATE_REGIONAL_PREWARM_TARGETS,
  PREWARM_DEBOUNCE_MS,
  PROGRESS_PUBLISH_THRESHOLDS,
  RenderAnrPolicy,
  SCROLL_SMOOTHNESS_STYLE_ID,
  WebPerfSnapshot,
  WebPerfTracker,
  beginPostGatePrewarmEpoch,
  buildNotifyBridgePermission,
  buildScrollSmoothnessScript,
  clampBfCacheSize,
  clampBfCacheTtlSec,
  configureControllerPerformance,
  formatPerfLog,
  isMuseOrigin,
  postGatePrewarmTotalSockets,
  prewarmMuseOrigins,
  prewarmPostGateOrigins,
  progressBucket,
  resetPostGatePrewarmEpoch,
  resetPrewarmDebounce,
  resolveBfCacheSettings,
  resolveLargestContentfulPaintMs,
  sanitizeDurationMs,
  sanitizeMusePerfLine,
  shouldPrewarm,
  shouldPublishProgress,
  shouldShowStartupLoading,
  initialStartupLoadState,
  WebStartupLoadState
} from '../main/ets/web/WebLifecycle';
import {
  FRAME_BOOST_IDLE_MS,
  MuseNotifyBridge,
  PROGRESS_BAR_MIN_STEP,
  StartupOverlayEvent,
  WEB_KEYBOARD_AVOID_MODE,
  computeFirstScreenPaintMs,
  retiresStartupOverlay,
  shouldRunDeferredPostGatePrewarm,
  shouldUpdateProgressBar
} from '../main/ets/web/MuseWebHost';
import { APP_KEYBOARD_AVOID_MODE } from '../main/ets/entryability/EntryAbility';
import {
  DisplaySync120HzBooster,
  FRAME_BOOST_FLING_MS,
  FRAME_BOOST_REARM_COALESCE_MS,
  TOUCH_KIND_CANCEL,
  TOUCH_KIND_DOWN,
  TOUCH_KIND_MOVE,
  TOUCH_KIND_UP,
  isFrameBoostReleaseTouch,
  shouldRearmFrameBoost
} from '../main/ets/core/performance/FrameRateHelper';
import {
  CDN_PRECONNECT_DELAY_MS,
  FB_LEARNED_PRENCONNECT_MAX,
  HOVER_FIX_JS,
  ICON_BOOST_JS,
  ICON_BOOST_WINDOW_FLAG,
  ICON_RETRY_DATASET_KEY,
  ICON_RETRY_SCAN_DELAY_MS,
  NAV_GLYPH_HOLD_ARM_WINDOW_MS,
  NAV_GLYPH_HOLD_MAX_MS,
  NAV_GLYPH_HOLD_MIN_ICONS,
  NAV_GLYPH_HOLD_OVERLAY_ID,
  NAV_GLYPH_MIN_ICON_PX,
  NAV_HYDRATION_HOLD_AFTER_LOAD_MS,
  NAV_HYDRATION_HOLD_MAX_MS,
  NAV_HOLD_MOUNTS_WINDOW_KEY,
  NAV_HOLD_NONNAV_COALESCE_MS,
  NAV_HOLD_SHOTS_WINDOW_KEY,
  NAV_SVG_MIN_PATH_LENGTH,
  NEXT_CHUNK_PREWARM_DELAY_MS,
  NEXT_CHUNK_PREWARM_MAX,
  NEXT_CHUNK_PREWARM_STAGGER_MS,
  SCROLL_PERF_JS,
  SVG_NUDGE_IDLE_TIMEOUT_MS,
  SVG_RESIZE_MIN_DELTA_PX,
  SVG_SAFE_RASTER_STYLE_ID,
  WEB_NOTIFICATION_BRIDGE_JS,
  WEB_NOTIFICATION_DELTA_BUFFER_CHARS,
  WEB_NOTIFICATION_DOM_PREVIEW_WALK,
  WEB_NOTIFICATION_MAX_ACTIVE_STREAMS,
  WEB_NOTIFICATION_MAX_BODY_CHARS,
  WEB_NOTIFICATION_MAX_PREVIEW_CHARS,
  WEB_NOTIFICATION_TASK_TITLE_MAX_CHARS,
  WEB_NOTIFICATION_TITLE_MAX_CHARS,
  WEB_PERF_PROBE_DELAY_MS,
  WEB_PERF_PROBE_JS,
  WEB_PERF_WINDOW_FLAG,
  buildDeferredEnhancementScripts,
  buildDefaultEnhancementScripts
} from '../main/ets/web/WebEnhancementScripts';
import { shouldStartProxyEarlyDuringInit } from '../main/ets/app/AppCoordinator';
import { ProxyRuntimeState } from '../main/ets/contracts/ProxyContracts';

export default function webPerformanceTest() {
  describe('webPerformance', () => {

    // ---------- WebPerfTracker: cold/warm stage timing ----------

    describe('WebPerfTracker', () => {
      it('recordsColdLoadStages', 0, () => {
        const tracker: WebPerfTracker = new WebPerfTracker(1000);
        tracker.markControllerAttached(1250);
        tracker.markPageBegin(1300);
        tracker.markFirstContentfulPaint(180);
        tracker.markFirstMeaningfulPaint(240);
        tracker.markLargestContentfulPaint(320);
        tracker.markPageEnd(1800);

        const snapshot: WebPerfSnapshot = tracker.snapshot();
        expect(snapshot.loadIndex).assertEqual(1);
        expect(snapshot.isColdLoad).assertTrue();
        expect(snapshot.coldStartMs).assertEqual(250);
        expect(snapshot.attachToPageBeginMs).assertEqual(50);
        expect(snapshot.firstContentfulPaintMs).assertEqual(180);
        expect(snapshot.firstMeaningfulPaintMs).assertEqual(240);
        expect(snapshot.largestContentfulPaintMs).assertEqual(320);
        expect(snapshot.pageLoadMs).assertEqual(500);
        expect(snapshot.totalMs).assertEqual(800);
      });

      it('recordsWarmLoadAndResetsPaintMetrics', 0, () => {
        const tracker: WebPerfTracker = new WebPerfTracker(1000);
        tracker.markControllerAttached(1200);
        tracker.markPageBegin(1300);
        tracker.markFirstContentfulPaint(100);
        tracker.markPageEnd(1500);

        tracker.markPageBegin(2000);
        tracker.markPageEnd(2400);

        const snapshot: WebPerfSnapshot = tracker.snapshot();
        expect(snapshot.loadIndex).assertEqual(2);
        expect(snapshot.isColdLoad).assertFalse();
        // Paint metrics reset at every onPageBegin.
        expect(snapshot.firstContentfulPaintMs).assertEqual(PERF_UNAVAILABLE_MS);
        // Warm total is pageBegin → pageEnd, not cold start → pageEnd.
        expect(snapshot.pageLoadMs).assertEqual(400);
        expect(snapshot.totalMs).assertEqual(400);
        // The original cold-start attach sample is preserved.
        expect(snapshot.coldStartMs).assertEqual(200);
      });

      it('markColdStartResetsAllState', 0, () => {
        const tracker: WebPerfTracker = new WebPerfTracker(1000);
        tracker.markControllerAttached(1100);
        tracker.markPageBegin(1200);
        tracker.markFirstContentfulPaint(50);
        tracker.markPageEnd(1300);

        tracker.markColdStart(5000);
        const snapshot: WebPerfSnapshot = tracker.snapshot();
        expect(snapshot.loadIndex).assertEqual(0);
        expect(snapshot.isColdLoad).assertTrue();
        expect(snapshot.coldStartMs).assertEqual(PERF_UNAVAILABLE_MS);
        expect(snapshot.pageLoadMs).assertEqual(PERF_UNAVAILABLE_MS);
        expect(snapshot.firstContentfulPaintMs).assertEqual(PERF_UNAVAILABLE_MS);
      });

      it('sanitizesInvalidDurations', 0, () => {
        expect(sanitizeDurationMs(Number.NaN)).assertEqual(PERF_UNAVAILABLE_MS);
        expect(sanitizeDurationMs(-5)).assertEqual(PERF_UNAVAILABLE_MS);
        expect(sanitizeDurationMs(12.6)).assertEqual(13);
        // Absurd clock samples are capped at 24 h rather than propagated.
        expect(sanitizeDurationMs(1e12)).assertEqual(86400000);
      });

      it('rejectsInvalidPaintSamples', 0, () => {
        const tracker: WebPerfTracker = new WebPerfTracker(0);
        tracker.markPageBegin(100);
        tracker.markFirstContentfulPaint(Number.NaN);
        tracker.markFirstMeaningfulPaint(-10);
        tracker.markLargestContentfulPaint(Number.NaN);
        const snapshot: WebPerfSnapshot = tracker.snapshot();
        expect(snapshot.firstContentfulPaintMs).assertEqual(PERF_UNAVAILABLE_MS);
        expect(snapshot.firstMeaningfulPaintMs).assertEqual(PERF_UNAVAILABLE_MS);
        expect(snapshot.largestContentfulPaintMs).assertEqual(PERF_UNAVAILABLE_MS);
      });

      it('logLineContainsNumbersOnly', 0, () => {
        const tracker: WebPerfTracker = new WebPerfTracker(1000);
        tracker.markControllerAttached(1100);
        tracker.markPageBegin(1200);
        tracker.markFirstContentfulPaint(90);
        tracker.markPageEnd(1600);
        const line: string = formatPerfLog(tracker.snapshot());
        expect(line.includes('perf load=1 cold')).assertTrue();
        expect(line.includes('coldStart=100ms')).assertTrue();
        expect(line.includes('fcp=90ms')).assertTrue();
        expect(line.includes('pageLoad=400ms')).assertTrue();
        // Sanitization contract: no URL, scheme, query or page identity.
        expect(line.includes('http')).assertFalse();
        expect(line.includes('://')).assertFalse();
        expect(line.includes('?')).assertFalse();
        expect(line.includes('muse')).assertFalse();
      });

      it('resolvesLargestContentfulPaintMetric', 0, () => {
        expect(resolveLargestContentfulPaintMs(120, 80)).assertEqual(120);
        expect(resolveLargestContentfulPaintMs(undefined, 80)).assertEqual(80);
        expect(resolveLargestContentfulPaintMs(120, undefined)).assertEqual(120);
        expect(resolveLargestContentfulPaintMs(undefined, undefined)).assertEqual(PERF_UNAVAILABLE_MS);
        expect(resolveLargestContentfulPaintMs(Number.NaN, 80)).assertEqual(80);
      });
    });

    // ---------- BFCache bounds clamping ----------

    describe('bfCachePolicy', () => {
      it('defaultsAreSixPagesAndTenMinutes', 0, () => {
        expect(BF_CACHE_DEFAULT_SIZE).assertEqual(6);
        expect(BF_CACHE_DEFAULT_TTL_SEC).assertEqual(600);
      });

      it('clampsSizeIntoEngineRange', 0, () => {
        expect(clampBfCacheSize(0)).assertEqual(1);
        expect(clampBfCacheSize(-9)).assertEqual(1);
        expect(clampBfCacheSize(6)).assertEqual(6);
        expect(clampBfCacheSize(999)).assertEqual(BF_CACHE_MAX_SIZE);
        expect(clampBfCacheSize(Number.NaN)).assertEqual(BF_CACHE_DEFAULT_SIZE);
      });

      it('clampsTtlIntoEngineRange', 0, () => {
        expect(clampBfCacheTtlSec(0)).assertEqual(1);
        expect(clampBfCacheTtlSec(-1)).assertEqual(1);
        expect(clampBfCacheTtlSec(600)).assertEqual(600);
        expect(clampBfCacheTtlSec(BF_CACHE_MAX_TTL_SEC + 100)).assertEqual(BF_CACHE_MAX_TTL_SEC);
        expect(clampBfCacheTtlSec(Number.NaN)).assertEqual(BF_CACHE_DEFAULT_TTL_SEC);
      });

      it('resolvesBothBoundsTogether', 0, () => {
        const settings: BfCacheSettings = resolveBfCacheSettings(999, 999999999);
        expect(settings.size).assertEqual(BF_CACHE_MAX_SIZE);
        expect(settings.timeToLive).assertEqual(BF_CACHE_MAX_TTL_SEC);
      });

      it('configureControllerPerformanceNeverThrows', 0, () => {
        let threw: boolean = false;
        try {
          const controller: webview.WebviewController = new webview.WebviewController();
          configureControllerPerformance(controller, 0, 0);
          configureControllerPerformance(controller, BF_CACHE_MAX_SIZE + 100, BF_CACHE_MAX_TTL_SEC + 100);
        } catch (err) {
          threw = true;
        }
        expect(threw).assertFalse();
      });
    });

    // ---------- Renderer ANR (not-responding) policy ----------

    describe('renderAnrPolicy', () => {
      it('armsOneGraceTimerPerEpisode', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        expect(policy.onNotResponding(0, 1000)).assertTrue();
        // The engine repeats the callback while stuck — no second timer.
        expect(policy.onNotResponding(0, 1500)).assertFalse();
        expect(policy.isAwaitingResponse()).assertTrue();
        // Nothing happens before the deadline; recovery is due at it.
        expect(policy.onGraceElapsed(1000 + ANR_GRACE_PERIOD_MS - 1)).assertFalse();
        expect(policy.onGraceElapsed(1000 + ANR_GRACE_PERIOD_MS)).assertTrue();
        expect(policy.isAwaitingResponse()).assertFalse();
        expect(policy.getLastReason()).assertEqual(0);
      });

      it('respondingBeforeGraceCancelsRecovery', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        policy.onNotResponding(1, 1000);
        expect(policy.onResponding(2000)).assertTrue();
        expect(policy.onGraceElapsed(1000 + ANR_GRACE_PERIOD_MS)).assertFalse();
        expect(policy.isAwaitingResponse()).assertFalse();
        // A later ANR is a fresh episode and may recover again.
        expect(policy.onNotResponding(0, 5000)).assertTrue();
        expect(policy.onGraceElapsed(5000 + ANR_GRACE_PERIOD_MS)).assertTrue();
        // Responding without a pending episode is a no-op.
        expect(policy.onResponding(9000)).assertFalse();
      });

      it('staleGraceTimerDoesNotFireInsideNewEpisode', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        policy.onNotResponding(0, 1000);
        policy.onResponding(2000);
        policy.onNotResponding(0, 2500);
        // The old timer fires at the first deadline — still inside the
        // second episode's grace window, so it must not terminate.
        expect(policy.onGraceElapsed(1000 + ANR_GRACE_PERIOD_MS)).assertFalse();
        expect(policy.isAwaitingResponse()).assertTrue();
        expect(policy.onGraceElapsed(2500 + ANR_GRACE_PERIOD_MS)).assertTrue();
      });

      it('cooldownBlocksImmediateSecondRecovery', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        policy.onNotResponding(0, 1000);
        expect(policy.onGraceElapsed(1000 + ANR_GRACE_PERIOD_MS)).assertTrue();
        const firstRecoveryAt: number = 1000 + ANR_GRACE_PERIOD_MS;
        policy.onRecoveryPerformed(firstRecoveryAt);
        expect(policy.getRecoveryCount()).assertEqual(1);
        // A hang right after recovery is refused: the cooldown protects
        // against terminate/reload thrash.
        const secondStart: number = firstRecoveryAt + 1000;
        policy.onNotResponding(0, secondStart);
        expect(policy.onGraceElapsed(secondStart + ANR_GRACE_PERIOD_MS)).assertFalse();
        // Once the cooldown has fully elapsed, recovery is allowed again.
        const thirdStart: number = firstRecoveryAt + ANR_RECOVERY_COOLDOWN_MS;
        policy.onNotResponding(0, thirdStart);
        expect(policy.onGraceElapsed(thirdStart + ANR_GRACE_PERIOD_MS)).assertTrue();
      });

      it('windowCapBoundsRecoveryStorm', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        let cursor: number = 1000;
        for (let i = 0; i < ANR_MAX_RECOVERIES_PER_WINDOW; i++) {
          policy.onNotResponding(0, cursor);
          expect(policy.onGraceElapsed(cursor + ANR_GRACE_PERIOD_MS)).assertTrue();
          policy.onRecoveryPerformed(cursor + ANR_GRACE_PERIOD_MS);
          cursor = cursor + ANR_GRACE_PERIOD_MS + ANR_RECOVERY_COOLDOWN_MS + 1;
        }
        expect(policy.getRecoveryCount()).assertEqual(ANR_MAX_RECOVERIES_PER_WINDOW);
        // Cap reached inside the window: even a fresh episode is refused.
        policy.onNotResponding(0, cursor);
        expect(policy.onGraceElapsed(cursor + ANR_GRACE_PERIOD_MS)).assertFalse();
        // The sliding window eventually frees a slot (the oldest recovery
        // leaves), so a genuinely stuck page still self-heals.
        const afterWindow: number =
          1000 + ANR_RECOVERY_WINDOW_MS + ANR_GRACE_PERIOD_MS + 1;
        policy.onNotResponding(0, afterWindow);
        expect(policy.onGraceElapsed(afterWindow + ANR_GRACE_PERIOD_MS)).assertTrue();
      });

      it('recoversOnlyAfterGraceAndNotBefore', 0, () => {
        const policy: RenderAnrPolicy = new RenderAnrPolicy();
        // Grace timer firing without any ANR report is a no-op.
        expect(policy.onGraceElapsed(1000)).assertFalse();
        policy.onNotResponding(0, 2000);
        expect(policy.onGraceElapsed(2000)).assertFalse();
        expect(policy.isAwaitingResponse()).assertTrue();
      });
    });

    // ---------- Progress-publish coalescing ----------

    describe('progressPublishCoalescing', () => {
      it('mapsProgressIntoFiveBuckets', 0, () => {
        expect(PROGRESS_PUBLISH_THRESHOLDS.length).assertEqual(4);
        expect(progressBucket(0)).assertEqual(0);
        expect(progressBucket(24)).assertEqual(0);
        expect(progressBucket(25)).assertEqual(1);
        expect(progressBucket(49)).assertEqual(1);
        expect(progressBucket(50)).assertEqual(2);
        expect(progressBucket(74)).assertEqual(2);
        expect(progressBucket(75)).assertEqual(3);
        expect(progressBucket(99)).assertEqual(3);
        expect(progressBucket(100)).assertEqual(4);
        // Out-of-range samples clamp instead of throwing.
        expect(progressBucket(-5)).assertEqual(0);
        expect(progressBucket(140)).assertEqual(4);
        expect(progressBucket(Number.NaN)).assertEqual(0);
      });

      it('publishesOnlyAtBoundaries', 0, () => {
        expect(shouldPublishProgress(0, 0)).assertFalse();
        expect(shouldPublishProgress(0, 24)).assertFalse();
        expect(shouldPublishProgress(24, 25)).assertTrue();
        expect(shouldPublishProgress(25, 49)).assertFalse();
        expect(shouldPublishProgress(49, 50)).assertTrue();
        expect(shouldPublishProgress(50, 74)).assertFalse();
        expect(shouldPublishProgress(74, 75)).assertTrue();
        expect(shouldPublishProgress(75, 99)).assertFalse();
        expect(shouldPublishProgress(99, 100)).assertTrue();
        expect(shouldPublishProgress(100, 100)).assertFalse();
        // Navigation restarts / regressions republish once per bucket.
        expect(shouldPublishProgress(100, 0)).assertTrue();
        expect(shouldPublishProgress(30, 10)).assertTrue();
        expect(shouldPublishProgress(40, 30)).assertFalse();
        expect(shouldPublishProgress(80, 60)).assertTrue();
      });

      it('monotonicLoadPublishesFourTimes', 0, () => {
        let published: number = 0;
        let previous: number = 0;
        for (let progress = 1; progress <= 100; progress++) {
          if (shouldPublishProgress(previous, progress)) {
            published++;
          }
          previous = progress;
        }
        // 25, 50, 75, 100 — begin/end publish separately in the host.
        expect(published).assertEqual(4);
      });
    });

    // ---------- Touch-driven 120 Hz window (Iteration 16C, zero IPC) ----------

    describe('frameBoostCoalescing', () => {
      it('touchKindCodesMirrorArkUiTouchType', 0, () => {
        // enums.d.ts TouchType order: Down, Up, Move, Cancel = 0..3.
        expect(TOUCH_KIND_DOWN).assertEqual(0);
        expect(TOUCH_KIND_UP).assertEqual(1);
        expect(TOUCH_KIND_MOVE).assertEqual(2);
        expect(TOUCH_KIND_CANCEL).assertEqual(3);
      });

      it('armsImmediatelyOnDownUpCancel', 0, () => {
        // Drag start and both release kinds must never be coalesced, even
        // when another arm happened in the same millisecond.
        expect(shouldRearmFrameBoost(TOUCH_KIND_DOWN, 1000, 1000)).assertTrue();
        expect(shouldRearmFrameBoost(TOUCH_KIND_UP, 1000, 1000)).assertTrue();
        expect(shouldRearmFrameBoost(TOUCH_KIND_CANCEL, 1000, 1000)).assertTrue();
        expect(isFrameBoostReleaseTouch(TOUCH_KIND_UP)).assertTrue();
        expect(isFrameBoostReleaseTouch(TOUCH_KIND_CANCEL)).assertTrue();
        expect(isFrameBoostReleaseTouch(TOUCH_KIND_DOWN)).assertFalse();
        expect(isFrameBoostReleaseTouch(TOUCH_KIND_MOVE)).assertFalse();
      });

      it('throttlesMoveSamplesToTheCoalesceWindow', 0, () => {
        expect(FRAME_BOOST_REARM_COALESCE_MS).assertEqual(250);
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 1000, 1000)).assertFalse();
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 1000, 1249)).assertFalse();
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 1000, 1250)).assertTrue();
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 1000, 5000)).assertTrue();
        // First move ever (no arm on record) arms immediately.
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 0, 1)).assertTrue();
        // Wall clock jumped backwards: recover on the next sample instead of
        // freezing the boost forever.
        expect(shouldRearmFrameBoost(TOUCH_KIND_MOVE, 1000, 500)).assertTrue();
        // Unknown / hover kinds never start the pump.
        expect(shouldRearmFrameBoost(9, 0, 1000)).assertFalse();
        expect(shouldRearmFrameBoost(-1, 0, 1000)).assertFalse();
      });

      it('cutsDragRearmChurnByOver95Percent', 0, () => {
        // 2 s of a fast 120 Hz drag after the initial Down.
        const frameIntervalMs: number = 1000 / 120;
        let lastArmMs: number = 1000;
        let arms: number = 1; // the initial Down
        let samples: number = 1;
        for (let i = 1; i <= 240; i++) {
          const nowMs: number = 1000 + i * frameIntervalMs;
          samples++;
          if (shouldRearmFrameBoost(TOUCH_KIND_MOVE, lastArmMs, nowMs)) {
            lastArmMs = nowMs;
            arms++;
          }
        }
        // Still re-arms during the drag (the pump never relaxes mid-drag)…
        expect(arms > 1).assertTrue();
        // …but at ~4 arms/s instead of ~120 arms/s (>95 % less churn).
        expect(arms * 20 <= samples).assertTrue();
      });

      it('flingBudgetOutlivesTheIdleWindow', 0, () => {
        expect(FRAME_BOOST_FLING_MS).assertEqual(1600);
        expect(FRAME_BOOST_IDLE_MS).assertEqual(600);
        expect(FRAME_BOOST_FLING_MS > FRAME_BOOST_IDLE_MS).assertTrue();
      });

      it('coalescedBoostForForwardsAtMostOncePerGap', 0, () => {
        const booster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
        // First request always passes through (nothing to coalesce against).
        expect(booster.coalescedBoostFor(FRAME_BOOST_IDLE_MS)).assertTrue();
        // A second request inside the 250 ms window is swallowed.
        expect(booster.coalescedBoostFor(FRAME_BOOST_IDLE_MS)).assertFalse();
        // An explicit zero gap disables coalescing (release-kind semantics).
        expect(booster.coalescedBoostFor(FRAME_BOOST_IDLE_MS, 0)).assertTrue();
        expect(booster.coalescedBoostFor(FRAME_BOOST_IDLE_MS, 0)).assertTrue();
        booster.dispose();
        // A disposed booster can never forward again.
        expect(booster.coalescedBoostFor(FRAME_BOOST_IDLE_MS, 0)).assertFalse();
        expect(booster.isDisposed()).assertTrue();
      });
    });

    // ---------- Local progress-bar repaint coalescing (Iteration 16C) ----------

    describe('progressBarCoalescing', () => {
      it('alwaysRepaintsOnBeginCompleteAndRestart', 0, () => {
        expect(shouldUpdateProgressBar(0, 0)).assertTrue(); // next === 0
        expect(shouldUpdateProgressBar(37, 0)).assertTrue();
        expect(shouldUpdateProgressBar(99, 100)).assertTrue();
        expect(shouldUpdateProgressBar(42, 100)).assertTrue();
        // Regressions (navigation restart / redirect) repaint immediately.
        expect(shouldUpdateProgressBar(100, 0)).assertTrue();
        expect(shouldUpdateProgressBar(50, 40)).assertTrue();
        expect(shouldUpdateProgressBar(1, 0)).assertTrue();
      });

      it('stepsAtLeastEightPercent', 0, () => {
        expect(PROGRESS_BAR_MIN_STEP).assertEqual(8);
        expect(shouldUpdateProgressBar(10, 17)).assertFalse();
        expect(shouldUpdateProgressBar(10, 18)).assertTrue();
        expect(shouldUpdateProgressBar(24, 25)).assertFalse();
        expect(shouldUpdateProgressBar(30, 38)).assertTrue();
        expect(shouldUpdateProgressBar(30, 30)).assertFalse();
      });

      it('ignoresInvalidSamplesAndClampsRange', 0, () => {
        expect(shouldUpdateProgressBar(10, Number.NaN)).assertFalse();
        expect(shouldUpdateProgressBar(Number.NaN, 5)).assertFalse();
        expect(shouldUpdateProgressBar(Number.NaN, 8)).assertTrue();
        // Out-of-range samples clamp before the step comparison.
        expect(shouldUpdateProgressBar(-10, 5)).assertFalse();
        expect(shouldUpdateProgressBar(120, 0)).assertTrue();
      });

      it('monotonicLoadRepaintsAtMostFifteenTimes', 0, () => {
        let displayed: number = 0;
        let repaints: number = 0;
        let maxStep: number = 0;
        for (let progress = 1; progress <= 100; progress++) {
          if (shouldUpdateProgressBar(displayed, progress)) {
            const step: number = progress - displayed;
            if (step > maxStep) {
              maxStep = step;
            }
            displayed = progress;
            repaints++;
          }
        }
        // The bar still lands on 100 % and never jumps more than one step.
        expect(displayed).assertEqual(100);
        expect(maxStep <= PROGRESS_BAR_MIN_STEP).assertTrue();
        // 13 repaints for 100 samples: >70 % fewer local ArkUI rebuilds.
        expect(repaints <= 15).assertTrue();
        expect(repaints < 100 * 0.3).assertTrue();
      });
    });

    // ---------- IME single-avoidance contract (Iteration 18B, Exp. C) ----------

    describe('imeSingleAvoidance', () => {
      it('pinsResizePlusReturnToUIContext', 0, () => {
        // EntryAbility must set the UIContext mode to RESIZE, not OFFSET:
        // RESIZE keeps the page top below the status bar and lifts the bottom
        // composer above the keyboard; OFFSET pushed chat text under the
        // status-bar clock while the `+ Message` pill was still clipped.
        expect(APP_KEYBOARD_AVOID_MODE).assertEqual(KeyboardAvoidMode.RESIZE);
        expect(KeyboardAvoidMode.OFFSET).assertEqual(0);
        expect(KeyboardAvoidMode.RESIZE).assertEqual(1);
        // ArkWeb must do NO component-level avoidance and follow that single
        // UIContext resize instead.
        expect(WEB_KEYBOARD_AVOID_MODE).assertEqual(WebKeyboardAvoidMode.RETURN_TO_UICONTEXT);
        expect(WebKeyboardAvoidMode.RETURN_TO_UICONTEXT).assertEqual(3);
      });

      it('neverDoubleAvoidsWithComponentLevelResize', 0, () => {
        // RESIZE_CONTENT / RESIZE_VISUAL shrink the layout viewport on top of
        // the UIContext RESIZE (double avoidance → composer jump).
        expect(WEB_KEYBOARD_AVOID_MODE === WebKeyboardAvoidMode.RESIZE_CONTENT).assertFalse();
        expect(WEB_KEYBOARD_AVOID_MODE === WebKeyboardAvoidMode.RESIZE_VISUAL).assertFalse();
        expect(WEB_KEYBOARD_AVOID_MODE === WebKeyboardAvoidMode.OVERLAYS_CONTENT).assertFalse();
      });
    });

    // ---------- Startup-overlay retirement (Iteration 18B, Exp. A) ----------

    describe('startupOverlayRetirement', () => {
      it('retiresOnFcpPageEndAndErrorPageOnly', 0, () => {
        expect(retiresStartupOverlay(StartupOverlayEvent.FIRST_CONTENTFUL_PAINT)).assertTrue();
        expect(retiresStartupOverlay(StartupOverlayEvent.PAGE_END)).assertTrue();
        expect(retiresStartupOverlay(StartupOverlayEvent.ERROR_PAGE)).assertTrue();
      });

      it('pageVisibleNeverRetiresTheOverlay', 0, () => {
        // Iteration 18B Exp. A: `awaitingFirstContent = false` inside
        // .onPageVisible destroyed the LoadingProgress overlay on the exact
        // vsync frame after OnPageBegin — both VizCompositorTh SIGSEGVs.
        expect(retiresStartupOverlay(StartupOverlayEvent.PAGE_VISIBLE)).assertFalse();
      });

      it('overlayStaysUpUntilAnAllowedEventArrives', 0, () => {
        const state: WebStartupLoadState = initialStartupLoadState();
        expect(state.awaitingFirstContent).assertTrue();
        // A page-visible event alone leaves the startup spinner up.
        expect(shouldShowStartupLoading(state, true)).assertTrue();
        // Only an allowed retirement event clears the overlay.
        expect(retiresStartupOverlay(StartupOverlayEvent.FIRST_CONTENTFUL_PAINT)).assertTrue();
        state.awaitingFirstContent = false;
        expect(shouldShowStartupLoading(state, true)).assertFalse();
      });
    });

    // ---------- Scroll smoothness script + origin guard ----------

    describe('scrollSmoothness', () => {
      it('scriptIsIdempotentCssOnly', 0, () => {
        const script: string = buildScrollSmoothnessScript();
        expect(script.includes('overscroll-behavior-y:contain')).assertTrue();
        expect(script.includes('-webkit-tap-highlight-color:transparent')).assertTrue();
        expect(script.includes('__muse_scroll_opt')).assertTrue();
        expect(script.includes(SCROLL_SMOOTHNESS_STYLE_ID)).assertTrue();
        // Repeated onPageEnd injections must hit the getElementById guard
        // instead of appending a second style node.
        expect(script.includes('getElementById')).assertTrue();
        expect(script.includes('appendChild')).assertTrue();
        expect(script.includes('<script')).assertFalse();
      });

      it('styleIdIsStableForIdempotency', 0, () => {
        expect(SCROLL_SMOOTHNESS_STYLE_ID).assertEqual('__muse_scroll_opt');
      });

      it('acceptsMuseHttpsOriginsOnly', 0, () => {
        expect(isMuseOrigin('https://muse.ai')).assertTrue();
        expect(isMuseOrigin('https://www.muse.ai/chat?x=1')).assertTrue();
        expect(isMuseOrigin('https://app.muse.ai/feed')).assertTrue();
        expect(isMuseOrigin('https://auth.muse.ai/sso/callback')).assertTrue();
        expect(isMuseOrigin('  https://APP.MUSE.AI/path  ')).assertTrue();
        expect(isMuseOrigin('https://muse.ai:443/')).assertTrue();
      });

      it('rejectsLookalikesAndNonHttps', 0, () => {
        expect(isMuseOrigin('http://muse.ai')).assertFalse();
        expect(isMuseOrigin('https://evil.com')).assertFalse();
        expect(isMuseOrigin('https://muse.ai.evil.com')).assertFalse();
        expect(isMuseOrigin('https://notmuse.ai')).assertFalse();
        expect(isMuseOrigin('https://user@muse.ai')).assertFalse();
        expect(isMuseOrigin('https://muse.ai:443.evil.com')).assertFalse();
        expect(isMuseOrigin('https://muse.ai:')).assertFalse();
        expect(isMuseOrigin('')).assertFalse();
        expect(isMuseOrigin('javascript:alert(1)')).assertFalse();
        expect(isMuseOrigin('resource://rawfile/fp_selftest.html')).assertFalse();
      });
    });

    // ---------- Origin prewarm targets + debounce ----------

    describe('originPrewarm', () => {
      it('targetsBothMuseOriginsWithBoundedSockets', 0, () => {
        expect(MUSE_PREWARM_TARGETS.length).assertEqual(2);
        expect(MUSE_PREWARM_TARGETS[0].url).assertEqual('https://muse.ai');
        expect(MUSE_PREWARM_TARGETS[0].sockets).assertEqual(4);
        expect(MUSE_PREWARM_TARGETS[1].url).assertEqual('https://auth.muse.ai');
        expect(MUSE_PREWARM_TARGETS[1].sockets).assertEqual(2);
      });

      it('debouncePredicateRespectsWindowAndClockSkew', 0, () => {
        expect(shouldPrewarm(1000, 0)).assertTrue();
        expect(shouldPrewarm(1000 + PREWARM_DEBOUNCE_MS - 1, 1000)).assertFalse();
        expect(shouldPrewarm(1000 + PREWARM_DEBOUNCE_MS, 1000)).assertTrue();
        // Clock moved backwards: allow a re-warm rather than freezing forever.
        expect(shouldPrewarm(500, 1000)).assertTrue();
      });

      it('prewarmMuseOriginsDebouncesRepeatedCalls', 0, () => {
        resetPrewarmDebounce();
        expect(prewarmMuseOrigins(1000)).assertTrue();
        expect(prewarmMuseOrigins(1000 + PREWARM_DEBOUNCE_MS - 1)).assertFalse();
        expect(prewarmMuseOrigins(1000 + PREWARM_DEBOUNCE_MS)).assertTrue();
        resetPrewarmDebounce();
      });
    });

    // ---------- Iteration 31A P0-2: regional CDN post-gate prewarm ----------

    describe('postGateRegionalCdnPrewarm', () => {
      it('preconnectsObservedAshburnIad6HostPostGateOnly', 0, () => {
        // iter30c measured 1,180.5 ms cold TCP+TLS to this exact host.
        expect(FB_REGIONAL_CONTENT_CDN_ORIGIN).assertEqual('https://scontent-iad6-1.xx.fbcdn.net');
        // The canonical post-gate origin list carries the observed regional
        // host alongside the two generic Meta CDNs.
        expect(POST_GATE_PREWARM_ORIGINS.indexOf(FB_REGIONAL_CONTENT_CDN_ORIGIN) >= 0).assertTrue();
        expect(POST_GATE_PREWARM_ORIGINS.indexOf(FB_STATIC_CDN_ORIGIN) >= 0).assertTrue();
        expect(POST_GATE_PREWARM_ORIGINS.indexOf(FB_CONTENT_CDN_ORIGIN) >= 0).assertTrue();
        expect(POST_GATE_PREWARM_ORIGINS.length).assertEqual(6);
        // The pinned five-target table stays intact; iad6 rides the regional
        // table warmed by the SAME post-gate pass.
        expect(POST_GATE_PREWARM_TARGETS.length).assertEqual(5);
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS.length).assertEqual(1);
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS[0].url)
          .assertEqual(FB_REGIONAL_CONTENT_CDN_ORIGIN);
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS[0].sockets >= 1).assertTrue();
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS[0].sockets <= 6).assertTrue();
        // POST-GATE ONLY: the pre-gate warm set never touches a Meta CDN, so
        // the regional host cannot open a direct (unproxied) socket.
        for (let i = 0; i < MUSE_PREWARM_TARGETS.length; i++) {
          expect(MUSE_PREWARM_TARGETS[i].url.includes('fbcdn.net')).assertFalse();
        }
        for (let i = 0; i < POST_GATE_PREWARM_ORIGINS.length; i++) {
          expect(POST_GATE_PREWARM_ORIGINS[i].startsWith('https://')).assertTrue();
        }
      });
    });

    // ---------- Iteration 32C: deferred lean post-gate prewarm ----------

    describe('iter32cDeferredPostGatePrewarm', () => {
      it('defersSecondaryCdnWarmUpAfterTheGateOpenLoad', 0, () => {
        // The old synchronous pass opened 22 sockets at the exact moment the
        // main navigation needed the verified exit (gate open → onPageBegin
        // alone measured 1,863–5,728 ms, median 2,126). 450 ms lets the main
        // HTML document win the freshly verified 2-hop chain first.
        expect(POST_GATE_PREWARM_DEFER_MS).assertEqual(450);
        expect(POST_GATE_PREWARM_DEFER_MS > 0).assertTrue();
      });

      it('runsOnlyWhileTheSameGateOpenEpochIsStillLive', 0, () => {
        // Fail-closed truth table for the deferred timer callback: a closed
        // gate or a superseded gate-open epoch opens ZERO sockets.
        expect(shouldRunDeferredPostGatePrewarm(false, 7, 7)).assertFalse();
        expect(shouldRunDeferredPostGatePrewarm(true, 7, 7)).assertTrue();
        // A close → reopen window allocates a newer epoch, so the stale
        // timer from the previous window must never warm.
        expect(shouldRunDeferredPostGatePrewarm(true, 8, 7)).assertFalse();
        expect(shouldRunDeferredPostGatePrewarm(false, 8, 7)).assertFalse();
        // A timer that fires before any epoch is allocated is stale too:
        // gate open at mount always allocates one first.
        expect(shouldRunDeferredPostGatePrewarm(true, 0, 1)).assertFalse();
      });

      it('keepsLeanHttp2SocketBudgetAcrossEveryPostGateTarget', 0, () => {
        // 22 → 10 simultaneous TLS sockets: HTTP/2 multiplexes 100+ streams
        // over ONE socket, so the lean set still covers every origin.
        expect(postGatePrewarmTotalSockets()).assertEqual(10);
        expect(postGatePrewarmTotalSockets() <= POST_GATE_PREWARM_SOCKET_BUDGET).assertTrue();
        expect(POST_GATE_PREWARM_SOCKET_BUDGET).assertEqual(12);
        expect(POST_GATE_PREWARM_TARGETS[0].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[1].sockets).assertEqual(1);
        expect(POST_GATE_PREWARM_TARGETS[2].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[3].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[4].sockets).assertEqual(1);
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS[0].sockets).assertEqual(2);
        // Every post-gate target stays HTTPS-only, and the pre-gate set
        // still never touches a Meta CDN (no direct-socket path exists).
        for (let i = 0; i < POST_GATE_PREWARM_TARGETS.length; i++) {
          expect(POST_GATE_PREWARM_TARGETS[i].url.startsWith('https://')).assertTrue();
        }
        for (let i = 0; i < MUSE_PREWARM_TARGETS.length; i++) {
          expect(MUSE_PREWARM_TARGETS[i].url.includes('fbcdn.net')).assertFalse();
        }
      });

      it('stillDedupesTheWarmUpPerGateOpenEpoch', 0, () => {
        resetPostGatePrewarmEpoch();
        const epoch: number = beginPostGatePrewarmEpoch();
        expect(prewarmPostGateOrigins(epoch, 1000)).assertTrue();
        // The controller attach re-anchors the deferred timer to the first
        // load; when it fires for the SAME window, epoch dedupe keeps
        // prepareForPageLoad from running a second time.
        expect(prewarmPostGateOrigins(epoch, 1450)).assertFalse();
        // A new gate-open window warms again exactly once.
        const nextEpoch: number = beginPostGatePrewarmEpoch();
        expect(prewarmPostGateOrigins(nextEpoch, 2000)).assertTrue();
        expect(prewarmPostGateOrigins(nextEpoch, 2001)).assertFalse();
        resetPostGatePrewarmEpoch();
      });
    });

    // ---------- Icon preconnect + broken-icon single retry (Iteration 12C),
    // ---------- Variant B zero-write icon path (Iteration 40A) ----------

    describe('iconBoostScript', () => {
      it('preconnectsBothMetaCdnOriginsAfterLoad', 0, () => {
        expect(CDN_PRECONNECT_DELAY_MS).assertEqual(1000);
        expect(ICON_BOOST_JS.includes(FB_STATIC_CDN_ORIGIN)).assertTrue();
        expect(ICON_BOOST_JS.includes(FB_CONTENT_CDN_ORIGIN)).assertTrue();
        expect(ICON_BOOST_JS.includes('rel="preconnect"')).assertTrue();
        expect(ICON_BOOST_JS.includes('crossOrigin="anonymous"')).assertTrue();
        // Existing page-level preconnect hints are detected, never duplicated.
        expect(ICON_BOOST_JS.includes('querySelectorAll')).assertTrue();
        expect(ICON_BOOST_JS.includes('appendChild')).assertTrue();
        // Iteration 40A: iter38a §2.2 measured ZERO static/scontent requests
        // needed for first paint, so both hints wait for load + 1000 ms.
        expect(ICON_BOOST_JS.includes(
          'setTimeout(armCdnPreconnect,CDN_PRECONNECT_DELAY_MS);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'window.addEventListener("load",scheduleCdnPreconnect,{once:true})')).assertTrue();
      });

      it('retriesBrokenImagesExactlyOnce', 0, () => {
        // An icon that lost the race with proxy startup is complete with a
        // zero natural width — exactly the broken-image signature.
        expect(ICON_BOOST_JS.includes('naturalWidth!==0')).assertTrue();
        expect(ICON_BOOST_JS.includes('img.dataset.' + ICON_RETRY_DATASET_KEY)).assertTrue();
        // The one retry clears and re-sets src (cache-safe reload).
        expect(ICON_BOOST_JS.includes('img.src="";img.src=absolute;')).assertTrue();
        // Late failures (sub-views mounted after load) are caught too.
        expect(ICON_BOOST_JS.includes('addEventListener("error",onResourceError,true)')).assertTrue();
      });

      it('scanRunsAfterLoadPlusFixedDelay', 0, () => {
        expect(ICON_BOOST_JS.includes('addEventListener("load",afterLoad,{once:true})')).assertTrue();
        expect(ICON_BOOST_JS.includes(',' + ICON_RETRY_SCAN_DELAY_MS.toString() + ');')).assertTrue();
        expect(ICON_RETRY_SCAN_DELAY_MS).assertEqual(1500);
      });

      it('hintsAsyncDecodingWithoutLayoutMutation', 0, () => {
        expect(ICON_BOOST_JS.includes('img.decoding="async"')).assertTrue();
        expect(ICON_BOOST_JS.includes('getBoundingClientRect')).assertTrue();
        // Passive for page-owned nodes: the ONLY style writes are on the
        // detached glyph clones / overlay (never svg["style"] or data-*).
        expect(ICON_BOOST_JS.includes('svg["style"]')).assertFalse();
        expect(ICON_BOOST_JS.includes('["style"].display')).assertFalse();
        expect(ICON_BOOST_JS.includes('.click(')).assertFalse();
        // The ONE fetch call site is the bounded same-origin Next chunk
        // prewarm (Iteration 31A P0-3); the icon retry never re-requests.
        const fetchAt: number = ICON_BOOST_JS.indexOf('fetch(');
        expect(fetchAt >= 0).assertTrue();
        expect(ICON_BOOST_JS.indexOf('fetch(', fetchAt + 1)).assertEqual(-1);
        expect(ICON_BOOST_JS.includes('XMLHttpRequest')).assertFalse();
      });

      it('isIdempotentAndMuseOriginScoped', 0, () => {
        expect(ICON_BOOST_JS.includes('window.' + ICON_BOOST_WINDOW_FLAG)).assertTrue();
        // IIFE hostname guard: fp_selftest.html / third-party SSO never match.
        expect(ICON_BOOST_JS.includes('(^|\\.)muse\\.ai$')).assertTrue();
        expect(ICON_BOOST_WINDOW_FLAG).assertEqual('__museIconBoost');
        expect(ICON_RETRY_DATASET_KEY).assertEqual('__museRetried');
      });

      it('isRegisteredWithMuseOnlyScriptRules', 0, () => {
        const scripts: Array<ScriptItem> = buildDefaultEnhancementScripts();
        let iconScriptFound: boolean = false;
        for (let i = 0; i < scripts.length; i++) {
          // NEVER inject any enhancement script on '*' again.
          expect(scripts[i].scriptRules.indexOf('*')).assertEqual(-1);
          if (scripts[i].script === ICON_BOOST_JS) {
            iconScriptFound = true;
            expect(scripts[i].scriptRules.length).assertEqual(2);
            expect(scripts[i].scriptRules[0]).assertEqual('https://muse.ai');
            expect(scripts[i].scriptRules[1]).assertEqual('https://*.muse.ai');
          }
        }
        expect(iconScriptFound).assertTrue();
      });

      it('retiresEveryForcedReflowRepairPass', 0, () => {
        // Iteration 40A: the 19A/24D/26D/27B/31A repair grid is gone.
        expect(ICON_BOOST_JS.includes('runSvgNudge')).assertFalse();
        expect(ICON_BOOST_JS.includes('nudgeComplexSvgs')).assertFalse();
        expect(ICON_BOOST_JS.includes('inspectSvgPaths')).assertFalse();
        expect(ICON_BOOST_JS.includes('applySvgFilterTo')).assertFalse();
        expect(ICON_BOOST_JS.includes('routeGen')).assertFalse();
        expect(ICON_BOOST_JS.includes('clickGen')).assertFalse();
        expect(ICON_BOOST_JS.includes('dirtySvgs')).assertFalse();
        expect(ICON_BOOST_JS.includes('coldLoadDone')).assertFalse();
        expect(ICON_BOOST_JS.includes('routeSawSvgChange')).assertFalse();
        // Iteration 46A: no page-node display reset survives; the only
        // offsetHeight reads are the private overlay record and the
        // laser-scoped reset on freshly replaced bottom-<nav> <svg> nodes.
        expect(ICON_BOOST_JS.includes('["style"].display="none"')).assertFalse();
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetHeight;d.style.display="block";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'svg.style.display="none";void svg.offsetHeight;svg.style.display="";'))
          .assertTrue();
        const firstRead: number = ICON_BOOST_JS.indexOf('offsetHeight');
        const lastRead: number = ICON_BOOST_JS.lastIndexOf('offsetHeight');
        expect(firstRead >= 0).assertTrue();
        expect(lastRead > firstRead).assertTrue();
        expect(ICON_BOOST_JS.substring(firstRead + 11, lastRead)
          .includes('offsetHeight')).assertFalse();
        // The perf probe still receives clean numeric counters.
        expect(ICON_BOOST_JS.includes('window.__museSvgNudgedCount=0;')).assertTrue();
      });

      it('hidesHoldAndStaysArmedOnViewportHeightResize', 0, () => {
        // Iteration 42A: the >= 40 px IME/orientation/viewport-meta gate hides
        // the overlay, drops the now-stale snapshot, and STAYS ARMED so the
        // next sighting re-snapshots at the new viewport. It never disarms.
        expect(ICON_BOOST_JS.includes(
          'window.addEventListener("resize",onResize,{passive:true})')).assertTrue();
        expect(SVG_RESIZE_MIN_DELTA_PX).assertEqual(40);
        expect(ICON_BOOST_JS.includes(
          'if(Math.abs(h-rh)<' + SVG_RESIZE_MIN_DELTA_PX.toString() + '){return;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('rh=h;hideOverlay();shots=null;')).assertTrue();
        expect(ICON_BOOST_JS.includes('rh=h;release();')).assertFalse();
        expect(ICON_BOOST_JS.includes('runSvgNudge')).assertFalse();
      });

      it('resetsOnlyReplacedBottomNavSvgsAndHoldsImgBitmaps', 0, () => {
        // Iteration 46A: the in-place hydration replacement (n === 6, all 6
        // still mounted) gets ONE batched rAF reset strictly on the replaced
        // bottom-<nav> <svg> nodes, and the continuity layer holds pre-decoded
        // <img> data-URL bitmaps instead of inline SVG clones.
        expect(NAV_SVG_MIN_PATH_LENGTH).assertEqual(80);
        expect(ICON_BOOST_JS.includes('var NPMIN=' + NAV_SVG_MIN_PATH_LENGTH.toString() + ';'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('svg.__museNavSvgFixed=1;')).assertTrue();
        expect(ICON_BOOST_JS.includes('svg.__museNavSvgReset=1;')).assertTrue();
        expect(ICON_BOOST_JS.includes('nraf=requestAnimationFrame(flushNavQueue);')).assertTrue();
        expect(ICON_BOOST_JS.includes('var withinNav=function(el,nav){try{')).assertTrue();
        // Never a data-* attribute write on a live nav node.
        expect(ICON_BOOST_JS.includes('setAttribute("data-')).assertFalse();
        expect(ICON_BOOST_JS.includes('svg.dataset')).assertFalse();
        // <img> data-URL bitmaps with an inline-clone fallback.
        expect(ICON_BOOST_JS.includes(
          'img.src="data:image/svg+xml;charset=utf-8,"+encodeURIComponent(xml);'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('typeof XMLSerializer!=="function"')).assertTrue();
        expect(ICON_BOOST_JS.includes('out.push({n:img||c,l:sh.l,t:sh.t,w:sh.w,h:sh.h});'))
          .assertTrue();
      });
    });

    // ---------- Iteration 31A P0-1/P0-2/P0-3 in-page speedups (retained) ----------

    describe('iter31aIconBoostSpeedups', () => {
      it('idleSchedulesChunkPrewarmOnly', 0, () => {
        expect(SVG_NUDGE_IDLE_TIMEOUT_MS).assertEqual(500);
        expect(ICON_BOOST_JS.includes('var scheduleIdle=function(fn,timeoutMs)')).assertTrue();
        expect(ICON_BOOST_JS.includes('window.requestIdleCallback')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'window.requestIdleCallback(fn,{timeout:timeoutMs||' +
            SVG_NUDGE_IDLE_TIMEOUT_MS.toString() + '});')).assertTrue();
        // rAF fallback for engines without requestIdleCallback.
        expect(ICON_BOOST_JS.includes('requestAnimationFrame(fn)')).assertTrue();
        expect(ICON_BOOST_JS.includes('scheduleIdle(prewarmNextChunks,2000)')).assertTrue();
        // No SVG repair pass rides the idle scheduler any more.
        expect(ICON_BOOST_JS.includes('scheduleIdle(function(){runSvgNudge')).assertFalse();
      });

      it('retiredTheRouteAndClickRepairSchedulers', 0, () => {
        expect(ICON_BOOST_JS.includes('scheduleRouteNudge')).assertFalse();
        expect(ICON_BOOST_JS.includes('scheduleClickNudge')).assertFalse();
        expect(ICON_BOOST_JS.includes('markSvgDirty')).assertFalse();
        expect(ICON_BOOST_JS.includes('clearAll(routeTimers);')).assertFalse();
        expect(ICON_BOOST_JS.includes('clearAll(clickTimers);')).assertFalse();
      });

      it('retiredTheDirtySetColdLoadScanner', 0, () => {
        expect(ICON_BOOST_JS.includes(
          'var dirtySvgs=[];var dirtyOverflow=false;var coldLoadDone=false;')).assertFalse();
        expect(ICON_BOOST_JS.includes('svgs=dirtySvgs;dirtySvgs=[];dirtyPass=true;'))
          .assertFalse();
        expect(ICON_BOOST_JS.includes('runSvgNudge(true);coldLoadDone=true;')).assertFalse();
        // Cold-start sampling publishes the numeric total instead.
        expect(ICON_BOOST_JS.includes('__museSvgTotal')).assertTrue();
      });

      it('learnsRegionalFbcdnHostsWithStrictValidation', 0, () => {
        expect(FB_LEARNED_PRENCONNECT_MAX).assertEqual(4);
        expect(ICON_BOOST_JS.includes('PerformanceObserver')).assertTrue();
        expect(ICON_BOOST_JS.includes('observe({type:"resource",buffered:true})')).assertTrue();
        // The mandated strict origin shape, applied to a credential-free
        // capture (no path, query, port or userinfo can slip through).
        expect(ICON_BOOST_JS.includes('/^https:\\/\\/[a-z0-9.-]+\\.fbcdn\\.net$/i')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(origin.indexOf("https://scontent-")!==0){return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('addPreconnect(origin);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(learnedCount>=' + FB_LEARNED_PRENCONNECT_MAX.toString() + '){return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('mediaObserver.disconnect()')).assertTrue();
        // Iteration 40A: the learner is deferred — it starts inside the
        // armCdnPreconnect pass (load + 1000 ms), never pre-FCP.
        const armStart: number = ICON_BOOST_JS.indexOf('var armCdnPreconnect=');
        const observeAt: number = ICON_BOOST_JS.indexOf('observe({type:"resource",buffered:true})');
        expect(armStart >= 0).assertTrue();
        expect(observeAt > armStart).assertTrue();
      });

      it('boundsIdleNextChunkPrewarm', 0, () => {
        expect(NEXT_CHUNK_PREWARM_DELAY_MS).assertEqual(2500);
        expect(NEXT_CHUNK_PREWARM_MAX).assertEqual(4);
        expect(NEXT_CHUNK_PREWARM_STAGGER_MS).assertEqual(150);
        expect(ICON_BOOST_JS.includes('var chunkPrewarmStarted=false;')).assertTrue();
        expect(ICON_BOOST_JS.includes('/_next/static/chunks/')).assertTrue();
        expect(ICON_BOOST_JS.includes('document.scripts')).assertTrue();
        expect(ICON_BOOST_JS.includes('__NEXT_DATA__')).assertTrue();
        expect(ICON_BOOST_JS.includes('self.__next_f')).assertTrue();
        // Strict same-origin .js path + low-priority same-origin fetch.
        // Iteration 49D: nested App Router chunk subpaths are allowed; each
        // segment stays charset-restricted and `.`/`..` traversal is rejected.
        expect(ICON_BOOST_JS.includes(
          'var chunkPath=/^\\/_next\\/static\\/chunks\\/(?:[A-Za-z0-9._~-]+\\/)*[A-Za-z0-9._~-]+\\.js$/;')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'fetch(url,{priority:"low",credentials:"same-origin"})')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'urls.length>=' + NEXT_CHUNK_PREWARM_MAX.toString())).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'w*' + NEXT_CHUNK_PREWARM_STAGGER_MS.toString())).assertTrue();
        // ONE idle pass per document; hidden documents never warm; the host
        // must still be muse.ai.
        expect(ICON_BOOST_JS.includes('scheduleIdle(prewarmNextChunks,2000)')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(document.hidden){return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(chunkPrewarmStarted){return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('(^|\\.)muse\\.ai$')).assertTrue();
      });
    });

    // ---------- Iteration 33B: document-start CSS SVG raster shield ----------

    describe('iter33bSvgRasterShield', () => {
      it('exportsStableStyleIdAndEmbedsIt', 0, () => {
        expect(SVG_SAFE_RASTER_STYLE_ID).assertEqual('__museSvgSafeRaster');
        expect(ICON_BOOST_JS.includes(SVG_SAFE_RASTER_STYLE_ID)).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'var SVG_STYLE_ID="' + SVG_SAFE_RASTER_STYLE_ID + '";')).assertTrue();
      });

      it('injectsTheExactLowSpecificityRuleWithoutImportant', 0, () => {
        expect(ICON_BOOST_JS.includes('var SVG_RASTER_CSS="svg{filter:opacity(0.999);}";'))
          .assertTrue();
        // Specificity (0,0,1) and NO !important: a page-authored class rule
        // or inline style="filter:…" still overrides the shield.
        expect(ICON_BOOST_JS.includes('svg{filter:opacity(0.999);}')).assertTrue();
        const shieldStart: number = ICON_BOOST_JS.indexOf('var SVG_RASTER_CSS=');
        const shieldEnd: number = ICON_BOOST_JS.indexOf('var ensureSvgRasterStyle=');
        expect(shieldStart >= 0).assertTrue();
        expect(shieldEnd > shieldStart).assertTrue();
        expect(ICON_BOOST_JS.substring(shieldStart, shieldEnd).includes('!important'))
          .assertFalse();
      });

      it('runsAtDocumentStartAfterTheMuseHostGuard', 0, () => {
        // Right after the muse.ai hostname guard (non-Muse documents such as
        // fp_selftest.html never receive the sheet) and BEFORE the preconnect
        // hints / continuity machinery.
        const hostGuard: number = ICON_BOOST_JS.indexOf(
          'if(!/(^|\\.)muse\\.ai$/.test(host))');
        const ensureDef: number = ICON_BOOST_JS.indexOf('var ensureSvgRasterStyle=');
        const firstEnsure: number = ICON_BOOST_JS.indexOf('ensureSvgRasterStyle();');
        const preconnect: number = ICON_BOOST_JS.indexOf('var addPreconnect=');
        expect(hostGuard >= 0).assertTrue();
        expect(ensureDef > hostGuard).assertTrue();
        expect(firstEnsure > ensureDef).assertTrue();
        expect(preconnect > firstEnsure).assertTrue();
        // Appended to documentElement (outside Next.js' reconciled <head> /
        // <body> trees), with document.head as the fallback root.
        expect(ICON_BOOST_JS.includes(
          'var root=document.documentElement||document.head;')).assertTrue();
      });

      it('isIdempotentAndGuardedByHeadHtmlChildList', 0, () => {
        // getElementById guard: repeated document-start / DCL / guard calls
        // never append a second <style>.
        expect(ICON_BOOST_JS.includes(
          'if(document.getElementById&&document.getElementById(SVG_STYLE_ID)){return;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('style.id=SVG_STYLE_ID;')).assertTrue();
        expect(ICON_BOOST_JS.includes('style.textContent=SVG_RASTER_CSS;')).assertTrue();
        expect(ICON_BOOST_JS.includes('root.appendChild(style);')).assertTrue();
        // Re-ensured on DOMContentLoaded (hydration may reconcile <head>).
        expect(ICON_BOOST_JS.includes(
          'document.addEventListener("DOMContentLoaded",ensureSvgRasterStyle,{once:true});'))
          .assertTrue();
        // Iteration 40A: lightweight direct-childList guard on <head>/<html>
        // re-appends the sheet if hydration removes it (O(1) per callback,
        // no subtree, no attributes, no characterData).
        expect(ICON_BOOST_JS.includes(
          'guardStyleRoot(document.head);guardStyleRoot(document.documentElement);'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('guard.observe(root,{childList:true});')).assertTrue();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
      });
    });

    // ---------- Iteration 40A: zero-blink nav glyph continuity ----------

    describe('iter40aNavGlyphHold', () => {
      it('exportsTheContinuityContract', 0, () => {
        expect(NAV_GLYPH_HOLD_OVERLAY_ID).assertEqual('__museNavGlyphHold');
        expect(NAV_GLYPH_HOLD_MAX_MS).assertEqual(3500);
        expect(NAV_GLYPH_HOLD_ARM_WINDOW_MS).assertEqual(20000);
        expect(NAV_GLYPH_HOLD_MIN_ICONS).assertEqual(5);
        expect(NAV_GLYPH_MIN_ICON_PX).assertEqual(12);
        expect(CDN_PRECONNECT_DELAY_MS).assertEqual(1000);
        expect(ICON_BOOST_JS.includes('var HOLD_ID="' + NAV_GLYPH_HOLD_OVERLAY_ID + '";'))
          .assertTrue();
      });

      it('mountsOneNonInteractiveOverlayAtSavedPixels', 0, () => {
        // Iteration 44A: ANY live drop below the saved clone count (partial
        // 6 -> 2 included) mounts only the missing slots.
        expect(ICON_BOOST_JS.includes(
          'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}')).assertTrue();
        expect(ICON_BOOST_JS.includes('var mountMissing=function(liveIcons)')).assertTrue();
        // A saved slot is covered only by a live icon near its center.
        expect(ICON_BOOST_JS.includes('lim=Math.max(shot.w,shot.h)*0.75')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(Math.sqrt(dx*dx+dy*dy)<=lim){covered=true;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(!covered){missing.push(shot);sel.push(i);}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('d.setAttribute("aria-hidden","true");')).assertTrue();
        // Iteration 42A: explicit 100vw/100vh, NO `contain: strict`.
        expect(ICON_BOOST_JS.includes(
          'st.position="fixed";st.left="0";st.top="0";')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'st.width="100vw";st.height="100vh";')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'st.pointerEvents="none";st.zIndex="2147483646";st.overflow="hidden";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('contain="strict"')).assertFalse();
        expect(ICON_BOOST_JS.includes('g.style.left=sh.l+"px";g.style.top=sh.t+"px";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.width=sh.w+"px";g.style.height=sh.h+"px";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('document.documentElement||document.body')).assertTrue();
        // Iteration 44A: private safe-raster filter on each clone + ONE
        // forced display-list record on our own container only.
        expect(ICON_BOOST_JS.includes('g.style.filter="opacity(0.999)";')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetHeight;d.style.display="block";'))
          .assertTrue();
        // Live-proof mount counter (numeric only).
        expect(ICON_BOOST_JS.includes(NAV_HOLD_MOUNTS_WINDOW_KEY + ')||0)+1;'))
          .assertTrue();
      });

      it('clonesSvgsWithPrefixRewrittenIdsAndHandlersStripped', 0, () => {
        expect(ICON_BOOST_JS.includes(
          'var c=s.cloneNode(true);clean(c);copyPaint(s,c);prefixIds(c,i);'))
          .assertTrue();
        // Iteration 44A: ids are NOT deleted; they are uniquely prefixed and
        // every url(#id)/href="#id" reference is rewritten to match.
        expect(ICON_BOOST_JS.includes('n.removeAttribute("id")')).assertFalse();
        expect(ICON_BOOST_JS.includes('var MGHP="__mgh_";')).assertTrue();
        expect(ICON_BOOST_JS.includes('var prefixIds=function(root,idx)')).assertTrue();
        expect(ICON_BOOST_JS.includes('nodes[i].setAttribute("id",pre+old);')).assertTrue();
        expect(ICON_BOOST_JS.includes('var rewriteRef=function(el,oldId,pre)')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          '["clip-path","mask","fill","stroke","filter","style"]')).assertTrue();
        expect(ICON_BOOST_JS.includes('"url(#"+oldId+")"')).assertTrue();
        expect(ICON_BOOST_JS.includes('["href","xlink:href"]')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(/^on/i.test(')).assertTrue();
        // Computed paint is copied onto the svg AND each vector child, but
        // never onto <defs>/<mask>/<clipPath>/<pattern>/<symbol> descendants.
        expect(ICON_BOOST_JS.includes(
          'VEC="path,circle,rect,line,polyline,polygon"')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'DEFTAGS="defs,mask,clippath,pattern,symbol"')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(inDefs(ok[k],src)||inDefs(dk[k],dst)){continue;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('dst.style.color=cs.color;')).assertTrue();
        expect(ICON_BOOST_JS.includes('dk[k].style.fill=ocs.fill;')).assertTrue();
        expect(ICON_BOOST_JS.includes('dk[k].style.fillRule=ocs.fillRule;')).assertTrue();
        // Computed url(#...) paint is never copied onto the clone (it would
        // re-introduce the live id after prefixIds rewrote it).
        expect(ICON_BOOST_JS.includes(
          'if(ocs.fill&&String(ocs.fill).indexOf("url(")<0)')).assertTrue();
        // The live page is never mutated: no dataset/style writes on svgs.
        expect(ICON_BOOST_JS.includes('svg.dataset')).assertFalse();
        expect(ICON_BOOST_JS.includes('svg["style"]')).assertFalse();
      });

      it('snapshotsAtFiveVisibleIconsAndMountsOnCollapse', 0, () => {
        expect(ICON_BOOST_JS.includes(
          'if(icons.length>=HMIN&&(!best||icons.length>best.length))')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(!ir||ir.width<GMIN||ir.height<GMIN)')).assertTrue();
        expect(ICON_BOOST_JS.includes('nr.top>vh*0.55&&nr.width>vw*0.65')).assertTrue();
        // CSS-hidden and half-faded icons count as collapsed.
        expect(ICON_BOOST_JS.includes(
          'cs.visibility==="hidden"||cs.opacity==="0"')).assertTrue();
        expect(ICON_BOOST_JS.includes('cs.display==="none"')).assertTrue();
        expect(ICON_BOOST_JS.includes('Number(cs.opacity)<0.5')).assertTrue();
        // Live icons return: HIDE the overlay IMMEDIATELY (before any
        // snapshot work) but stay armed for the next collapse.
        expect(ICON_BOOST_JS.includes('if(ov){hideOverlay();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(ov){release();return;}')).assertFalse();
      });

      it('neverReclonesOnHydrationChurnAfterTheFirstSnapshot', 0, () => {
        // Only the four one-shot prime() samples may refresh the snapshot;
        // observer batches reuse the stored clone set.
        expect(ICON_BOOST_JS.includes('var checkHold=function(refresh)')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(shots===null||refresh===true){')).assertTrue();
        expect(ICON_BOOST_JS.includes('var s=snap(ic);')).assertTrue();
        expect(ICON_BOOST_JS.includes('checkHold(true);')).assertTrue();
        // Our own overlay insert/remove never re-enters checkHold.
        expect(ICON_BOOST_JS.includes('if(an&&an.nodeType===1&&an!==ov)')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(rn&&rn.nodeType===1&&rn!==ov)')).assertTrue();
      });

      it('separatesHideOverlayFromDisarmForMultiCycleCoverage', 0, () => {
        // Per-mount failsafe hides the layer but does NOT disarm.
        expect(ICON_BOOST_JS.includes('ft=setTimeout(hideOverlay,HMAX);')).assertTrue();
        // Only the 20 s arm deadline / hidden transition disarms.
        expect(ICON_BOOST_JS.includes('wt=setTimeout(disarm,HWIN);')).assertTrue();
        // A >= 40 px viewport change clears stale rects and stays armed.
        expect(ICON_BOOST_JS.includes('rh=h;hideOverlay();shots=null;')).assertTrue();
        expect(ICON_BOOST_JS.includes('rh=h;release();')).assertFalse();
        expect(ICON_BOOST_JS.includes(
          'document.addEventListener("visibilitychange",function(){try{' +
            'if(document.hidden&&armed){disarm();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(document.hidden){disarm();return;}')).assertTrue();
        // Permanent disarm also disconnects the observer.
        expect(ICON_BOOST_JS.includes('if(mo){try{mo.disconnect();}catch(e){}mo=null;}'))
          .assertTrue();
      });

      it('publishesNumericLiveProofCounters', 0, () => {
        expect(NAV_HOLD_SHOTS_WINDOW_KEY).assertEqual('__museNavHoldShots');
        expect(NAV_HOLD_MOUNTS_WINDOW_KEY).assertEqual('__museNavHoldMounts');
        expect(ICON_BOOST_JS.includes('window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=0;'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=0;'))
          .assertTrue();
        // shots mirrors the stored clone count after every >= HMIN sighting.
        expect(ICON_BOOST_JS.includes(
          'window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=shots?shots.length:0;')).assertTrue();
      });

      it('observerIsChildListOnlyAndColdWindowScoped', 0, () => {
        expect(ICON_BOOST_JS.includes(
          'mo.observe(document.documentElement||document,{childList:true,subtree:true})'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('nodeType===1')).assertTrue();
        expect(ICON_BOOST_JS.includes('attributeFilter')).assertFalse();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
        expect(ICON_BOOST_JS.includes('observe(document.body')).assertFalse();
        expect(ICON_BOOST_JS.includes('addEventListener("scroll"')).assertFalse();
      });
    });

    // ---------- Iteration 49D: injected-JS hot-path optimizations ----------

    describe('iter49dHotPathOptimizations', () => {
      it('foregroundWebSocketFastPathSkipsParseAndCachesSuppression', 0, () => {
        const handlerAt: number = WEB_NOTIFICATION_BRIDGE_JS.indexOf('var handleMessage');
        expect(handlerAt).assertLargerOrEqual(0);
        // ONE visibility snapshot per frame; a visible streaming delta writes
        // nothing and returns before any parse/extract/DOM work.
        const hiddenAt: number =
          WEB_NOTIFICATION_BRIDGE_JS.indexOf('var hidden=document.hidden===true;', handlerAt);
        const parseAt: number =
          WEB_NOTIFICATION_BRIDGE_JS.indexOf('JSON.parse(raw)', handlerAt);
        expect(hiddenAt).assertLargerOrEqual(0);
        expect(hiddenAt < parseAt).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(contentBackground()){bufferDeltaText(raw);}')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'return document.hidden===true||hostForeground===false;')).assertTrue();
        // The suppression probe is computed ONCE, before JSON.parse.
        const fgAt: number =
          WEB_NOTIFICATION_BRIDGE_JS.indexOf('var fg=(!hidden)&&isForeground();', handlerAt);
        expect(fgAt).assertLargerOrEqual(0);
        expect(fgAt < parseAt).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('if(fg){return;}')).assertTrue();
        // The old double probe is gone: visible+foreground returns before
        // parse, and a hidden document never crosses the bridge for it.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'isForeground()&&document.hidden!==true')).assertFalse();
        // Title checks use the same cheap-visibility-first ordering.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(document.hidden!==true&&isForeground()){return;}')).assertTrue();
      });

      it('prewarmNextChunksSupportsNestedAppRouterPaths', 0, () => {
        // The emitted regex must not reject App Router subpaths.
        expect(ICON_BOOST_JS.includes(
          'var chunkPath=/^\\/_next\\/static\\/chunks\\/(?:[A-Za-z0-9._~-]+\\/)*[A-Za-z0-9._~-]+\\.js$/;'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'var chunkTraversal=/(^|\\/)\\.\\.?(\\/|$)/;')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(chunkTraversal.test(path)){return;}')).assertTrue();
        // Behavioural mirror of the emitted regexes.
        const chunkPath: RegExp =
          new RegExp('^/_next/static/chunks/(?:[A-Za-z0-9._~-]+/)*[A-Za-z0-9._~-]+\\.js$');
        const traversal: RegExp = new RegExp('(^|/)\\.\\.?(/|$)');
        const accepts: (p: string) => boolean = (p: string): boolean => {
          return chunkPath.test(p) && !traversal.test(p);
        };
        // Classic flat chunk + nested App Router route chunks both match.
        expect(accepts('/_next/static/chunks/webpack-abc123.js')).assertTrue();
        expect(accepts('/_next/static/chunks/app/feed/page-abc123.js')).assertTrue();
        expect(accepts('/_next/static/chunks/pages/settings/page-def.js')).assertTrue();
        // Traversal / malformed segments are rejected.
        expect(traversal.test('/_next/static/chunks/../../evil.js')).assertTrue();
        expect(traversal.test('/_next/static/chunks/a/../evil.js')).assertTrue();
        expect(accepts('/_next/static/chunks/../evil.js')).assertFalse();
        expect(accepts('/_next/static/chunks/a/../evil.js')).assertFalse();
        expect(chunkPath.test('/_next/static/chunks/a//b.js')).assertFalse();
        expect(chunkPath.test('/_next/static/chunks/app/feed/page.js?x=1')).assertFalse();
      });

      it('nonNavMutationBatchesCoalesceWithoutDelayingNavCollapse', 0, () => {
        expect(NAV_HOLD_NONNAV_COALESCE_MS).assertEqual(120);
        // Cheap nav/svg gate scoped to the added/removed subtree.
        expect(ICON_BOOST_JS.includes('var navProbe=function(node,fromNav){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(node.querySelector){return !!node.querySelector("nav");}')).assertTrue();
        expect(ICON_BOOST_JS.includes('owner.closest("dialog,[role=dialog]")')).assertTrue();
        expect(ICON_BOOST_JS.includes('var scheduleHoldCheck=function(){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'holdTimer=setTimeout(function(){holdTimer=0;checkHold();},' +
            NAV_HOLD_NONNAV_COALESCE_MS.toString() + ');')).assertTrue();
        // Nav/svg churn takes the synchronous path (zero-delay blink cover);
        // ordinary content churn is coalesced into ONE trailing check.
        expect(ICON_BOOST_JS.includes(
          'if(strong){if(holdTimer){clearTimeout(holdTimer);holdTimer=0;}checkHold();}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('else{scheduleHoldCheck();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(navProbe(an,fromNav)){')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(navProbe(rn,fromNav)){strong=true;')).assertTrue();
        // The 46A nav scan is still gated on a real bottom nav, and the
        // overlay-only forced record + laser-scoped nav reset are unchanged.
        expect(ICON_BOOST_JS.includes('if(nav){try{scanNavSvg(an,nav);}catch(e){}}')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetHeight;d.style.display="block";')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'svg.style.display="none";void svg.offsetHeight;svg.style.display="";')).assertTrue();
        // Disarm clears a pending coalesced check.
        expect(ICON_BOOST_JS.includes(
          'if(holdTimer){clearTimeout(holdTimer);holdTimer=0;}')).assertTrue();
      });

      it('cssAndScrollHelpersStayReflowFree', 0, () => {
        // HOVER_FIX_JS is pure injected CSS: no layout read, no universal
        // selector, no click/touch handler near the tap path.
        expect(HOVER_FIX_JS.includes('*{')).assertFalse();
        expect(HOVER_FIX_JS.includes('getBoundingClientRect')).assertFalse();
        expect(HOVER_FIX_JS.includes('getComputedStyle')).assertFalse();
        expect(HOVER_FIX_JS.includes('touchstart')).assertFalse();
        expect(HOVER_FIX_JS.includes('touchend')).assertFalse();
        // SCROLL_PERF patches addEventListener ONCE and never reads layout.
        expect(SCROLL_PERF_JS.includes('if(proto.__musePassivePatch){return;}')).assertTrue();
        expect(SCROLL_PERF_JS.includes('passive:true')).assertTrue();
        expect(SCROLL_PERF_JS.includes(
          'type==="touchstart"||type==="touchmove"||type==="wheel"')).assertTrue();
        expect(SCROLL_PERF_JS.includes('passiveTypes')).assertFalse();
        expect(SCROLL_PERF_JS.includes('getBoundingClientRect')).assertFalse();
        expect(SCROLL_PERF_JS.includes('getComputedStyle')).assertFalse();
        expect(SCROLL_PERF_JS.includes('offsetHeight')).assertFalse();
        expect(SCROLL_PERF_JS.includes('*{')).assertFalse();
      });
    });

    // ---------- Iteration 50: proactive hydration bitmap hold ----------
    // iter49a §A.2–A.7: the residual 7/54 ghost frames are the page-owned
    // #F3F4F6 pill fade, which drops Skia's long-path raster while the DOM
    // keeps n = 6 at opacity 1. The proactive hold mounts the pre-decoded
    // <img> bitmaps over ONLY the long-path slots for the bounded hydration
    // window, with instant nav-tap cancel and in-place rect re-sync.
    describe('iter50HydrationBitmapHold', () => {
      it('pinsTheHydrationHoldTimebounds', 0, () => {
        expect(NAV_HYDRATION_HOLD_AFTER_LOAD_MS).assertEqual(4500);
        expect(NAV_HYDRATION_HOLD_MAX_MS).assertEqual(10000);
        expect(ICON_BOOST_JS.includes('var HLOAD=' +
          NAV_HYDRATION_HOLD_AFTER_LOAD_MS.toString() + ';')).assertTrue();
        expect(ICON_BOOST_JS.includes('var HCAP=' +
          NAV_HYDRATION_HOLD_MAX_MS.toString() + ';')).assertTrue();
        // The hard cap is armed at mount; the post-load timer replaces it
        // only when load + 4,500 ms lands before mount + 10,000 ms.
        expect(ICON_BOOST_JS.includes('ht=setTimeout(endHydrationHold,HCAP);')).assertTrue();
        expect(ICON_BOOST_JS.includes('lt=setTimeout(endHydrationHold,HLOAD);')).assertTrue();
        expect(ICON_BOOST_JS.includes('var cap=hMountedAt+HCAP;')).assertTrue();
        expect(ICON_BOOST_JS.includes('var deadline=Date.now()+HLOAD;')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(deadline>=cap){return;}')).assertTrue();
      });

      it('tagsLongPathShotsAndWarmsTheImageDecode', 0, () => {
        // `snap()` stores the long-path signature on every shot without
        // touching the previously pinned out.push() line.
        expect(ICON_BOOST_JS.includes('out[out.length-1].long=hasLongPath(s);')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(shots[i].long===true){sel.push(i);}')).assertTrue();
        // bitmap() warms img.decode() before the layer can ever mount it.
        expect(ICON_BOOST_JS.includes('if(typeof img.decode==="function")')).assertTrue();
        expect(ICON_BOOST_JS.includes('var dp=img.decode();')).assertTrue();
        expect(ICON_BOOST_JS.includes('typeof dp.catch==="function"')).assertTrue();
        expect(ICON_BOOST_JS.includes('dp.catch(function(){});')).assertTrue();
      });

      it('mountsOnlyLongSlotsAndRepublishesTheMountCounter', 0, () => {
        expect(ICON_BOOST_JS.includes('var mountHydrationHold=function(){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(hydrationHoldActive||hydrationHoldDone){return;}')).assertTrue();
        // Arms at the FIRST snapshot (R1/R3 live proof: the pill fade can
        // begin BEFORE the window `load` event); the load + 4,500 ms release
        // and the 10,000 ms hard cap bound the layer.
        expect(ICON_BOOST_JS.includes('if(document.readyState!=="complete"){return;}'))
          .assertFalse();
        expect(ICON_BOOST_JS.includes(
          'if(document.hidden||!shots||shots.length<HMIN){return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(!sel.length){hydrationHoldDone=true;return;}')).assertTrue();
        expect(ICON_BOOST_JS.includes('root.appendChild(d);ov=d;ovSlots=sel;ovHydration=true;'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=(Number(window.' +
          NAV_HOLD_MOUNTS_WINDOW_KEY + ')||0)+1;')).assertTrue();
        // D10/D14 live proof: an <img> that loads while its ancestor is
        // DETACHED never paints in ArkWeb; every held glyph is a FRESH
        // <img> appended to the CONNECTED overlay BEFORE its src is set.
        expect(ICON_BOOST_JS.includes('if(g&&g.tagName==="IMG"&&g.src){')).assertTrue();
        expect(ICON_BOOST_JS.includes('d.appendChild(gf);' +
          'gf.src=g.src;g=gf;')).assertTrue();
        // mountMissing() gets the same connected-first fresh-img treatment.
        expect(ICON_BOOST_JS.includes(
          'var gf=document.createElement("img");gf.setAttribute("alt","");')).assertTrue();
        // Top-layer promotion + ONE forced display-list record on our own
        // layer via offsetWidth (the two-site offsetHeight pin is intact).
        expect(ICON_BOOST_JS.includes('d.showPopover();')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetWidth;d.style.display="block";'))
          .assertTrue();
        // The hold layer is the same non-interactive, max-z overlay contract.
        expect(ICON_BOOST_JS.includes('st.width="100vw";st.height="100vh";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.zIndex="2147483647";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.background="transparent";')).assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.pointerEvents="none";')).assertTrue();
      });

      it('cancelsInstantlyOnNavPointerdownOrTouchstart', 0, () => {
        expect(ICON_BOOST_JS.includes('var onNavIntent=function(ev){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'document.addEventListener("pointerdown",onNavIntent,{capture:true,passive:true});'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'document.addEventListener("touchstart",onNavIntent,{capture:true,passive:true});'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(nav&&withinNav(ev&&ev.target,nav)){endHydrationHold();}')).assertTrue();
        // Both listeners (and the load re-arm hook) are removed on teardown.
        expect(ICON_BOOST_JS.includes(
          'document.removeEventListener("pointerdown",onNavIntent,true);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'document.removeEventListener("touchstart",onNavIntent,true);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'window.removeEventListener("load",armLoadTimer);')).assertTrue();
      });

      it('resyncsRectsInPlaceDuringPrimeWithoutRemounting', 0, () => {
        // Iter 50 D1 live proof: the DCL+300 snapshot can predate the
        // settled layout (viewport meta + hydration move the fixed nav
        // down by tens of px with NO resize event), so the mounted layer
        // tracks the LIVE icons by horizontal slot index instead.
        expect(ICON_BOOST_JS.includes(
          'var resyncHydrationHold=function(liveIcons){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(liveIcons.length<shots.length){return;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'var idx=hSlots[i],shot=shots[idx],img=hImgs[i],cur=hRects[i];')).assertTrue();
        expect(ICON_BOOST_JS.includes('Math.abs(lr.left-cur.l)>2')).assertTrue();
        expect(ICON_BOOST_JS.includes('Math.abs(lr.top-cur.t)>2')).assertTrue();
        expect(ICON_BOOST_JS.includes('Math.abs(lr.width-cur.w)>2')).assertTrue();
        expect(ICON_BOOST_JS.includes('Math.abs(lr.height-cur.h)>2')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'img.style.left=shot.l+"px";img.style.top=shot.t+"px";')).assertTrue();
        // The mounted geometry is tracked separately from the stored shots
        // and a later mountMissing() takeover uses the same fresh rects.
        expect(ICON_BOOST_JS.includes('hSlots=sel;hImgs=imgs;hRects=rects;')).assertTrue();
        expect(ICON_BOOST_JS.includes('rects.push({l:shot.l,t:shot.t,w:shot.w,h:shot.h});'))
          .assertTrue();
        // Every check keeps the stored shot GEOMETRY in lockstep with the
        // live icons (rect-only sync, zero cloning), so the one-shot primes
        // and a mountMissing() takeover work on the SETTLED nav position.
        expect(ICON_BOOST_JS.includes('if(shots&&ic&&n>=shots.length){')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(Math.abs(gr.left-gs.l)>2')).assertTrue();
        expect(ICON_BOOST_JS.includes('gs.l=gr.left;gs.t=gr.top;gs.w=gr.width;gs.h=gr.height;'))
          .assertTrue();
        // prime() still refreshes the snapshot (fresh geometry) and the
        // recovery branch keeps the mounted layer via the in-place re-sync.
        expect(ICON_BOOST_JS.includes('var s=snap(ic);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'else if(hydrationHoldActive&&ovHydration){resyncHydrationHold(ic);}')).assertTrue();
      });

      it('coexistsWithMountMissingAndTheIter46ARecoveryPath', 0, () => {
        // The original recovery/failsafe contract is untouched for hold-off
        // states and mountMissing() still takes over on a real DOM removal.
        expect(ICON_BOOST_JS.includes('if(ov){hideOverlay();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('ft=setTimeout(hideOverlay,HMAX);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}')).assertTrue();
        // endHydrationHold() removes ONLY its own layer; a mountMissing()
        // overlay is left to its own failsafe.
        expect(ICON_BOOST_JS.includes('if(ovHydration&&ov){hideOverlay();}')).assertTrue();
        // R2/R3 live proof: the transient hydration teardown must not hand
        // over to mountMissing() while the hydration layer is mounted.
        expect(ICON_BOOST_JS.includes('if(hydrationHoldActive&&ovHydration){return;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('ov=null;ovSlots=null;ovHydration=false;')).assertTrue();
        // Permanent disarm also ends the hydration hold.
        expect(ICON_BOOST_JS.includes('endHydrationHold();' +
          'hideOverlay();')).assertTrue();
      });

      it('addsPathLevelNavSvgRecoveryWithoutAttributeFilters', 0, () => {
        // scanNavSvg(): an added vector child walks up to the enclosing
        // bottom-nav <svg> and queues it for the one-shot reset.
        expect(ICON_BOOST_JS.includes('if(VEC.indexOf(nm)>=0){')).assertTrue();
        expect(ICON_BOOST_JS.includes('var vp=node.parentNode;')).assertTrue();
        expect(ICON_BOOST_JS.includes('while(vp&&vp!==nav){')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(!vp.__museNavSvgFixed&&withinNav(vp,nav)&&hasLongPath(vp)){queueNavSvg(vp);}'))
          .assertTrue();
        // navProbe(): a vector node with a <nav> ancestor takes the strong
        // (zero-delay) path so the observer reaches that scan.
        expect(ICON_BOOST_JS.includes(
          'var fromNav=!!(owner&&owner.closest&&owner.closest("nav"));'))
          .assertTrue();
        // The zero-attribute-observation performance contract still holds.
        expect(ICON_BOOST_JS.includes('attributeFilter')).assertFalse();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
      });

      it('keepsExactlyTheTwoOwnedOffsetHeightSites', 0, () => {
        // The hydration hold mounts pre-decoded bitmaps and must NOT add a
        // third forced display-list record (44A overlay + 46A nav reset only).
        const first: number = ICON_BOOST_JS.indexOf('offsetHeight');
        const last: number = ICON_BOOST_JS.lastIndexOf('offsetHeight');
        expect(first >= 0).assertTrue();
        expect(last > first).assertTrue();
        const between: string = ICON_BOOST_JS.substring(first + 11, last);
        expect(between.includes('offsetHeight')).assertFalse();
      });

      it('perfProbePublishesHoldsAndShots', 0, () => {
        expect(WEB_PERF_PROBE_JS.includes('" holds="+holds+" shots="+shots')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes(
          'holds=readCount(window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + ');')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes(
          'shots=readCount(window.' + NAV_HOLD_SHOTS_WINDOW_KEY + ');')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes(
          ' svgs="+svgs+" nudged="+nudged')).assertTrue();
      });
    });

    // ---------- [MUSE_PERF] numeric-only telemetry (Iteration 15A) ----------

    describe('musePerfTelemetry', () => {
      it('acceptsOnlyTheExactNumericShape', 0, () => {
        expect(MUSE_PERF_LOG_PREFIX).assertEqual('[MUSE_PERF] ');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=42 broken=3 fcp=180 lcp=420'))
          .assertEqual('imgs=42 broken=3 fcp=180 lcp=420');
        // Unavailable paint metrics stay numeric (-1), never a string.
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=0 broken=0 fcp=-1 lcp=-1'))
          .assertEqual('imgs=0 broken=0 fcp=-1 lcp=-1');
        // Leading/trailing whitespace from the console bridge is tolerated.
        expect(sanitizeMusePerfLine('  [MUSE_PERF] imgs=1 broken=0 fcp=12 lcp=34  '))
          .assertEqual('imgs=1 broken=0 fcp=12 lcp=34');
        // A trailing newline is trimmed before validation; the forwarded
        // payload itself is always newline-free.
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1\n'))
          .assertEqual('imgs=1 broken=0 fcp=1 lcp=1');
      });

      it('rejectsUrlsTextAndArbitraryStrings', 0, () => {
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 https://muse.ai/chat')).assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 <script>alert(1)</script>')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=one broken=0 fcp=1 lcp=1')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=1 broken=0 fcp=1')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 extra=2'))
          .assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] broken=0 imgs=1 fcp=1 lcp=1')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF]imgs=1 broken=0 fcp=1 lcp=1')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1.5')).assertEqual('');
        expect(sanitizeMusePerfLine('perf load=1 cold fcp=90ms')).assertEqual('');
        expect(sanitizeMusePerfLine('')).assertEqual('');
      });

      it('rejectsLogInjectionAndOversizedSamples', 0, () => {
        // An embedded newline could forge a second log line: refused.
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1\n[MUSE_PERF] imgs=9 broken=9 fcp=9 lcp=9'))
          .assertEqual('');
        // Absurd counters are refused instead of bloating the log.
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1234567890 broken=0 fcp=1 lcp=1')).assertEqual('');
        // The whole line stays bounded (a huge tail is refused before any
        // pattern work, so no unbounded string reaches hilog).
        let oversized: string = '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 ';
        for (let i = 0; i < 10; i++) {
          oversized = oversized + 'padding-padding-padding-';
        }
        expect(oversized.length > 96).assertTrue();
        expect(sanitizeMusePerfLine(oversized)).assertEqual('');
      });

      it('probeScriptIsPassiveAndNumericOnly', 0, () => {
        expect(WEB_PERF_PROBE_DELAY_MS).assertEqual(2500);
        // The report runs AFTER the one-shot broken-icon retry completed.
        expect(WEB_PERF_PROBE_DELAY_MS > ICON_RETRY_SCAN_DELAY_MS).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('[MUSE_PERF] imgs=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('broken=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('fcp=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('lcp=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('largest-contentful-paint')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('buffered:true')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('getEntriesByType("paint")')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('addEventListener("load"')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes(',' + WEB_PERF_PROBE_DELAY_MS.toString() + ');'))
          .assertTrue();
        // Passive only: no DOM mutation, no network, no polling, no prompts.
        expect(WEB_PERF_PROBE_JS.includes('.style')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('appendChild')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('innerHTML')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('fetch(')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('XMLHttpRequest')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('setInterval')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('alert(')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('location.href')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('MutationObserver')).assertFalse();
        // Muse-only guard + per-document idempotency flag.
        expect(WEB_PERF_PROBE_JS.includes('(^|\\.)muse\\.ai$')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('window.' + WEB_PERF_WINDOW_FLAG)).assertTrue();
        expect(WEB_PERF_WINDOW_FLAG).assertEqual('__musePerfProbe');
      });

      it('probeIsDeferredToDocumentEndOnMuseOnlyRules', 0, () => {
        // Iteration 24D: the probe is NOT on the document-start path.
        const startScripts: Array<ScriptItem> = buildDefaultEnhancementScripts();
        for (let i = 0; i < startScripts.length; i++) {
          // NEVER inject any enhancement script on '*' again.
          expect(startScripts[i].scriptRules.indexOf('*')).assertEqual(-1);
          expect(startScripts[i].script === WEB_PERF_PROBE_JS).assertFalse();
        }
        // It is the single document-END script, on the same Muse-only rules.
        const deferred: Array<ScriptItem> = buildDeferredEnhancementScripts();
        expect(deferred.length).assertEqual(1);
        expect(deferred[0].script === WEB_PERF_PROBE_JS).assertTrue();
        expect(deferred[0].scriptRules.indexOf('*')).assertEqual(-1);
        expect(deferred[0].scriptRules.length).assertEqual(2);
        expect(deferred[0].scriptRules[0]).assertEqual('https://muse.ai');
        expect(deferred[0].scriptRules[1]).assertEqual('https://*.muse.ai');
      });
    });

    // ---------- First-screen-paint duration (Iteration 24D) ----------

    describe('firstScreenPaintTelemetry', () => {
      it('computesWholeMillisecondDuration', 0, () => {
        expect(computeFirstScreenPaintMs(1000, 1450)).assertEqual(450);
        expect(computeFirstScreenPaintMs(0, 0)).assertEqual(0);
        expect(computeFirstScreenPaintMs(500, 500)).assertEqual(0);
        expect(computeFirstScreenPaintMs(100.2, 100.9)).assertEqual(1);
      });

      it('rejectsInvalidReversedAndNonFiniteSamples', 0, () => {
        expect(computeFirstScreenPaintMs(-1, 100)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(100, -1)).assertEqual(-1);
        // Reversed samples are invalid: this is also what a microsecond
        // navigationStartTime mixed with a millisecond paint time yields.
        expect(computeFirstScreenPaintMs(1000, 900)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(1200000, 1800)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(Number.NaN, 100)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(100, Number.NaN)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(Number.POSITIVE_INFINITY, 100)).assertEqual(-1);
        expect(computeFirstScreenPaintMs(100, Number.NEGATIVE_INFINITY)).assertEqual(-1);
      });
    });

    // ---------- Instant tap + CSS-only hover fix (Iteration 12D) ----------

    describe('hoverFixScript', () => {
      it('usesInstantTapCssOnInteractiveElements', 0, () => {
        // touch-action:manipulation removes the double-tap-zoom 300 ms delay
        // (0 ms instant tap) and the transparent tap highlight kills the
        // native sticky overlay.
        expect(HOVER_FIX_JS.includes('touch-action:manipulation')).assertTrue();
        expect(HOVER_FIX_JS.includes('-webkit-tap-highlight-color:transparent')).assertTrue();
        // Interactive elements only — never `*`, which would break page-owned
        // canvas/gesture handlers.
        expect(HOVER_FIX_JS.includes(
          'a,button,[role="button"],input,textarea,select,summary,[tabindex]')).assertTrue();
        expect(HOVER_FIX_JS.includes('*{')).assertFalse();
      });

      it('neverWalksHoverChainOrBlocksClicks', 0, () => {
        // Zero JS on touchend: no listener, no O(n) :hover walk, no attribute
        // write and — critically — NO pointer-events:none near the click chain
        // (the old fix swallowed/retargeted synthetic clicks on buttons).
        expect(HOVER_FIX_JS.includes('touchend')).assertFalse();
        expect(HOVER_FIX_JS.includes('touchstart')).assertFalse();
        expect(HOVER_FIX_JS.includes('matches(')).assertFalse();
        expect(HOVER_FIX_JS.includes('pointer-events')).assertFalse();
        expect(HOVER_FIX_JS.includes('data-muse-hover-clear')).assertFalse();
      });

      it('keepsStickyHoverMitigationCssOnly', 0, () => {
        // Any sticky-hover mitigation must live in @media (hover: none) and
        // stay CSS-only (hover transitions snap instead of animating).
        expect(HOVER_FIX_JS.includes('@media (hover:none)')).assertTrue();
        expect(HOVER_FIX_JS.includes('transition-duration:0s!important')).assertTrue();
        expect(HOVER_FIX_JS.includes('transition-delay:0s!important')).assertTrue();
        // Idempotent per document: repeated document-start injections no-op.
        expect(HOVER_FIX_JS.includes('getElementById(STYLE_ID)')).assertTrue();
      });
    });

    // ---------- MuseNotifyBridge ----------

    describe('museNotifyBridge', () => {
      it('legacyNotifyKeepsSignature', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        let seenTitle: string = '';
        let seenBody: string = '';
        let seenTag: string = '';
        bridge.onNotify = (title: string, body: string, tag: string): void => {
          seenTitle = title;
          seenBody = body;
          seenTag = tag;
        };
        bridge.notify('Muse', 'New message', 'chat-1');
        expect(seenTitle).assertEqual('Muse');
        expect(seenBody).assertEqual('New message');
        expect(seenTag).assertEqual('chat-1');
      });

      it('notifyPayloadForwardsStructuredJson', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        let seenTitle: string = '';
        let seenBody: string = 'sentinel';
        let seenTag: string = '';
        bridge.onNotify = (title: string, body: string, tag: string): void => {
          seenTitle = title;
          seenBody = body;
          seenTag = tag;
        };
        const payload: string = '{"kind":"chat","id":7}';
        bridge.notifyPayload(payload);
        expect(seenTitle).assertEqual(payload);
        expect(seenBody).assertEqual('');
        expect(seenTag).assertEqual('__payload__');
      });

      it('capabilityProbesDefaultAndOverride', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        expect(bridge.isEnabled()).assertTrue();
        expect(bridge.isForeground()).assertTrue();
        bridge.isEnabledProvider = (): boolean => false;
        bridge.isForegroundProvider = (): boolean => false;
        expect(bridge.isEnabled()).assertFalse();
        expect(bridge.isForeground()).assertFalse();
      });

      it('cancelForwardsTag', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        let cancelledTag: string = '';
        bridge.onCancel = (tag: string): void => {
          cancelledTag = tag;
        };
        bridge.cancel('chat-9');
        expect(cancelledTag).assertEqual('chat-9');
      });

      it('notificationKeyboardBridgeTracksInputIntent', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        let deferred: boolean = true;
        bridge.notificationKeyboardDeferred = (): boolean => deferred;
        bridge.onNotificationInputIntent = (): void => { deferred = false; };
        expect(bridge.isNotificationKeyboardDeferred()).assertTrue();
        bridge.allowNotificationKeyboard();
        expect(bridge.isNotificationKeyboardDeferred()).assertFalse();
      });

      it('methodListMatchesBridgeSurface', 0, () => {
        expect(NOTIFY_BRIDGE_METHOD_LIST.length).assertEqual(8);
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('notify') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('notifyPayload') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('isEnabled') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('isForeground') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('cancel') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('allowNotificationKeyboard') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('isNotificationKeyboardDeferred') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('setSheetOpen') >= 0).assertTrue();
      });
    });

    // ---------- Iteration 31F: real notification previews ----------

    describe('iter31fNotificationPreview', () => {
      it('extractsReadableTextFromPayloadsAndContentBlocks', 0, () => {
        expect(WEB_NOTIFICATION_MAX_PREVIEW_CHARS).assertEqual(280);
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var extractText=function(v,depth)')).assertTrue();
        // Priority order: text → content → body → message → summary → …
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var TEXT_FIELDS=["text","content","body","message","summary","description"')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('"tool_name"')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('"task_title"')).assertTrue();
        // Bounded recursion + 280-char clamp.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('if(d>3){return "";}')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('clampText(v,PREVIEW_MAX)')).assertTrue();
        // Arrays of content blocks ([{type:"text",text:"..."}]) are joined.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('Array.isArray(v)')).assertTrue();
        // Numbers/booleans are never treated as preview text (ids/status).
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(typeof v!=="object"){return "";}')).assertTrue();
      });

      it('streamExtractorPreservesChunkSpacing', 0, () => {
        expect(WEB_NOTIFICATION_MAX_ACTIVE_STREAMS).assertEqual(4);
        expect(WEB_NOTIFICATION_DELTA_BUFFER_CHARS).assertEqual(320);
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var extractStreamText=function(v,depth)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('extractStreamText(payload)')).assertTrue();
        // Raw chunk text is NOT whitespace-collapsed before buffering, so
        // "Hel" + "lo " + "world" assembles to "Hello world".
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'return v.length>DELTA_BUFFER_CHARS?v.slice(0,DELTA_BUFFER_CHARS):v;')).assertTrue();
      });

      it('parsesUnreadCountAndSuppressesBareTitleChurn', 0, () => {
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var parseUnreadCount=function(title)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var hasUnreadMarker=function(title)')).assertTrue();
        // Bare "Muse" / navigation titles without an unread marker never post.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(unread===0&&!hasUnreadMarker(title)){return;}')).assertTrue();
        // Title events are tagged source:"title" with the parsed unread count.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'sessionId:titleTag,kind:"chat",unreadCount:unread')).assertTrue();
        // A title has no message ID. Only a fresh assistant reply in the
        // same mounted transcript can supply the preview.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('var preview=freshTitleReply();')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('before.log.contains(before.node)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'post(buildPayload(title,preview,titleTag,')).assertTrue();
      });

      it('readsBoundedDomPreviewOnlyWhenBackgrounded', 0, () => {
        expect(WEB_NOTIFICATION_DOM_PREVIEW_WALK).assertEqual(12);
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var extractLatestDomPreview=function(messageId)')).assertTrue();
        // NEVER during foreground browsing: the reader itself refuses.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(!contentBackground()){return "";}')).assertTrue();
        // Explicit assistant identity only, walked backwards and bounded.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          '[data-message-author-role=\\"assistant\\"]')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('"article","main p"')).assertFalse();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('if(id!==messageId){continue;}')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var last=nodes.length-1;var stop=last-DOM_PREVIEW_WALK+1;')).assertTrue();
        // UI chrome and pure timestamps are skipped.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var isTimestampLike=function(t)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('DOM_CHROME_SELECTOR')).assertTrue();
      });

      it('buffersBackgroundDeltaStreamsWithZeroForegroundCost', 0, () => {
        // The O(1) foreground path is unchanged: one indexOf + return.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(raw.indexOf("delta.text_append")>=0){')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(contentBackground()){bufferDeltaText(raw);}')).assertTrue();
        // Bounded buffers with FIFO eviction and a hard char cap.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var bufferDeltaText=function(frame)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(streamKeys.length>=MAX_ACTIVE_STREAMS){')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(merged.length>DELTA_BUFFER_CHARS){merged=merged.slice(0,DELTA_BUFFER_CHARS);}'))
          .assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('streamBuffers[key]=merged;')).assertTrue();
        // The terminal frame consumes and clears the buffer.
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var buffered=takeStreamBuffer(bufferKey);')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var bufferKey=JSON.stringify([sessionId,messageId]);')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var takeStreamBuffer=function(key)')).assertTrue();
      });

      it('messageEventsPreferPayloadThenStreamThenDom', 0, () => {
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var replyText=extractChatText(payload,messageId);')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(replyText.length===0&&!finalContent){replyText=buffered;}')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'if(replyText.length===0&&!finalContent){replyText=extractLatestDomPreview(messageId);}')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('title=resolveAgentName(payload)||"Muse";')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('isReplacement?"replacement"')).assertTrue();
        // The legacy generic stub is gone.
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('"Muse 有新回复"')).assertEqual(-1);
        expect(WEB_NOTIFICATION_TITLE_MAX_CHARS).assertEqual(48);
      });

      it('taskAndApprovalEventsCarryRealDetails', 0, () => {
        expect(WEB_NOTIFICATION_TASK_TITLE_MAX_CHARS).assertEqual(36);
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var taskName=extractText(payload.title)||extractText(payload.task_title)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          '"Muse 任务 · "+taskName.slice(0,TASK_TITLE_MAX_CHARS)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('extractText(payload.summary)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('extractText(payload.result)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var approvalTitle=extractText(payload.title);')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'var approvalDetail=extractText(payload)||extractText(payload.tool_name)')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('"Muse · 待确认"')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes('"有操作需要你的确认"')).assertTrue();
      });

      it('notificationShimFillsEmptyBodyAndClampsLongText', 0, () => {
        expect(WEB_NOTIFICATION_MAX_BODY_CHARS).assertEqual(300);
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'extractLatestDomPreview(safeText(data0.message_id||data0.messageId))')).assertTrue();
        expect(WEB_NOTIFICATION_BRIDGE_JS.includes(
          'body:clampRaw(body,kind==="chat"?CHAT_PREVIEW_CHARS:MAX_BODY_CHARS)')).assertTrue();
        // The bridge stays passive: no logging, no scroll listener and only
        // the title and background transcript subtree observers.
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('console.log')).assertEqual(-1);
        expect(WEB_NOTIFICATION_BRIDGE_JS.indexOf('"scroll"')).assertEqual(-1);
        expect(WEB_NOTIFICATION_BRIDGE_JS.split('subtree:true').length - 1).assertEqual(2);
      });
    });

    // ---------- Iteration 35C: early proxy boot during cold start ----------

    describe('iter35cEarlyProxyBoot', () => {
      it('firesOnlyForARequiredManualIdleBoot', 0, () => {
        // The one allowed combination: a proxy is required, automation does
        // not own the boot, the user did not choose DIRECT, kernel is IDLE.
        expect(shouldStartProxyEarlyDuringInit(true, false, false,
          ProxyRuntimeState.IDLE)).assertTrue();
      });

      it('neverBootsWhenNoProxyIsRequired', 0, () => {
        // Intentional DIRECT (dorm router `out world` SSID rule →
        // DISABLE_PROXY, or the user turned the proxy off): zero kernel work.
        expect(shouldStartProxyEarlyDuringInit(false, false, false,
          ProxyRuntimeState.IDLE)).assertFalse();
      });

      it('defersToTheAutomationOwnedBoot', 0, () => {
        // ENABLE_STANDARD / ENABLE_CHAINED: the network watcher applies the
        // mode FIRST and then boots, exactly as before Iter 35C.
        expect(shouldStartProxyEarlyDuringInit(true, true, false,
          ProxyRuntimeState.IDLE)).assertFalse();
      });

      it('manualDirectIntentAlwaysWins', 0, () => {
        expect(shouldStartProxyEarlyDuringInit(true, false, true,
          ProxyRuntimeState.IDLE)).assertFalse();
        expect(shouldStartProxyEarlyDuringInit(false, false, true,
          ProxyRuntimeState.IDLE)).assertFalse();
      });

      it('neverDoubleStartsANonIdleRuntime', 0, () => {
        expect(shouldStartProxyEarlyDuringInit(true, false, false,
          ProxyRuntimeState.STARTING)).assertFalse();
        expect(shouldStartProxyEarlyDuringInit(true, false, false,
          ProxyRuntimeState.RUNNING)).assertFalse();
        expect(shouldStartProxyEarlyDuringInit(true, false, false,
          ProxyRuntimeState.STOPPING)).assertFalse();
        expect(shouldStartProxyEarlyDuringInit(true, false, false,
          ProxyRuntimeState.ERROR)).assertFalse();
      });
    });

    // ---------- javaScriptProxy permission JSON ----------

    describe('bridgePermission', () => {
      it('restrictsAllMethodsToMuseHttpsHosts', 0, () => {
        const permission: string = buildNotifyBridgePermission();
        expect(permission.includes('"javascriptProxyPermission"')).assertTrue();
        expect(permission.includes('"urlPermissionList"')).assertTrue();
        expect(permission.includes('"scheme":"https"')).assertTrue();
        expect(permission.includes('"host":"muse.ai"')).assertTrue();
        expect(permission.includes('"host":"www.muse.ai"')).assertTrue();
        expect(permission.includes('"host":"app.muse.ai"')).assertTrue();
        expect(permission.includes('"host":"auth.muse.ai"')).assertTrue();
        expect(permission.includes('"host":"*.muse.ai"')).assertTrue();
        expect(permission.includes('http://')).assertFalse();
        expect(permission.includes('evil')).assertFalse();
        expect(permission.includes('"scheme":"resource"')).assertFalse();
      });
    });
  });
}
