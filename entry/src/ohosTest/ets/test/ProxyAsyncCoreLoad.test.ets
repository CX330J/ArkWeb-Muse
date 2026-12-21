/**
 * ProxyAsyncCoreLoad.test.ets — Iter 38B native async core load + boot
 * telemetry contract.
 *
 * Pins:
 *  - MihomoCore.loadAsync() single-flight deduplication: concurrent callers
 *    share ONE in-flight Promise and ONE resolved result, and the slot is
 *    released once that exact attempt settles so a failed load stays
 *    retryable;
 *  - loadAsync() never rejects in-band failures (local test stubs / legacy
 *    binaries fall back to the synchronous loadCore call and report
 *    ok === false with a readable error);
 *  - the synchronous load()/isAvailable() surface is unchanged;
 *  - the `boot timing:` line carries the new numeric-only sub-phases
 *    (cfgInputs / cfgChain / cfgYaml / cfgWrite / applyTotal / applyJoin /
 *    fastGateOpen) and nothing that could leak a URL, node name or secret;
 *  - Iter 40B: the gentle pipelined background verify head start (350 ms)
 *    and the two pure web-host policies it feeds — post-paint secondary
 *    prewarm admission (at most once per gate-open epoch, never while the
 *    gate is closed) and the stuck-initial-load route-switch reload guard —
 *    including every fail-closed / settled-page edge case;
 *  - Iter 44C: the pipelined slot-0 WALL-CLOCK health contract. A remembered
 *    route may only keep the fast gate when mihomo's `/delay` answered AND
 *    the single probe itself finished inside
 *    `PIPELINED_SLOT0_MAX_WALL_MS` (3200 ms); slow-but-positive "flaky"
 *    routes (the iter43 `pipelined bg slot0` defect) are demoted instead of
 *    being trusted again on the next cold boot.
 *
 * No fixture here uses a real subscription URL or credential.
 */

import { describe, it, expect } from '@ohos/hypium';
import { CoreLoadResult } from 'libmihomo.so';
import { MihomoCore } from '../../../main/ets/proxy/core/MihomoCore';
import {
  BootTimingSample,
  ConfigBuildTiming,
  PIPELINED_BG_VERIFY_HEADSTART_MS,
  PIPELINED_SLOT0_MAX_WALL_MS,
  emptyConfigBuildTiming,
  formatBootTiming,
  isPipelinedSlot0Healthy
} from '../../../main/ets/proxy/core/ProxyManager';
import {
  shouldReloadStuckInitialLoadOnRouteSwitch,
  shouldRunDeferredPostGatePrewarm,
  shouldSchedulePostPaintPrewarm
} from '../../../main/ets/web/MuseWebHost';

/** Full-populated numeric sample used by the formatter tests. */
function sampleBootTiming(): BootTimingSample {
  const sample: BootTimingSample = {
    configMs: 101,
    kernelMs: 202,
    readyMs: 15,
    applyJoinMs: 5,
    applyTotalMs: 55,
    verifyMs: 30,
    probeWallMs: 2100,
    fastGate: true,
    totalMs: 999,
    slot0: true,
    cfgInputsMs: 61,
    cfgChainMs: 22,
    cfgHuksMs: 7,
    cfgComposeMs: 12,
    cfgYamlMs: 8,
    cfgWriteMs: 3,
    fastGateOpenMs: 123
  };
  return sample;
}

