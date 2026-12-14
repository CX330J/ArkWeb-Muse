/**
 * AuditPass1ManagerSwitch.test.ets — regression pins for the full-chain forensic
 * audit (Worker B slice): subscription switch → kernel restart → gate/connect →
 * node tap → speed test → auto-select → auto-switch/failover.
 *
 * Every case below pins a concrete defect found in Pass 1 and its fix:
 *
 *  1. `resolvePingVerdict` — `pingNode()` must PROPAGATE the controller-offline
 *     sentinel (-2) instead of collapsing it to -1. Otherwise AppCoordinator's
 *     `syncDelayFromExternalProbe()` re-recorded the public `-1` as a stored `0`
 *     (超时), poisoning pool health / ChainBuilder scoring for a probe that never
 *     ran; HopAttribution could also never report OFFLINE.
 *  2. `shouldRecordDeadRouteOnFailover` — an emergency failover decision reaching
 *     the threshold returns a FAILOVER_* action (not ACTIVE_FAILING) and the
 *     switched branch returns early, so with a 1-round fail threshold the
 *     confirmed dead route was never written as `0` and stayed "alive" through a
 *     stale positive sample.
 *  3. `resolveSwitchedActiveDelayMs` — `applyStickyDecision` used to call
 *     `updateActiveSnapshot(switchedTo, decision.delayMs)`, but an emergency
 *     failover decision carries the OLD route's failed delay (<= 0), resetting
 *     the freshly probed new route to 未测速 right after `stickySwitch()` set it.
 *  4. `shouldWaitForSelectionIdle` — a manual node tap must also wait for a
 *     background pool maintenance pass (replenish / 30-minute silent refresh):
 *     their hot reload re-asserts the previous leaf and could silently revert a
 *     tap's `PUT /proxies/<group>`.
 *  5. Cross-subscription boot memory — `resolveLastGoodInPool` maps a remembered
 *     route from the previous subscription to '' when it is not in the new live
 *     pool, so it can never front-load / block a boot on a different pool.
 *
 * Mirrored pair: entry/src/test/AuditPass1ManagerSwitch.test.ets and
 * entry/src/ohosTest/ets/test/AuditPass1ManagerSwitch.test.ets — keep both in
 * sync; only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ProxyManagerImpl,
  resolvePingVerdict,
  resolveSwitchedActiveDelayMs,
  shouldRecordDeadRouteOnFailover,
  shouldRecordStickyFailure,
  shouldCommitAutoSelection,
  shouldWaitForSelectionIdle
} from '../main/ets/proxy/core/ProxyManager';
import {
  NodeTopologyMeta,
  PoolTier,
  resolveLastGoodInPool,
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_EXHAUSTED,
  STICKY_ACTION_FAILOVER_SWITCHED,
  STICKY_PROBE_FAIL,
  STICKY_PROBE_OFFLINE,
  StickyHealthController,
  StickyProbeFn,
  StickySwitchFn,
  StickyTickDecision
} from '../main/ets/proxy/chain/StickyHealthController';
import { PROBE_OFFLINE } from '../main/ets/proxy/chain/HopAttribution';

/** Deterministic seconds clock for the controller failover pin. */
class AuditClock {
  seconds: number = 1000000;
}

