/**
 * StartupTimingPolicy.test.ets — pins for the pure Iter 38D startup contracts.
 *
 * Covers:
 *  - monotonic `StartupTimelineTracker` deltas, including the explicit
 *    `ATTACH -> LOAD_DISPATCH` vs `LOAD_DISPATCH -> PAGE_BEGIN` split;
 *  - missing anchors, backwards clocks and invalid timestamps -> -1;
 *  - the ONE compact numeric/label-only log line (zero PII);
 *  - every fail-closed cold-cookie-restore path (dirty/missing/corrupt
 *    marker, incognito, owner mismatch, epoch mismatch, zero/negative epoch)
 *    and the clean-matching skip + serialize/parse round trip;
 *  - exact UTF-8 byte lengths for ASCII, 2-byte, 3-byte CJK and 4-byte
 *    emoji/surrogate pairs, lone surrogates, and bundle summation;
 *  - Iter 42B process-shared coordinator bootstrap: the single-flight
 *    `BootstrapInitGate` (exactly one start per attempt, retry after failure,
 *    no re-run after success), the explicit-anchor precedence that keeps the
 *    timeline aligned with the AbilityStage timestamp, listener re-attach
 *    replaying the latest snapshot immediately, and `disposeShared()`
 *    clearing the singleton.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/StartupTimingPolicy.test.ets and
 * entry/src/ohosTest/ets/test/StartupTimingPolicy.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  COOKIE_RESTORE_REASON_CLEAN_MATCH,
  COOKIE_RESTORE_REASON_DIRTY_MARKER,
  COOKIE_RESTORE_REASON_EPOCH_MISMATCH,
  COOKIE_RESTORE_REASON_INCOGNITO,
  COOKIE_RESTORE_REASON_INVALID_INPUT,
  COOKIE_RESTORE_REASON_INVALID_MARKER,
  COOKIE_RESTORE_REASON_JAR_EMPTY_MISMATCH,
  COOKIE_RESTORE_REASON_MISSING_MARKER,
  COOKIE_RESTORE_REASON_PROFILE_MISMATCH,
  CookieJarStateMarker,
  CookieRestoreDecision,
  evaluateColdCookieRestorePolicy,
  evaluateColdCookieRestoreWithLiveJar,
  formatStartupTimelineLog,
  measureScriptBundleBytes,
  parseCookieJarMarker,
  ScriptBundleReport,
  ScriptSourceEntry,
  serializeCookieJarMarker,
  shouldSkipRedundantColdCookieRestore,
  STARTUP_UNAVAILABLE_MS,
  StartupPhase,
  StartupTimelineSummary,
  StartupTimelineTracker,
  utf8ByteLength
} from '../../../main/ets/web/StartupTimingPolicy';
import {
  AppCoordinator,
  AppUiSnapshot,
  BfCacheRelaxSchedule,
  BootstrapInitGate,
  createBfCacheRelaxSchedule,
  resolveStartupAnchorMs,
  resolveBfCacheRelaxDelay,
  shouldJoinInFlightInit
} from '../../../main/ets/app/AppCoordinator';

/** Typed marker fixture keeps object literals ArkTS-clean. */
function markerOf(owner: string, clean: boolean, epoch: number,
  updated: number): CookieJarStateMarker {
  const marker: CookieJarStateMarker = {
    ownerProfileId: owner,
    clean: clean,
    jarEpoch: epoch,
    updatedAtMs: updated
  };
  return marker;
}