export default function proxyAsyncCoreLoadTest() {
  describe('proxyAsyncCoreLoad', () => {

    it('loadAsyncIsSingleFlightAndRetryableAfterSettle', 0, async () => {
      // Both calls are issued before either can settle: they MUST join the
      // same native load (same Promise object), not queue a second dlopen.
      const first: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      const second: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      expect(first === second).assertTrue();

      const firstResult: CoreLoadResult = await first;
      const secondResult: CoreLoadResult = await second;
      // One shared result object; the promise never rejects.
      expect(firstResult === secondResult).assertTrue();
      expect(typeof firstResult.ok).assertEqual('boolean');
      // In-band failure shape: a non-ok result always carries a readable
      // error, never a thrown exception.
      if (!firstResult.ok) {
        expect(firstResult.error !== undefined).assertTrue();
      }

      // The settled attempt released the single-flight slot: a later call is
      // a NEW attempt (a failed local-stub load must be retryable).
      const third: Promise<CoreLoadResult> = MihomoCore.loadAsync('bundle-dir', 'safe-dir');
      expect(third === first).assertFalse();
      const thirdResult: CoreLoadResult = await third;
      expect(typeof thirdResult.ok).assertEqual('boolean');
    });

    it('syncLoadSurfaceRemainsIntact', 0, () => {
      // The pre-iter38b synchronous API must keep working unchanged.
      const syncResult: CoreLoadResult = MihomoCore.load('bundle-dir', 'safe-dir');
      expect(typeof syncResult.ok).assertEqual('boolean');
      expect(typeof MihomoCore.isAvailable()).assertEqual('boolean');
    });

    it('bootTimingLineCarriesNumericSubPhasesOnly', 0, () => {
      const line: string = formatBootTiming(sampleBootTiming());
      expect(line.indexOf('boot timing: ') === 0).assertTrue();
      // Every phase / sub-phase is present as a plain numeric field.
      expect(line.indexOf('config=101ms') >= 0).assertTrue();
      expect(line.indexOf('kernel=202ms') >= 0).assertTrue();
      expect(line.indexOf('ready=15ms') >= 0).assertTrue();
      expect(line.indexOf('applyTotal=55ms') >= 0).assertTrue();
      expect(line.indexOf('applyJoin=5ms') >= 0).assertTrue();
      expect(line.indexOf('verify=30ms') >= 0).assertTrue();
      expect(line.indexOf('probeWall=2100ms') >= 0).assertTrue();
      expect(line.indexOf('cfgInputs=61ms') >= 0).assertTrue();
      expect(line.indexOf('cfgChain=22ms') >= 0).assertTrue();
      expect(line.indexOf('cfgHuks=7ms') >= 0).assertTrue();
      expect(line.indexOf('cfgCompose=12ms') >= 0).assertTrue();
      expect(line.indexOf('cfgYaml=8ms') >= 0).assertTrue();
      expect(line.indexOf('cfgWrite=3ms') >= 0).assertTrue();
      expect(line.indexOf('fastGateOpen=123ms') >= 0).assertTrue();
      expect(line.indexOf('fastGate=1') >= 0).assertTrue();
      expect(line.indexOf('slot0=1') >= 0).assertTrue();
      expect(line.indexOf('total=999ms') >= 0).assertTrue();
      // Secret-safe: numeric fields and fixed ASCII keys only.
      expect(line.indexOf('://') >= 0).assertFalse();
      expect(line.indexOf('@') >= 0).assertFalse();
      expect(line.indexOf('http') >= 0).assertFalse();
    });

    it('bootTimingRendersUnopenedGateAsMinusOne', 0, () => {
      const sample: BootTimingSample = sampleBootTiming();
      sample.fastGate = false;
      sample.slot0 = false;
      sample.fastGateOpenMs = -1;
      sample.applyTotalMs = -1;
      const line: string = formatBootTiming(sample);
      expect(line.indexOf('fastGateOpen=-1ms') >= 0).assertTrue();
      expect(line.indexOf('applyTotal=-1ms') >= 0).assertTrue();
      expect(line.indexOf('fastGate=0') >= 0).assertTrue();
      expect(line.indexOf('slot0=0') >= 0).assertTrue();
    });

    it('emptyConfigBuildTimingIsAllZero', 0, () => {
      const timing: ConfigBuildTiming = emptyConfigBuildTiming();
      expect(timing.inputsMs).assertEqual(0);
      expect(timing.chainMs).assertEqual(0);
      expect(timing.huksMs).assertEqual(0);
      expect(timing.composeMs).assertEqual(0);
      expect(timing.yamlMs).assertEqual(0);
      expect(timing.writeMs).assertEqual(0);
    });
  });

  // ------------------------------------------------ Iter 40B: gentle pipelined background verify
  describe('pipelinedBgVerifyHeadstart', () => {
    it('headstartGivesPrimaryDocumentExclusivePriority', 0, () => {
      // 350 ms of clean head start before ANY background probe may open a
      // second 2-hop TLS handshake over the exit the page load already owns.
      expect(PIPELINED_BG_VERIFY_HEADSTART_MS).assertEqual(350);
      expect(PIPELINED_BG_VERIFY_HEADSTART_MS > 0).assertTrue();
      expect(Number.isFinite(PIPELINED_BG_VERIFY_HEADSTART_MS)).assertTrue();
      expect(Number.isInteger(PIPELINED_BG_VERIFY_HEADSTART_MS)).assertTrue();
    });
  });

  // ------------------------------------------------ Iter 40B: post-paint prewarm admission
  describe('postPaintPrewarmPolicy', () => {
    it('neverArmsWhileTheGateIsClosed', 0, () => {
      // Fail-closed: a closed gate can never open a prewarm socket, no
      // matter which epoch is being considered.
      expect(shouldSchedulePostPaintPrewarm(false, 5, -1)).assertFalse();
      expect(shouldSchedulePostPaintPrewarm(false, 5, 5)).assertFalse();
      expect(shouldSchedulePostPaintPrewarm(false, 6, 5)).assertFalse();
    });

    it('neverArmsWithoutARealGateOpenEpoch', 0, () => {
      // Epoch 0 / negative = no gate-open window has ever been allocated.
      expect(shouldSchedulePostPaintPrewarm(true, 0, -1)).assertFalse();
      expect(shouldSchedulePostPaintPrewarm(true, 0, 0)).assertFalse();
      expect(shouldSchedulePostPaintPrewarm(true, -3, -1)).assertFalse();
    });

    it('armsExactlyOncePerGateOpenEpoch', 0, () => {
      // First post-paint callback of a fresh epoch arms the one pass.
      expect(shouldSchedulePostPaintPrewarm(true, 5, -1)).assertTrue();
      // FCP then onPageEnd in the same epoch: the second call is refused.
      expect(shouldSchedulePostPaintPrewarm(true, 5, 5)).assertFalse();
      // A close → reopen / remount allocates a NEW epoch and re-arms.
      expect(shouldSchedulePostPaintPrewarm(true, 6, 5)).assertTrue();
      expect(shouldSchedulePostPaintPrewarm(true, 7, 5)).assertTrue();
      // An older armed epoch (gate closed then reopened at a newer epoch)
      // never matches again for the newer window.
      expect(shouldSchedulePostPaintPrewarm(true, 5, 6)).assertTrue();
    });

    it('deferredTimerGuardKeepsItsOriginalFailClosedBehavior', 0, () => {
      // `shouldRunDeferredPostGatePrewarm` stays exported and behaviorally
      // identical (pinned by the owned WebLifecycle / WebPerformance suites):
      // gate open + same epoch runs; everything else refuses.
      expect(shouldRunDeferredPostGatePrewarm(false, 3, 3)).assertFalse();
      expect(shouldRunDeferredPostGatePrewarm(true, 3, 3)).assertTrue();
      expect(shouldRunDeferredPostGatePrewarm(true, 4, 3)).assertFalse();
      expect(shouldRunDeferredPostGatePrewarm(false, 4, 3)).assertFalse();
      expect(shouldRunDeferredPostGatePrewarm(true, 0, 1)).assertFalse();
    });
  });

  // ------------------------------------------------ Iter 44C: wall-clock slot-0 demotion
  describe('pipelinedSlot0WallClockHealth', () => {
    it('healthyTwoHopChainPassesWithinTheWallClockBar', 0, () => {
      // Healthy 2-hop chains report a positive `/delay` and really answer in
      // 1.45-2.20 s of wall clock, far below the 3.2 s bar.
      expect(isPipelinedSlot0Healthy(300, 1800)).assertTrue();
      expect(isPipelinedSlot0Healthy(1, 1)).assertTrue();
      expect(isPipelinedSlot0Healthy(297, 2199)).assertTrue();
    });

    it('acceptsTheExactWallClockBoundaryInclusive', 0, () => {
      // The bar is inclusive: exactly 3200 ms is still healthy.
      expect(PIPELINED_SLOT0_MAX_WALL_MS).assertEqual(3200);
      expect(Number.isInteger(PIPELINED_SLOT0_MAX_WALL_MS)).assertTrue();
      expect(isPipelinedSlot0Healthy(300, PIPELINED_SLOT0_MAX_WALL_MS)).assertTrue();
    });

    it('demotesAFlakySlowProbeOneMillisecondOverTheBar', 0, () => {
      // The iter43 defect: `/delay` still answers (~300 ms unified delay)
      // while the REAL probe wall clock exceeds the bar — degraded, never
      // trusted by the slot-0 fast path again.
      expect(isPipelinedSlot0Healthy(300, PIPELINED_SLOT0_MAX_WALL_MS + 1)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, 6000)).assertFalse();
      expect(isPipelinedSlot0Healthy(5500, 9000)).assertFalse();
    });

    it('rejectsNonPositiveDelayVerdicts', 0, () => {
      // Timeout (-1), controller offline (-2) and a zero verdict all mean the
      // probe produced no positive success — never healthy.
      expect(isPipelinedSlot0Healthy(0, 1800)).assertFalse();
      expect(isPipelinedSlot0Healthy(-1, 1800)).assertFalse();
      expect(isPipelinedSlot0Healthy(-2, 1800)).assertFalse();
    });

    it('rejectsANonPositiveProbeWallClock', 0, () => {
      // A missing (0) or impossible negative wall measurement can never
      // certify health even when `/delay` answered.
      expect(isPipelinedSlot0Healthy(300, 0)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, -1)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, -3200)).assertFalse();
    });

    it('failsClosedOnNonFiniteInputs', 0, () => {
      expect(isPipelinedSlot0Healthy(Number.NaN, 1800)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, Number.NaN)).assertFalse();
      expect(isPipelinedSlot0Healthy(Number.POSITIVE_INFINITY, 1800)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, Number.POSITIVE_INFINITY)).assertFalse();
      expect(isPipelinedSlot0Healthy(300, Number.NEGATIVE_INFINITY)).assertFalse();
    });
  });

  // ------------------------------------------------ Iter 40B: stuck initial load route-switch reload
  describe('stuckInitialLoadRouteSwitchReload', () => {
    it('reloadsOnlyWhileTheInitialLoadIsStillInFlight', 0, () => {
      // Advancing tick + open gate + attached controller + first load not
      // completed + still loading → reload over the verified replacement.
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, true, true, false, true))
        .assertTrue();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(4, 9, true, true, false, true))
        .assertTrue();
    });

    it('ignoresAStaleOrRepeatedTick', 0, () => {
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(3, 3, true, true, false, true))
        .assertFalse();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(4, 3, true, true, false, true))
        .assertFalse();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 0, true, true, false, true))
        .assertFalse();
    });

    it('failsClosedWhileTheGateIsClosedOrControllerDetached', 0, () => {
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, false, true, false, true))
        .assertFalse();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, true, false, false, true))
        .assertFalse();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, false, false, false, true))
        .assertFalse();
    });

    it('neverReloadsASettledOrPaintedPage', 0, () => {
      // First document completed → the user already saw content.
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, true, true, true, true))
        .assertFalse();
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, true, true, true, false))
        .assertFalse();
      // Not loading (idle / settled) but the flag never flipped.
      expect(shouldReloadStuckInitialLoadOnRouteSwitch(0, 1, true, true, false, false))
        .assertFalse();
    });
  });
}