export default function auditPass1ManagerSwitchTest() {
  describe('auditPass1ManagerSwitch', () => {

    describe('offlineSentinel', () => {
      it('offlineSentinelsAreTheSameValue', 0, () => {
        // AppCoordinator imports PROBE_OFFLINE while ProxyManager returns
        // STICKY_PROBE_OFFLINE; they must stay byte-identical.
        expect(PROBE_OFFLINE).assertEqual(-2);
        expect(STICKY_PROBE_OFFLINE).assertEqual(-2);
        expect(PROBE_OFFLINE).assertEqual(STICKY_PROBE_OFFLINE);
      });

      it('positiveDelayIsPropagatedUnchanged', 0, () => {
        expect(resolvePingVerdict(220)).assertEqual(220);
        expect(resolvePingVerdict(1)).assertEqual(1);
        expect(resolvePingVerdict(9999)).assertEqual(9999);
      });

      it('genuineFailureCollapsesToMinusOne', 0, () => {
        expect(resolvePingVerdict(-1)).assertEqual(-1);
        expect(resolvePingVerdict(0)).assertEqual(-1);
        expect(resolvePingVerdict(-77)).assertEqual(-1);
      });

      it('controllerOfflineIsPropagatedNotCollapsed', 0, () => {
        // The P2-14 / fake-timeout regression: -2 must survive so callers that
        // record the public result never store a 0 (超时).
        expect(resolvePingVerdict(STICKY_PROBE_OFFLINE)).assertEqual(-2);
        expect(resolvePingVerdict(-2)).assertEqual(-2);
      });
    });

    describe('failoverDeathRecording', () => {
      it('emergencyFailoverOfADeadRouteIsRecorded', 0, () => {
        expect(shouldRecordDeadRouteOnFailover(true, -1)).assertTrue();
        expect(shouldRecordDeadRouteOnFailover(true, 0)).assertTrue();
      });

      it('controllerOfflineIsNeverADeath', 0, () => {
        expect(shouldRecordDeadRouteOnFailover(true, STICKY_PROBE_OFFLINE)).assertFalse();
      });

      it('aPositiveDelayIsNotADeath', 0, () => {
        expect(shouldRecordDeadRouteOnFailover(true, 240)).assertFalse();
      });

      it('proactiveAndPromotionSwitchesNeverRecordADeath', 0, () => {
        // Their `delayMs` is the NEW candidate's positive probe; even a
        // non-positive one must not be recorded as a death of the old route.
        expect(shouldRecordDeadRouteOnFailover(false, -1)).assertFalse();
        expect(shouldRecordDeadRouteOnFailover(false, 0)).assertFalse();
      });

      it('legacyActiveFailingPinIsUnchanged', 0, () => {
        // The exported P2-15 helper keeps its pinned contract (ProxyGatePolicy).
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, -1)).assertTrue();
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, 0)).assertTrue();
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING,
          STICKY_PROBE_OFFLINE)).assertFalse();
        expect(shouldRecordStickyFailure(STICKY_ACTION_FAILOVER_EXHAUSTED, 0)).assertFalse();
      });
    });

    describe('switchedActiveDelay', () => {
      it('emergencyFailoverKeepsTheFreshlyProbedDelay', 0, () => {
        // stickySwitch() already set 320 ms for the new route; the FAILOVER
        // decision carries the old route's -1: keep 320.
        expect(resolveSwitchedActiveDelayMs(320, -1)).assertEqual(320);
        expect(resolveSwitchedActiveDelayMs(320, 0)).assertEqual(320);
      });

      it('proactiveSwitchAdoptsTheNewProbeDelay', 0, () => {
        expect(resolveSwitchedActiveDelayMs(320, 180)).assertEqual(180);
        expect(resolveSwitchedActiveDelayMs(0, 180)).assertEqual(180);
      });

      it('deadOldAndUnprobedNewResolveToZeroNotNegative', 0, () => {
        expect(resolveSwitchedActiveDelayMs(0, -1)).assertEqual(0);
        expect(resolveSwitchedActiveDelayMs(-1, -1)).assertEqual(0);
      });
    });

    describe('selectionIdleGate', () => {
      it('idleKernelNeedsNoWait', 0, () => {
        expect(shouldWaitForSelectionIdle(false, false, false)).assertFalse();
      });

      it('lifecycleOpBusyWaits', 0, () => {
        expect(shouldWaitForSelectionIdle(true, false, false)).assertTrue();
      });

      it('manualTapSupersedesAutoSelectPreparation', 0, () => {
        expect(shouldWaitForSelectionIdle(false, true, false)).assertFalse();
      });

      it('manualTapSupersedesBackgroundPoolPreparation', 0, () => {
        // Candidate builds are discarded by the selection revision guard.
        // Only a lifecycle owner holds the kernel across a long operation.
        expect(shouldWaitForSelectionIdle(false, false, true)).assertFalse();
        expect(shouldWaitForSelectionIdle(true, true, true)).assertTrue();
      });

      it('manualTapInvalidatesPendingAutoSelectResult', 0, () => {
        expect(shouldCommitAutoSelection(false, 4, 4)).assertTrue();
        expect(shouldCommitAutoSelection(false, 4, 5)).assertFalse();
        expect(shouldCommitAutoSelection(true, 4, 5)).assertTrue();
      });

      it('freshManagerReportsNoMaintenance', 0, () => {
        const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
        expect(manager.isPoolMaintenanceRunning()).assertFalse();
        expect(manager.isBusy()).assertFalse();
      });
    });

    describe('failoverDecisionRoute', () => {
      it('switchedDecisionReportsTheFailedRouteAsActive', 0, async () => {
        // `baseDecision` reads `this.active`, which `applySwitch` has already
        // moved to the replacement. ProxyManager zeroes `decision.active` as
        // the dead route, so a switched failover decision MUST report the
        // FAILED route — otherwise the fresh replacement would be marked dead.
        const clock = new AuditClock();
        const controller: StickyHealthController =
          new StickyHealthController((): number => clock.seconds);
        const failed: NodeTopologyMeta = {
          name: 'active', frontName: 'active', frontHost: 'h1',
          provider: 'p1', tier: PoolTier.NEAR
        };
        const backup: NodeTopologyMeta = {
          name: 'backup', frontName: 'backup', frontHost: 'h2',
          provider: 'p2', tier: PoolTier.NEAR
        };
        controller.setTopology([failed, backup], []);
        controller.observeActive('active', PoolTier.NEAR);
        clock.seconds += 60;
        const probe: StickyProbeFn =
          (name: string, url: string, timeoutMs: number): Promise<number> => {
            return Promise.resolve(name === 'active' ? STICKY_PROBE_FAIL : 120);
          };
        let switches: number = 0;
        const switchFn: StickySwitchFn =
          (name: string, tier: PoolTier, reason: string): Promise<boolean> => {
            switches++;
            return Promise.resolve(true);
          };
        await controller.tickActiveHealth(probe, switchFn);
        await controller.tickActiveHealth(probe, switchFn);
        const third: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
        expect(third.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
        expect(third.switchedTo).assertEqual('backup');
        expect(third.active).assertEqual('active');
        expect(third.delayMs <= 0).assertTrue();
        expect(shouldRecordDeadRouteOnFailover(third.isEmergencyFailover,
          third.delayMs)).assertTrue();
        expect(switches).assertEqual(1);
        expect(controller.getActiveNode()).assertEqual('backup');
      });
    });

    describe('crossSubscriptionRememberedRoute', () => {
      it('aVanishedRouteResolvesToEmpty', 0, () => {
        // Subscription A's remembered chain must never match Subscription B's
        // pool, so it can neither front-load nor block the new boot.
        const poolB: Array<string> = [
          '203.0.113.7 | 机场B | JP 01',
          '203.0.113.7 | 机场B | US 02'
        ];
        expect(resolveLastGoodInPool('203.0.113.5 | 机场A | HK 09', poolB)).assertEqual('');
      });

      it('aRenamedLandingPrefixStillResolves', 0, () => {
        // Same airport+label route under a new landing prefix is the SAME route.
        const poolB: Array<string> = ['203.0.113.7 | 机场B | JP 01'];
        expect(resolveLastGoodInPool('落地出口 | 机场B | JP 01', poolB))
          .assertEqual('203.0.113.7 | 机场B | JP 01');
      });

      it('anExactMemberWins', 0, () => {
        const poolB: Array<string> = ['a | b | c', 'a | b | d'];
        expect(resolveLastGoodInPool('a | b | d', poolB)).assertEqual('a | b | d');
      });

      it('emptyMemoryOrEmptyPoolStaysEmpty', 0, () => {
        expect(resolveLastGoodInPool('', ['a | b | c'])).assertEqual('');
        expect(resolveLastGoodInPool('a | b | c', [])).assertEqual('');
      });
    });
  });
}
