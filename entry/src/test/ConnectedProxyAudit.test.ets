/**
 * ConnectedProxyAudit.test.ets — regression tests for the single connected
 * 6-dimension proxy-chain audit fixes.
 *
 * Pinned invariants:
 *  1. DEFERRED LIFECYCLE WORK (Dimension 1/3): a pool change that lands while
 *     the silent timed refresh owns the config must be DEFERRED (never
 *     restarted concurrently), and the drain must keep its flags while ANY
 *     owner runs (auto-select race / replenish / timed refresh / silent
 *     screen). Every owner's `finally` now re-schedules the drain.
 *  2. STALE ROUTE PROJECTION (Dimension 1/6): a boot attempt clears the
 *     previous activeNode / latency / attribution BEFORE the config build, so
 *     a fail-closed boot (e.g. deleting the last subscription while RUNNING)
 *     can never publish a vanished exit.
 *  3. FILTER PERSISTENCE TRI-STATE (Dimension 2): an ABSENT
 *     `enableAdvancedRules` field keeps the historical STRICT behavior,
 *     matching FilterEngine; only an explicit `false` relaxes it.
 *  4. FILTER SAVE ZERO-DISCONNECT (Dimension 2/3): STANDARD / DIRECT configs
 *     never embed the filter, so saving preferences must not restart the
 *     kernel; CHAINED RUNNING still reloads.
 *  5. ACTIVE-SUBSCRIPTION SWITCH (Dimension 1/3): in CHAINED mode the config
 *     is built from the ENABLED pool, so the switch uses the signature-
 *     guarded pool reload instead of an unconditional restart.
 *  6. HOP ATTRIBUTION COHERENCE (Dimension 5/6): a coordinator-run 链路检测
 *     verdict is written through the manager snapshot, so the next manager
 *     publish cannot revert it.
 *
 * Pure logic + a listener-free ProxyManagerImpl; no Kit API, no network.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  HopAttributionResult,
  HopAttributionStatus,
  ProxyMode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic
} from '../main/ets/contracts/ProxyContracts';
import {
  isLifecycleKernelOwned,
  resetRouteProjection,
  shouldDeferPoolChangedNotification
} from '../main/ets/proxy/core/ProxyRecoveryPolicy';
import {
  filterSaveRequiresKernelRestart,
  resolveAdvancedRulesOnLoad,
  subscriptionActivationUsesPoolSignatureGuard
} from '../main/ets/app/CoordinatorHelpers';
import { ProxyManagerImpl } from '../main/ets/proxy/core/ProxyManager';

/** Fully populated snapshot with a stale route from a previous kernel. */
function populatedSnapshot(): ProxySnapshot {
  const traffic: ProxyTraffic = {
    uploadBytes: 4096,
    downloadBytes: 8192,
    activeConnections: 3
  };
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.OK,
    chainDelayMs: 320,
    frontDelayMs: 180,
    overheadMs: 140,
    activeChainName: '203.0.113.7 | 机场A | JP 01',
    activeFrontName: '前置 | 机场A | JP 01',
    checkedAt: 123456
  };
  const snapshot: ProxySnapshot = {
    state: ProxyRuntimeState.RUNNING,
    mode: ProxyMode.CHAINED,
    activeSubscriptionId: 'sub-1',
    activeGroup: 'Muse · 链式出口',
    activeNode: '203.0.113.7 | 机场A | JP 01',
    activeDelayMs: 320,
    mixedPort: 17890,
    controllerPort: 19090,
    traffic: traffic,
    attribution: attribution,
    lastError: '',
    verifiedExitReady: true,
    gateReason: '',
    pipelinedSwitchTick: 2
  };
  return snapshot;
}

