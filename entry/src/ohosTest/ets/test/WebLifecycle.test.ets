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
  CDN_PRECONNECT_DELAY_MS,
  HOVER_FIX_JS,
  ICON_BOOST_JS,
  NAV_GLYPH_HOLD_ARM_WINDOW_MS,
  NAV_GLYPH_HOLD_MAX_MS,
  NAV_GLYPH_HOLD_MIN_ICONS,
  NAV_GLYPH_HOLD_OVERLAY_ID,
  NAV_GLYPH_MIN_ICON_PX,
  NAV_HYDRATION_HOLD_AFTER_LOAD_MS,
  NAV_HYDRATION_HOLD_MAX_MS,
  NAV_SVG_MIN_PATH_LENGTH,
  NAV_HOLD_MOUNTS_WINDOW_KEY,
  NAV_HOLD_SHOTS_WINDOW_KEY,
  SVG_NUDGE_CLICK_DELAY_MS,
  SVG_NUDGE_CLICK_LATE_MS,
  SVG_NUDGE_LOAD_12S_MS,
  SVG_NUDGE_LOAD_5S_MS,
  SVG_NUDGE_LOAD_8S_MS,
  SVG_NUDGE_LOAD_DELAY_MS,
  SVG_NUDGE_LOAD_EARLY_MS,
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
  SVG_RESIZE_MIN_DELTA_PX,
  SVG_SAFE_RASTER_STYLE_ID,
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

      it('acceptsHydrationHoldCounters', 0, () => {
        // Iteration 50: the 8-field line adds the numeric live-proof
        // counters holds= (#__museNavGlyphHold mounts) and shots= (stored
        // snapshot size). Both pass the exact-shape sanitizer.
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=42 broken=3 fcp=180 lcp=420 svgs=15 nudged=0 holds=1 shots=6'))
          .assertEqual('imgs=42 broken=3 fcp=180 lcp=420 svgs=15 nudged=0 holds=1 shots=6');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=0 broken=0 fcp=-1 lcp=-1 svgs=9 nudged=0 holds=0 shots=0'))
          .assertEqual('imgs=0 broken=0 fcp=-1 lcp=-1 svgs=9 nudged=0 holds=0 shots=0');
        // The 6-field extended shape stays valid WITHOUT the hold counters
        // (backward compatible with any older probe build).
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0'))
          .assertEqual('imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0');
      });

      it('rejectsPartialOrNonNumericHoldPayloads', 0, () => {
        // One extra field without the full holds=/shots= pair is rejected.
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=1'))
          .assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=x shots=6'))
          .assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=-1 shots=6'))
          .assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=1 shots=6 ' +
            'https://muse.ai')).assertEqual('');
        expect(sanitizeMusePerfLine(
          '[MUSE_PERF] imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=1 shots=6\n'))
          .assertEqual('imgs=1 broken=0 fcp=1 lcp=1 svgs=2 nudged=0 holds=1 shots=6');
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

    // Iteration 40A (iter38a Variant B): the generated ICON_BOOST is
    // CSS-only — one document-start raster shield, zero inline page-node
    // writes, zero display-list resets — plus the non-mutating
    // #__museNavGlyphHold continuity layer, CDN preconnects deferred to
    // load + 1000 ms and the unchanged img/chunk post-load helpers.
    describe('iconBoostVariantBAndNavGlyphHold', () => {
      it('hoverFixCarriesDocumentStartOverscrollContainment', 0, () => {
        expect(HOVER_FIX_JS.includes('overscroll-behavior-y:contain')).assertTrue();
        expect(HOVER_FIX_JS.includes('html,body{')).assertTrue();
        expect(HOVER_FIX_JS.includes('muse-tap-css')).assertTrue();
      });

      it('keepsTheCssOnlyRasterShieldAndDropsInlineFilterWrites', 0, () => {
        expect(SVG_SAFE_RASTER_STYLE_ID).assertEqual('__museSvgSafeRaster');
        expect(ICON_BOOST_JS.includes(
          'var SVG_STYLE_ID="' + SVG_SAFE_RASTER_STYLE_ID + '";')).assertTrue();
        expect(ICON_BOOST_JS.includes('var SVG_RASTER_CSS="svg{filter:opacity(0.999);}";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('opacity(0.999)')).assertTrue();
        // Variant B: ZERO inline page-node filter writes (the 19A
        // `svg.style.filter` stamping is gone).
        expect(ICON_BOOST_JS.includes('st.filter="opacity(0.999)"')).assertFalse();
        expect(ICON_BOOST_JS.includes('["style"].filter')).assertFalse();
        expect(ICON_BOOST_JS.includes('if(st&&!st.filter)')).assertFalse();
      });

      it('runsOnePrivateDisplayListRecordAndPublishesCleanCounters', 0, () => {
        // Iteration 44A: the private #__museNavGlyphHold container performs
        // its own forced record (d): display:none -> offsetHeight -> block.
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetHeight;d.style.display="block";'))
          .assertTrue();
        // Iteration 46A adds exactly ONE more offsetHeight read: the
        // laser-scoped reset on freshly replaced bottom-<nav> <svg> nodes.
        expect(ICON_BOOST_JS.includes(
          'svg.style.display="none";void svg.offsetHeight;svg.style.display="";'))
          .assertTrue();
        const firstRead: number = ICON_BOOST_JS.indexOf('offsetHeight');
        const lastRead: number = ICON_BOOST_JS.lastIndexOf('offsetHeight');
        expect(firstRead >= 0).assertTrue();
        expect(lastRead > firstRead).assertTrue();
        // No second read anywhere between the two owned reset sites.
        const between: string = ICON_BOOST_JS.substring(firstRead + 11, lastRead);
        expect(between.includes('offsetHeight')).assertFalse();
        // No legacy page-node style resets survive.
        expect(ICON_BOOST_JS.includes('["style"].display="none"')).assertFalse();
        expect(ICON_BOOST_JS.includes('batch[k].display')).assertFalse();
        expect(ICON_BOOST_JS.includes('svgSignature')).assertFalse();
        expect(ICON_BOOST_JS.includes('readSvgSig')).assertFalse();
        expect(ICON_BOOST_JS.includes('writeSvgSig')).assertFalse();
        expect(ICON_BOOST_JS.includes('__museSvgSig')).assertFalse();
        // [MUSE_PERF] payload stays numeric: total sampled, nudged 0.
        expect(ICON_BOOST_JS.includes('__museSvgTotal')).assertTrue();
        expect(ICON_BOOST_JS.includes('window.__museSvgNudgedCount=0;')).assertTrue();
      });

      it('keepsLegacyNudgeConstantsExported', 0, () => {
        // The 19A/24D/26D/27B/31A timing pins stay exported so the pinned
        // contract (and any external importer) never breaks.
        expect(SVG_NUDGE_MIN_PATH_LENGTH).assertEqual(300);
        expect(SVG_NUDGE_SIG_KEY).assertEqual('__museSvgSig');
        expect(SVG_NUDGE_LOAD_EARLY_MS).assertEqual(250);
        expect(SVG_NUDGE_LOAD_LATE_MS).assertEqual(1500);
        expect(SVG_NUDGE_LOAD_DELAY_MS).assertEqual(500);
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
      });

      it('holdsBottomNavGlyphsWithTheZeroMutationContract', 0, () => {
        expect(NAV_GLYPH_HOLD_OVERLAY_ID).assertEqual('__museNavGlyphHold');
        expect(NAV_GLYPH_HOLD_MAX_MS).assertEqual(3500);
        expect(NAV_GLYPH_HOLD_ARM_WINDOW_MS).assertEqual(20000);
        expect(NAV_GLYPH_HOLD_MIN_ICONS).assertEqual(5);
        expect(NAV_GLYPH_MIN_ICON_PX).assertEqual(12);
        expect(CDN_PRECONNECT_DELAY_MS).assertEqual(1000);
        expect(ICON_BOOST_JS.includes('var HOLD_ID="' + NAV_GLYPH_HOLD_OVERLAY_ID + '";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('var HMIN=' + NAV_GLYPH_HOLD_MIN_ICONS.toString() + ';'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('var HMAX=' + NAV_GLYPH_HOLD_MAX_MS.toString() + ';'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('var HWIN=' +
          NAV_GLYPH_HOLD_ARM_WINDOW_MS.toString() + ';')).assertTrue();
        // Iteration 42A overlay contract: fixed viewport layer sized with
        // 100vw/100vh + overflow:hidden (NO `contain: strict`, which can
        // suppress rendering without explicit dimensions), non-interactive,
        // hidden from accessibility, max z-index.
        expect(ICON_BOOST_JS.includes('d.setAttribute("aria-hidden","true");')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.position="fixed";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.width="100vw";st.height="100vh";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.overflow="hidden";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.pointerEvents="none";')).assertTrue();
        expect(ICON_BOOST_JS.includes('st.zIndex="2147483646";')).assertTrue();
        expect(ICON_BOOST_JS.includes('contain="strict"')).assertFalse();
        // Clones are placed at the exact saved viewport rectangles and the
        // computed ink colors are copied onto BOTH the svg and its vectors.
        expect(ICON_BOOST_JS.includes('s.cloneNode(true)')).assertTrue();
        expect(ICON_BOOST_JS.includes('copyPaint(s,c);')).assertTrue();
        expect(ICON_BOOST_JS.includes('VEC="path,circle,rect,line,polyline,polygon"'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.left=sh.l+"px"')).assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.top=sh.t+"px"')).assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.width=sh.w+"px"')).assertTrue();
        expect(ICON_BOOST_JS.includes('g.style.height=sh.h+"px"')).assertTrue();
        // Bottom-nav geometry (iter38a: navy=669, navh=81) and the >= 40 px
        // viewport gate.
        expect(ICON_BOOST_JS.includes('nr.top>vh*0.55&&nr.width>vw*0.65')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'Math.abs(h-rh)<' + SVG_RESIZE_MIN_DELTA_PX.toString() + '')).assertTrue();
        // Strict 3,500 ms per-mount failsafe even when the live icons never
        // return; it HIDES the layer without disarming the cold window.
        expect(ICON_BOOST_JS.includes('ft=setTimeout(hideOverlay,HMAX);')).assertTrue();
        // Iteration 44A: ANY live count below the saved clone count mounts
        // ONLY the missing slots (partial dropout included).
        expect(ICON_BOOST_JS.includes(
          'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}')).assertTrue();
        expect(ICON_BOOST_JS.includes('var mountMissing=function(liveIcons)')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'lim=Math.max(shot.w,shot.h)*0.75')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(!covered){missing.push(shot);sel.push(i);}'))
          .assertTrue();
        // Half-faded and display:none icons count as collapsed.
        expect(ICON_BOOST_JS.includes('cs.display==="none"')).assertTrue();
        expect(ICON_BOOST_JS.includes('Number(cs.opacity)<0.5')).assertTrue();
        // Our private clones carry an explicit safe-raster filter and the
        // overlay forces exactly one display-list record on itself.
        expect(ICON_BOOST_JS.includes('g.style.filter="opacity(0.999)";')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'd.style.display="none";void d.offsetHeight;d.style.display="block";'))
          .assertTrue();
        // Iteration 46A: held glyphs are pre-decoded <img> data-URL bitmaps
        // (immune to Skia's inline-SVG path drop) with an inline-clone
        // fallback when XMLSerializer is unavailable.
        expect(ICON_BOOST_JS.includes(
          'img.src="data:image/svg+xml;charset=utf-8,"+encodeURIComponent(xml);'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('typeof XMLSerializer!=="function"'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('c.setAttribute("xmlns","http://www.w3.org/2000/svg");'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('c.setAttribute("viewBox","0 0 "+ow+" "+oh);'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('out.push({n:img||c,l:sh.l,t:sh.t,w:sh.w,h:sh.h});'))
          .assertTrue();
        // Internal SVG ids are prefix-rewritten (never stripped) so masks,
        // clips, gradients and <use> references survive the clone.
        expect(ICON_BOOST_JS.includes('var MGHP="__mgh_";')).assertTrue();
        expect(ICON_BOOST_JS.includes('var prefixIds=function(root,idx)')).assertTrue();
        expect(ICON_BOOST_JS.includes('nodes[i].setAttribute("id",pre+old);')).assertTrue();
        expect(ICON_BOOST_JS.includes('var rewriteRef=function(el,oldId,pre)')).assertTrue();
        expect(ICON_BOOST_JS.includes('n.removeAttribute("id")')).assertFalse();
        // <defs>/<mask>/<clipPath>/<pattern>/<symbol> descendants are never
        // repainted by the computed-style copy.
        expect(ICON_BOOST_JS.includes('var DEFTAGS="defs,mask,clippath,pattern,symbol";'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('if(inDefs(ok[k],src)||inDefs(dk[k],dst)){continue;}'))
          .assertTrue();
        // Iteration 42A live-proof counters (numeric only).
        expect(NAV_HOLD_SHOTS_WINDOW_KEY).assertEqual('__museNavHoldShots');
        expect(NAV_HOLD_MOUNTS_WINDOW_KEY).assertEqual('__museNavHoldMounts');
        expect(ICON_BOOST_JS.includes('window.' + NAV_HOLD_SHOTS_WINDOW_KEY + '=0;'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('window.' + NAV_HOLD_MOUNTS_WINDOW_KEY + '=0;'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(NAV_HOLD_MOUNTS_WINDOW_KEY + ')||0)+1;'))
          .assertTrue();
        // Zero page-node writes: no dataset/style access on live svgs.
        expect(ICON_BOOST_JS.includes('svg.dataset')).assertFalse();
        expect(ICON_BOOST_JS.includes('svg["style"]')).assertFalse();
        expect(ICON_BOOST_JS.includes('addEventListener("scroll"')).assertFalse();
      });

      it('observerIsStreamingSafeAndColdWindowOnly', 0, () => {
        expect(ICON_BOOST_JS.includes('MutationObserver')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'mo.observe(document.documentElement||document,{childList:true,subtree:true})'))
          .assertTrue();
        // Streaming text tokens are rejected with an O(1) nodeType check
        // BEFORE any DOM query; attributes/characterData are never observed.
        expect(ICON_BOOST_JS.includes('nodeType===1')).assertTrue();
        expect(ICON_BOOST_JS.includes('attributeFilter')).assertFalse();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
        expect(ICON_BOOST_JS.includes('observe(document.body')).assertFalse();
        // Armed once per cold document; only the 20 s deadline / hidden
        // transition permanently disarms (recovery and resize stay armed).
        expect(ICON_BOOST_JS.includes('armed=true;rh=window.innerHeight||0;')).assertTrue();
        expect(ICON_BOOST_JS.includes('wt=setTimeout(disarm,HWIN);')).assertTrue();
        expect(ICON_BOOST_JS.includes('armed=false;shots=null;')).assertTrue();
        // iter38a: layout lands ~300 ms after DCL, so one re-prime runs there;
        // Iteration 42A adds the load + 500 ms prime (four one-shot primes).
        expect(ICON_BOOST_JS.includes('setTimeout(prime,300);')).assertTrue();
        expect(ICON_BOOST_JS.includes('setTimeout(prime,500);')).assertTrue();
        // Only prime() refreshes the snapshot; hydration churn never re-clones.
        expect(ICON_BOOST_JS.includes('var checkHold=function(refresh)')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(shots===null||refresh===true){')).assertTrue();
      });

      it('resetsNewlyReplacedBottomNavSvgsInOneBatchedFrame', 0, () => {
        // Iteration 46A: React hydration replacing the 6 bottom-<nav> <svg>
        // nodes in place (n === 6, all still mounted) leaves Skia's first
        // paint of the long paths blank for 1-3 frames. Only the newly
        // replaced nav nodes are reset, inside ONE requestAnimationFrame.
        expect(NAV_SVG_MIN_PATH_LENGTH).assertEqual(80);
        expect(ICON_BOOST_JS.includes('var NPMIN=' + NAV_SVG_MIN_PATH_LENGTH.toString() + ';'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('if(d&&String(d).length>=NPMIN){return true;}'))
          .assertTrue();
        // The expando (never a data-* attribute) guarantees one reset per node.
        expect(ICON_BOOST_JS.includes('svg.__museNavSvgFixed=1;')).assertTrue();
        expect(ICON_BOOST_JS.includes('svg.__museNavSvgFixed')).assertTrue();
        expect(ICON_BOOST_JS.includes('svg.__museNavSvgReset')).assertTrue();
        expect(ICON_BOOST_JS.includes('svg.dataset')).assertFalse();
        expect(ICON_BOOST_JS.includes('setAttribute("data-')).assertFalse();
        // ONE batched rAF drives the reset; the 80 ms follow-up only re-checks
        // an insertion that had zero layout in the immediate frame.
        expect(ICON_BOOST_JS.includes('nraf=requestAnimationFrame(flushNavQueue);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'setTimeout(function(){try{resetNavSvg(node);}catch(e){}},80);')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(r&&r.width===0){laterReset(svg);}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(nq.indexOf(svg)>=0){return;}')).assertTrue();
        // Strictly bottom-nav scoped: the nav lookup is resolved once per
        // batch and every candidate must be a descendant of it.
        expect(ICON_BOOST_JS.includes('var bottomNav=function(){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(nr&&nr.top>vh*0.55&&nr.width>vw*0.65){return navs[n];}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('var withinNav=function(el,nav){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(svg.__museNavSvgFixed||!withinNav(svg,nav)||!hasLongPath(svg)){continue;}'))
          .assertTrue();
        // Parser-inserted SSR icons are stamped without a reset; only a
        // later replacement re-queues.
        expect(ICON_BOOST_JS.includes(
          'if(document.readyState==="loading"&&shots===null){svg.__museNavSvgFixed=1;}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('if(nav){try{scanNavSvg(an,nav);}catch(e){}}'))
          .assertTrue();
        // The <html>/<body> guard keeps a root replacement from walking the
        // whole document.
        expect(ICON_BOOST_JS.includes('if(nm==="html"||nm==="body"){return;}')).assertTrue();
        // Still no full-document SVG scan and no characterData/attribute watch.
        expect(ICON_BOOST_JS.includes('querySelectorAll("svg")')).assertTrue();
        expect(ICON_BOOST_JS.includes('characterData')).assertFalse();
      });

      it('separatesHideOverlayFromDisarmForMultiCycleCoverage', 0, () => {
        // hideOverlay tears down the layer but leaves the window armed; only
        // disarm ends the cold window.
        expect(ICON_BOOST_JS.includes('var hideOverlay=function(){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes('var disarm=function(){try{')).assertTrue();
        expect(ICON_BOOST_JS.includes('disarm();')).assertTrue();
        // A live recovery hides the layer but stays armed for the NEXT
        // hydration teardown (Iteration 42A: runs 6/7 saw two collapses).
        expect(ICON_BOOST_JS.includes('if(ov){hideOverlay();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(ov){release();return;}')).assertFalse();
        // A >= 40 px viewport change hides the layer, drops stale rects and
        // STAYS ARMED so the next sighting re-snapshots at the new viewport.
        expect(ICON_BOOST_JS.includes('rh=h;hideOverlay();shots=null;')).assertTrue();
        expect(ICON_BOOST_JS.includes('rh=h;release();')).assertFalse();
        // hidden permanently disarms both the observer and the deadline.
        expect(ICON_BOOST_JS.includes('if(document.hidden&&armed){disarm();}')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(document.hidden){disarm();return;}')).assertTrue();
        // CSS-hidden icons also count as collapsed.
        expect(ICON_BOOST_JS.includes(
          'cs.visibility==="hidden"||cs.opacity==="0"')).assertTrue();
      });

      it('addsTheIter50ProactiveHydrationBitmapHold', 0, () => {
        // Iteration 50 (iter49a §A.2–A.7): the #F3F4F6 pill fade drops only
        // the long-path nav glyphs while the DOM keeps n = 6 at opacity 1.
        expect(NAV_HYDRATION_HOLD_AFTER_LOAD_MS).assertEqual(4500);
        expect(NAV_HYDRATION_HOLD_MAX_MS).assertEqual(10000);
        expect(ICON_BOOST_JS.includes('var HLOAD=' +
          NAV_HYDRATION_HOLD_AFTER_LOAD_MS.toString() + ';')).assertTrue();
        expect(ICON_BOOST_JS.includes('var HCAP=' +
          NAV_HYDRATION_HOLD_MAX_MS.toString() + ';')).assertTrue();
        // Only long-path slots are held; every shot carries the tag.
        expect(ICON_BOOST_JS.includes('out[out.length-1].long=hasLongPath(s);')).assertTrue();
        expect(ICON_BOOST_JS.includes('if(shots[i].long===true){sel.push(i);}')).assertTrue();
        // Pre-decoded bitmap warm before mount.
        expect(ICON_BOOST_JS.includes('var dp=img.decode();')).assertTrue();
        expect(ICON_BOOST_JS.includes('dp.catch(function(){});')).assertTrue();
        // Bounded teardown + instant user-intent cancel.
        expect(ICON_BOOST_JS.includes('ht=setTimeout(endHydrationHold,HCAP);')).assertTrue();
        expect(ICON_BOOST_JS.includes('lt=setTimeout(endHydrationHold,HLOAD);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'document.addEventListener("pointerdown",onNavIntent,{capture:true,passive:true});'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(nav&&withinNav(ev&&ev.target,nav)){endHydrationHold();}')).assertTrue();
        // In-place re-sync during prime(); mountMissing() still takes over.
        expect(ICON_BOOST_JS.includes(
          'else if(hydrationHoldActive&&ovHydration){resyncHydrationHold(ic);}')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'if(shots&&shots.length>=HMIN&&n<shots.length){mountMissing(ic);}')).assertTrue();
        // Path-level scanNavSvg() defence; still zero attribute observation.
        expect(ICON_BOOST_JS.includes(
          'if(!vp.__museNavSvgFixed&&withinNav(vp,nav)&&hasLongPath(vp)){queueNavSvg(vp);}'))
          .assertTrue();
        expect(ICON_BOOST_JS.includes('attributeFilter')).assertFalse();
      });

      it('defersCdnPreconnectUntilAfterLoad', 0, () => {
        expect(CDN_PRECONNECT_DELAY_MS).assertEqual(1000);
        expect(ICON_BOOST_JS.includes('addPreconnect(preconnectOrigins[i])')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'setTimeout(armCdnPreconnect,CDN_PRECONNECT_DELAY_MS);')).assertTrue();
        expect(ICON_BOOST_JS.includes(
          'window.addEventListener("load",scheduleCdnPreconnect,{once:true})')).assertTrue();
        // No history/route/click repair machinery remains.
        expect(ICON_BOOST_JS.includes('pushState')).assertFalse();
        expect(ICON_BOOST_JS.includes('replaceState')).assertFalse();
        expect(ICON_BOOST_JS.includes('"popstate"')).assertFalse();
        expect(ICON_BOOST_JS.includes('addEventListener("click"')).assertFalse();
      });

      it('retiresTheFailedTransformNudge', 0, () => {
        expect(ICON_BOOST_JS.includes('scale(1.001)')).assertFalse();
        expect(ICON_BOOST_JS.includes('will-change')).assertFalse();
        expect(ICON_BOOST_JS.includes('transform')).assertFalse();
        expect(ICON_BOOST_JS.includes('svg.dataset.__museSvgNudged')).assertFalse();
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