/** ASCII letter only (timeline labels). */
function isAsciiLetter(ch: string): boolean {
  const code: number = ch.charCodeAt(0);
  return (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

/** Optional '-' + digits + optional 'ms' (timeline numeric values). */
function isNumericToken(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  let i: number = 0;
  if (value.charAt(0) === '-') {
    i = 1;
  }
  let digits: number = 0;
  while (i < value.length) {
    const code: number = value.charCodeAt(i);
    if (code < 48 || code > 57) {
      break;
    }
    digits++;
    i++;
  }
  if (digits === 0) {
    return false;
  }
  const rest: string = value.substring(i);
  return rest.length === 0 || rest === 'ms';
}

/** Every whitespace-separated token on the line must be `label=number`. */
function isNumericLabelLine(line: string): boolean {
  if (!line.startsWith('startup ')) {
    return false;
  }
  if (line.indexOf('\n') >= 0 || line.indexOf('\r') >= 0) {
    return false;
  }
  const tokens: Array<string> = line.substring(8).split(' ');
  for (let i = 0; i < tokens.length; i++) {
    const token: string = tokens[i];
    const eq: number = token.indexOf('=');
    if (eq <= 0 || eq === token.length - 1) {
      return false;
    }
    const label: string = token.substring(0, eq);
    const value: string = token.substring(eq + 1);
    for (let j = 0; j < label.length; j++) {
      if (!isAsciiLetter(label.charAt(j))) {
        return false;
      }
    }
    if (!isNumericToken(value)) {
      return false;
    }
  }
  return true;
}

export default function startupTimingPolicyTest() {
  describe('startupTimelineTracker', () => {
    it('fullMonotonicTimeline_exactDeltas', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      expect(tracker.mark(StartupPhase.STAGE, 1120)).assertTrue();
      expect(tracker.mark(StartupPhase.COORDINATOR_INIT, 1300)).assertTrue();
      expect(tracker.mark(StartupPhase.WEB_MOUNT, 1400)).assertTrue();
      expect(tracker.mark(StartupPhase.ATTACH, 1500)).assertTrue();
      expect(tracker.mark(StartupPhase.FAST_GATE_OPEN, 1700)).assertTrue();
      expect(tracker.mark(StartupPhase.LOAD_DISPATCH, 1800)).assertTrue();
      expect(tracker.mark(StartupPhase.PAGE_BEGIN, 2600)).assertTrue();
      expect(tracker.mark(StartupPhase.FCP, 3200)).assertTrue();
      expect(tracker.mark(StartupPhase.OVERLAY_RETIRED, 3300)).assertTrue();
      expect(tracker.mark(StartupPhase.PAGE_END, 4000)).assertTrue();
      expect(tracker.mark(StartupPhase.INTERACTIVE, 4500)).assertTrue();

      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.launchToStageMs).assertEqual(120);
      expect(summary.stageToCoordinatorInitMs).assertEqual(180);
      expect(summary.coordinatorInitToWebMountMs).assertEqual(100);
      expect(summary.webMountToAttachMs).assertEqual(100);
      expect(summary.attachToFastGateOpenMs).assertEqual(200);
      expect(summary.fastGateOpenToLoadDispatchMs).assertEqual(100);
      // The old attachToBegin blind spot is split into these two fields.
      expect(summary.attachToLoadDispatchMs).assertEqual(300);
      expect(summary.loadDispatchToPageBeginMs).assertEqual(800);
      expect(summary.pageBeginToFcpMs).assertEqual(600);
      expect(summary.fcpToOverlayRetiredMs).assertEqual(100);
      expect(summary.overlayRetiredToPageEndMs).assertEqual(700);
      expect(summary.pageEndToInteractiveMs).assertEqual(500);
      expect(summary.launchToCoordinatorInitMs).assertEqual(300);
      expect(summary.launchToAttachMs).assertEqual(500);
      expect(summary.launchToFastGateOpenMs).assertEqual(700);
      expect(summary.launchToLoadDispatchMs).assertEqual(800);
      expect(summary.launchToPageBeginMs).assertEqual(1600);
      expect(summary.launchToFcpMs).assertEqual(2200);
      expect(summary.launchToOverlayRetiredMs).assertEqual(2300);
      expect(summary.launchToPageEndMs).assertEqual(3000);
      expect(summary.launchToInteractiveMs).assertEqual(3500);
      expect(summary.loadDispatchToInteractiveMs).assertEqual(2700);
      expect(summary.fcpToInteractiveMs).assertEqual(1300);
      expect(summary.missingPhaseCount).assertEqual(0);
    });

    it('attachToBegin_isNotConflatedWithDispatch', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(0);
      tracker.mark(StartupPhase.ATTACH, 500);
      tracker.mark(StartupPhase.LOAD_DISPATCH, 900);
      tracker.mark(StartupPhase.PAGE_BEGIN, 5400);
      const summary: StartupTimelineSummary = tracker.snapshot();
      // Pre-dispatch work and post-dispatch network TTFB stay separate.
      expect(summary.attachToLoadDispatchMs).assertEqual(400);
      expect(summary.loadDispatchToPageBeginMs).assertEqual(4500);
      expect(summary.attachToLoadDispatchMs + summary.loadDispatchToPageBeginMs)
        .assertEqual(4900);
    });

    it('missingPhase_returnsMinusOne', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      tracker.mark(StartupPhase.STAGE, 1100);
      tracker.mark(StartupPhase.ATTACH, 1400);
      tracker.mark(StartupPhase.LOAD_DISPATCH, 1600);
      tracker.mark(StartupPhase.PAGE_BEGIN, 2000);
      tracker.mark(StartupPhase.FCP, 2600);
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.launchToStageMs).assertEqual(100);
      expect(summary.stageToCoordinatorInitMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.attachToFastGateOpenMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.fastGateOpenToLoadDispatchMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      // Anchored pairs that ARE present still compute exactly.
      expect(summary.attachToLoadDispatchMs).assertEqual(200);
      expect(summary.loadDispatchToPageBeginMs).assertEqual(400);
      expect(summary.pageBeginToFcpMs).assertEqual(600);
      expect(summary.launchToLoadDispatchMs).assertEqual(600);
      expect(summary.launchToFcpMs).assertEqual(1600);
      // Missing: COORDINATOR_INIT, WEB_MOUNT, FAST_GATE_OPEN, OVERLAY_RETIRED,
      // PAGE_END, INTERACTIVE.
      expect(summary.missingPhaseCount).assertEqual(6);
    });

    it('backwardsClock_returnsMinusOne', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      tracker.mark(StartupPhase.LOAD_DISPATCH, 2000);
      tracker.mark(StartupPhase.PAGE_BEGIN, 1500);
      tracker.mark(StartupPhase.FCP, 1400);
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.loadDispatchToPageBeginMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.pageBeginToFcpMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.attachToLoadDispatchMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      // Absolute launch anchors remain individually valid.
      expect(summary.launchToLoadDispatchMs).assertEqual(1000);
      expect(summary.launchToFcpMs).assertEqual(400);
    });

    it('invalidTimestamps_areRejected', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(500);
      expect(tracker.mark(StartupPhase.STAGE, NaN)).assertFalse();
      expect(tracker.mark(StartupPhase.STAGE, -5)).assertFalse();
      expect(tracker.mark(StartupPhase.STAGE, Infinity)).assertFalse();
      expect(tracker.timestampOf(StartupPhase.STAGE)).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(tracker.hasPhase(StartupPhase.STAGE)).assertFalse();

      // Valid marks round to whole milliseconds.
      expect(tracker.mark(StartupPhase.PAGE_BEGIN, 1234.6)).assertTrue();
      expect(tracker.timestampOf(StartupPhase.PAGE_BEGIN)).assertEqual(1235);
      expect(tracker.mark(StartupPhase.STAGE, 0)).assertTrue();
      expect(tracker.timestampOf(StartupPhase.STAGE)).assertEqual(0);

      // Invalid launch input leaves the origin unset.
      tracker.markLaunch(NaN);
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.launchToStageMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.launchToPageBeginMs).assertEqual(STARTUP_UNAVAILABLE_MS);
    });

    it('missingLaunch_makesLaunchDeltasUnavailable', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker();
      tracker.mark(StartupPhase.STAGE, 1000);
      tracker.mark(StartupPhase.ATTACH, 1500);
      tracker.mark(StartupPhase.LOAD_DISPATCH, 2000);
      tracker.mark(StartupPhase.FCP, 3000);
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.launchToStageMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.launchToAttachMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.launchToLoadDispatchMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.launchToFcpMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.attachToLoadDispatchMs).assertEqual(500);
    });

    it('reset_clearsEveryMark', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      tracker.mark(StartupPhase.STAGE, 1100);
      tracker.mark(StartupPhase.FCP, 2000);
      expect(tracker.snapshot().launchToFcpMs).assertEqual(1000);
      tracker.reset();
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.launchToStageMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.launchToFcpMs).assertEqual(STARTUP_UNAVAILABLE_MS);
      expect(summary.missingPhaseCount).assertEqual(11);
      expect(tracker.hasPhase(StartupPhase.STAGE)).assertFalse();
    });

    it('markFcpRelative_anchorsOnPageBegin', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      tracker.mark(StartupPhase.PAGE_BEGIN, 2000);
      expect(tracker.markFcpRelative(500)).assertTrue();
      expect(tracker.timestampOf(StartupPhase.FCP)).assertEqual(2500);
      const summary: StartupTimelineSummary = tracker.snapshot();
      expect(summary.pageBeginToFcpMs).assertEqual(500);
      expect(summary.launchToFcpMs).assertEqual(1500);

      const empty: StartupTimelineTracker = new StartupTimelineTracker(1000);
      expect(empty.markFcpRelative(500)).assertFalse();
      empty.mark(StartupPhase.PAGE_BEGIN, 2000);
      expect(empty.markFcpRelative(NaN)).assertFalse();
      expect(empty.markFcpRelative(-1)).assertFalse();
      expect(empty.hasPhase(StartupPhase.FCP)).assertFalse();
    });

    it('formatLog_isNumericLabelOnlyAndPiiFree', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker(1000);
      tracker.mark(StartupPhase.STAGE, 1120);
      tracker.mark(StartupPhase.COORDINATOR_INIT, 1300);
      tracker.mark(StartupPhase.WEB_MOUNT, 1400);
      tracker.mark(StartupPhase.ATTACH, 1500);
      tracker.mark(StartupPhase.FAST_GATE_OPEN, 1700);
      tracker.mark(StartupPhase.LOAD_DISPATCH, 1800);
      tracker.mark(StartupPhase.PAGE_BEGIN, 2600);
      tracker.mark(StartupPhase.FCP, 3200);
      tracker.mark(StartupPhase.OVERLAY_RETIRED, 3300);
      const line: string = tracker.formatLog();
      expect(line).assertEqual(formatStartupTimelineLog(tracker.snapshot()));
      expect(isNumericLabelLine(line)).assertTrue();
      expect(line.indexOf('launchToFcp=2200ms') > -1).assertTrue();
      expect(line.indexOf('dispatchToBegin=800ms') > -1).assertTrue();
      expect(line.indexOf('attachToDispatch=300ms') > -1).assertTrue();
      expect(line.indexOf('missing=') > -1).assertTrue();
      // No URL, profile, node, cookie or secret surfaces may appear.
      expect(line.indexOf('/') < 0).assertTrue();
      expect(line.indexOf(':') < 0).assertTrue();
      expect(line.indexOf('@') < 0).assertTrue();
      expect(line.indexOf('http') < 0).assertTrue();
      expect(line.indexOf('muse') < 0).assertTrue();
      expect(line.indexOf('profile') < 0).assertTrue();
      expect(line.indexOf('node') < 0).assertTrue();
      expect(line.indexOf('cookie') < 0).assertTrue();
      expect(line.indexOf('secret') < 0).assertTrue();
      expect(line.length < 400).assertTrue();
    });

    it('formatLog_missingFieldsRenderMinusOne', 0, () => {
      const tracker: StartupTimelineTracker = new StartupTimelineTracker();
      tracker.mark(StartupPhase.STAGE, 1000);
      const summary: StartupTimelineSummary = tracker.snapshot();
      const line: string = formatStartupTimelineLog(summary);
      expect(isNumericLabelLine(line)).assertTrue();
      expect(line.indexOf('launchToFcp=-1ms') > -1).assertTrue();
      expect(line.indexOf('missing=10') > -1).assertTrue();
    });
  });

  describe('cookieRestorePolicy', () => {
    it('cleanMatchingRestart_skipsRedundantRestore', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 7);
      expect(decision.shouldSkipRestore).assertTrue();
      expect(decision.fullRestoreRequired).assertFalse();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_CLEAN_MATCH);
      expect(shouldSkipRedundantColdCookieRestore(marker, 'profile-a', false, 7)).assertTrue();
    });

    /**
     * Iter 44B: a clean marker is NOT enough — if the profile is known to
     * store cookies but the live jar is empty (external wipe / OS clear /
     * crash), the full HUKS restore must run and self-heal the session.
     */
    it('liveJarEmpty_failsClosedEvenOnCleanMarker', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const emptyJar: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(marker, 'profile-a', false, 7, 43, false);
      expect(emptyJar.shouldSkipRestore).assertFalse();
      expect(emptyJar.fullRestoreRequired).assertTrue();
      expect(emptyJar.reason).assertEqual(COOKIE_RESTORE_REASON_JAR_EMPTY_MISMATCH);

      // Live jar populated + clean marker -> the fast path still applies.
      const liveJar: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(marker, 'profile-a', false, 7, 43, true);
      expect(liveJar.shouldSkipRestore).assertTrue();
      expect(liveJar.reason).assertEqual(COOKIE_RESTORE_REASON_CLEAN_MATCH);

      // A profile that legitimately stores 0 cookies is never failed closed.
      const freshProfile: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(marker, 'profile-a', false, 7, 0, false);
      expect(freshProfile.shouldSkipRestore).assertTrue();

      // A marker that already fails the base policy keeps its original reason.
      const dirty: CookieJarStateMarker = markerOf('profile-a', false, 7, 1700000010000);
      const dirtyDecision: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(dirty, 'profile-a', false, 7, 43, false);
      expect(dirtyDecision.shouldSkipRestore).assertFalse();
      expect(dirtyDecision.reason).assertEqual(COOKIE_RESTORE_REASON_DIRTY_MARKER);

      // Mismatched owner still reports the profile mismatch, not jar-empty.
      const wrongOwner: CookieJarStateMarker = markerOf('profile-b', true, 7, 1700000010000);
      const wrongOwnerDecision: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(wrongOwner, 'profile-a', false, 7, 43, false);
      expect(wrongOwnerDecision.reason).assertEqual(COOKIE_RESTORE_REASON_PROFILE_MISMATCH);

      // Invalid expected count degrades to 0 (cannot prove an expectation).
      const unknownCount: CookieRestoreDecision =
        evaluateColdCookieRestoreWithLiveJar(marker, 'profile-a', false, 7, NaN, false);
      expect(unknownCount.shouldSkipRestore).assertTrue();
    });

    it('dirtyMarker_forcesFullRestore', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', false, 7, 1700000010000);
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 7);
      expect(decision.shouldSkipRestore).assertFalse();
      expect(decision.fullRestoreRequired).assertTrue();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_DIRTY_MARKER);
      expect(shouldSkipRedundantColdCookieRestore(marker, 'profile-a', false, 7)).assertFalse();
    });

    it('incognito_neverTrustsTheNormalJar', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(marker, 'profile-a', true, 7);
      expect(decision.shouldSkipRestore).assertFalse();
      expect(decision.fullRestoreRequired).assertTrue();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_INCOGNITO);
    });

    it('missingOrCorruptMarker_failsClosed', 0, () => {
      const missing: CookieJarStateMarker | null = parseCookieJarMarker('');
      expect(missing === null).assertTrue();
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(missing, 'profile-a', false, 7);
      expect(decision.shouldSkipRestore).assertFalse();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_MISSING_MARKER);

      const corruptJson: string = '{not valid json';
      expect(parseCookieJarMarker(corruptJson) === null).assertTrue();
      expect(parseCookieJarMarker('   ') === null).assertTrue();
      expect(parseCookieJarMarker('null') === null).assertTrue();
      expect(parseCookieJarMarker('[]') === null).assertTrue();
      expect(parseCookieJarMarker('123') === null).assertTrue();
      expect(parseCookieJarMarker('true') === null).assertTrue();
      // Well-formed object with missing/mistyped fields is malformed too.
      expect(parseCookieJarMarker('{}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":123,"clean":true,"jarEpoch":7,"updatedAtMs":1}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":"p","clean":"yes","jarEpoch":7,"updatedAtMs":1}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":"p","clean":true,"jarEpoch":7.5,"updatedAtMs":1}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":"p","clean":true,"jarEpoch":-1,"updatedAtMs":1}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":"p","clean":true,"jarEpoch":7,"updatedAtMs":-5}') === null).assertTrue();
      expect(parseCookieJarMarker(
        '{"ownerProfileId":"p","clean":true,"jarEpoch":7,"updatedAtMs":"x"}') === null).assertTrue();
    });

    it('ownerMismatch_forcesFullRestore', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-b', true, 7, 1700000010000);
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 7);
      expect(decision.shouldSkipRestore).assertFalse();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_PROFILE_MISMATCH);

      const emptyOwner: CookieJarStateMarker = markerOf('', true, 7, 1700000010000);
      expect(shouldSkipRedundantColdCookieRestore(emptyOwner, 'profile-a', false, 7))
        .assertFalse();
      expect(shouldSkipRedundantColdCookieRestore(marker, '', false, 7)).assertFalse();
    });

    it('epochMismatchOrZero_forcesFullRestore', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const mismatch: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 8);
      expect(mismatch.shouldSkipRestore).assertFalse();
      expect(mismatch.reason).assertEqual(COOKIE_RESTORE_REASON_EPOCH_MISMATCH);

      const zeroMarker: CookieJarStateMarker = markerOf('profile-a', true, 0, 1700000010000);
      const zeroDecision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(zeroMarker, 'profile-a', false, 7);
      expect(zeroDecision.shouldSkipRestore).assertFalse();
      expect(zeroDecision.reason).assertEqual(COOKIE_RESTORE_REASON_EPOCH_MISMATCH);

      // Invalid expected input fails closed before it can be trusted.
      const expectedZero: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(zeroMarker, 'profile-a', false, 0);
      expect(expectedZero.shouldSkipRestore).assertFalse();
      expect(expectedZero.reason).assertEqual(COOKIE_RESTORE_REASON_INVALID_INPUT);
      expect(shouldSkipRedundantColdCookieRestore(marker, 'profile-a', false, -3))
        .assertFalse();
      expect(shouldSkipRedundantColdCookieRestore(marker, 'profile-a', false, NaN))
        .assertFalse();
      expect(shouldSkipRedundantColdCookieRestore(marker, 'profile-a', false, 7.5))
        .assertFalse();
    });

    it('structurallyInvalidMarker_failsClosed', 0, () => {
      const nanEpoch: CookieJarStateMarker = {
        ownerProfileId: 'profile-a',
        clean: true,
        jarEpoch: NaN,
        updatedAtMs: 1700000010000
      };
      const decision: CookieRestoreDecision =
        evaluateColdCookieRestorePolicy(nanEpoch, 'profile-a', false, 7);
      expect(decision.shouldSkipRestore).assertFalse();
      expect(decision.reason).assertEqual(COOKIE_RESTORE_REASON_INVALID_MARKER);

      const negativeUpdated: CookieJarStateMarker = {
        ownerProfileId: 'profile-a',
        clean: true,
        jarEpoch: 7,
        updatedAtMs: -1
      };
      expect(shouldSkipRedundantColdCookieRestore(negativeUpdated, 'profile-a', false, 7))
        .assertFalse();
    });

    it('roundTrip_serializeParse_preservesFields', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const json: string = serializeCookieJarMarker(marker);
      const parsed: CookieJarStateMarker | null = parseCookieJarMarker(json);
      expect(parsed === null).assertFalse();
      if (parsed !== null) {
        expect(parsed.ownerProfileId).assertEqual('profile-a');
        expect(parsed.clean).assertTrue();
        expect(parsed.jarEpoch).assertEqual(7);
        expect(parsed.updatedAtMs).assertEqual(1700000010000);
        // Round-tripped marker still yields the clean skip.
        expect(shouldSkipRedundantColdCookieRestore(parsed, 'profile-a', false, 7))
          .assertTrue();
      }
    });

    it('serializeInvalidNumbers_isSanitized', 0, () => {
      const marker: CookieJarStateMarker = {
        ownerProfileId: 'profile-a',
        clean: false,
        jarEpoch: NaN,
        updatedAtMs: -5
      };
      const parsed: CookieJarStateMarker | null =
        parseCookieJarMarker(serializeCookieJarMarker(marker));
      expect(parsed === null).assertFalse();
      if (parsed !== null) {
        expect(parsed.jarEpoch).assertEqual(0);
        expect(parsed.updatedAtMs).assertEqual(0);
        expect(parsed.clean).assertFalse();
        expect(shouldSkipRedundantColdCookieRestore(parsed, 'profile-a', false, 7))
          .assertFalse();
      }
    });

    it('decisionFlags_areAlwaysInverse', 0, () => {
      const marker: CookieJarStateMarker = markerOf('profile-a', true, 7, 1700000010000);
      const cases: Array<CookieRestoreDecision> = [
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 7),
        evaluateColdCookieRestorePolicy(marker, 'profile-a', true, 7),
        evaluateColdCookieRestorePolicy(null, 'profile-a', false, 7),
        evaluateColdCookieRestorePolicy(marker, 'profile-b', false, 7),
        evaluateColdCookieRestorePolicy(marker, 'profile-a', false, 8)
      ];
      for (let i = 0; i < cases.length; i++) {
        expect(cases[i].fullRestoreRequired).assertEqual(!cases[i].shouldSkipRestore);
      }
    });
  });

  describe('scriptByteTelemetry', () => {
    it('asciiAndEmpty_areExact', 0, () => {
      expect(utf8ByteLength('')).assertEqual(0);
      expect(utf8ByteLength('a')).assertEqual(1);
      expect(utf8ByteLength('abc')).assertEqual(3);
      const ascii: string = 'var x = "hello"; // 123';
      expect(utf8ByteLength(ascii)).assertEqual(ascii.length);
    });

    it('twoByteLatin1_isTwoBytes', 0, () => {
      const eAcute: string = String.fromCodePoint(0xE9);
      expect(utf8ByteLength(eAcute)).assertEqual(2);
      expect(utf8ByteLength('a' + eAcute)).assertEqual(3);
    });

    it('threeByteCjk_isThreeBytes', 0, () => {
      const zhong: string = String.fromCodePoint(0x4E2D);
      const wen: string = String.fromCodePoint(0x6587);
      expect(utf8ByteLength(zhong)).assertEqual(3);
      expect(utf8ByteLength(zhong + wen)).assertEqual(6);
      expect(utf8ByteLength('a' + zhong + 'b')).assertEqual(5);
      expect(utf8ByteLength(zhong + zhong + zhong)).assertEqual(9);
    });

    it('fourByteEmoji_isFourBytes', 0, () => {
      const emoji: string = String.fromCodePoint(0x1F600);
      expect(emoji.length).assertEqual(2);
      expect(utf8ByteLength(emoji)).assertEqual(4);
      expect(utf8ByteLength('a' + emoji + 'b')).assertEqual(6);
      expect(utf8ByteLength(emoji + emoji)).assertEqual(8);
    });

    it('surrogatePair_isCountedOnce', 0, () => {
      const high: string = String.fromCharCode(0xD83D);
      const low: string = String.fromCharCode(0xDE00);
      const pair: string = high + low;
      const cp: number | undefined = pair.codePointAt(0);
      expect(cp === undefined ? 0 : cp).assertEqual(0x1F600);
      expect(pair.length).assertEqual(2);
      expect(utf8ByteLength(pair)).assertEqual(4);
    });

    it('loneSurrogate_isReplacementBytes', 0, () => {
      // A standards-compliant UTF-8 encoder emits U+FFFD (3 bytes).
      expect(utf8ByteLength(String.fromCharCode(0xD800))).assertEqual(3);
      expect(utf8ByteLength(String.fromCharCode(0xDFFF))).assertEqual(3);
      // A high surrogate followed by normal ASCII: 3 + 1.
      expect(utf8ByteLength(String.fromCharCode(0xD800) + 'a')).assertEqual(4);
    });

    it('bundleSumsEveryEntry', 0, () => {
      const cjk: string = String.fromCodePoint(0x4E2D);
      const emoji: string = String.fromCodePoint(0x1F600);
      const entries: Array<ScriptSourceEntry> = [
        { label: 'ASCII', script: 'abc' },
        { label: 'CJK', script: cjk + cjk },
        { label: 'EMOJI', script: emoji },
        { label: 'EMPTY', script: '' }
      ];
      const report: ScriptBundleReport = measureScriptBundleBytes(entries);
      expect(report.entries.length).assertEqual(4);
      expect(report.entries[0].label).assertEqual('ASCII');
      expect(report.entries[0].utf8Bytes).assertEqual(3);
      expect(report.entries[1].label).assertEqual('CJK');
      expect(report.entries[1].utf8Bytes).assertEqual(6);
      expect(report.entries[2].label).assertEqual('EMOJI');
      expect(report.entries[2].utf8Bytes).assertEqual(4);
      expect(report.entries[3].label).assertEqual('EMPTY');
      expect(report.entries[3].utf8Bytes).assertEqual(0);
      expect(report.totalBytes).assertEqual(13);
    });

    it('emptyBundle_isZero', 0, () => {
      const report: ScriptBundleReport = measureScriptBundleBytes([]);
      expect(report.entries.length).assertEqual(0);
      expect(report.totalBytes).assertEqual(0);
    });

    it('labelsDoNotChangeByteCounts', 0, () => {
      const entries: Array<ScriptSourceEntry> = [
        { label: 'ONE', script: 'abc' },
        { label: 'TWO', script: 'abc' }
      ];
      const report: ScriptBundleReport = measureScriptBundleBytes(entries);
      expect(report.entries[0].utf8Bytes).assertEqual(report.entries[1].utf8Bytes);
      expect(report.totalBytes).assertEqual(6);
    });

    it('reportNeverContainsScriptBodies', 0, () => {
      const secretBody: string = 'SUPER_SECRET_SCRIPT_BODY';
      const entries: Array<ScriptSourceEntry> = [
        { label: 'SECRET', script: secretBody }
      ];
      const report: ScriptBundleReport = measureScriptBundleBytes(entries);
      expect(report.entries[0].utf8Bytes).assertEqual(secretBody.length);
      expect(JSON.stringify(report).indexOf(secretBody) < 0).assertTrue();
    });
  });

  describe('sharedCoordinatorBootstrap', () => {
    it('singleFlightGateStartsExactlyOnceAndRefusesAfterSuccess', 0, () => {
      const gate: BootstrapInitGate = new BootstrapInitGate();
      expect(gate.isRunning()).assertFalse();
      expect(gate.isCompleted()).assertFalse();
      // EntryAbility preload wins the one and only start.
      expect(gate.tryBegin()).assertTrue();
      expect(gate.isRunning()).assertTrue();
      expect(gate.isCompleted()).assertFalse();
      // Index.aboutToAppear() (or a second ability) can never start again.
      expect(gate.tryBegin()).assertFalse();
      expect(gate.tryBegin()).assertFalse();
      gate.complete();
      expect(gate.isRunning()).assertFalse();
      expect(gate.isCompleted()).assertTrue();
      expect(gate.tryBegin()).assertFalse();
    });

    it('failedAttemptReleasesTheGateForRetry', 0, () => {
      const gate: BootstrapInitGate = new BootstrapInitGate();
      expect(gate.tryBegin()).assertTrue();
      gate.fail();
      expect(gate.isRunning()).assertFalse();
      expect(gate.isCompleted()).assertFalse();
      // P1-APP-14: the 重试初始化 path can start a fresh attempt.
      expect(gate.tryBegin()).assertTrue();
      gate.complete();
      expect(gate.tryBegin()).assertFalse();
    });

    it('joinRuleCoversCompletedAndInFlightOnly', 0, () => {
      expect(shouldJoinInFlightInit(false, false)).assertFalse();
      expect(shouldJoinInFlightInit(false, true)).assertTrue();
      expect(shouldJoinInFlightInit(true, false)).assertTrue();
      expect(shouldJoinInFlightInit(true, true)).assertTrue();
    });

    it('startupAnchorPrefersTheExplicitAbilityStageTimestamp', 0, () => {
      // EntryAbility hands over the real AbilityStage timestamp: launch and
      // STAGE stay anchored to the process entry, not to page appearance.
      expect(resolveStartupAnchorMs(1500, 1000, 9000)).assertEqual(1500);
      expect(resolveStartupAnchorMs(-1, 1000, 9000)).assertEqual(1000);
      expect(resolveStartupAnchorMs(0, 0, 9000)).assertEqual(9000);
      expect(resolveStartupAnchorMs(Number.NaN, Number.NaN, 1234.6)).assertEqual(1235);
      expect(resolveStartupAnchorMs(Number.POSITIVE_INFINITY, -5, -1)).assertEqual(0);
      expect(resolveStartupAnchorMs(-0.5, 2500, 9000)).assertEqual(2500);
    });

    it('bfCachePressureRestoreKeepsTheForegroundDeadline', 0, () => {
      const schedule: BfCacheRelaxSchedule = createBfCacheRelaxSchedule(1000);
      expect(schedule.pending).assertTrue();
      expect(schedule.deadlineMs).assertEqual(61000);
      expect(resolveBfCacheRelaxDelay(schedule, 1000)).assertEqual(60000);
    });

    it('bfCachePressureRestoreRetainsRemainingTimeAcrossHideShow', 0, () => {
      const schedule: BfCacheRelaxSchedule = createBfCacheRelaxSchedule(1000);
      // onPageHide pauses only the timer; the deadline stays authoritative.
      expect(resolveBfCacheRelaxDelay(schedule, 11000)).assertEqual(50000);
      // A foreground return after the deadline restores immediately.
      expect(resolveBfCacheRelaxDelay(schedule, 61000)).assertEqual(0);
    });

    it('bfCachePressureRestoreNeverCreatesDuplicateDeadlineOnResume', 0, () => {
      const schedule: BfCacheRelaxSchedule = createBfCacheRelaxSchedule(1000);
      const resumedAt: number = 21000;
      const firstDelay: number = resolveBfCacheRelaxDelay(schedule, resumedAt);
      const secondDelay: number = resolveBfCacheRelaxDelay(schedule, resumedAt);
      expect(firstDelay).assertEqual(40000);
      expect(secondDelay).assertEqual(firstDelay);
      expect(schedule.deadlineMs).assertEqual(61000);
    });

    it('bfCachePressureRestoreIgnoresDisposedOrInvalidSchedules', 0, () => {
      const disposed: BfCacheRelaxSchedule = { pending: false, deadlineMs: 61000 };
      expect(resolveBfCacheRelaxDelay(disposed, 2000)).assertEqual(-1);
      const invalid: BfCacheRelaxSchedule = { pending: true, deadlineMs: Number.NaN };
      expect(resolveBfCacheRelaxDelay(invalid, 2000)).assertEqual(-1);
      expect(resolveBfCacheRelaxDelay(invalid, Number.NaN)).assertEqual(-1);
    });

    it('resubscribeReplaysTheLatestSnapshotImmediately', 0, () => {
      const coordinator: AppCoordinator = new AppCoordinator();
      const initial: AppUiSnapshot = coordinator.getSnapshot();
      expect(initial.initialized).assertFalse();
      let firstDeliveries: number = 0;
      let firstSnapshot: AppUiSnapshot = initial;
      const unsubscribe: () => void = coordinator.subscribe((snap: AppUiSnapshot): void => {
        firstDeliveries++;
        firstSnapshot = snap;
      });
      // Imperative hand-off: the listener is invoked synchronously with the
      // CURRENT snapshot, so a page that appears AFTER init completed can
      // never miss the `initialized === true` render.
      expect(firstDeliveries).assertEqual(1);
      expect(firstSnapshot === initial).assertTrue();
      unsubscribe();
      let secondDeliveries: number = 0;
      const unsubscribeSecond: () => void =
        coordinator.subscribe((snap: AppUiSnapshot): void => {
          secondDeliveries++;
        });
      expect(secondDeliveries).assertEqual(1);
      unsubscribeSecond();
    });

    it('sharedSingletonIsReusedAndDisposeClearsIt', 0, () => {
      const first: AppCoordinator = AppCoordinator.acquireShared();
      const second: AppCoordinator = AppCoordinator.acquireShared();
      expect(first === second).assertTrue();
      expect(AppCoordinator.peekShared() === first).assertTrue();
      // EntryAbility.onDestroy(): the singleton is disposed and reset so a
      // recreated ability preloads a clean instance.
      AppCoordinator.disposeShared();
      expect(AppCoordinator.peekShared() === null).assertTrue();
    });
  });
}
