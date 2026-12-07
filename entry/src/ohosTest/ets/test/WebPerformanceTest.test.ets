/**
 * WebPerformanceTest.test.ets — ohosTest coverage for the ArkWeb performance
 * and notification-bridge policy added in the P10 web-perf-opt worktree.
 *
 * Covers:
 *  - WebPerfTracker cold/warm stage timing and numeric sanitization.
 *  - configureControllerPerformance / resolveBfCacheSettings clamping.
 *  - buildScrollSmoothnessScript + isMuseOrigin guard.
 *  - MuseNotifyBridge legacy notify(), structured notifyPayload(),
 *    isEnabled()/isForeground() probes and cancel() forwarding.
 *  - javaScriptProxy permission JSON restricted to Muse HTTPS hosts.
 *
 * NOTE: List.test.ets intentionally does not register this suite yet; the
 * main integrator wires it after merging the worker branches.
 */
import { describe, it, expect } from '@ohos/hypium';
import { webview } from '@kit.ArkWeb';
import {
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  BF_CACHE_MAX_SIZE,
  BF_CACHE_MAX_TTL_SEC,
  BfCacheSettings,
  MUSE_PREWARM_TARGETS,
  NOTIFY_BRIDGE_METHOD_LIST,
  PERF_UNAVAILABLE_MS,
  PREWARM_DEBOUNCE_MS,
  SCROLL_SMOOTHNESS_STYLE_ID,
  WebPerfSnapshot,
  WebPerfTracker,
  buildNotifyBridgePermission,
  buildScrollSmoothnessScript,
  clampBfCacheSize,
  clampBfCacheTtlSec,
  configureControllerPerformance,
  formatPerfLog,
  isMuseOrigin,
  prewarmMuseOrigins,
  resetPrewarmDebounce,
  resolveBfCacheSettings,
  resolveLargestContentfulPaintMs,
  sanitizeDurationMs,
  shouldPrewarm
} from '../../../main/ets/web/WebLifecycle';
import { MuseNotifyBridge } from '../../../main/ets/web/MuseWebHost';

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

    // ---------- Scroll smoothness script + origin guard ----------

    describe('scrollSmoothness', () => {
      it('scriptIsIdempotentCssOnly', 0, () => {
        const script: string = buildScrollSmoothnessScript();
        expect(script.includes('overscroll-behavior-y:contain')).assertTrue();
        expect(script.includes('-webkit-overflow-scrolling:touch')).assertTrue();
        expect(script.includes(SCROLL_SMOOTHNESS_STYLE_ID)).assertTrue();
        expect(script.includes('appendChild')).assertTrue();
        expect(script.includes('<script')).assertFalse();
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

      it('methodListMatchesBridgeSurface', 0, () => {
        expect(NOTIFY_BRIDGE_METHOD_LIST.length).assertEqual(5);
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('notify') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('notifyPayload') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('isEnabled') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('isForeground') >= 0).assertTrue();
        expect(NOTIFY_BRIDGE_METHOD_LIST.indexOf('cancel') >= 0).assertTrue();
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
