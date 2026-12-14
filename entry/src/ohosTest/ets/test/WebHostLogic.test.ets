/**
 * WebHostLogic.test.ets — Hypium unit tests for the pure web-host logic:
 * RenderRecoveryPolicy (crash cap, other cap, backoff ladder, pageEnd reset,
 * invisible deferral), WebSchemeRouter.evaluateUrlNavigation (Muse HTTPS
 * allow, mailto/tel/sms dispatch, javascript: block), plus the Iteration 9H
 * remount policies:
 *  - startup loading state (D1: remount never exposes a dead white surface);
 *  - Accept-Language sanitization + safe header construction;
 *  - strict incognito flag normalization for the keyed remount (D8);
 *  - Iteration 13C 120 Hz displaySync idle-window policy;
 *  - Iteration 13C bounded same-origin prefetch admission policy;
 *  - Iteration 25B return-home transition overlay admission policy (M5);
 *  - Iter 34C Domain-2 audit fixes: web permission grant filtering (P1-5),
 *    notify payload sentinel (P1-2), OAuth popup attach-load policy (P2-13),
 *    nonce parsing ceiling (P2-8), bottom-inset publication policy (P2-16)
 *    and the post-gate prewarm deferral invariant (P2-17).
 *
 * Mirrored pair: entry/src/test/WebHostLogic.test.ets and
 * entry/src/ohosTest/ets/test/WebHostLogic.test.ets — keep both in sync;
 * only the import paths differ.
 */
import { describe, it, expect } from '@ohos/hypium';
import {
  RenderRecoveryPolicy,
  MAX_CRASH_RELOADS,
  MAX_OTHER_RELOADS,
  DEFAULT_ACCEPT_LANGUAGE,
  POST_GATE_PREWARM_DEFER_MS,
  WebStartupLoadState,
  buildAcceptLanguageHeaders,
  initialStartupLoadState,
  resolveIncognitoMode,
  sanitizeAcceptLanguage,
  shouldShowStartupLoading
} from '../../../main/ets/web/WebLifecycle';
import {
  SchemeActionKind,
  SchemeDecision,
  DEFAULT_IN_APP_HOSTS,
  evaluateUrlNavigation,
  evaluateWebViewLoadIntercept
} from '../../../main/ets/web/WebSchemeRouter';
import {
  FRAME_BOOST_IDLE_MS,
  MuseNotifyBridge,
  NOTIFY_PAYLOAD_SENTINEL,
  PREFETCH_MIN_INTERVAL_MS,
  StartupOverlayEvent,
  retiresStartupOverlay,
  shouldArmTransitionOverlay,
  shouldKeepFrameBoost,
  shouldPrefetchMuseUrl,
  shouldPreserveDocumentAcrossHandoff,
  shouldRunDeferredPostGatePrewarm
} from '../../../main/ets/web/MuseWebHost';
import { filterGrantableWebResources } from '../../../main/ets/web/WebPermissions';
import { shouldLoadPopupOnAttach } from '../../../main/ets/web/WebOAuthSheet';
import {
  MAX_WANT_NONCE,
  MAX_WANT_NUMBER,
  parseBoundedWantNumber,
  shouldPublishBottomInsetVp
} from '../../../main/ets/entryability/EntryAbility';