export default function connectedProxyAuditTest() {
  describe('deferredLifecycleDrain', () => {
    it('timedRefreshIsAPoolChangeOwner', 0, () => {
      // The silent 30-minute refresh builds + hot-reloads the config; a
      // concurrent pool-change restart gives it two writers.
      expect(shouldDeferPoolChangedNotification(false, false, false, true)).assertTrue();
      expect(shouldDeferPoolChangedNotification(false, false, true, false)).assertTrue();
      expect(shouldDeferPoolChangedNotification(false, true, false, false)).assertTrue();
      expect(shouldDeferPoolChangedNotification(true, false, false, false)).assertTrue();
      expect(shouldDeferPoolChangedNotification(false, false, false, false)).assertFalse();
    });

    it('drainKeepsFlagsWhileAnyOwnerRuns', 0, () => {
      // busy / auto-select / replenish / timed refresh / silent screen.
      expect(isLifecycleKernelOwned(true, false, false, false, false)).assertTrue();
      expect(isLifecycleKernelOwned(false, true, false, false, false)).assertTrue();
      expect(isLifecycleKernelOwned(false, false, true, false, false)).assertTrue();
      expect(isLifecycleKernelOwned(false, false, false, true, false)).assertTrue();
      expect(isLifecycleKernelOwned(false, false, false, false, true)).assertTrue();
      expect(isLifecycleKernelOwned(false, false, false, false, false)).assertFalse();
    });
  });

  describe('staleRouteProjection', () => {
    it('clearsThePreviousRouteBeforeABootBuild', 0, () => {
      const snapshot: ProxySnapshot = populatedSnapshot();
      resetRouteProjection(snapshot);
      // The vanished exit must never survive into an ERROR snapshot.
      expect(snapshot.activeNode).assertEqual('');
      expect(snapshot.activeDelayMs).assertEqual(0);
      expect(snapshot.attribution.status).assertEqual(HopAttributionStatus.UNKNOWN);
      expect(snapshot.attribution.chainDelayMs).assertEqual(0);
      expect(snapshot.attribution.frontDelayMs).assertEqual(0);
      expect(snapshot.attribution.overheadMs).assertEqual(0);
      expect(snapshot.attribution.activeChainName).assertEqual('');
      expect(snapshot.attribution.activeFrontName).assertEqual('');
      expect(snapshot.attribution.checkedAt).assertEqual(0);
      // Unrelated projection fields are untouched.
      expect(snapshot.state).assertEqual(ProxyRuntimeState.RUNNING);
      expect(snapshot.mode).assertEqual(ProxyMode.CHAINED);
      expect(snapshot.activeGroup).assertEqual('Muse · 链式出口');
      expect(snapshot.traffic.downloadBytes).assertEqual(8192);
      expect(snapshot.verifiedExitReady === true).assertTrue();
      expect(snapshot.pipelinedSwitchTick).assertEqual(2);
    });
  });

  describe('filterConfigPersistenceTriState', () => {
    it('absentFieldKeepsLegacyStrictBehavior', 0, () => {
      // Matches FilterEngine.strictRulesActive(): omitted -> strict.
      expect(resolveAdvancedRulesOnLoad(undefined)).assertTrue();
      expect(resolveAdvancedRulesOnLoad(true)).assertTrue();
      expect(resolveAdvancedRulesOnLoad(false)).assertFalse();
    });

    it('onlyChainedRunningNeedsTheFilterRestart', 0, () => {
      // STANDARD / DIRECT configs never embed the filter.
      expect(filterSaveRequiresKernelRestart(ProxyMode.STANDARD,
        ProxyRuntimeState.RUNNING)).assertFalse();
      expect(filterSaveRequiresKernelRestart(ProxyMode.DIRECT,
        ProxyRuntimeState.RUNNING)).assertFalse();
      // CHAINED RUNNING does embed it and must reload.
      expect(filterSaveRequiresKernelRestart(ProxyMode.CHAINED,
        ProxyRuntimeState.RUNNING)).assertTrue();
      // ERROR / IDLE keep the regular recovery path (handled by the caller).
      expect(filterSaveRequiresKernelRestart(ProxyMode.CHAINED,
        ProxyRuntimeState.ERROR)).assertFalse();
      expect(filterSaveRequiresKernelRestart(ProxyMode.STANDARD,
        ProxyRuntimeState.IDLE)).assertFalse();
    });
  });

  describe('subscriptionActivationReloadGuard', () => {
    it('chainedRunningUsesThePoolSignatureGuard', 0, () => {
      // CHAINED builds from the enabled pool, not the active subscription.
      expect(subscriptionActivationUsesPoolSignatureGuard(ProxyMode.CHAINED,
        ProxyRuntimeState.RUNNING)).assertTrue();
      // STANDARD must restart (the active subscription IS the pool).
      expect(subscriptionActivationUsesPoolSignatureGuard(ProxyMode.STANDARD,
        ProxyRuntimeState.RUNNING)).assertFalse();
      expect(subscriptionActivationUsesPoolSignatureGuard(ProxyMode.DIRECT,
        ProxyRuntimeState.RUNNING)).assertFalse();
      // Non-RUNNING keeps the ERROR/IDLE recovery path.
      expect(subscriptionActivationUsesPoolSignatureGuard(ProxyMode.CHAINED,
        ProxyRuntimeState.ERROR)).assertFalse();
      expect(subscriptionActivationUsesPoolSignatureGuard(ProxyMode.CHAINED,
        ProxyRuntimeState.IDLE)).assertFalse();
    });
  });

  describe('externalHopAttribution', () => {
    it('rejectsAttributionWithoutVerifiedProbe', 0, () => {
      const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
      const result: HopAttributionResult = {
        status: HopAttributionStatus.EXIT_OR_TRANSIT_FAIL,
        chainDelayMs: 0,
        frontDelayMs: 210,
        overheadMs: 0,
        activeChainName: '203.0.113.7 | 机场A | JP 01',
        activeFrontName: '前置 | 机场A | JP 01',
        checkedAt: 987654
      };
      const probe = manager.beginHopAttributionProbe();
      manager.applyExternalAttribution(result, probe);
      const snap: ProxySnapshot = manager.getSnapshot();
      expect(snap.attribution.status).assertEqual(HopAttributionStatus.UNKNOWN);
      expect(snap.attribution.chainDelayMs).assertEqual(0);
      expect(snap.attribution.frontDelayMs).assertEqual(0);
      expect(snap.attribution.overheadMs).assertEqual(0);
      expect(snap.attribution.activeChainName).assertEqual('');
      expect(snap.attribution.activeFrontName).assertEqual('');
      expect(snap.attribution.checkedAt).assertEqual(0);
      // A caller mutation cannot affect the untouched manager snapshot.
      result.frontDelayMs = 999;
      result.activeChainName = 'mutated';
      expect(snap.attribution.frontDelayMs).assertEqual(0);
      expect(snap.attribution.activeChainName).assertEqual('');
    });

    it('rejectsMalformedAttributionWithoutVerifiedProbe', 0, () => {
      const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
      const malformed: HopAttributionResult = {
        status: HopAttributionStatus.TRANSIENT,
        chainDelayMs: Number.NaN,
        frontDelayMs: Number.POSITIVE_INFINITY,
        overheadMs: Number.NaN,
        activeChainName: '',
        activeFrontName: '',
        checkedAt: Number.NaN
      };
      const probe = manager.beginHopAttributionProbe();
      manager.applyExternalAttribution(malformed, probe);
      const snap: ProxySnapshot = manager.getSnapshot();
      expect(snap.attribution.status).assertEqual(HopAttributionStatus.UNKNOWN);
      expect(snap.attribution.chainDelayMs).assertEqual(0);
      expect(snap.attribution.frontDelayMs).assertEqual(0);
      expect(snap.attribution.overheadMs).assertEqual(0);
      expect(snap.attribution.activeChainName).assertEqual('');
      expect(snap.attribution.activeFrontName).assertEqual('');
      expect(snap.attribution.checkedAt).assertEqual(0);
    });
  });
}
