/**
 * DirectStandbyProbe.test.ets — Hypium unit tests for the iter53 DIRECT-mode
 * standby probe kernel.
 *
 * Behaviors pinned here (pure policy only — no Kit API, no device, no kernel):
 *
 *  1. PROBE ADMISSION (`canProbeInCurrentState`):
 *     - a real RUNNING kernel always probes;
 *     - an IDLE runtime probes ONLY while the standby probe kernel is active;
 *     - a lifecycle transition (STARTING / STOPPING / ERROR) NEVER probes,
 *       even if a stale standby flag were set — standby can never shadow a
 *       real transition.
 *
 *  2. IDLE TEARDOWN (`shouldAutoStopStandbyKernel`):
 *     - only a standby kernel is eligible (a REAL running tunnel is never
 *       auto-stopped by this policy);
 *     - teardown fires at/after the 60 s window, not before;
 *     - malformed idle samples fail closed; a malformed timeout falls back to
 *       the pinned window; an explicit override is honoured.
 *
 *  3. STANDBY BUILD TARGETS A REAL MODE (`resolveEffectiveProxyMode`):
 *     - DIRECT + no chain resolves to STANDARD (never a kernel with no real
 *       outbounds);
 *     - an enabled chain resolves to CHAINED from idle DIRECT;
 *     - the standby build can never remain DIRECT.
 *
 *  4. AUTOMATIC DIRECT PRE-WARM (iter54):
 *     - `shouldAutoPrewarmDirectStandby` triggers only with the toggle ON, a
 *       genuinely IDLE runtime, a non-empty loaded pool and fewer than 12
 *       confirmed-alive nodes (malformed counters fail closed);
 *     - `shouldContinueDirectPrewarm` stops exactly at the 12-alive target or
 *       when the bounded round budget is spent;
 *     - the 10-node auto-screen trigger floor is preserved and 12 sits inside
 *       the requested 10–15 usable-node band.
 */

import { describe, it, expect } from '@ohos/hypium';
import { ProxyMode, ProxyRuntimeState } from '../main/ets/contracts/ProxyContracts';
import {
  AUTO_SCREEN_TARGET_ALIVE,
  canProbeInCurrentState,
  CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR,
  DIRECT_PREWARM_BATCH_GAP_MS,
  DIRECT_PREWARM_MAX_ROUNDS,
  MIN_ALIVE_AUTO_SCREEN_THRESHOLD,
  resolveEffectiveProxyMode,
  shouldAutoPrewarmDirectStandby,
  shouldAutoStopStandbyKernel,
  shouldContinueDirectPrewarm,
  STANDBY_PROBE_IDLE_TIMEOUT_MS
} from '../main/ets/proxy/core/ProxyManager';

