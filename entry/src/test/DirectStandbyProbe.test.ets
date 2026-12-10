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
 */

import { describe, it, expect } from '@ohos/hypium';
import { ProxyMode, ProxyRuntimeState } from '../main/ets/contracts/ProxyContracts';
import {
  canProbeInCurrentState,
  CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR,
  resolveEffectiveProxyMode,
  shouldAutoStopStandbyKernel,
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
  });
}