export default function webHostLogicTest() {
  describe('webHostLogic', () => {
    it('loadedProtectedPageSurvivesHandoff', 0, () => {
      expect(shouldPreserveDocumentAcrossHandoff(true, true)).assertTrue();
    });
    it('unprotectedPageStillUsesDestructiveSafetyFallback', 0, () => {
      expect(shouldPreserveDocumentAcrossHandoff(true, false)).assertFalse();
    });
    it('incompleteDocumentRemainsEligibleForSingleInitialRetry', 0, () => {
      expect(shouldPreserveDocumentAcrossHandoff(false, true)).assertFalse();
      expect(shouldPreserveDocumentAcrossHandoff(false, false)).assertFalse();
    });
    describe('RenderRecoveryPolicy', () => {
      it('crashCapIsFive', 0, () => {
        expect(MAX_CRASH_RELOADS).assertEqual(5);
      });

      it('otherCapIsTen', 0, () => {
        expect(MAX_OTHER_RELOADS).assertEqual(10);
      });

      it('crashBackoffLadder', 0, () => {
        const policy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
        policy.onPageVisible(true);
        const expected: Array<number> = [300, 600, 1200, 2400, 4000];
        for (let i = 0; i < expected.length; i++) {
          policy.onRenderExited('crash');
          expect(policy.getBackoffDelayMs()).assertEqual(expected[i]);
          // Visible → reload granted; consume it before the next exit.
          expect(policy.shouldReloadNow2()).assertTrue();
          expect(policy.consumeReload()).assertTrue();
        }
      });

      it('crashCapExhaustedAfterFive', 0, () => {
        const policy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
        policy.onPageVisible(true);
        for (let i = 0; i < 5; i++) {
          policy.onRenderExited('crash');
          policy.consumeReload();
        }
        expect(policy.getCrashReloadCount()).assertEqual(5);
        // 6th crash exceeds the cap of 5.
        policy.onRenderExited('crash');
        expect(policy.getCrashReloadCount()).assertEqual(6);
        expect(policy.shouldReloadNow2()).assertFalse();
        expect(policy.isRecoveryExhausted()).assertTrue();
      });

      it('otherCapExhaustedAfterTen', 0, () => {
        const policy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
        policy.onPageVisible(true);
        for (let i = 0; i < 10; i++) {
          policy.onRenderExited('other');
          policy.consumeReload();
        }
        expect(policy.getOtherReloadCount()).assertEqual(10);
        policy.onRenderExited('oom');
        expect(policy.getOtherReloadCount()).assertEqual(11);
        expect(policy.shouldReloadNow2()).assertFalse();
      });

      it('resetOnSuccessfulPageEnd', 0, () => {
        const policy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
        policy.onPageVisible(true);
        policy.onRenderExited('crash');
        policy.onRenderExited('crash');
        policy.onRenderExited('other');
        expect(policy.getCrashReloadCount()).assertEqual(2);
        expect(policy.getOtherReloadCount()).assertEqual(1);
        policy.onSuccessfulPageEnd();
        expect(policy.getCrashReloadCount()).assertEqual(0);
        expect(policy.getOtherReloadCount()).assertEqual(0);
        expect(policy.isRecoveryExhausted()).assertFalse();
        expect(policy.isReloadPending()).assertFalse();
      });

      it('invisibleDefersReload', 0, () => {
        const policy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
        policy.onPageVisible(false);
        policy.onRenderExited('crash');
        expect(policy.getBackoffDelayMs()).assertEqual(300);
        // Page invisible: reload is pending, not actionable.
        expect(policy.isReloadPending()).assertTrue();
        expect(policy.shouldReloadNow2()).assertFalse();
        // Becoming visible releases the deferred reload.
        policy.onPageVisible(true);
        expect(policy.shouldReloadNow2()).assertTrue();
        expect(policy.consumeReload()).assertTrue();
      });

      it('reasonFromEnumMapping', 0, () => {
        // web.d.ts RenderExitReason: 0 ProcessAbnormalTermination,
        // 1 ProcessWasKilled, 2 ProcessCrashed, 3 ProcessOom,
        // 4 ProcessExitUnknown.
        expect(RenderRecoveryPolicy.reasonFromEnum(0)).assertEqual('crash');
        expect(RenderRecoveryPolicy.reasonFromEnum(1)).assertEqual('killed');
        expect(RenderRecoveryPolicy.reasonFromEnum(2)).assertEqual('crash');
        expect(RenderRecoveryPolicy.reasonFromEnum(3)).assertEqual('oom');
        expect(RenderRecoveryPolicy.reasonFromEnum(4)).assertEqual('other');
      });
    });

    describe('evaluateUrlNavigation', () => {
      it('httpsMuseAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('https://muse.ai/chat', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        expect(decision.reason).assertEqual('in-app-host');
      });

      it('httpsSubdomainMuseAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('https://app.muse.ai/home', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('httpsExternalHostDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('https://example.com/page', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.reason).assertEqual('external-host');
      });

      it('mailtoDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('mailto:support@muse.ai?subject=hi', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.target).assertEqual('support@muse.ai');
        expect(decision.reason).assertEqual('mailto-dispatch');
      });

      it('telGoesToDialer', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('tel:+12125550123', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.DIAL_PHONE);
        expect(decision.target).assertEqual('+12125550123');
      });

      it('smsDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('sms:+12125550123?body=hello', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.target).assertEqual('+12125550123');
        expect(decision.reason).assertEqual('sms-messaging');
      });

      it('javascriptBlocked', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('javascript:alert(1)', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
        expect(decision.reason).assertEqual('scheme-blocked');
      });

      it('vbscriptBlocked', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('vbscript:msgbox(1)', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
      });

      it('aboutBlankAllowedAndDataBlockedInWeb', 0, () => {
        const about: SchemeDecision =
          evaluateUrlNavigation('about:blank', DEFAULT_IN_APP_HOSTS);
        expect(about.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        const data: SchemeDecision =
          evaluateUrlNavigation('data:text/html,hello', DEFAULT_IN_APP_HOSTS);
        expect(data.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
      });

      it('blobAndResourceAllowedInWeb', 0, () => {
        const blob: SchemeDecision =
          evaluateUrlNavigation('blob:https://muse.ai/1234-5678', DEFAULT_IN_APP_HOSTS);
        expect(blob.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        const resource: SchemeDecision =
          evaluateUrlNavigation('resource://rawfile/web_error.html', DEFAULT_IN_APP_HOSTS);
        expect(resource.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('defaultHostsUsedWhenListEmpty', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('https://auth.muse.ai/login', []);
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('customHostListRespected', 0, () => {
        const hosts: Array<string> = ['internal.example.org'];
        const inside: SchemeDecision =
          evaluateUrlNavigation('https://app.internal.example.org/x', hosts);
        expect(inside.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        const outside: SchemeDecision =
          evaluateUrlNavigation('https://muse.ai', hosts);
        expect(outside.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
      });

      it('schemeCaseInsensitive', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('JAVASCRIPT:alert(1)', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
      });

      it('inAppHostKeepsWwwSubdomain', 0, () => {
        const decision: SchemeDecision =
          evaluateUrlNavigation('https://WWW.MUSE.AI/Chat', DEFAULT_IN_APP_HOSTS);
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });
    });

    describe('evaluateWebViewLoadIntercept', () => {
      it('museAiAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('https://muse.ai');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        expect(decision.reason).assertEqual('webview-load-allow');
      });

      it('authRedirectAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('https://auth.muse.ai/login?redirect=https%3A%2F%2Fmuse.ai');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('metaLoginAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('https://www.meta.com/login');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('googleOauthAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('https://accounts.google.com/o/oauth2/v2/auth?client_id=abc');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('appleIdAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('https://appleid.apple.com/auth/authorize');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('plainHttpAllowedInWeb', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('http://cdn.example.org/challenge.js');
        expect(decision.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });

      it('telGoesToDialer', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('tel:+12125550123');
        expect(decision.action).assertEqual(SchemeActionKind.DIAL_PHONE);
        expect(decision.target).assertEqual('+12125550123');
        expect(decision.reason).assertEqual('tel-dialer');
      });

      it('mailtoDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('mailto:support@muse.ai?subject=hi');
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.target).assertEqual('support@muse.ai');
        expect(decision.reason).assertEqual('mailto-dispatch');
      });

      it('smsDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('sms:+12125550123?body=hello');
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.target).assertEqual('+12125550123');
      });

      it('javascriptBlocked', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('javascript:alert(1)');
        expect(decision.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
        expect(decision.reason).assertEqual('scheme-blocked');
      });

      it('weixinExternalAppDispatched', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('weixin://dl/business/?t=abc');
        expect(decision.action).assertEqual(SchemeActionKind.OPEN_EXTERNAL_WANT);
        expect(decision.reason).assertEqual('external-app-scheme');
      });

      it('unknownSchemeBlocked', 0, () => {
        const decision: SchemeDecision =
          evaluateWebViewLoadIntercept('customproto://payload');
        expect(decision.action).assertEqual(SchemeActionKind.BLOCK_UNSAFE);
      });

      it('blobAndAboutStayInWeb', 0, () => {
        const blob: SchemeDecision =
          evaluateWebViewLoadIntercept('blob:https://muse.ai/1234-5678');
        expect(blob.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
        const about: SchemeDecision = evaluateWebViewLoadIntercept('about:blank');
        expect(about.action).assertEqual(SchemeActionKind.ALLOW_IN_WEB);
      });
    });

    // ---------- Iteration 9H: remount startup loading state (D1) ----------

    describe('startupLoadingState', () => {
      it('remountStartsLoadingAtZeroProgress', 0, () => {
        const state: WebStartupLoadState = initialStartupLoadState();
        expect(state.progress).assertEqual(0);
        expect(state.isLoading).assertTrue();
        expect(state.awaitingFirstContent).assertTrue();
      });

      it('overlayShownUntilFirstContentArrives', 0, () => {
        const state: WebStartupLoadState = initialStartupLoadState();
        expect(shouldShowStartupLoading(state, true)).assertTrue();
        // onFirstContentfulPaint / onPageEnd clear the flag; the thin top
        // progress bar may still run while isLoading stays true.
        state.awaitingFirstContent = false;
        expect(shouldShowStartupLoading(state, true)).assertFalse();
      });

      it('overlayHiddenWhenLoadFinished', 0, () => {
        const state: WebStartupLoadState = initialStartupLoadState();
        state.isLoading = false;
        expect(shouldShowStartupLoading(state, true)).assertFalse();
      });

      it('failClosedGateOverlayOwnsTheSurface', 0, () => {
        // While the proxy gate is closed the native gate overlay covers the
        // whole web area; the startup overlay must not stack on top of it.
        const state: WebStartupLoadState = initialStartupLoadState();
        expect(shouldShowStartupLoading(state, false)).assertFalse();
      });
    });

    // ---------- Iteration 25B: return-home transition overlay (M5) ----------

    describe('transitionOverlayPolicy', () => {
      it('selfTestToHomeArmsTheOverlay', 0, () => {
        // The local self-test document is torn down instantly, while the new
        // muse.ai document needs ~1.7 s to reach FCP: the full-screen
        // overlay must cover that gap (M5, `v9_back_home.jpeg`).
        expect(shouldArmTransitionOverlay(
          'resource://rawfile/fp_selftest.html', 'https://muse.ai')).assertTrue();
        expect(shouldArmTransitionOverlay(
          'file:///data/storage/el2/base/haps/entry/files/fp_selftest.html',
          'https://muse.ai')).assertTrue();
      });

      it('errorPageToHomeArmsTheOverlay', 0, () => {
        expect(shouldArmTransitionOverlay(
          'resource://rawfile/web_error.html', 'https://muse.ai')).assertTrue();
      });

      it('spaNavigationNeverArmsTheOverlay', 0, () => {
        // A live Muse page stays composed until the next document commits:
        // a full-screen spinner would only flash over working content, so
        // in-site navigation must never show it.
        expect(shouldArmTransitionOverlay(
          'https://muse.ai/feed', 'https://muse.ai/goals')).assertFalse();
        expect(shouldArmTransitionOverlay(
          'https://muse.ai', 'https://muse.ai')).assertFalse();
        expect(shouldArmTransitionOverlay(
          'https://www.muse.ai/chat', 'https://muse.ai')).assertFalse();
        expect(shouldArmTransitionOverlay(
          'https://auth.muse.ai/login', 'https://muse.ai')).assertFalse();
      });

      it('leavingAnOAuthPageForHomeArmsTheOverlay', 0, () => {
        // Cross-document navigation away from a third-party auth page: the
        // old surface is destroyed, so the cover is legitimate.
        expect(shouldArmTransitionOverlay(
          'https://accounts.google.com/o/oauth2/v2/auth?client_id=abc',
          'https://muse.ai')).assertTrue();
        expect(shouldArmTransitionOverlay(
          'https://appleid.apple.com/auth/authorize', 'https://muse.ai')).assertTrue();
      });

      it('unknownPreviousSurfaceFailsSafeAndArms', 0, () => {
        // Controller not attached / getUrl() threw / blank surface: covering
        // an unknown surface is always preferable to exposing a blank one.
        expect(shouldArmTransitionOverlay('', 'https://muse.ai')).assertTrue();
        expect(shouldArmTransitionOverlay('   ', 'https://muse.ai')).assertTrue();
        expect(shouldArmTransitionOverlay('about:blank', 'https://muse.ai')).assertTrue();
        expect(shouldArmTransitionOverlay('not a url', 'https://muse.ai')).assertTrue();
      });

      it('invalidOrLocalTargetsNeverArm', 0, () => {
        // No navigation target (or a local target that paints from memory):
        // there is no multi-second blank window to cover.
        expect(shouldArmTransitionOverlay('https://muse.ai', '')).assertFalse();
        expect(shouldArmTransitionOverlay('https://muse.ai', '   ')).assertFalse();
        expect(shouldArmTransitionOverlay('https://muse.ai',
          'resource://rawfile/fp_selftest.html')).assertFalse();
        expect(shouldArmTransitionOverlay('resource://rawfile/web_error.html',
          'about:blank')).assertFalse();
        expect(shouldArmTransitionOverlay('resource://rawfile/fp_selftest.html',
          'javascript:alert(1)')).assertFalse();
      });

      it('comparisonIsTrimmedAndCaseInsensitive', 0, () => {
        expect(shouldArmTransitionOverlay(
          '  HTTPS://MUSE.AI/FEED  ', '  https://muse.ai/goals  ')).assertFalse();
        expect(shouldArmTransitionOverlay(
          'RESOURCE://RAWFILE/FP_SELFTEST.HTML', 'HTTPS://MUSE.AI')).assertTrue();
      });
    });

    describe('startupOverlayRetirement', () => {
      it('onlyRealContentRetiresTheOverlay', 0, () => {
        // Iteration 18B Experiment A: `onPageVisible` must NEVER retire the
        // overlay (it destroyed the LoadingProgress animation on the
        // navigation-commit vsync frame — the VizCompositorTh SIGSEGV
        // timing). FCP / page end / the local error page are the only
        // retirement events, and no timer is ever involved.
        expect(retiresStartupOverlay(StartupOverlayEvent.PAGE_VISIBLE)).assertFalse();
        expect(retiresStartupOverlay(StartupOverlayEvent.FIRST_CONTENTFUL_PAINT)).assertTrue();
        expect(retiresStartupOverlay(StartupOverlayEvent.PAGE_END)).assertTrue();
        expect(retiresStartupOverlay(StartupOverlayEvent.ERROR_PAGE)).assertTrue();
      });
    });

    // ---------- Iteration 9H: Accept-Language header policy ----------

    describe('acceptLanguageHeader', () => {
      it('personaValuePassesThrough', 0, () => {
        expect(sanitizeAcceptLanguage('en-US,en;q=0.9')).assertEqual('en-US,en;q=0.9');
        expect(sanitizeAcceptLanguage('  en-US,en;q=0.9  ')).assertEqual('en-US,en;q=0.9');
      });

      it('crlfCannotInjectASecondHeader', 0, () => {
        const value: string = sanitizeAcceptLanguage('en-US\r\nX-Evil: 1');
        expect(value.indexOf('\r')).assertEqual(-1);
        expect(value.indexOf('\n')).assertEqual(-1);
        expect(value).assertEqual('en-US X-Evil: 1');
      });

      it('controlAndNonAsciiBytesAreDropped', 0, () => {
        expect(sanitizeAcceptLanguage('en-US\u0000\u0007,en')).assertEqual('en-US,en');
        // Non-ASCII cannot travel in a header value; the trailing separator
        // left behind is trimmed instead of reaching the wire.
        expect(sanitizeAcceptLanguage('en-US,中文')).assertEqual('en-US');
      });

      it('emptyOrPunctuationOnlyFallsBackToUsDefault', 0, () => {
        expect(sanitizeAcceptLanguage('')).assertEqual(DEFAULT_ACCEPT_LANGUAGE);
        expect(sanitizeAcceptLanguage('   ')).assertEqual(DEFAULT_ACCEPT_LANGUAGE);
        expect(sanitizeAcceptLanguage(';;,')).assertEqual(DEFAULT_ACCEPT_LANGUAGE);
        expect(sanitizeAcceptLanguage('\r\n\t')).assertEqual(DEFAULT_ACCEPT_LANGUAGE);
      });

      it('overlongValueFallsBackToUsDefault', 0, () => {
        let long: string = 'en-US';
        while (long.length <= 128) {
          long += ',en';
        }
        expect(sanitizeAcceptLanguage(long)).assertEqual(DEFAULT_ACCEPT_LANGUAGE);
      });

      it('buildsExactlyOneSafeHeader', 0, () => {
        const headers = buildAcceptLanguageHeaders('en-US,en;q=0.9');
        expect(headers.length).assertEqual(1);
        expect(headers[0].headerKey).assertEqual('Accept-Language');
        expect(headers[0].headerValue).assertEqual('en-US,en;q=0.9');
        const hostile = buildAcceptLanguageHeaders('en-US\r\nX-Evil: 1');
        expect(hostile.length).assertEqual(1);
        expect(hostile[0].headerValue.indexOf('\r')).assertEqual(-1);
      });
    });

    // ---------- Iteration 9H: incognito flag policy (D8) ----------

    describe('incognitoFlagPolicy', () => {
      it('onlyLiteralTrueEnablesIncognito', 0, () => {
        // Persistent accounts (M1, M2…) must always mount with false; only
        // the ephemeral 无痕 profile may mount with true. The host is keyed
        // and remounted on every switch, so ArkWeb re-reads this flag at Web
        // creation instead of keeping a stale incognito value.
        expect(resolveIncognitoMode(true)).assertTrue();
        expect(resolveIncognitoMode(false)).assertFalse();
      });
    });

    // ---------- Iteration 13C: 120 Hz displaySync idle window ----------

    describe('frameRateBoostPolicy', () => {
      it('idleWindowIsSixHundredMs', 0, () => {
        expect(FRAME_BOOST_IDLE_MS).assertEqual(600);
      });

      it('keepsBoostWhileInteractionIsFresh', 0, () => {
        expect(shouldKeepFrameBoost(1000, 1000)).assertTrue();
        expect(shouldKeepFrameBoost(1000, 1300)).assertTrue();
        expect(shouldKeepFrameBoost(1000, 1599)).assertTrue();
      });

      it('stopsBoostAfterIdleWindow', 0, () => {
        // 600 ms of no touch/scroll samples: stop the 120 Hz request so a
        // statically read page drops back to the system frame rate.
        expect(shouldKeepFrameBoost(1000, 1600)).assertFalse();
        expect(shouldKeepFrameBoost(1000, 5000)).assertFalse();
      });

      it('backwardsClockStopsBoostInsteadOfSticking', 0, () => {
        // A wall-clock jump backwards must never pin the panel at 120 Hz.
        expect(shouldKeepFrameBoost(1000, 500)).assertFalse();
      });
    });

    // ---------- Iteration 13C: bounded same-origin prefetch ----------

    describe('prefetchPolicy', () => {
      it('admitsOnlyPostGateAttachedMuseUrls', 0, () => {
        const now: number = 10000;
        expect(shouldPrefetchMuseUrl('https://muse.ai/chat/1', true, true, '', 0, now))
          .assertTrue();
        // Closed gate: a prefetch would open a direct socket outside the tunnel.
        expect(shouldPrefetchMuseUrl('https://muse.ai/chat/1', false, true, '', 0, now))
          .assertFalse();
        // Controller not attached yet.
        expect(shouldPrefetchMuseUrl('https://muse.ai/chat/1', true, false, '', 0, now))
          .assertFalse();
      });

      it('rejectsNonMuseAndLookalikeOrigins', 0, () => {
        const now: number = 10000;
        expect(shouldPrefetchMuseUrl('https://evil.com/x', true, true, '', 0, now))
          .assertFalse();
        expect(shouldPrefetchMuseUrl('https://muse.ai.evil.com/x', true, true, '', 0, now))
          .assertFalse();
        expect(shouldPrefetchMuseUrl('http://muse.ai/x', true, true, '', 0, now))
          .assertFalse();
        expect(shouldPrefetchMuseUrl('resource://rawfile/fp_selftest.html', true, true, '', 0, now))
          .assertFalse();
        expect(shouldPrefetchMuseUrl('   ', true, true, '', 0, now)).assertFalse();
      });

      it('throttlesSameUrlForFiveHundredMs', 0, () => {
        const lastAt: number = 10000;
        const target: string = 'https://muse.ai/a';
        expect(shouldPrefetchMuseUrl(target, true, true, target, lastAt, lastAt))
          .assertFalse();
        expect(shouldPrefetchMuseUrl(target, true, true, target, lastAt,
          lastAt + PREFETCH_MIN_INTERVAL_MS - 1)).assertFalse();
        // The documented engine window has fully elapsed: admitted again.
        expect(shouldPrefetchMuseUrl(target, true, true, target, lastAt,
          lastAt + PREFETCH_MIN_INTERVAL_MS)).assertTrue();
      });

      it('differentMuseUrlBypassesSameUrlThrottle', 0, () => {
        expect(shouldPrefetchMuseUrl('https://muse.ai/b', true, true,
          'https://muse.ai/a', 10000, 10001)).assertTrue();
      });

      it('backwardsClockDoesNotLatchThrottle', 0, () => {
        // Negative elapsed must not suppress the URL until the clock catches
        // up; a fresh call after a clock change is admitted.
        expect(shouldPrefetchMuseUrl('https://muse.ai/a', true, true,
          'https://muse.ai/a', 10000, 500)).assertTrue();
      });
    });

    // ---------- Iter 34C: web permission grant filtering (P1-5) ----------

    describe('webPermissionGrantFilter', () => {
      it('stripsUnvettedResourcesFromMixedRequests', 0, () => {
        // A hostile mixed request must NEVER smuggle a resource the consent
        // dialog never showed (e.g. TYPE_PROTECTED_MEDIA_ID) through the
        // grant() call.
        const mixed: Array<string> = [
          'TYPE_AUDIO_CAPTURE', 'TYPE_PROTECTED_MEDIA_ID', 'TYPE_VIDEO_CAPTURE', 'TYPE_MIDI'
        ];
        const grantable: Array<string> = filterGrantableWebResources(mixed);
        expect(grantable.length).assertEqual(2);
        expect(grantable[0]).assertEqual('TYPE_AUDIO_CAPTURE');
        expect(grantable[1]).assertEqual('TYPE_VIDEO_CAPTURE');
        expect(grantable.includes('TYPE_PROTECTED_MEDIA_ID')).assertFalse();
        expect(grantable.includes('TYPE_MIDI')).assertFalse();
      });

      it('returnsEmptySoCallersDenyWhenNothingGrantableRemains', 0, () => {
        expect(filterGrantableWebResources(['TYPE_PROTECTED_MEDIA_ID']).length).assertEqual(0);
        expect(filterGrantableWebResources([]).length).assertEqual(0);
        expect(filterGrantableWebResources(['TYPE_MIDI', 'TYPE_CLIPBOARD']).length).assertEqual(0);
      });

      it('collapsesDuplicatesAndKeepsOrder', 0, () => {
        const grantable: Array<string> = filterGrantableWebResources(
          ['TYPE_VIDEO_CAPTURE', 'TYPE_VIDEO_CAPTURE', 'TYPE_AUDIO_CAPTURE']);
        expect(grantable.length).assertEqual(2);
        expect(grantable[0]).assertEqual('TYPE_VIDEO_CAPTURE');
        expect(grantable[1]).assertEqual('TYPE_AUDIO_CAPTURE');
      });
    });

    // ---------- Iter 34C: shared notify payload sentinel (P1-2) ----------

    describe('notifyPayloadSentinel', () => {
      it('isStableAcrossModules', 0, () => {
        // AppCoordinator (iter34e) imports this exact shared constant, so the
        // literal may never drift.
        expect(NOTIFY_PAYLOAD_SENTINEL).assertEqual('__payload__');
      });

      it('notifyPayloadDeliversJsonWithSentinelTag', 0, () => {
        const bridge: MuseNotifyBridge = new MuseNotifyBridge();
        let seenTitle: string = '';
        let seenBody: string = '';
        let seenTag: string = '';
        bridge.onNotify = (title: string, body: string, tag: string): void => {
          seenTitle = title;
          seenBody = body;
          seenTag = tag;
        };
        bridge.notifyPayload('{"kind":"message"}');
        expect(seenTitle).assertEqual('{"kind":"message"}');
        expect(seenBody).assertEqual('');
        expect(seenTag).assertEqual(NOTIFY_PAYLOAD_SENTINEL);
      });
    });

    // ---------- Iter 34C: OAuth popup attach-load policy (P2-13) ----------

    describe('oauthPopupAttachLoadPolicy', () => {
      it('loadsOnlyOpenerReleasedHttpLinks', 0, () => {
        // Plain target=_blank links release the opener and load on attach.
        expect(shouldLoadPopupOnAttach(true, 'https://muse.ai/article')).assertTrue();
        expect(shouldLoadPopupOnAttach(true, 'http://example.com/a')).assertTrue();
        expect(shouldLoadPopupOnAttach(true, '  HTTPS://Example.com/X  ')).assertTrue();
      });

      it('neverReloadsOpenerBoundPopups', 0, () => {
        // window.open('', name) + form submit: the opener owns the document;
        // stop()+load() here would destroy the login form it wrote.
        expect(shouldLoadPopupOnAttach(false, 'https://accounts.google.com/o/oauth2'))
          .assertFalse();
        expect(shouldLoadPopupOnAttach(false, 'about:blank')).assertFalse();
      });

      it('refusesNonHttpTargetsEvenWhenReleased', 0, () => {
        expect(shouldLoadPopupOnAttach(true, 'about:blank')).assertFalse();
        expect(shouldLoadPopupOnAttach(true, 'data:text/html,hello')).assertFalse();
        expect(shouldLoadPopupOnAttach(true, 'resource://rawfile/x.html')).assertFalse();
        expect(shouldLoadPopupOnAttach(true, '')).assertFalse();
      });
    });

    // ---------- Iter 34C: Want nonce parsing ceiling (P2-8) ----------

    describe('wantNonceParsing', () => {
      it('preservesDateNowScaleNonces', 0, () => {
        // A Date.now()-scale nonce must survive the Want parse intact; the
        // old 32-bit clamp truncated every value to 2147483647.
        expect(MAX_WANT_NONCE).assertEqual(Number.MAX_SAFE_INTEGER);
        expect(parseBoundedWantNumber('1700000000001', MAX_WANT_NONCE))
          .assertEqual(1700000000001);
        expect(parseBoundedWantNumber('2147483648', MAX_WANT_NONCE))
          .assertEqual(2147483648);
      });

      it('keepsNotificationIdsInInt32Range', 0, () => {
        // notificationId stays on the 32-bit ceiling.
        expect(MAX_WANT_NUMBER).assertEqual(2147483647);
        expect(parseBoundedWantNumber('42', MAX_WANT_NUMBER)).assertEqual(42);
        expect(parseBoundedWantNumber('9999999999999', MAX_WANT_NUMBER))
          .assertEqual(MAX_WANT_NUMBER);
      });

      it('stopsAtFirstNonDigitAndRejectsJunk', 0, () => {
        expect(parseBoundedWantNumber('', MAX_WANT_NONCE)).assertEqual(0);
        expect(parseBoundedWantNumber('12x34', MAX_WANT_NONCE)).assertEqual(12);
        expect(parseBoundedWantNumber('1700000000001x', MAX_WANT_NONCE))
          .assertEqual(1700000000001);
        expect(parseBoundedWantNumber('not-a-number', MAX_WANT_NONCE)).assertEqual(0);
        expect(parseBoundedWantNumber('-5', MAX_WANT_NONCE)).assertEqual(0);
      });
    });

    // ---------- Iter 34C: bottom inset publication policy (P2-16) ----------

    describe('bottomInsetPublicationPolicy', () => {
      it('ignoresPreMeasurementZeros', 0, () => {
        // Before any real measurement, a zero sample must not wipe the
        // first-frame spacer.
        expect(shouldPublishBottomInsetVp(0, false)).assertFalse();
      });

      it('honorsRealZeroAfterMeasurement', 0, () => {
        // Hidden gesture bar / rotation / desktop mode: the zero is real and
        // must collapse the spacer.
        expect(shouldPublishBottomInsetVp(0, true)).assertTrue();
      });

      it('publishesPositiveSamples', 0, () => {
        expect(shouldPublishBottomInsetVp(34, false)).assertTrue();
        expect(shouldPublishBottomInsetVp(34, true)).assertTrue();
      });

      it('rejectsInvalidSamples', 0, () => {
        expect(shouldPublishBottomInsetVp(-1, true)).assertFalse();
        expect(shouldPublishBottomInsetVp(NaN, true)).assertFalse();
        expect(shouldPublishBottomInsetVp(Number.POSITIVE_INFINITY, true)).assertFalse();
      });
    });

    // ---------- Iter 34C: post-gate prewarm deferral invariant (P2-17) ----------

    describe('postGatePrewarmDeferral', () => {
      it('neverAllowsAnUngatedOrStaleWarmUp', 0, () => {
        // The ONLY warm-up after gate open is the deferred pass; removing
        // the synchronous prewarm must not make it run outside its guards.
        expect(POST_GATE_PREWARM_DEFER_MS).assertEqual(450);
        expect(shouldRunDeferredPostGatePrewarm(false, 3, 3)).assertFalse();
        expect(shouldRunDeferredPostGatePrewarm(true, 3, 3)).assertTrue();
        expect(shouldRunDeferredPostGatePrewarm(true, 4, 3)).assertFalse();
      });
    });
  });
}