export default function directStandbyProbeTest() {
  describe('directStandbyProbe', () => {
    it('pinsIdleTimeoutAtSixtySeconds', 0, () => {
      expect(STANDBY_PROBE_IDLE_TIMEOUT_MS).assertEqual(60000);
      // A positive finite window is required for the teardown policy.
      expect(Number.isFinite(STANDBY_PROBE_IDLE_TIMEOUT_MS)).assertTrue();
      expect(STANDBY_PROBE_IDLE_TIMEOUT_MS > 0).assertTrue();
    });

    it('probingAllowedForRunningAndStandbyOnly', 0, () => {
      // A real running tunnel always probes, with or without a standby flag.
      expect(canProbeInCurrentState(ProxyRuntimeState.RUNNING, false)).assertTrue();
      expect(canProbeInCurrentState(ProxyRuntimeState.RUNNING, true)).assertTrue();
      // DIRECT mode: only the probe-only standby kernel may probe.
      expect(canProbeInCurrentState(ProxyRuntimeState.IDLE, true)).assertTrue();
      expect(canProbeInCurrentState(ProxyRuntimeState.IDLE, false)).assertFalse();
    });

    it('standbyNeverShadowsLifecycleStates', 0, () => {
      // A transition / ERROR runtime owns the ports: no probe kernel.
      expect(canProbeInCurrentState(ProxyRuntimeState.STARTING, true)).assertFalse();
      expect(canProbeInCurrentState(ProxyRuntimeState.STOPPING, true)).assertFalse();
      expect(canProbeInCurrentState(ProxyRuntimeState.ERROR, true)).assertFalse();
      expect(canProbeInCurrentState(ProxyRuntimeState.STARTING, false)).assertFalse();
      expect(canProbeInCurrentState(ProxyRuntimeState.STOPPING, false)).assertFalse();
      expect(canProbeInCurrentState(ProxyRuntimeState.ERROR, false)).assertFalse();
    });

    it('autoStopsOnlyAfterIdleTimeout', 0, () => {
      expect(shouldAutoStopStandbyKernel(true, 0)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, 1)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, STANDBY_PROBE_IDLE_TIMEOUT_MS - 1))
        .assertFalse();
      expect(shouldAutoStopStandbyKernel(true, STANDBY_PROBE_IDLE_TIMEOUT_MS))
        .assertTrue();
      expect(shouldAutoStopStandbyKernel(true, STANDBY_PROBE_IDLE_TIMEOUT_MS + 5000))
        .assertTrue();
    });

    it('neverAutoStopsRealRunningTunnel', 0, () => {
      // `standbyActive === false` means the REAL tunnel: teardown is inert,
      // no matter how long it has been quiet.
      expect(shouldAutoStopStandbyKernel(false, 0)).assertFalse();
      expect(shouldAutoStopStandbyKernel(false,
        10 * STANDBY_PROBE_IDLE_TIMEOUT_MS)).assertFalse();
      expect(shouldAutoStopStandbyKernel(false,
        STANDBY_PROBE_IDLE_TIMEOUT_MS, 1)).assertFalse();
    });

    it('idleTeardownFailsClosedOnMalformedSamples', 0, () => {
      // Non-finite / negative idle samples never trigger a teardown.
      expect(shouldAutoStopStandbyKernel(true, Number.NaN)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, Number.POSITIVE_INFINITY)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, Number.NEGATIVE_INFINITY)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, -1)).assertFalse();
      // A malformed timeout falls back to the pinned 60 s window.
      expect(shouldAutoStopStandbyKernel(true, STANDBY_PROBE_IDLE_TIMEOUT_MS, 0))
        .assertTrue();
      expect(shouldAutoStopStandbyKernel(true, STANDBY_PROBE_IDLE_TIMEOUT_MS, Number.NaN))
        .assertTrue();
    });

    it('honoursExplicitTimeoutOverride', 0, () => {
      expect(shouldAutoStopStandbyKernel(true, 4999, 5000)).assertFalse();
      expect(shouldAutoStopStandbyKernel(true, 5000, 5000)).assertTrue();
      // A shorter override fires sooner (still gated by standbyActive).
      expect(shouldAutoStopStandbyKernel(true, 1500, 1000)).assertTrue();
    });

    it('standbyBuildTargetsRealModeNeverDirect', 0, () => {
      // Idle DIRECT + no chain → STANDARD, so the probe kernel always has
      // real outbounds to measure.
      expect(resolveEffectiveProxyMode(ProxyMode.DIRECT, false, false, ProxyMode.DIRECT))
        .assertEqual(ProxyMode.STANDARD);
      // An enabled chain → CHAINED even while the runtime is idle DIRECT.
      expect(resolveEffectiveProxyMode(ProxyMode.DIRECT, true, false, ProxyMode.DIRECT))
        .assertEqual(ProxyMode.CHAINED);
      expect(resolveEffectiveProxyMode(ProxyMode.STANDARD, true, false, ProxyMode.DIRECT))
        .assertEqual(ProxyMode.CHAINED);
      // A saved STANDARD stays STANDARD.
      expect(resolveEffectiveProxyMode(ProxyMode.STANDARD, false, false, ProxyMode.DIRECT))
        .assertEqual(ProxyMode.STANDARD);
      expect(resolveEffectiveProxyMode(ProxyMode.STANDARD, false, false, ProxyMode.STANDARD))
        .assertEqual(ProxyMode.STANDARD);
    });

    it('chainedStandbyFailsClosedWithoutSubscriptions', 0, () => {
      // The chained standby build reuses the exact fail-closed reason, never
      // a silent downgrade to direct/1-hop.
      expect(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR.length > 0).assertTrue();
    });

    it('pinsDirectPrewarmTargetInTenToFifteenBand', 0, () => {
      // The 10-node trigger floor is PRESERVED (iter51 tests depend on it);
      // the automatic DIRECT pre-warm stops at the 12-node target instead.
      expect(MIN_ALIVE_AUTO_SCREEN_THRESHOLD).assertEqual(10);
      expect(AUTO_SCREEN_TARGET_ALIVE).assertEqual(12);
      expect(AUTO_SCREEN_TARGET_ALIVE >= 10).assertTrue();
      expect(AUTO_SCREEN_TARGET_ALIVE <= 15).assertTrue();
      // Gentle pacing: ≤2 probes every ~1.5 s, bounded rounds.
      expect(DIRECT_PREWARM_BATCH_GAP_MS).assertEqual(1500);
      expect(DIRECT_PREWARM_MAX_ROUNDS > 0).assertTrue();
      expect(DIRECT_PREWARM_MAX_ROUNDS <= 20).assertTrue();
    });

    it('autoPrewarmTriggersOnlyInIdleDirectBelowTarget', 0, () => {
      // DIRECT + toggle ON + loaded pool + fewer than 12 alive → trigger.
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 0))
        .assertTrue();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 1))
        .assertTrue();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 10))
        .assertTrue();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 11))
        .assertTrue();
      // 12 is the stop target: at/above it no pre-warm may start.
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 12))
        .assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 15))
        .assertFalse();
      // The user toggle OFF disables it.
      expect(shouldAutoPrewarmDirectStandby(false, ProxyRuntimeState.IDLE, 60, 0))
        .assertFalse();
      // A real/transitional runtime owns the kernel: never pre-warm.
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.RUNNING, 60, 0))
        .assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.STARTING, 60, 0))
        .assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.STOPPING, 60, 0))
        .assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.ERROR, 60, 0))
        .assertFalse();
      // An empty loaded pool has nothing to probe.
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 0, 0))
        .assertFalse();
      // Malformed counters fail closed.
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE,
        Number.NaN, 0)).assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE,
        Number.POSITIVE_INFINITY, 0)).assertFalse();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60,
        Number.NaN)).assertFalse();
      // An explicit target override is honoured (10–15 band is configurable).
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 13, 15))
        .assertTrue();
      expect(shouldAutoPrewarmDirectStandby(true, ProxyRuntimeState.IDLE, 60, 15, 15))
        .assertFalse();
    });

    it('directPrewarmStopsAtTwelveAliveOrRoundBudget', 0, () => {
      // Continue below 12, stop exactly at 12 / above.
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE, 0,
        DIRECT_PREWARM_MAX_ROUNDS)).assertTrue();
      expect(shouldContinueDirectPrewarm(11, AUTO_SCREEN_TARGET_ALIVE, 5,
        DIRECT_PREWARM_MAX_ROUNDS)).assertTrue();
      expect(shouldContinueDirectPrewarm(12, AUTO_SCREEN_TARGET_ALIVE, 5,
        DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      expect(shouldContinueDirectPrewarm(13, AUTO_SCREEN_TARGET_ALIVE, 0,
        DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      // Bounded rounds: the last permitted round stops the loop.
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE,
        DIRECT_PREWARM_MAX_ROUNDS - 1, DIRECT_PREWARM_MAX_ROUNDS)).assertTrue();
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE,
        DIRECT_PREWARM_MAX_ROUNDS, DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      // Malformed samples / negative round counts fail closed.
      expect(shouldContinueDirectPrewarm(Number.NaN, AUTO_SCREEN_TARGET_ALIVE,
        0, DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE, -1,
        DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      // A malformed target falls back to the pinned 12.
      expect(shouldContinueDirectPrewarm(11, Number.NaN, 0,
        DIRECT_PREWARM_MAX_ROUNDS)).assertTrue();
      expect(shouldContinueDirectPrewarm(12, Number.NaN, 0,
        DIRECT_PREWARM_MAX_ROUNDS)).assertFalse();
      // A malformed round budget falls back to the pinned bound.
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE,
        DIRECT_PREWARM_MAX_ROUNDS, 0)).assertFalse();
      expect(shouldContinueDirectPrewarm(0, AUTO_SCREEN_TARGET_ALIVE,
        DIRECT_PREWARM_MAX_ROUNDS - 1, Number.NaN)).assertTrue();
    });
  });
}
