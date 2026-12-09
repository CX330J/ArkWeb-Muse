/**
 * WebLifecycle.test.ets — fail-closed proxy-gate URL policy.
 *
 * `shouldBlockUrlForProxyGate` is the pure decision that runs FIRST inside
 * `<Web>.onLoadIntercept` (MuseWebHost + WebOAuthSheet). Getting it wrong in
 * either direction is a real-world IP leak (block too little) or a broken
 * local page / SSO flow (block too much), so every branch is pinned here.
 *
 * Mirrored pair: entry/src/test/WebLifecycle.test.ets and
 * entry/src/ohosTest/ets/test/WebLifecycle.test.ets — keep both in sync;
 * only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import { AbilityConstant } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import {
  applyWebMemoryTrim,
  buildScrollSmoothnessScript,
  SCROLL_SMOOTHNESS_STYLE_ID,
  shouldBlockUrlForProxyGate,
  shouldClearWebRamCache,
  shouldPrewarm,
  resetPrewarmDebounce,
  prewarmMuseOrigins,
  POST_GATE_PREWARM_DEFER_MS,
  POST_GATE_PREWARM_SOCKET_BUDGET,
  POST_GATE_PREWARM_TARGETS,
  POST_GATE_REGIONAL_PREWARM_TARGETS,
  postGatePrewarmTotalSockets,
  PrewarmTarget,
  FB_CONTENT_CDN_ORIGIN,
  FB_STATIC_CDN_ORIGIN,
  beginPostGatePrewarmEpoch,
  prewarmPostGateOrigins,
  resetPostGatePrewarmEpoch,
  MUSE_PERF_LOG_PREFIX,
  sanitizeMusePerfLine,
  resolveWebPressureLevel,
  WEB_RAM_CACHE_CLEAR_ROM
} from '../../../main/ets/web/WebLifecycle';
import {
  MemoryTrimPlan,
  planForMemoryLevel
} from '../../../main/ets/core/performance/MemoryPressurePolicy';
import { WEB_SOCKET_IDLE_TIMEOUT_S } from '../../../main/ets/core/constants/AppConfig';
import {
  HOVER_FIX_JS,
  ICON_BOOST_JS,
  SVG_NUDGE_CLICK_DELAY_MS,
  SVG_NUDGE_CLICK_LATE_MS,
  SVG_NUDGE_LOAD_12S_MS,
  SVG_NUDGE_LOAD_5S_MS,
  SVG_NUDGE_LOAD_8S_MS,
  SVG_NUDGE_LOAD_DELAY_MS,
  SVG_NUDGE_LOAD_LATE_MS,
  SVG_NUDGE_LOAD_LATEST_MS,
  SVG_NUDGE_MIN_PATH_LENGTH,
  SVG_NUDGE_OBSERVER_DEBOUNCE_MS,
  SVG_NUDGE_ROUTE_DELAY_MS,
  SVG_NUDGE_ROUTE_LATE_MS,
  SVG_NUDGE_SETTLE_DELAY_MS,
  SVG_NUDGE_SETTLE_LAST_MS,
  SVG_NUDGE_SETTLE_LATE_MS,
  SVG_NUDGE_SIG_KEY,
  WEB_PERF_PROBE_JS
} from '../../../main/ets/web/WebEnhancementScripts';

export default function webLifecycleTest() {
  describe('webLifecycle', () => {
    describe('shouldBlockUrlForProxyGate', () => {
      it('gateReadyNeverBlocks', 0, () => {
        expect(shouldBlockUrlForProxyGate('https://muse.ai', true)).assertFalse();
        expect(shouldBlockUrlForProxyGate('http://example.com/x', true)).assertFalse();
        expect(shouldBlockUrlForProxyGate('HTTPS://AUTH.MUSE.AI/LOGIN', true)).assertFalse();
        expect(shouldBlockUrlForProxyGate('resource://rawfile/fp_selftest.html', true)).assertFalse();
        expect(shouldBlockUrlForProxyGate('', true)).assertFalse();
      });

      it('gateClosedBlocksHttpAndHttps', 0, () => {
        expect(shouldBlockUrlForProxyGate('https://muse.ai', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('http://muse.ai', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('https://auth.muse.ai/login', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('http://cdn.example.org/a.js', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('https://example.com:8443/p?q=1#h', false)).assertTrue();
      });

      it('gateClosedIsCaseInsensitiveAndTrimmed', 0, () => {
        expect(shouldBlockUrlForProxyGate('HTTPS://MUSE.AI/CHAT', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('HtTp://Example.COM', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('   https://muse.ai/path   ', false)).assertTrue();
        expect(shouldBlockUrlForProxyGate('\n\t HTTPS://evil.test \r\n', false)).assertTrue();
      });

      it('gateClosedAllowsLocalInternalSchemes', 0, () => {
        // fp_selftest / web_error are served from resources/resfile.
        expect(shouldBlockUrlForProxyGate('resource://rawfile/fp_selftest.html', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('resource://rawfile/web_error.html', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('about:blank', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('about:srcdoc', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('data:text/html,hello', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('blob:https://muse.ai/1234-5678', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('file:///data/storage/el2/base/haps/entry/files/a.html',
          false)).assertFalse();
      });

      it('gateClosedIsCaseInsensitiveForInternalSchemes', 0, () => {
        expect(shouldBlockUrlForProxyGate('RESOURCE://rawfile/fp_selftest.html', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('About:Blank', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('DATA:text/html,x', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('BLOB:https://muse.ai/x', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('FILE:///tmp/x.html', false)).assertFalse();
      });

      it('gateClosedLeavesNonWebSchemesToTheRouter', 0, () => {
        // These open no direct HTTP socket here; the scheme router still
        // blocks javascript: and dispatches tel:/mailto:.
        expect(shouldBlockUrlForProxyGate('javascript:alert(1)', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('tel:+12125550123', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('mailto:support@muse.ai', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('', false)).assertFalse();
      });

      it('gateClosedDoesNotBlockLookalikeSchemes', 0, () => {
        // Only literal http:// and https:// are network navigations; these
        // are not and must reach the router (which will block them).
        expect(shouldBlockUrlForProxyGate('httpx://evil.test', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('https:/muse.ai', false)).assertFalse();
        expect(shouldBlockUrlForProxyGate('web+https://x', false)).assertFalse();
      });
    });

    describe('prewarmPolicyStillPinned', () => {
      it('debouncePredicateUnchanged', 0, () => {
        expect(shouldPrewarm(1000, 0)).assertTrue();
        expect(shouldPrewarm(2000, 1000)).assertFalse();
      });

      it('prewarmRunsAfterReset', 0, () => {
        resetPrewarmDebounce();
        expect(prewarmMuseOrigins(5000)).assertTrue();
        expect(prewarmMuseOrigins(5001)).assertFalse();
        resetPrewarmDebounce();
      });
    });

    // Iteration 12C: post-gate CDN preconnect set + epoch dedupe. Every
    // target here is warmed ONLY after the verified proxy exit is up, so
    // the icon CDNs never see a direct socket.
    // Iteration 32C: the socket counts are LEAN (HTTP/2 multiplexes streams
    // over one TLS socket) and the pass is deferred behind the primary
    // navigation, so the 22-socket TLS herd that starved the main document
    // by 1.9–5.7 s on every cold start can never recur.
    describe('postGatePrewarm', () => {
      it('warmsAppShellSsoAndBothMetaIconCdns', 0, () => {
        expect(POST_GATE_PREWARM_TARGETS.length).assertEqual(5);
        expect(POST_GATE_PREWARM_TARGETS[0].url).assertEqual('https://muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[0].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[1].url).assertEqual('https://www.muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[1].sockets).assertEqual(1);
        expect(POST_GATE_PREWARM_TARGETS[2].url).assertEqual(FB_STATIC_CDN_ORIGIN);
        expect(POST_GATE_PREWARM_TARGETS[2].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[3].url).assertEqual(FB_CONTENT_CDN_ORIGIN);
        expect(POST_GATE_PREWARM_TARGETS[3].sockets).assertEqual(2);
        expect(POST_GATE_PREWARM_TARGETS[4].url).assertEqual('https://auth.muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[4].sockets).assertEqual(1);
      });

      it('keepsTheWholePostGateSetWithinTheHttp2SocketBudget', 0, () => {
        // 2 + 1 + 2 + 2 + 1 (pinned five) + 2 (observed regional CDN) = 10.
        expect(postGatePrewarmTotalSockets()).assertEqual(10);
        expect(postGatePrewarmTotalSockets() <= POST_GATE_PREWARM_SOCKET_BUDGET).assertTrue();
        expect(POST_GATE_PREWARM_SOCKET_BUDGET).assertEqual(12);
        // The observed regional host stays lean too (iter30c measured a
        // 1,180.5 ms cold TCP+TLS connect on iad6; still post-gate only).
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS.length).assertEqual(1);
        expect(POST_GATE_REGIONAL_PREWARM_TARGETS[0].sockets).assertEqual(2);
        // Every single target is HTTP/2-sized: never more than 2 sockets.
        for (let i = 0; i < POST_GATE_PREWARM_TARGETS.length; i++) {
          expect(POST_GATE_PREWARM_TARGETS[i].sockets <= 2).assertTrue();
        }
        for (let i = 0; i < POST_GATE_REGIONAL_PREWARM_TARGETS.length; i++) {
          expect(POST_GATE_REGIONAL_PREWARM_TARGETS[i].sockets <= 2).assertTrue();
        }
      });

      it('defersTheWarmUpBehindThePrimaryNavigation', 0, () => {
        // The host issues loadGateTarget()/loadInitialUrl() FIRST and arms
        // the warm-up on a cancellable timer; 450 ms lets the main HTML
        // document own the freshly verified 2-hop chain before any
        // secondary-origin socket opens.
        expect(POST_GATE_PREWARM_DEFER_MS).assertEqual(450);
        expect(POST_GATE_PREWARM_DEFER_MS > 0).assertTrue();
      });

      it('usesHttpsOnlyAndEngineSafeSocketCounts', 0, () => {
        for (let i = 0; i < POST_GATE_PREWARM_TARGETS.length; i++) {
          const target: PrewarmTarget = POST_GATE_PREWARM_TARGETS[i];
          // A plain-HTTP preconnect would be a downgrade; the gate policy
          // and the engine only ever accept HTTPS origins here.
          expect(target.url.startsWith('https://')).assertTrue();
          // prepareForPageLoad rejects out-of-range socket counts (17100013).
          expect(target.sockets >= 1).assertTrue();
          expect(target.sockets <= 6).assertTrue();
        }
      });

      it('warmsOncePerGateOpenEpoch', 0, () => {
        resetPostGatePrewarmEpoch();
        const epoch: number = beginPostGatePrewarmEpoch();
        expect(prewarmPostGateOrigins(epoch, 1000)).assertTrue();
        // Repeated state publishes while the gate stays open never re-warm.
        expect(prewarmPostGateOrigins(epoch, 1001)).assertFalse();
        // A new gate-open transition (or a fresh host mount) warms again.
        const nextEpoch: number = beginPostGatePrewarmEpoch();
        expect(nextEpoch > epoch).assertTrue();
        expect(prewarmPostGateOrigins(nextEpoch, 2000)).assertTrue();
        resetPostGatePrewarmEpoch();
      });
    });

    // Iteration 16A: [MUSE_PERF] accepts the legacy 4-field shape, the
    // extended 6-field shape (svgs/nudged) and the tap-latency shape while
    // rejecting every forged/non-numeric/URL payload.
    describe('musePerfSanitizerFormats', () => {
      it('acceptsLegacyFourFieldPayload', 0, () => {
        expect(MUSE_PERF_LOG_PREFIX).assertEqual('[MUSE_PERF] ');
        expect(sanitizeMusePerfLine('[MUSE_PERF] imgs=42 broken=3 fcp=180 lcp=420'))
          .assertEqual('imgs=42 broken=3 fcp=180 lcp=420');
        expect(sanitizeMusePerfLine('  [MUSE_PERF] imgs=0 broken=0 fcp=-1 lcp=-1\n'))
          .assertEqual('imgs=0 broken=0 fcp=-1 lcp=-1');
      });

      it('acceptsExtendedSvgPayload', 0, () => {
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=42 broken=3 fcp=180 lcp=420 svgs=17 nudged=12'))
          .assertEqual('imgs=42 broken=3 fcp=180 lcp=420 svgs=17 nudged=12');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=0 broken=0 fcp=-1 lcp=-1 svgs=0 nudged=0'))
          .assertEqual('imgs=0 broken=0 fcp=-1 lcp=-1 svgs=0 nudged=0');
      });

      it('acceptsTapLatencyPayload', 0, () => {
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=17 maxTap=83 taps=9'))
          .assertEqual('tap=17 maxTap=83 taps=9');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=0 maxTap=0 taps=1'))
          .assertEqual('tap=0 maxTap=0 taps=1');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] tap=123456 maxTap=654321 taps=123456789'))
          .assertEqual('tap=123456 maxTap=654321 taps=123456789');
      });

      it('rejectsPartialExtendedAndTapPayloads', 0, () => {
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2')).assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=x')).assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=1234567890 nudged=1'))
          .assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=1 maxTap=2')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=1 maxTap=2 taps=3 extra=4'))
          .assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=1234567 maxTap=2 taps=3'))
          .assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=-1 maxTap=2 taps=3')).assertEqual('');
        expect(sanitizeMusePerfLine('[MUSE_PERF] tap=1 maxTap=2 taps=3 https://muse.ai'))
          .assertEqual('');
        expect(sanitizeMusePerfLine('tap=1 maxTap=2 taps=3')).assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] tap=1 maxTap=2 taps=3\n[MUSE_PERF] tap=9 maxTap=9 taps=9'))
          .assertEqual('');
      });

      it('keepsExtendedLineUnderThe128CharCap', 0, () => {
        const widest: string = '[MUSE_PERF] imgs=999999999 broken=999999999' +
          ' fcp=-999999999 lcp=-999999999 svgs=999999999 nudged=999999999';
        expect(widest.length <= 128).assertTrue();
        expect(sanitizeMusePerfLine(widest).length > 0).assertTrue();
        let oversized: string = widest + ' ';
        for (let i = 0; i < 6; i++) {
          oversized = oversized + 'padding-padding-padding-';
        }
        expect(oversized.length > 128).assertTrue();
        expect(sanitizeMusePerfLine(oversized)).assertEqual('');
      });
    });

    // Iteration 19A: document-start overscroll CSS + the empirically proven
    // inline-SVG first-paint repair (persistent filter:opacity(0.999) +
    // signature-deduped display-list reset + streaming-safe `d` observer) +
    // passive tap telemetry contracts (static script pinning).
    describe('svgFirstPaintAndTapTelemetry', () => {
      it('hoverFixCarriesDocumentStartOverscrollContainment', 0, () => {
        expect(HOVER_FIX_JS.includes('overscroll-behavior-y:contain')).assertTrue();
        expect(HOVER_FIX_JS.includes('html,body{')).assertTrue();
        expect(HOVER_FIX_JS.includes('muse-tap-css')).assertTrue();
      });

      it('iconBoostAppliesPersistentFilterToComplexPaths', 0, () => {
        expect(SVG_NUDGE_MIN_PATH_LENGTH).assertEqual(300);
        expect(SVG_NUDGE_SIG_KEY).assertEqual('__museSvgSig');
        expect(ICON_BOOST_JS.includes('opacity(0.999)')).assertTrue();
        expect(ICON_BOOST_JS.includes('d.length>=300')).assertTrue();
        expect(ICON_BOOST_JS.includes('__museSvgSig')).assertTrue();
        // A page-owned inline filter is never overwritten.
        expect(ICON_BOOST_JS.includes('if(st&&!st.filter)')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(stf&&!stf.filter)')).assertTrue();
      });

      it('iconBoostBatchesDisplayListResetAndRestoresExactDisplay', 0, () => {
        expect(ICON_BOOST_JS.includes('["style"].display="none"')).assertTrue();
        expect(ICON_BOOST_JS.includes('void document.documentElement.offsetHeight'))
          .assertTrue();
        // The exact previous display value is restored (page-owned
        // display:flex / display:none survive the reset untouched).
        expect(ICON_BOOST_JS.includes('["style"].display=batch[k].display')).assertTrue();
        expect(ICON_BOOST_JS.includes('svgSignature')).assertTrue();
        expect(ICON_BOOST_JS.includes('readSvgSig')).assertTrue();
        expect(ICON_BOOST_JS.includes('writeSvgSig')).assertTrue();
        expect(ICON_BOOST_JS.includes('__museSvgTotal')).assertTrue();
        expect(ICON_BOOST_JS.includes('__museSvgNudgedCount')).assertTrue();
      });

      it('iconBoostObserverIsStreamingSafe', 0, () => {
        expect(ICON_BOOST_JS.includes('MutationObserver')).assertTrue();
        // documentElement only — never document.body.
        expect(ICON_BOOST_JS.includes('observe(document.documentElement||document'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('attributeFilter:["d"]')).assertTrue();
        expect(ICON_BOOST_JS.includes('childList:true')).assertTrue();
        // Streaming text tokens are rejected with an O(1) nodeType check
        // BEFORE any DOM query.
        expect(ICON_BOOST_JS.includes('nodeType!==1')).assertTrue();
        expect(ICON_BOOST_JS.includes('getElementsByTagName("svg")')).assertTrue();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
        expect(ICON_BOOST_JS.includes('observe(document.body')).assertFalse();
        expect(ICON_BOOST_JS.includes('addEventListener("scroll"')).assertFalse();
      });

      it('iconBoostRetiresTheFailedTransformNudge', 0, () => {
        expect(ICON_BOOST_JS.includes('scale(1.001)')).assertFalse();
        expect(ICON_BOOST_JS.includes('will-change')).assertFalse();
        expect(ICON_BOOST_JS.includes('transform')).assertFalse();
        expect(ICON_BOOST_JS.includes('svg.dataset.__museSvgNudged')).assertFalse();
        // Bracket style access keeps the passive-script contract
        // (WebPerformanceTest bans the literal `.style`).
        expect(ICON_BOOST_JS.includes('.style')).assertFalse();
      });

      it('iconBoostSchedulesHydrationRouteAndClickRepairs', 0, () => {
        expect(SVG_NUDGE_LOAD_DELAY_MS).assertEqual(500);
        expect(SVG_NUDGE_LOAD_LATE_MS).assertEqual(1500);
        expect(SVG_NUDGE_LOAD_LATEST_MS).assertEqual(3000);
        expect(SVG_NUDGE_LOAD_5S_MS).assertEqual(5000);
        expect(SVG_NUDGE_LOAD_8S_MS).assertEqual(8000);
        expect(SVG_NUDGE_LOAD_12S_MS).assertEqual(12000);
        expect(SVG_NUDGE_ROUTE_DELAY_MS).assertEqual(250);
        expect(SVG_NUDGE_ROUTE_LATE_MS).assertEqual(900);
        expect(SVG_NUDGE_CLICK_DELAY_MS).assertEqual(250);
        expect(SVG_NUDGE_CLICK_LATE_MS).assertEqual(800);
        expect(SVG_NUDGE_SETTLE_DELAY_MS).assertEqual(1800);
        expect(SVG_NUDGE_SETTLE_LATE_MS).assertEqual(3000);
        expect(SVG_NUDGE_SETTLE_LAST_MS).assertEqual(4500);
        expect(SVG_NUDGE_OBSERVER_DEBOUNCE_MS).assertEqual(120);
        expect(ICON_BOOST_JS.includes('DOMContentLoaded')).assertTrue();
        expect(ICON_BOOST_JS.includes('pushState')).assertTrue();
        expect(ICON_BOOST_JS.includes('replaceState')).assertTrue();
        expect(ICON_BOOST_JS.includes('"popstate"')).assertTrue();
        expect(ICON_BOOST_JS.includes('addEventListener("click"')).assertTrue();
      });

      it('perfProbeReportsSvgCountsAndPassiveTapLatency', 0, () => {
        expect(WEB_PERF_PROBE_JS.includes(' svgs="+svgs+" nudged="+nudged'))
          .assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('[MUSE_PERF] tap=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('maxTap=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('taps=')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('"pointerup"')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('{capture:true,passive:true}')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('requestAnimationFrame')).assertTrue();
        expect(WEB_PERF_PROBE_JS.includes('MutationObserver')).assertFalse();
        expect(WEB_PERF_PROBE_JS.includes('setInterval')).assertFalse();
      });
    });

    // Iteration 20C: MuseWebHost no longer injects the document-end
    // scroll-smoothness script (HOVER_FIX_JS contains overscroll at
    // document-start), but the export stays for the third-party OAuth
    // popup (WebOAuthSheet), which receives no document-start sheet.
    describe('oauthPopupScrollHintRetained', () => {
      it('buildScrollSmoothnessScriptStaysExportedForOAuthPopups', 0, () => {
        const script: string = buildScrollSmoothnessScript();
        expect(script.includes('overscroll-behavior-y:contain')).assertTrue();
        expect(script.includes('-webkit-tap-highlight-color:transparent')).assertTrue();
        expect(script.includes(SCROLL_SMOOTHNESS_STYLE_ID)).assertTrue();
        expect(SCROLL_SMOOTHNESS_STYLE_ID).assertEqual('__muse_scroll_opt');
        // Idempotent: repeated popup onPageEnd injections hit the guard
        // instead of appending a second style node.
        expect(script.includes('getElementById')).assertTrue();
        expect(script.includes('<script')).assertFalse();
      });
    });

    // Iteration 17C: CRITICAL-class plans grant an ArkWeb RAM-only cache
    // flush (`removeCache(false)`); MODERATE/LOW never do. The engine
    // pressure mapping and the tightened idle socket timeout are pinned too.
    describe('memoryPressureRamCacheFlush', () => {
      it('ramCacheFlushIsCriticalClassOnly', 0, () => {
        // Conservative plans never clear the engine RAM cache.
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE))).assertFalse();
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW))).assertFalse();
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN))).assertFalse();
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE))).assertFalse();
        // CRITICAL-class plans (the ones that already purge inactive web
        // caches) grant the RAM-only flush.
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL))).assertTrue();
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL))).assertTrue();
        expect(shouldClearWebRamCache(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW))).assertTrue();
      });

      it('clearRamCacheTracksInactiveCachePurgeAtEveryLevel', 0, () => {
        const levels: Array<AbilityConstant.MemoryLevel> = [
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW,
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL
        ];
        for (let i = 0; i < levels.length; i++) {
          const plan: MemoryTrimPlan = planForMemoryLevel(levels[i]);
          expect(plan.clearRamCache).assertEqual(plan.purgeInactiveWebCaches);
        }
      });

      it('webRamCacheClearRomArgumentIsAlwaysFalse', 0, () => {
        // removeCache(false) = RAM only; true would wipe the disk cache.
        expect(WEB_RAM_CACHE_CLEAR_ROM).assertFalse();
      });

      it('resolveWebPressureLevelMappingIsExact', 0, () => {
        // UI-only plans must not touch the engine at all.
        expect(resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE)) === null).assertTrue();
        expect(resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_UI_HIDDEN)) === null).assertTrue();

        const low: webview.PressureLevel | null = resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW));
        expect(low === webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE).assertTrue();
        const bgModerate: webview.PressureLevel | null = resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_MODERATE));
        expect(bgModerate === webview.PressureLevel.MEMORY_PRESSURE_LEVEL_MODERATE).assertTrue();

        const critical: webview.PressureLevel | null = resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL));
        expect(critical === webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL).assertTrue();
        const bgLow: webview.PressureLevel | null = resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW));
        expect(bgLow === webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL).assertTrue();
        const bgCritical: webview.PressureLevel | null = resolveWebPressureLevel(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL));
        expect(bgCritical === webview.PressureLevel.MEMORY_PRESSURE_LEVEL_CRITICAL).assertTrue();
      });

      it('applyWebMemoryTrimIsSafeWithoutController', 0, () => {
        // No live Web component yet (or already torn down): every branch
        // must no-op safely instead of throwing.
        applyWebMemoryTrim(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL), null);
        applyWebMemoryTrim(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_MODERATE), null);
        applyWebMemoryTrim(planForMemoryLevel(
          AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL), null);
        expect(true).assertTrue();
      });

      it('webSocketIdleTimeoutStaysInTightenedRange', 0, () => {
        // 90 s: inside the engine's [30, 300] clamp and the tightened
        // [30, 120] budget; reclaims idle socket buffers 3.3× faster.
        expect(WEB_SOCKET_IDLE_TIMEOUT_S >= 30).assertTrue();
        expect(WEB_SOCKET_IDLE_TIMEOUT_S <= 120).assertTrue();
        expect(WEB_SOCKET_IDLE_TIMEOUT_S).assertEqual(90);
      });
    });
  });
}
