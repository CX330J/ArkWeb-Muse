/**
 * FastFailoverPolicy.test.ets — fast 10 s failover re-probe policy pins.
 *
 * A dead active node used to wait `activeFailRounds` consecutive NORMAL
 * heartbeat rounds (~3 minutes at 60 s) before eviction. The burst policy
 * re-probes every `fastRetryIntervalSec` (default 10 s) after the first
 * failure, so death is confirmed in ~15–20 s, and relaxes back to the normal
 * interval the moment a probe succeeds again.
 *
 * Covers:
 *  - healthy (`failStreak === 0`) -> the user's normal interval;
 *  - first failure (`failStreak >= 1`) -> the 10 s fast retry;
 *  - custom / clamped (5..30 s, rounds 2..5) and NaN-safe resolution;
 *  - offline is a handoff, never a burst;
 *  - the ~20 s confirmation window and the confirmation gate;
 *  - the one-line compact policy summary (auto off / net off / fallbacks).
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/FastFailoverPolicy.test.ets and
 * entry/src/ohosTest/ets/test/FastFailoverPolicy.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  clampFastConfirmRounds,
  clampFastRetrySec,
  clampNormalIntervalSec,
  computeFastConfirmWindowMs,
  computeNextHeartbeatDelayMs,
  defaultFastFailoverConfig,
  FastFailoverConfig,
  formatCompactAutoPolicySummary,
  isFastBurstConfirmed,
  resolveFastFailoverConfig,
  shouldUseFastBurst
} from '../../../main/ets/proxy/chain/FastFailoverPolicy';

/** Typed fixture keeps the object literal ArkTS-clean. */
function policyOf(retrySec: number, rounds: number): FastFailoverConfig {
  const policy: FastFailoverConfig = {
    fastRetryIntervalSec: retrySec,
    fastConfirmRounds: rounds
  };
  return policy;
}

