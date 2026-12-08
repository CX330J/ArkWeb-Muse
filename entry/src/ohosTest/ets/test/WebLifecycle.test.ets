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
import {
  shouldBlockUrlForProxyGate,
  shouldPrewarm,
  resetPrewarmDebounce,
  prewarmMuseOrigins,
  POST_GATE_PREWARM_TARGETS,
  PrewarmTarget,
  FB_CONTENT_CDN_ORIGIN,
  FB_STATIC_CDN_ORIGIN,
  beginPostGatePrewarmEpoch,
  prewarmPostGateOrigins,
  resetPostGatePrewarmEpoch
} from '../../../main/ets/web/WebLifecycle';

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
    describe('postGatePrewarm', () => {
      it('warmsAppShellSsoAndBothMetaIconCdns', 0, () => {
        expect(POST_GATE_PREWARM_TARGETS.length).assertEqual(5);
        expect(POST_GATE_PREWARM_TARGETS[0].url).assertEqual('https://muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[0].sockets).assertEqual(6);
        expect(POST_GATE_PREWARM_TARGETS[1].url).assertEqual('https://www.muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[1].sockets).assertEqual(4);
        expect(POST_GATE_PREWARM_TARGETS[2].url).assertEqual(FB_STATIC_CDN_ORIGIN);
        expect(POST_GATE_PREWARM_TARGETS[2].sockets).assertEqual(6);
        expect(POST_GATE_PREWARM_TARGETS[3].url).assertEqual(FB_CONTENT_CDN_ORIGIN);
        expect(POST_GATE_PREWARM_TARGETS[3].sockets).assertEqual(4);
        expect(POST_GATE_PREWARM_TARGETS[4].url).assertEqual('https://auth.muse.ai');
        expect(POST_GATE_PREWARM_TARGETS[4].sockets).assertEqual(2);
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
  });
}