export default function fastFailoverPolicyTest() {
  describe('fastFailoverPolicy', () => {
    describe('computeNextHeartbeatDelayMs', () => {
      it('healthy_usesNormalInterval', 0, () => {
        expect(computeNextHeartbeatDelayMs(60, 0)).assertEqual(60000);
        expect(computeNextHeartbeatDelayMs(180, 0)).assertEqual(180000);
        expect(computeNextHeartbeatDelayMs(300, 0)).assertEqual(300000);
      });

      it('firstFailure_switchesTo10sBurst', 0, () => {
        expect(computeNextHeartbeatDelayMs(60, 1)).assertEqual(10000);
        expect(computeNextHeartbeatDelayMs(300, 1)).assertEqual(10000);
        expect(computeNextHeartbeatDelayMs(60, 2)).assertEqual(10000);
        expect(computeNextHeartbeatDelayMs(60, 9)).assertEqual(10000);
      });

      it('recovery_relaxesBackToNormal', 0, () => {
        // A successful probe zeroes the streak; the very next delay is normal.
        expect(computeNextHeartbeatDelayMs(60, 0)).assertEqual(60000);
      });

      it('customPolicy_isHonoured', 0, () => {
        expect(computeNextHeartbeatDelayMs(60, 1, policyOf(5, 2))).assertEqual(5000);
        expect(computeNextHeartbeatDelayMs(60, 1, policyOf(20, 4))).assertEqual(20000);
      });

      it('policy_isClamped', 0, () => {
        expect(computeNextHeartbeatDelayMs(60, 1, policyOf(99, 9))).assertEqual(30000);
        expect(computeNextHeartbeatDelayMs(60, 1, policyOf(1, 1))).assertEqual(5000);
        expect(computeNextHeartbeatDelayMs(60, 1, policyOf(NaN, NaN))).assertEqual(10000);
      });

      it('normalInterval_isClampedAndNaNSafe', 0, () => {
        expect(computeNextHeartbeatDelayMs(NaN, 0)).assertEqual(60000);
        expect(computeNextHeartbeatDelayMs(-5, 0)).assertEqual(5000);
        expect(computeNextHeartbeatDelayMs(99999, 0)).assertEqual(3600000);
      });
    });

    describe('shouldUseFastBurst', () => {
      it('onlyAfterFirstFailureWhileOnline', 0, () => {
        expect(shouldUseFastBurst(0, true)).assertFalse();
        expect(shouldUseFastBurst(1, true)).assertTrue();
        expect(shouldUseFastBurst(5, true)).assertTrue();
      });

      it('offlineIsHandoffNotFailure', 0, () => {
        expect(shouldUseFastBurst(0, false)).assertFalse();
        expect(shouldUseFastBurst(3, false)).assertFalse();
      });

      it('nonFiniteStreakIsIgnored', 0, () => {
        expect(shouldUseFastBurst(NaN, true)).assertFalse();
      });
    });

    describe('confirmation', () => {
      it('defaultWindowIsAbout20s', 0, () => {
        expect(computeFastConfirmWindowMs()).assertEqual(20000);
        expect(computeFastConfirmWindowMs(policyOf(5, 2))).assertEqual(5000);
        expect(computeFastConfirmWindowMs(policyOf(10, 4))).assertEqual(30000);
      });

      it('gateNeedsAllRapidRounds', 0, () => {
        expect(isFastBurstConfirmed(0)).assertFalse();
        expect(isFastBurstConfirmed(2)).assertFalse();
        expect(isFastBurstConfirmed(3)).assertTrue();
        expect(isFastBurstConfirmed(4)).assertTrue();
        expect(isFastBurstConfirmed(2, policyOf(10, 2))).assertTrue();
        expect(isFastBurstConfirmed(NaN)).assertFalse();
      });
    });

    describe('clamps', () => {
      it('boundsMatchContract', 0, () => {
        expect(clampFastRetrySec(10)).assertEqual(10);
        expect(clampFastRetrySec(0)).assertEqual(5);
        expect(clampFastRetrySec(120)).assertEqual(30);
        expect(clampFastRetrySec(NaN)).assertEqual(10);
        expect(clampFastConfirmRounds(3)).assertEqual(3);
        expect(clampFastConfirmRounds(1)).assertEqual(2);
        expect(clampFastConfirmRounds(99)).assertEqual(5);
        expect(clampNormalIntervalSec(0)).assertEqual(5);
        expect(clampNormalIntervalSec(7200)).assertEqual(3600);
      });

      it('defaultsAreStable', 0, () => {
        const def: FastFailoverConfig = defaultFastFailoverConfig();
        expect(def.fastRetryIntervalSec).assertEqual(10);
        expect(def.fastConfirmRounds).assertEqual(3);
        const resolved: FastFailoverConfig = resolveFastFailoverConfig();
        expect(resolved.fastRetryIntervalSec).assertEqual(10);
        expect(resolved.fastConfirmRounds).assertEqual(3);
        const partial: FastFailoverConfig = resolveFastFailoverConfig(policyOf(NaN, 4));
        expect(partial.fastRetryIntervalSec).assertEqual(10);
        expect(partial.fastConfirmRounds).assertEqual(4);
      });
    });

    describe('formatCompactAutoPolicySummary', () => {
      it('fullLine', 0, () => {
        expect(formatCompactAutoPolicySummary(60, 120, true, true, 'Wi-Fi', '链式'))
          .assertEqual('探活 60s · 急检 10s×3 · 冷却 120s · 自动切换开 · Wi-Fi → 链式');
      });

      it('autoSwitchOff_omitsBurstSegment', 0, () => {
        expect(formatCompactAutoPolicySummary(180, 300, false, true, '蜂窝', '标准'))
          .assertEqual('探活 180s · 冷却 300s · 自动切换关 · 蜂窝 → 标准');
      });

      it('netAutomationOff_collapsesEnvSegment', 0, () => {
        expect(formatCompactAutoPolicySummary(60, 120, true, false, '', ''))
          .assertEqual('探活 60s · 急检 10s×3 · 冷却 120s · 自动切换开 · 网络自动化关');
      });

      it('blankAndNaNFallBack', 0, () => {
        expect(formatCompactAutoPolicySummary(NaN, NaN, true, true, '  ', '  '))
          .assertEqual('探活 60s · 急检 10s×3 · 冷却 120s · 自动切换开 · 当前网络 → 保持');
      });
    });
  });
}
