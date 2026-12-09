/**
 * StickyHealthControllerTest.test.ets — deterministic state-machine tests for
 * the OpenWrt v3.1 sticky health controller port.
 *
 * Every test injects a fake epoch clock and a mock probe/switch, so the suite
 * exercises exact policy math and time gates without sleeping, networking or
 * touching a real mihomo core.
 *
 * Coverage map:
 *  - composite score: P50/P90 interpolation, jitter cap, Laplace failure
 *    penalty, sample penalty, EWMA escalation/decay, shared-host EWMA;
 *  - dual-URL round-robin fallback, phase alternation, offline short-circuit,
 *    dynamic timeout budget clamping;
 *  - sticky anti-flap: 1/2 misses keep, 3rd consecutive miss fails over;
 *  - multi-probe verification: proven 2/3, unproven 3/3, unproven 2/3 fails;
 *  - emergency gap 60 s, switch cooldown 1800 s, abandon 600 s,
 *    quarantine 1800 s, exponential backoff schedule;
 *  - host/provider diversity ordering;
 *  - conservative proactive switching and far -> near promotion;
 *  - near-first failover and far fallback;
 *  - cold-start bounded-concurrency screening;
 *  - fast verified boot race: single-URL wave probing, one-success / grace
 *    early exit, wave 2 expansion only after an all-fail wave, provider
 *    interleaving, proven-node priority, restored Top-4 last-good fast pack
 *    (concurrent t=0 race + 250 ms tail stagger) and fail-closed coverage;
 *  - JSON state export/import round-trip.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  CandidateVerifyResult,
  ClockFn,
  DEFAULT_MOBILE_STICKY_POLICY,
  FAILOVER_MAX_CANDIDATES,
  FAILOVER_MAX_WALL_MS,
  FAST_BOOT_HEADSTART_PACK_SIZE,
  FAST_BOOT_SLOT0_HEADSTART_MS,
  FAST_BOOT_TOP_GOOD_MAX,
  InitialPickResult,
  NodeHealthStats,
  NodeTopologyMeta,
  PoolTier,
  resolveLastGoodInPool,
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_DEFERRED,
  STICKY_ACTION_FAILOVER_EXHAUSTED,
  STICKY_ACTION_FAILOVER_SWITCHED,
  STICKY_ACTION_KEEP,
  STICKY_ACTION_NO_ACTIVE,
  STICKY_ACTION_NO_CANDIDATE,
  STICKY_ACTION_OFFLINE,
  STICKY_ACTION_PROACTIVE_DEFERRED,
  STICKY_ACTION_PROACTIVE_SWITCHED,
  STICKY_ACTION_PROACTIVE_UNPROVEN,
  STICKY_ACTION_PROMOTED,
  STICKY_ACTION_RECOVERED,
  STICKY_ACTION_SKIPPED,
  STICKY_ACTION_SWITCH_FAILED,
  STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL,
  STICKY_ATTRIBUTION_FRONT_FAIL,
  STICKY_ATTRIBUTION_OFFLINE,
  STICKY_ATTRIBUTION_OK,
  STICKY_PROBE_FAIL,
  STICKY_PROBE_OFFLINE,
  StickyHealthController,
  StickyProbeFn,
  StickySwitchFn,
  StickyTickDecision,
  WarmReserveResult
} from '../../../main/ets/proxy/chain/StickyHealthController';
import {
  FALLBACK_PROBE_URL,
  PRIMARY_PROBE_URL
} from '../../../main/ets/proxy/core/ProxyConstants';

// ---------------------------------------------------------------- helpers

/** Deterministic epoch clock. */
class FakeClock {
  seconds: number;

  constructor(start: number) {
    this.seconds = start;
  }

  advance(seconds: number): void {
    this.seconds += seconds;
  }
}

function clockFnOf(clock: FakeClock): ClockFn {
  return (): number => clock.seconds;
}

function controllerAt(clock: FakeClock): StickyHealthController {
  return new StickyHealthController(clockFnOf(clock));
}

function nearMeta(name: string, frontHost: string, provider: string): NodeTopologyMeta {
  return {
    name: name,
    frontName: name,
    frontHost: frontHost,
    provider: provider,
    tier: PoolTier.NEAR
  };
}

function farMeta(name: string, frontHost: string, provider: string): NodeTopologyMeta {
  return {
    name: name,
    frontName: name,
    frontHost: frontHost,
    provider: provider,
    tier: PoolTier.FAR
  };
}

/** A genuine 2-hop chain node (`<front> | <airport> | <label>` style). */
function chainMeta(name: string, frontName: string, frontHost: string,
  provider: string, tier: PoolTier): NodeTopologyMeta {
  return {
    name: name,
    frontName: frontName,
    frontHost: frontHost,
    provider: provider,
    tier: tier
  };
}

/** Wrap a synchronous probe decision into the injectable async probe. */
function probeFrom(fn: (name: string, url: string, timeoutMs: number) => number): StickyProbeFn {
  return (name: string, url: string, timeoutMs: number): Promise<number> => {
    return Promise.resolve(fn(name, url, timeoutMs));
  };
}

interface SwitchCall {
  nodeName: string;
  tier: PoolTier;
  reason: string;
}

class SwitchRecorder {
  calls: Array<SwitchCall> = [];
  accept: boolean = true;
}

function switchFnOf(recorder: SwitchRecorder): StickySwitchFn {
  return (nodeName: string, tier: PoolTier, reason: string): Promise<boolean> => {
    const call: SwitchCall = { nodeName: nodeName, tier: tier, reason: reason };
    recorder.calls.push(call);
    return Promise.resolve(recorder.accept);
  };
}

/** Record `count` samples at `startAt + i * gapSec`, then leave the clock there. */
function seedFlat(controller: StickyHealthController, clock: FakeClock, nodeName: string,
  delayMs: number, count: number, startAt: number, gapSec: number): void {
  for (let index = 0; index < count; index++) {
    clock.seconds = startAt + index * gapSec;
    controller.recordProbe(nodeName, delayMs);
  }
}

/** Prime the controller's probe-verified last-good route (boot slot 0). */
function rememberLastGoodRoute(controller: StickyHealthController, nodeName: string,
  delayMs: number = 260): void {
  controller.observeActive(nodeName, PoolTier.NEAR);
  controller.recordProbe(nodeName, delayMs);
}

/**
 * Prime the controller's fast pack with `names.length` verified routes. Each
 * verified active is promoted to the FRONT, so the LAST name becomes the pack
 * head (boot slot 0) and the list reads back in reverse insertion order.
 */
function rememberLastGoodPack(controller: StickyHealthController, names: Array<string>): void {
  for (const name of names) {
    rememberLastGoodRoute(controller, name);
  }
}

function numOr(value: number | null, fallback: number): number {
  return value === null ? fallback : value;
}

function nearlyEqual(actual: number, expected: number, epsilon: number): boolean {
  return Math.abs(actual - expected) <= epsilon;
}

/**
 * `count` NEAR nodes spread round-robin over three providers (`p0`/`p1`/`p2`)
 * with unique front hosts, named `n0..n<count-1>`; the provider is encoded in
 * the last two name characters so probes can key off it.
 */
function fastBootNearPool(count: number): Array<NodeTopologyMeta> {
  const nodes: Array<NodeTopologyMeta> = [];
  for (let index = 0; index < count; index++) {
    const provider: string = 'p' + (index % 3).toString();
    nodes.push(nearMeta('n' + index.toString() + provider, 'h' + index.toString(), provider));
  }
  return nodes;
}

/** `count` FAR nodes (`f0..`) across the same three providers. */
function fastBootFarPool(count: number): Array<NodeTopologyMeta> {
  const nodes: Array<NodeTopologyMeta> = [];
  for (let index = 0; index < count; index++) {
    const provider: string = 'p' + (index % 3).toString();
    nodes.push(farMeta('f' + index.toString() + provider, 'fh' + index.toString(), provider));
  }
  return nodes;
}

const EPS: number = 1e-6;
const PRIMARY: string = DEFAULT_MOBILE_STICKY_POLICY.primaryUrl;
const SECONDARY: string = DEFAULT_MOBILE_STICKY_POLICY.secondaryUrl;
/**
 * Short stagger window for timer-wake tests. Production uses
 * `FAST_BOOT_SLOT0_HEADSTART_MS` (250 ms); waiting that long per test would
 * make the suite slow and flake-prone, so the timer-wake scenario injects a
 * 120 ms window instead. The fast-fail and happy-path scenarios keep the
 * production default so they prove the real boot behaviour.
 */
const TEST_HEAD_START_MS: number = 120;

// ---------------------------------------------------------------- score

export default function stickyHealthControllerTest() {
  describe('stickyHealthScore', () => {
    it('p50P90JitterSamplePenaltyExact', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      const delays: Array<number> = [100, 200, 300, 400, 500];
      for (const delay of delays) {
        controller.recordProbe('n1', delay);
      }
      const stats: NodeHealthStats | null = controller.computeStats('n1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(stats.samples).assertEqual(5);
        expect(stats.ok).assertEqual(5);
        expect(nearlyEqual(numOr(stats.median, -1), 300, EPS)).assertTrue();
        expect(nearlyEqual(numOr(stats.p90, -1), 460, EPS)).assertTrue();
        expect(nearlyEqual(numOr(stats.jitter, -1), 160, EPS)).assertTrue();
        expect(nearlyEqual(stats.jitterPenalty, 96, EPS)).assertTrue();
        // 5 samples already exceed the (responsive) minSamples of 4.
        expect(nearlyEqual(stats.samplePenalty, 0, EPS)).assertTrue();
        expect(nearlyEqual(stats.adjustedSuccess, 7.0 / 9.0, EPS)).assertTrue();
        expect(nearlyEqual(stats.failPenalty, (1.0 - 7.0 / 9.0) * 1200, EPS)).assertTrue();
        expect(nearlyEqual(stats.score, 300 + 96 + (1.0 - 7.0 / 9.0) * 1200, EPS)).assertTrue();
        expect(nearlyEqual(stats.successRate, 1.0, EPS)).assertTrue();
        expect(stats.maxDelay).assertEqual(500);
      }
    });

    it('jitterPenaltyCapsAt400ms', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      for (let index = 0; index < 8; index++) {
        controller.recordProbe('n1', 100);
      }
      controller.recordProbe('n1', 1000);
      controller.recordProbe('n1', 1000);
      const stats: NodeHealthStats | null = controller.computeStats('n1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(nearlyEqual(numOr(stats.median, -1), 100, EPS)).assertTrue();
        expect(nearlyEqual(numOr(stats.p90, -1), 1000, EPS)).assertTrue();
        expect(nearlyEqual(numOr(stats.jitter, -1), 900, EPS)).assertTrue();
        expect(nearlyEqual(stats.jitterPenalty, 240, EPS)).assertTrue();
        expect(nearlyEqual(stats.samplePenalty, 0, EPS)).assertTrue();
        // 10/10 successes still carries the Laplace term (12/14).
        expect(nearlyEqual(stats.score, 100 + 240 + (1.0 - 12.0 / 14.0) * 1200, EPS)).assertTrue();
      }
    });

    it('laplaceFailurePenaltyAndSamplePenalty', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', 100);
      controller.recordProbe('n1', 200);
      controller.recordProbe('n1', 300);
      const stats: NodeHealthStats | null = controller.computeStats('n1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(stats.samples).assertEqual(6);
        expect(stats.ok).assertEqual(3);
        expect(nearlyEqual(stats.successRate, 0.5, EPS)).assertTrue();
        expect(nearlyEqual(stats.adjustedSuccess, 0.5, EPS)).assertTrue();
        expect(nearlyEqual(stats.failPenalty, 600, EPS)).assertTrue();
        expect(nearlyEqual(stats.samplePenalty, 0, EPS)).assertTrue();
        expect(nearlyEqual(numOr(stats.median, -1), 200, EPS)).assertTrue();
      }
    });

    it('ewmaEscalatesAndDecaysToZero', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      let stats: NodeHealthStats | null = controller.computeStats('n1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0.18, EPS)).assertTrue();
      }
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      stats = controller.computeStats('n1');
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0.3276, EPS)).assertTrue();
      }
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      stats = controller.computeStats('n1');
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0.448632, EPS)).assertTrue();
      }
      for (let index = 0; index < 40; index++) {
        controller.recordProbe('n1', 100);
      }
      stats = controller.computeStats('n1');
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0, EPS)).assertTrue();
        expect(stats.samples).assertEqual(40);
        expect(stats.ok).assertEqual(40);
      }
    });

    it('sharedHostEwmaPenaltyAppliesToSiblings', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('n1', 'shared-host', 'p1'),
        nearMeta('n2', 'shared-host', 'p1')
      ], []);
      controller.recordProbe('n2', 100);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      const stats: NodeHealthStats | null = controller.computeStats('n2');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0, EPS)).assertTrue();
        expect(nearlyEqual(stats.hostEwmaFail, 0.4375, EPS)).assertTrue();
        expect(nearlyEqual(stats.hostPenalty, 0.4375 * 800, EPS)).assertTrue();
        // 1 sample: sample penalty = (4 - 1) * 30 = 90; host penalty = 350.
        expect(nearlyEqual(stats.score, 100 + 90 + 480 + 350, EPS)).assertTrue();
        expect(stats.host).assertEqual('shared-host');
      }
    });
  });

  // -------------------------------------------------------------- dual URL

  describe('stickyHealthDualUrl', () => {
    it('primaryFailFallsBackToSecondary', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      const urls: Array<string> = [];
      const timeouts: Array<number> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        timeouts.push(timeoutMs);
        return url === PRIMARY ? STICKY_PROBE_FAIL : 180;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_KEEP);
      expect(decision.delayMs).assertEqual(180);
      expect(urls.length).assertEqual(2);
      expect(urls[0]).assertEqual(PRIMARY);
      expect(urls[1]).assertEqual(SECONDARY);
      // No history yet -> default median 250 ms -> 1750 -> clamped to the
      // P1-13 floor (5500 ms, matching the empirical 2-hop dial wall-clock).
      expect(timeouts[0]).assertEqual(5500);
      const stats: NodeHealthStats | null = controller.computeStats('n1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(stats.samples).assertEqual(1);
        expect(stats.lastDelay).assertEqual(180);
      }
    });

    it('probePhaseAlternatesEveryRound', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      const urls: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        return url === PRIMARY ? STICKY_PROBE_FAIL : 180;
      });
      const recorder = new SwitchRecorder();
      await controller.tickActiveHealth(probe, switchFnOf(recorder));
      expect(urls.length).assertEqual(2);
      expect(urls[0]).assertEqual(PRIMARY);
      expect(urls[1]).assertEqual(SECONDARY);
      urls.length = 0;
      await controller.tickActiveHealth(probe, switchFnOf(recorder));
      expect(urls.length).assertEqual(1);
      expect(urls[0]).assertEqual(SECONDARY);
    });

    it('offlineShortCircuitsAndNeverPenalises', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      const urls: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        return STICKY_PROBE_OFFLINE;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_OFFLINE);
      expect(decision.delayMs).assertEqual(STICKY_PROBE_OFFLINE);
      expect(urls.length).assertEqual(1);
      expect(controller.computeStats('n1') === null).assertTrue();
      expect(controller.getActiveFailRounds()).assertEqual(0);
    });

    it('noActiveNodeIsSafe', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      const recorder = new SwitchRecorder();
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => 100);
      const tick: StickyTickDecision = await controller.tickActiveHealth(probe, switchFnOf(recorder));
      expect(tick.action).assertEqual(STICKY_ACTION_NO_ACTIVE);
      const proactive: StickyTickDecision = await controller.evaluateProactiveOrPromote(probe,
        switchFnOf(recorder));
      expect(proactive.action).assertEqual(STICKY_ACTION_NO_ACTIVE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('dynamicBudgetClampsTo6000ms', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      seedFlat(controller, clock, 'n1', 2000, 6, 999000, 1);
      clock.seconds = 1000000;
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      const timeouts: Array<number> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        timeouts.push(timeoutMs);
        return 2000;
      });
      await controller.tickActiveHealth(probe, switchFnOf(new SwitchRecorder()));
      expect(timeouts[0]).assertEqual(6000);
    });
  });

  // ------------------------------------------------------------- anti-flap

  describe('stickyHealthAntiFlap', () => {
    it('twoMissesKeepAndThirdConsecutiveMissFailsOver', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h1', 'p1'),
        nearMeta('backup', 'h2', 'p2')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      let activeCalls: number = 0;
      let backupCalls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        if (name === 'active') {
          activeCalls++;
          return STICKY_PROBE_FAIL;
        }
        backupCalls++;
        return 120;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);

      const first: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(first.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(first.failRounds).assertEqual(1);
      expect(recorder.calls.length).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('active');

      const second: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(second.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(second.failRounds).assertEqual(2);
      expect(recorder.calls.length).assertEqual(0);

      const third: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(third.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(third.failRounds).assertEqual(3);
      expect(third.switched).assertTrue();
      // A dead-node failover is the ONLY emergency switch class.
      expect(third.isEmergencyFailover).assertTrue();
      expect(third.switchedTo).assertEqual('backup');
      expect(third.switchedTier === PoolTier.NEAR).assertTrue();
      expect(recorder.calls.length).assertEqual(1);
      expect(recorder.calls[0].nodeName).assertEqual('backup');
      expect(recorder.calls[0].tier === PoolTier.NEAR).assertTrue();
      expect(controller.getActiveNode()).assertEqual('backup');
      expect(controller.getActiveFailRounds()).assertEqual(0);
      expect(controller.isQuarantined('active')).assertTrue();
      expect(controller.isAbandoned('active')).assertTrue();
      expect(activeCalls).assertEqual(6);
      expect(backupCalls).assertEqual(3);
    });

    it('oneMissThenRecoveryResetsTheCounter', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('active', 'h1', 'p1')], []);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      let round: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        round++;
        return round <= 2 ? STICKY_PROBE_FAIL : 150;
      });
      const recorder = new SwitchRecorder();
      const failing: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(recorder));
      expect(failing.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(failing.failRounds).assertEqual(1);
      const recovered: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(recorder));
      expect(recovered.action).assertEqual(STICKY_ACTION_RECOVERED);
      expect(recovered.failRounds).assertEqual(0);
      expect(controller.getActiveFailRounds()).assertEqual(0);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('failoverExhaustedKeepsTheActiveNode', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h1', 'p1'),
        nearMeta('dead', 'h2', 'p2')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return STICKY_PROBE_FAIL;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(decision.action).assertEqual(STICKY_ACTION_FAILOVER_EXHAUSTED);
      expect(decision.switched).assertFalse();
      expect(decision.candidatesTried).assertEqual(1);
      expect(recorder.calls.length).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('active');
    });

    it('switchCallbackFailureLeavesTheActiveNode', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h1', 'p1'),
        nearMeta('backup', 'h2', 'p2')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return name === 'active' ? STICKY_PROBE_FAIL : 100;
      });
      const recorder = new SwitchRecorder();
      recorder.accept = false;
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(decision.action).assertEqual(STICKY_ACTION_SWITCH_FAILED);
      expect(decision.switched).assertFalse();
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.getActiveNode()).assertEqual('active');
    });

    // P1-6: failover must be bounded — never scan a 60-chain pool for minutes.
    it('failoverStopsAtCandidateCap', 0, async () => {
      expect(FAILOVER_MAX_CANDIDATES).assertEqual(8);
      expect(FAILOVER_MAX_WALL_MS).assertEqual(10000);
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      // 1 active + 12 dead near candidates, all failing.
      const near: Array<NodeTopologyMeta> = [nearMeta('active', 'h0', 'p0')];
      for (let i = 1; i <= 12; i++) {
        near.push(nearMeta('dead' + i.toString(), 'h' + i.toString(), 'p' + i.toString()));
      }
      controller.setTopology(near, []);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return STICKY_PROBE_FAIL;
      });
      await controller.tickActiveHealth(probe, switchFnOf(new SwitchRecorder()));
      await controller.tickActiveHealth(probe, switchFnOf(new SwitchRecorder()));
      const decision: StickyTickDecision =
        await controller.tickActiveHealth(probe, switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_FAILOVER_EXHAUSTED);
      // The pass stopped at the candidate cap, not after all 12 dead nodes
      // (each dead candidate burns 3 probes before the outcome is settled).
      expect(decision.candidatesTried).assertEqual(FAILOVER_MAX_CANDIDATES);
      expect(decision.candidatesTried < 12).assertTrue();
    });
  });

  // ------------------------------------------------------- budget floors (P1-13)

  describe('stickyHealthBudgetFloors', () => {
    it('heartbeatAndPromotionFloorsMatchTwoHopWallClock', 0, () => {
      // P1-13: a healthy 2-hop chain takes 1.45-5.8 s of dial + TLS wall-clock.
      // A 4000 ms floor cut slow-but-alive chains; both floors are now 5500 ms.
      expect(DEFAULT_MOBILE_STICKY_POLICY.probeMinBudgetMs).assertEqual(5500);
      expect(DEFAULT_MOBILE_STICKY_POLICY.promoteProbeBudgetMs).assertEqual(5500);
      // The min/max invariant must stay valid (min <= max).
      expect(DEFAULT_MOBILE_STICKY_POLICY.probeMaxBudgetMs >=
        DEFAULT_MOBILE_STICKY_POLICY.probeMinBudgetMs).assertTrue();
    });
  });

  // ------------------------------------------------------- candidate verify

  describe('stickyHealthCandidateVerify', () => {
    it('provenCandidatePassesWithTwoOfThreeAndExitsEarly', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('c1', 'h1', 'p1')], []);
      for (let index = 0; index < 4; index++) {
        controller.recordProbe('c1', 100);
      }
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return calls <= 2 ? 100 : STICKY_PROBE_FAIL;
      });
      const result: CandidateVerifyResult = await controller.verifyCandidate('c1', probe);
      expect(result.proven).assertTrue();
      expect(result.required).assertEqual(2);
      expect(result.ok).assertTrue();
      expect(result.probes).assertEqual(2);
      expect(result.successes).assertEqual(2);
      expect(result.failures).assertEqual(0);
      expect(calls).assertEqual(2);
    });

    it('unprovenCandidateFailsOnTwoOfThree', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('c1', 'h1', 'p1')], []);
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return calls <= 2 ? 100 : STICKY_PROBE_FAIL;
      });
      const result: CandidateVerifyResult = await controller.verifyCandidate('c1', probe);
      expect(result.proven).assertFalse();
      expect(result.required).assertEqual(3);
      expect(result.ok).assertFalse();
      expect(result.probes).assertEqual(3);
      expect(result.successes).assertEqual(2);
      expect(result.failures).assertEqual(1);
    });

    it('unprovenCandidatePassesOnThreeOfThree', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('c1', 'h1', 'p1')], []);
      const urls: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        return 100;
      });
      const result: CandidateVerifyResult = await controller.verifyCandidate('c1', probe);
      expect(result.proven).assertFalse();
      expect(result.required).assertEqual(3);
      expect(result.ok).assertTrue();
      expect(result.probes).assertEqual(3);
      expect(result.successes).assertEqual(3);
      expect(urls[0]).assertEqual(PRIMARY);
      expect(urls[1]).assertEqual(SECONDARY);
      expect(urls[2]).assertEqual(PRIMARY);
    });

    it('unprovenCandidateExitsAfterFirstFailure', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('c1', 'h1', 'p1')], []);
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return STICKY_PROBE_FAIL;
      });
      const result: CandidateVerifyResult = await controller.verifyCandidate('c1', probe);
      expect(result.ok).assertFalse();
      expect(result.probes).assertEqual(1);
      expect(result.failures).assertEqual(1);
      expect(calls).assertEqual(1);
    });
  });

  // ------------------------------------------------------------ cooldowns

  describe('stickyHealthCooldowns', () => {
    it('backoffScheduleMatchesRouterAndExpires', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      expect(controller.backoffSecondsFor(0)).assertEqual(30);
      expect(controller.backoffSecondsFor(1)).assertEqual(30);
      expect(controller.backoffSecondsFor(2)).assertEqual(60);
      expect(controller.backoffSecondsFor(3)).assertEqual(120);
      expect(controller.backoffSecondsFor(4)).assertEqual(240);
      expect(controller.backoffSecondsFor(5)).assertEqual(600);
      expect(controller.backoffSecondsFor(6)).assertEqual(1200);
      expect(controller.backoffSecondsFor(7)).assertEqual(1800);
      expect(controller.backoffSecondsFor(8)).assertEqual(3600);
      expect(controller.backoffSecondsFor(99)).assertEqual(3600);

      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      expect(controller.isBackedOff('n1')).assertTrue();
      clock.advance(119);
      expect(controller.isBackedOff('n1')).assertTrue();
      clock.advance(1);
      expect(controller.isBackedOff('n1')).assertFalse();
    });

    it('emergencyGapQuarantineAndAbandonWindows', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2'),
        nearMeta('c', 'h3', 'p3')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      clock.advance(60);
      const failing: Set<string> = new Set<string>();
      failing.add('a');
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return failing.has(name) ? STICKY_PROBE_FAIL : 100;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);

      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const firstSwitch: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(firstSwitch.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(firstSwitch.switchedTo).assertEqual('b');
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.isQuarantined('a')).assertTrue();

      // Make the new active fail immediately; the 60 s emergency gap blocks
      // the next switch even though the 3-round threshold is met again.
      failing.add('b');
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const deferred: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(deferred.action).assertEqual(STICKY_ACTION_FAILOVER_DEFERRED);
      expect(recorder.calls.length).assertEqual(1);

      clock.advance(60);
      const secondSwitch: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(secondSwitch.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(secondSwitch.switchedTo).assertEqual('c');
      expect(recorder.calls.length).assertEqual(2);
      expect(controller.isQuarantined('b')).assertTrue();

      // Abandon = 300 s from the first switch, quarantine = 900 s.
      clock.advance(540); // now first switch + 600 s
      expect(controller.isAbandoned('a')).assertFalse();
      expect(controller.isQuarantined('a')).assertTrue();
      clock.advance(300); // now first switch + 900 s
      expect(controller.isQuarantined('a')).assertFalse();
      // b was quarantined at first switch + 60 s -> expires 900 s later.
      expect(controller.isQuarantined('b')).assertTrue();
      clock.advance(60); // b quarantine 900 s elapsed
      expect(controller.isQuarantined('b')).assertFalse();
    });
  });

  // ------------------------------------------------------------- ordering

  describe('stickyHealthOrdering', () => {
    it('independentHostAndProviderRankAheadOfSameHostSibling', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('cur', 'h1', 'p1'),
        nearMeta('sib', 'h1', 'p1'),
        nearMeta('samep', 'h2', 'p1'),
        nearMeta('indep', 'h3', 'p3')
      ], []);
      const ordered: Array<string> = controller.orderedCandidates(PoolTier.NEAR, 'cur');
      expect(ordered.length).assertEqual(3);
      expect(ordered[0]).assertEqual('indep');
      expect(ordered[1]).assertEqual('samep');
      expect(ordered[2]).assertEqual('sib');
    });

    it('provenCandidateOutranksDiversityKeys', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('cur', 'h1', 'p1'),
        nearMeta('sib', 'h1', 'p1'),
        nearMeta('samep', 'h2', 'p1'),
        nearMeta('indep', 'h3', 'p3')
      ], []);
      for (let index = 0; index < 4; index++) {
        controller.recordProbe('sib', 100);
      }
      const ordered: Array<string> = controller.orderedCandidates(PoolTier.NEAR, 'cur');
      expect(ordered[0]).assertEqual('sib');
      expect(ordered[1]).assertEqual('indep');
      expect(ordered[2]).assertEqual('samep');
    });
  });

  // ------------------------------------------------------------ proactive

  describe('stickyHealthProactive', () => {
    it('healthyActiveKeepsRouteWhenCandidateIsNotDramaticallyFaster', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 200, 10, 1000800, 100);
      // 50 ms advantage is below the 100 ms fast-upgrade floor: no switch.
      seedFlat(controller, clock, 'c', 150, 10, 1000800, 100);
      clock.seconds = 1001800;
      let probeCalls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probeCalls++;
        return 150;
      });
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(probe,
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
      expect(probeCalls).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('a');
    });

    it('healthyActiveUpgradesSeamlesslyToDramaticallyFasterCandidate', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 200, 10, 1000800, 100);
      // 200 -> 50 ms is >= 100 ms AND >= 30% better: seamless fast upgrade
      // even though the active node is perfectly healthy.
      seedFlat(controller, clock, 'c', 50, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 50),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROACTIVE_SWITCHED);
      expect(decision.switched).assertTrue();
      expect(decision.switchedTo).assertEqual('c');
      expect(decision.reason).assertEqual('significantly faster proven candidate');
      // Proactive upgrades never flush live connections.
      expect(decision.isEmergencyFailover).assertFalse();
      // Candidate was verified twice: score = 50 + (1 - 14/16) * 1200 = 200.
      expect(nearlyEqual(decision.candidateScore, 200, EPS)).assertTrue();
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.getActiveNode()).assertEqual('c');
      expect(controller.isAbandoned('a')).assertTrue();
      expect(controller.isQuarantined('a')).assertFalse();
    });

    it('degradedActiveSwitchesToIndependentProvenCandidate', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 600, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 100, 10, 1000800, 100);
      clock.seconds = 1001800;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return 100;
      });
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(probe,
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROACTIVE_SWITCHED);
      expect(decision.switched).assertTrue();
      expect(decision.switchedTo).assertEqual('c');
      expect(decision.switchedTier === PoolTier.NEAR).assertTrue();
      expect(decision.reason).assertEqual('sustained composite score advantage');
      expect(decision.isEmergencyFailover).assertFalse();
      // Candidate gets two verified clean samples (2/3 proven gate):
      // score = 100 + (1 - 14/16) * 1200 = 250; active = 600 + (2/14) * 1200.
      expect(nearlyEqual(decision.candidateScore, 250, EPS)).assertTrue();
      expect(nearlyEqual(decision.advantageMs, (600 + (2.0 / 14.0) * 1200) - 250, EPS)).assertTrue();
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.getActiveNode()).assertEqual('c');
      expect(controller.isAbandoned('a')).assertTrue();
      expect(controller.isQuarantined('a')).assertFalse();
      clock.advance(600);
      expect(controller.isAbandoned('a')).assertFalse();
    });

    it('proactiveSwitchIsDeferredDuringCooldown', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      seedFlat(controller, clock, 'a', 600, 10, 999000, 100);
      seedFlat(controller, clock, 'c', 100, 10, 999000, 100);
      clock.seconds = 1000000;
      controller.observeActive('a', PoolTier.NEAR);
      clock.advance(100);
      let probeCalls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probeCalls++;
        return 100;
      });
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(probe,
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROACTIVE_DEFERRED);
      expect(recorder.calls.length).assertEqual(0);
      expect(probeCalls).assertEqual(0);
    });

    it('proactiveRejectsSmallAbsoluteAdvantage', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 600, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 500, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 500),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('proactiveRejectsSmallRatioAdvantage', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 1000, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 800, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 800),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('proactiveRequiresIndependentFrontHost', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h1', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 600, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 100, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 100),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('proactiveRequiresMinimumCandidateSamples', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 600, 10, 1000800, 100);
      // Two samples are below proactiveMinSamples (3): never trusted.
      seedFlat(controller, clock, 'c', 100, 2, 1000900, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 100),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('degradedActiveRejectsSubSixtyMsAdvantage', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 300, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 260, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 260),
        switchFnOf(recorder));
      // 40 ms advantage is below the 60 ms degraded floor.
      expect(decision.action).assertEqual(STICKY_ACTION_NO_CANDIDATE);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('skipsProactiveSwitchingWhileActiveIsFailing', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      clock.advance(60);
      await controller.tickActiveHealth(
        probeFrom((name: string, url: string, timeoutMs: number): number => STICKY_PROBE_FAIL),
        switchFnOf(new SwitchRecorder()));
      expect(controller.getActiveFailRounds()).assertEqual(1);
      let probeCalls: number = 0;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => {
          probeCalls++;
          return 100;
        }),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_SKIPPED);
      expect(probeCalls).assertEqual(0);
      expect(recorder.calls.length).assertEqual(0);
    });

    it('candidatePreSwitchProbeFailureBlocksTheSwitch', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('c', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      seedFlat(controller, clock, 'a', 600, 10, 1000800, 100);
      seedFlat(controller, clock, 'c', 100, 10, 1000800, 100);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => STICKY_PROBE_FAIL),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROACTIVE_UNPROVEN);
      expect(decision.candidatesTried).assertEqual(1);
      expect(recorder.calls.length).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('a');
    });
  });

  // ------------------------------------------------------------- topology

  describe('stickyHealthTopology', () => {
    it('nearPoolIsExhaustedBeforeFarPool', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h1', 'p1'),
        nearMeta('near1', 'h2', 'p2')
      ], [
        farMeta('far1', 'h3', 'p3')
      ]);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      let farCalls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        if (name === 'active') {
          return STICKY_PROBE_FAIL;
        }
        if (name === 'far1') {
          farCalls++;
          return 50;
        }
        return 100;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(decision.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(decision.switchedTo).assertEqual('near1');
      expect(decision.switchedTier === PoolTier.NEAR).assertTrue();
      expect(farCalls).assertEqual(0);
    });

    it('fallsBackToFarWhenNearVerificationFails', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h1', 'p1'),
        nearMeta('near1', 'h2', 'p2')
      ], [
        farMeta('far1', 'h3', 'p3')
      ]);
      controller.observeActive('active', PoolTier.NEAR);
      clock.advance(60);
      let nearCalls: number = 0;
      let farCalls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        if (name === 'active') {
          return STICKY_PROBE_FAIL;
        }
        if (name === 'near1') {
          nearCalls++;
          return STICKY_PROBE_FAIL;
        }
        farCalls++;
        return 100;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(decision.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(decision.switchedTo).assertEqual('far1');
      expect(decision.switchedTier === PoolTier.FAR).assertTrue();
      expect(decision.reason).assertEqual('nearby checks failed; verified remote replacement');
      expect(nearCalls).assertEqual(1);
      expect(farCalls).assertEqual(3);
    });

    it('promotesBackFromFarToStableNearCandidate', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('near1', 'h1', 'p1')
      ], [
        farMeta('far1', 'h2', 'p2')
      ]);
      controller.observeActive('far1', PoolTier.FAR);
      seedFlat(controller, clock, 'near1', 100, 6, 1001400, 78);
      clock.seconds = 1001800;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 90),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROMOTED);
      expect(decision.switched).assertTrue();
      expect(decision.switchedTo).assertEqual('near1');
      expect(decision.switchedTier === PoolTier.NEAR).assertTrue();
      expect(decision.reason).assertEqual('stable nearby connection recovered');
      // Promotions are seamless, never an emergency connection flush.
      expect(decision.isEmergencyFailover).assertFalse();
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.getActiveNode()).assertEqual('near1');
      expect(controller.isAbandoned('far1')).assertTrue();
      expect(controller.isQuarantined('far1')).assertFalse();
    });
  });

  // ------------------------------------------------------------ cold start

  describe('stickyHealthInitialPick', () => {
    it('screensDiverseHostsFirstAndPrefersNearPool', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a1', 'h1', 'p1'),
        nearMeta('a2', 'h1', 'p1'),
        nearMeta('b1', 'h2', 'p2'),
        nearMeta('c1', 'h3', 'p3'),
        nearMeta('d1', 'h4', 'p4')
      ], [
        farMeta('f1', 'h5', 'p5')
      ]);
      const order: Array<string> = [];
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('a1', 200);
      delays.set('a2', 150);
      delays.set('b1', 120);
      delays.set('c1', 180);
      delays.set('d1', 90);
      delays.set('f1', 50);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        order.push(name);
        const value: number | undefined = delays.get(name);
        return value !== undefined ? value : STICKY_PROBE_FAIL;
      });
      const result: InitialPickResult = await controller.selectInitialBest(probe, 1);
      expect(order.length).assertEqual(5);
      expect(order[0]).assertEqual('a1');
      expect(order[1]).assertEqual('b1');
      expect(order[2]).assertEqual('c1');
      expect(order[3]).assertEqual('d1');
      expect(order[4]).assertEqual('a2');
      expect(order.indexOf('f1')).assertEqual(-1);
      expect(result.selected === 'd1').assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
      expect(result.probed).assertEqual(5);
      expect(result.succeeded).assertEqual(5);
      expect(controller.getActiveNode()).assertEqual('d1');
      expect(controller.getActiveTier() === PoolTier.NEAR).assertTrue();
    });

    it('fallsBackToFarWhenEveryNearProbeFails', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('n1', 'h1', 'p1'),
        nearMeta('n2', 'h2', 'p2')
      ], [
        farMeta('f1', 'h3', 'p3')
      ]);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return name === 'f1' ? 80 : STICKY_PROBE_FAIL;
      });
      const result: InitialPickResult = await controller.selectInitialBest(probe, 2);
      expect(result.selected === 'f1').assertTrue();
      expect(result.tier === PoolTier.FAR).assertTrue();
      expect(result.probed).assertEqual(3);
      expect(result.succeeded).assertEqual(1);
    });

    it('boundsColdStartConcurrency', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      const nodes: Array<NodeTopologyMeta> = [];
      for (let index = 0; index < 8; index++) {
        nodes.push(nearMeta('n' + index.toString(), 'h' + index.toString(), 'p' + index.toString()));
      }
      controller.setTopology(nodes, []);
      let inFlight: number = 0;
      let maxInFlight: number = 0;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        inFlight++;
        if (inFlight > maxInFlight) {
          maxInFlight = inFlight;
        }
        return Promise.resolve(100).then((value: number): number => {
          inFlight--;
          return value;
        });
      };
      const result: InitialPickResult = await controller.selectInitialBest(probe, 3);
      expect(result.probed).assertEqual(8);
      expect(maxInFlight <= 3).assertTrue();
      expect(maxInFlight >= 2).assertTrue();
    });

    it('selectsNothingWhenEveryProbeFails', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('n1', 'h1', 'p1')
      ], []);
      const result: InitialPickResult = await controller.selectInitialBest(
        probeFrom((name: string, url: string, timeoutMs: number): number => STICKY_PROBE_FAIL), 1);
      expect(result.selected === null).assertTrue();
      expect(result.succeeded).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('');
    });
  });

  // ------------------------------------------------------ fast boot race

  describe('stickyHealthFastBoot', () => {
    it('fastPackConstantsPinTop4And250msStagger', 0, () => {
      // Iteration 32B: the boot head start is a 4-wide fast pack racing the
      // persisted Top-4 routes at t = 0, with only a 250 ms tail stagger —
      // the old single-slot 1050 ms window froze 11 siblings behind a dead
      // remembered route.
      expect(FAST_BOOT_TOP_GOOD_MAX).assertEqual(4);
      expect(FAST_BOOT_HEADSTART_PACK_SIZE).assertEqual(4);
      expect(FAST_BOOT_SLOT0_HEADSTART_MS).assertEqual(250);
    });

    it('earlyExitsWhenThreeFastCandidatesSucceedInA60Pool', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), fastBootFarPool(30));
      let probed: number = 0;
      let secondaryUsed: boolean = false;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        // Single-URL race: the fast path must only ever use the primary URL.
        if (url !== PRIMARY) {
          secondaryUsed = true;
        }
        return Promise.resolve(120);
      };
      const startedAt: number = Date.now();
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      const elapsed: number = Date.now() - startedAt;
      expect(secondaryUsed).assertFalse();
      expect(result.selected !== null).assertTrue();
      expect(result.succeeded >= 3).assertTrue();
      // 60 candidates exist, but the race settles after the first wave's
      // early-exit instead of screening every node.
      expect(result.probed < 60).assertTrue();
      expect(probed < 60).assertTrue();
      expect(elapsed < 2000).assertTrue();
      expect(controller.getActiveNode()).assertEqual(result.selected);
    });

    it('picksTheFastestEarlyWinnerAndRecordsEverySample', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(12), []);
      const delays: Map<string, number> = new Map<string, number>();
      for (let index = 0; index < 12; index++) {
        delays.set('n' + index.toString() + 'p' + (index % 3).toString(), 60 + index * 10);
      }
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        const value: number | undefined = delays.get(name);
        return Promise.resolve(value !== undefined ? value : STICKY_PROBE_FAIL);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      let fastest: number = Number.MAX_SAFE_INTEGER;
      for (const row of result.rows) {
        if (row.ok && row.delayMs < fastest) {
          fastest = row.delayMs;
        }
      }
      expect(result.selected !== null).assertTrue();
      expect(result.rows.length > 0).assertTrue();
      expect(fastest).assertEqual(60);
      let selectedDelay: number = -1;
      for (const row of result.rows) {
        if (row.name === result.selected) {
          selectedDelay = row.delayMs;
        }
      }
      expect(selectedDelay).assertEqual(60);
      // Every completed probe seeded the rolling history / UI latency map.
      const latest: Map<string, number> = controller.getLatestDelays();
      for (const row of result.rows) {
        expect(latest.has(row.name)).assertTrue();
      }
    });

    it('expandsToWaveTwoOnlyWhenWaveOneHasNoSuccess', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      // 12 near candidates = exactly wave 1; all of them fail.
      controller.setTopology(fastBootNearPool(12), fastBootFarPool(48));
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        return Promise.resolve(name.startsWith('n') ? STICKY_PROBE_FAIL : 180);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      expect(result.selected !== null).assertTrue();
      expect(result.tier === PoolTier.FAR).assertTrue();
      expect(result.probed > 12).assertTrue();
      expect(result.probed < 60).assertTrue();
      expect(result.succeeded >= 1).assertTrue();
    });

    it('failsClosedWhenEveryCandidateFails', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), fastBootFarPool(30));
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probeFrom((name: string, url: string, timeoutMs: number): number => STICKY_PROBE_FAIL),
        8, 3, 50, 2500);
      expect(result.selected === null).assertTrue();
      expect(result.tier === null).assertTrue();
      expect(result.succeeded).assertEqual(0);
      // Full fail-closed coverage: every one of the 60 candidates was probed.
      // The bounded secondary-URL near wave (P2-PROXY-17) adds a few extra
      // probes on top, so assert COVERAGE rather than an exact call count.
      expect(result.probed >= 60).assertTrue();
      const covered: Set<string> = new Set<string>();
      for (const row of result.rows) {
        covered.add(row.name);
      }
      expect(covered.size).assertEqual(60);
      expect(controller.getActiveNode()).assertEqual('');
    });

    it('interleavesAirportsSoOneDeadProviderCannotStallBoot', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      // 3 providers x 10 near nodes; provider p0 is completely dead and its
      // probes NEVER settle, so a provider-serialised order would hang boot.
      controller.setTopology(fastBootNearPool(30), []);
      const providersSeen: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        const provider: string = name.substring(name.length - 2);
        providersSeen.push(provider);
        if (provider === 'p0') {
          return new Promise<number>((resolve: (value: number) => void): void => {
            // Never settles: only an early-exit race can boot past this.
          });
        }
        return Promise.resolve(100);
      };
      const startedAt: number = Date.now();
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      const elapsed: number = Date.now() - startedAt;
      expect(result.selected !== null).assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
      expect(elapsed < 2000).assertTrue();
      // The first wave interleaves providers instead of exhausting p0 first.
      const firstWave: Array<string> = providersSeen.slice(0, 12);
      expect(firstWave.indexOf('p1') >= 0).assertTrue();
      expect(firstWave.indexOf('p2') >= 0).assertTrue();
      expect(result.selected !== null ? result.selected.endsWith('p1') ||
        result.selected.endsWith('p2') : false).assertTrue();
    });

    it('probesPreviouslyProvenHealthyNodesBeforeUnknownOnes', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), []);
      // Seed 4 healthy samples on a node that is registered LATE in the pool
      // (index 27 -> p0, so provider round-robin would never put it first).
      const proven: string = 'n27p0';
      seedFlat(controller, clock, proven, 40, 4, 1000000, 10);
      clock.seconds = 1000100;
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        order.push(name);
        return Promise.resolve(name === proven ? 40 : 300);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      expect(order[0]).assertEqual(proven);
      expect(result.selected).assertEqual(proven);
    });

    it('reportsEveryProbeThroughTheOptionalCallback', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(12), []);
      const seen: Map<string, number> = new Map<string, number>();
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        return Promise.resolve(150);
      };
      const onProbe = (nodeName: string, delayMs: number): void => {
        seen.set(nodeName, delayMs);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 8, 3, 50, 2500, onProbe);
      expect(result.selected !== null).assertTrue();
      // Every snapshot row was reported; in-flight stragglers that settle
      // after the race may report too (they keep seeding measured delays).
      expect(seen.size >= result.rows.length).assertTrue();
      for (const row of result.rows) {
        expect(seen.get(row.name)).assertEqual(row.delayMs);
      }
    });

    it('stopsExpandingWavesWhenTheControllerIsOffline', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), fastBootFarPool(30));
      let probed: number = 0;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        return Promise.resolve(STICKY_PROBE_OFFLINE);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(probe, 8, 3, 50, 2500);
      expect(result.selected === null).assertTrue();
      // Wave 1 only: an offline controller must not burn 60 probe timeouts.
      expect(result.probed).assertEqual(12);
      expect(probed).assertEqual(12);
    });

    it('emptyTopologyResolvesImmediately', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([], []);
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probeFrom((name: string, url: string, timeoutMs: number): number => 100), 8, 3, 50, 2500);
      expect(result.selected === null).assertTrue();
      expect(result.probed).assertEqual(0);
      expect(result.rows.length).assertEqual(0);
    });

    it('honoursACustomFirstWaveSizeForTheManualPick', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(40), []);
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        return Promise.resolve(90);
      };
      // Manual "自动选优" config: top-24 wave. A high success target forces
      // the whole custom wave to complete (rather than an early 6-success exit).
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 10, 24, 50, 2500, undefined, 24);
      expect(result.selected !== null).assertTrue();
      expect(result.rows.length > 12).assertTrue();
      expect(result.rows.length < 40).assertTrue();
    });

    it('settlesFastWithoutWaitingForSlowOrHungWaveSiblings', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(12), []);
      const fastNode: string = 'n0p0';
      let fastProbes: number = 0;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        if (name === fastNode) {
          fastProbes++;
          return Promise.resolve(200);
        }
        // Eleven siblings hang far past the post-first-success grace: the
        // boot race must settle on the ONE verified node without awaiting
        // these un-settled probe promises.
        return new Promise<number>((resolve: (value: number) => void): void => {
          // Never settles.
        });
      };
      const startedAt: number = Date.now();
      // Iteration 10E boot config: 12-wide wave, 2 target successes, 200 ms
      // grace, 1.8 s per-probe budget.
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 2, 200, 1800);
      const elapsed: number = Date.now() - startedAt;
      expect(fastProbes).assertEqual(1);
      expect(result.selected).assertEqual(fastNode);
      expect(result.tier === PoolTier.NEAR).assertTrue();
      // ~200 ms probe + 200 ms grace; the hung workers add nothing.
      expect(elapsed < 600).assertTrue();
    });

    it('hardTotalBudgetFailsClosedWhenEveryProbeHangs', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), fastBootFarPool(30));
      let probed: number = 0;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        return new Promise<number>((resolve: (value: number) => void): void => {
          // Never settles: only the hard wall-clock deadline can end this.
        });
      };
      const startedAt: number = Date.now();
      // A deliberately tiny budget keeps the test fast; production passes the
      // 8000 ms STARTUP_TOTAL_BUDGET_MS constant.
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 2, 200, 1800, undefined, 12, 800);
      const elapsed: number = Date.now() - startedAt;
      // Fail closed: no verified exit, no gate.
      expect(result.selected === null).assertTrue();
      expect(result.tier === null).assertTrue();
      expect(result.succeeded).assertEqual(0);
      // The deadline stopped the race after wave 1 instead of walking all 60
      // candidates (and the secondary/FAR phases never started).
      expect(probed <= 12).assertTrue();
      expect(probed < 60).assertTrue();
      expect(elapsed < 2500).assertTrue();
      expect(controller.getActiveNode()).assertEqual('');
    });

    it('restoredLastGoodNodeRacesFirstAfterAColdStart', 0, async () => {
      const clock = new FakeClock(1000000);
      const first = controllerAt(clock);
      first.setTopology(fastBootNearPool(30), []);
      // A full session proves one specific chain healthy AS THE ACTIVE route
      // (only the observed active qualifies as "last good").
      const proven: string = 'n27p0';
      first.observeActive(proven, PoolTier.NEAR);
      first.recordProbe(proven, 300);
      const saved: string = first.exportStateJson();
      expect(saved.indexOf('"lastGoodNode":"' + proven + '"') > 0).assertTrue();

      // Cold start: brand-new controller, SAME pool, no observed active yet.
      const clock2 = new FakeClock(1000100);
      const second = controllerAt(clock2);
      second.setTopology(fastBootNearPool(30), []);
      second.importStateJson(saved);
      expect(second.getLastGoodNode()).assertEqual(proven);
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        order.push(name);
        return Promise.resolve(name === proven ? 300 : 900);
      };
      const result: InitialPickResult = await second.selectInitialBestFast(probe, 12, 1, 150, 1800);
      expect(order[0]).assertEqual(proven);
      expect(result.selected).assertEqual(proven);
      expect(result.slot0Hit).assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
    });

    it('lastGoodNodeOutranksTheUnverifiedIndexZeroActive', 0, async () => {
      const clock = new FakeClock(1000000);
      const first = controllerAt(clock);
      first.setTopology(fastBootNearPool(30), []);
      // A full session proves one specific route healthy AS THE ACTIVE.
      const proven: string = 'n27p0';
      first.observeActive(proven, PoolTier.NEAR);
      first.recordProbe(proven, 300);
      const saved: string = first.exportStateJson();

      // Cold start: mihomo (`store-selected: false`) booted the exit group on
      // an arbitrary index-0 member and syncLiveActiveSelection observed it.
      const clock2 = new FakeClock(1000100);
      const second = controllerAt(clock2);
      second.setTopology(fastBootNearPool(30), []);
      second.importStateJson(saved);
      second.observeActive('n0p0', PoolTier.NEAR);
      expect(second.getActiveNode()).assertEqual('n0p0');
      expect(second.getLastGoodNode()).assertEqual(proven);

      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        order.push(name);
        return Promise.resolve(name === proven ? 300 : 900);
      };
      const result: InitialPickResult = await second.selectInitialBestFast(
        probe, 12, 1, 150, 1800);
      // Slot 0 is the PROBE-VERIFIED route of the previous session, never
      // mihomo's arbitrary (and possibly dead) index-0 default.
      expect(order[0]).assertEqual(proven);
      // Iteration 32B: the observed active now races INSIDE the fast pack
      // (slot 1) at t = 0 instead of waiting behind an uncontested slot 0.
      expect(order.indexOf('n0p0') >= 0).assertTrue();
      expect(order.indexOf('n0p0') < FAST_BOOT_HEADSTART_PACK_SIZE).assertTrue();
      expect(result.selected).assertEqual(proven);
      expect(result.slot0Hit).assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
    });

    it('lastGoodNodeSurvivesALandingPrefixRename', 0, async () => {
      const clock = new FakeClock(1000000);
      const legacy: string = '落地出口 | example-airport | 🇭🇰 V-HK 01';
      const renamed: string = '203.0.113.7 | example-airport | 🇭🇰 V-HK 01';
      // Session 1: the chain carried the legacy role prefix.
      const first = controllerAt(clock);
      first.setTopology([
        nearMeta(legacy, 'h1', 'example-airport'),
        nearMeta('n1p1', 'h2', 'p1'),
        nearMeta('n2p2', 'h3', 'p2')
      ], []);
      first.observeActive(legacy, PoolTier.NEAR);
      first.recordProbe(legacy, 290);
      const saved: string = first.exportStateJson();
      expect(saved.indexOf(legacy) > 0).assertTrue();

      // Session 2: the landing proxy name is now the server IP literal.
      const clock2 = new FakeClock(1000100);
      const second = controllerAt(clock2);
      second.setTopology([
        nearMeta(renamed, 'h1', 'example-airport'),
        nearMeta('n1p1', 'h2', 'p1'),
        nearMeta('n2p2', 'h3', 'p2')
      ], []);
      second.importStateJson(saved);
      // mihomo's arbitrary index-0 default again, as on every cold start.
      second.observeActive('n1p1', PoolTier.NEAR);
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        order.push(name);
        return Promise.resolve(name === renamed ? 290 : 800);
      };
      const result: InitialPickResult = await second.selectInitialBestFast(
        probe, 12, 1, 150, 1800);
      // The renamed landing is matched by its `<airport> | <label>` suffix and
      // still takes slot 0 of Wave 1.
      expect(order[0]).assertEqual(renamed);
      expect(result.selected).assertEqual(renamed);
    });

    it('resolveLastGoodInPoolMatchesExactThenAirportLabelSuffix', 0, () => {
      // Exact match wins even when the name also appears later in the pool.
      expect(resolveLastGoodInPool('a | b | c', ['x | b | c', 'a | b | c']))
        .assertEqual('a | b | c');
      // Landing-prefix rename: same airport + label, different role prefix.
      expect(resolveLastGoodInPool('落地出口 | example-airport | HK', ['203.0.113.7 | example-airport | HK']))
        .assertEqual('203.0.113.7 | example-airport | HK');
      // A plain name has no suffix: it can only match exactly.
      expect(resolveLastGoodInPool('gone', ['a | b'])).assertEqual('');
      expect(resolveLastGoodInPool('a | b', [])).assertEqual('');
      expect(resolveLastGoodInPool('', ['a | b'])).assertEqual('');
    });

    it('oneFastNodeSettlesTheWaveWithinTheGraceWindow', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(12), []);
      const fastNode: string = 'n0p0';
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        if (name === fastNode) {
          // Answers ~100 ms after the race starts.
          return new Promise<number>((resolve: (value: number) => void): void => {
            setTimeout((): void => {
              resolve(100);
            }, 100);
          });
        }
        // Eleven siblings never settle: only the grace timer can end this.
        return new Promise<number>((resolve: (value: number) => void): void => {
          // Never settles.
        });
      };
      const startedAt: number = Date.now();
      // Production boot config: 1 target success, 150 ms post-first grace.
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 1, 150, 1800);
      const elapsed: number = Date.now() - startedAt;
      expect(result.selected).assertEqual(fastNode);
      expect(result.succeeded).assertEqual(1);
      // ~100 ms probe + 150 ms grace; the hung siblings add nothing.
      expect(elapsed < 400).assertTrue();
    });

    it('frontLoadsTheHealthyActiveNodeAndMixesAirportsInWaveOne', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), []);
      // Last-known-good route: a node that provider round-robin would put
      // late in the pool (index 27, provider p0).
      const lastGood: string = 'n27p0';
      controller.observeActive(lastGood, PoolTier.NEAR);
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        order.push(name);
        return Promise.resolve(100);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 2, 50, 1800);
      expect(result.selected !== null).assertTrue();
      // Slot 0 is the last-known-good route, not an unknown candidate.
      expect(order[0]).assertEqual(lastGood);
      // Wave 1 (12 probes) still races all three enabled airports instead of
      // burning the whole wave on the active node's airport.
      const firstWave: Array<string> = order.slice(0, 12);
      const providers: Set<string> = new Set<string>();
      for (const name of firstWave) {
        providers.add(name.substring(name.length - 2));
      }
      expect(providers.size).assertEqual(3);
    });

    it('racesThePersistedTop4PackAtZeroSoADeadSlot0CannotStallBoot', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), []);
      // Four probe-verified routes of the previous session. The LAST one
      // remembered becomes the pack head (slot 0), the one before it slot 1.
      rememberLastGoodPack(controller, ['n24p0', 'n25p1', 'n26p2', 'n27p0']);
      const pack: Array<string> = controller.getLastGoodNodes();
      expect(pack.length).assertEqual(FAST_BOOT_TOP_GOOD_MAX);
      expect(pack[0]).assertEqual('n27p0');
      expect(pack[1]).assertEqual('n26p2');
      const deadSlot0: string = pack[0];
      const fastSlot1: string = pack[1];
      let probed: number = 0;
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        order.push(name);
        if (name === deadSlot0) {
          // The remembered head died overnight: its 2-hop TLS probe hangs
          // until the per-probe budget kills it long after boot.
          return new Promise<number>((): void => {
            // Never settles.
          });
        }
        if (name === fastSlot1) {
          // The second remembered route answers in 120 ms.
          return new Promise<number>((resolve: (value: number) => void): void => {
            setTimeout((): void => {
              resolve(120);
            }, 120);
          });
        }
        if (pack.indexOf(name) >= 0) {
          return new Promise<number>((): void => {
            // Never settles.
          });
        }
        // Unknown tail answers instantly: a leaked stagger would settle on
        // one of them before the fast pack answers.
        return Promise.resolve(200);
      };
      const startedAt: number = Date.now();
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 1, 150, 1800);
      const elapsed: number = Date.now() - startedAt;
      // All four remembered routes launched at t = 0, so slot 1's 120 ms
      // answer won immediately — ZERO 250 ms stagger wait, zero 1050 ms stall.
      expect(probed).assertEqual(FAST_BOOT_HEADSTART_PACK_SIZE);
      expect(order.length).assertEqual(FAST_BOOT_HEADSTART_PACK_SIZE);
      expect(order[0]).assertEqual(deadSlot0);
      expect(order[1]).assertEqual(fastSlot1);
      expect(result.selected).assertEqual(fastSlot1);
      expect(result.slot0Hit).assertFalse();
      expect(elapsed < 600).assertTrue();
    });

    it('wakesTheGatedTailImmediatelyWhenEveryFastPackProbeFailsFast', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), []);
      rememberLastGoodPack(controller, ['n24p0', 'n25p1', 'n26p2', 'n27p0']);
      const pack: Array<string> = controller.getLastGoodNodes();
      let probed: number = 0;
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        order.push(name);
        if (pack.indexOf(name) >= 0) {
          // Every fast-pack route fails in 30 ms.
          return new Promise<number>((resolve: (value: number) => void): void => {
            setTimeout((): void => {
              resolve(STICKY_PROBE_FAIL);
            }, 30);
          });
        }
        // The tail is alive but slower than the 30 ms pack failures.
        return new Promise<number>((resolve: (value: number) => void): void => {
          setTimeout((): void => {
            resolve(110);
          }, 60);
        });
      };
      const startedAt: number = Date.now();
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 1, 150, 1800);
      const elapsed: number = Date.now() - startedAt;
      const selected: string = result.selected !== null ? result.selected : '';
      expect(selected.length > 0).assertTrue();
      expect(pack.indexOf(selected)).assertEqual(-1);
      expect(result.slot0Hit).assertFalse();
      // All four pack routes were probed first, in pack order.
      expect(order[0]).assertEqual(pack[0]);
      expect(order[1]).assertEqual(pack[1]);
      expect(order[2]).assertEqual(pack[2]);
      expect(order[3]).assertEqual(pack[3]);
      // The LAST pack failure opened the gate at ~30 ms: the whole 12-wide
      // wave probed well before the 250 ms stagger timer.
      expect(probed).assertEqual(12);
      expect(elapsed < FAST_BOOT_SLOT0_HEADSTART_MS).assertTrue();
    });

    it('launchesTheGatedTailAtTheStaggerWhenEveryFastPackProbeHangs', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(30), []);
      rememberLastGoodPack(controller, ['n24p0', 'n25p1', 'n26p2', 'n27p0']);
      const pack: Array<string> = controller.getLastGoodNodes();
      let probed: number = 0;
      const order: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        order.push(name);
        if (pack.indexOf(name) >= 0) {
          // All four remembered routes hang past the stagger window.
          return new Promise<number>((): void => {
            // Never settles.
          });
        }
        return Promise.resolve(110);
      };
      const startedAt: number = Date.now();
      // Injected 120 ms stagger (production: FAST_BOOT_SLOT0_HEADSTART_MS =
      // 250 ms) keeps this timer-wake test fast without changing behaviour.
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 12, 1, 150, 1800, undefined, 12, 8000, TEST_HEAD_START_MS);
      const elapsed: number = Date.now() - startedAt;
      const selected: string = result.selected !== null ? result.selected : '';
      expect(selected.length > 0).assertTrue();
      expect(pack.indexOf(selected)).assertEqual(-1);
      expect(result.slot0Hit).assertFalse();
      expect(order[0]).assertEqual(pack[0]);
      expect(order[1]).assertEqual(pack[1]);
      expect(order[2]).assertEqual(pack[2]);
      expect(order[3]).assertEqual(pack[3]);
      // The first four probes were the pack; the tail only joined when the
      // stagger timer opened the gate, and then settled the wave at once.
      expect(probed).assertEqual(12);
      expect(elapsed >= TEST_HEAD_START_MS - 25).assertTrue();
      expect(elapsed < TEST_HEAD_START_MS + 400).assertTrue();
    });

    it('manualAutoSelectSkipsTheHeadStartAndLaunchesAllWorkers', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(40), []);
      const remembered: string = 'n27p0';
      rememberLastGoodRoute(controller, remembered);
      let probed: number = 0;
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed++;
        return Promise.resolve(120);
      };
      const startedAt: number = Date.now();
      // Manual "auto-select": 6 verified successes over a 24-wide wave.
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 10, 6, 1200, 2500, undefined, 24);
      const elapsed: number = Date.now() - startedAt;
      expect(result.selected !== null).assertTrue();
      // targetSuccesses > 1 disables the stagger entirely: the six required
      // successes were probed immediately (a stagger would leave exactly ONE
      // probe waiting out the 250 ms fast-pack window).
      expect(probed >= 6).assertTrue();
      expect(elapsed < FAST_BOOT_SLOT0_HEADSTART_MS).assertTrue();
    });
  });

  // ------------------------------------------------------ delay revision

  describe('stickyHealthDelayRevision', () => {
    it('incrementsStrictlyOnRecordedProbesAndIgnoresOffline', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      const afterTopology: number = controller.getDelayRevision();
      controller.recordProbe('n1', 120);
      const afterSuccess: number = controller.getDelayRevision();
      expect(afterSuccess > afterTopology).assertTrue();
      controller.recordProbe('n1', STICKY_PROBE_FAIL);
      const afterFailure: number = controller.getDelayRevision();
      expect(afterFailure > afterSuccess).assertTrue();
      // Controller-offline (-2) records NO sample: the revision must not move,
      // so the ProxyManager mirrored-delay cache stays valid.
      controller.recordProbe('n1', STICKY_PROBE_OFFLINE);
      expect(controller.getDelayRevision()).assertEqual(afterFailure);
      // Re-registering the topology changes what getLatestDelays() reports,
      // so it must invalidate derived caches too.
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      expect(controller.getDelayRevision() > afterFailure).assertTrue();
    });
  });

  // ----------------------------------------------------- near-only stage

  describe('stickyHealthNearOnlyStage', () => {
    it('fastBootPicksNearOverFasterFarAndNeverProbesFar', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('jp', 'h1', 'p1')], [farMeta('us', 'h2', 'p2')]);
      const probed: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed.push(name);
        // The US node is 5x faster; it must still never be touched.
        return Promise.resolve(name === 'us' ? 50 : 280);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 8, 3, 50, 2500);
      expect(result.selected).assertEqual('jp');
      expect(result.tier === PoolTier.NEAR).assertTrue();
      expect(probed.indexOf('us')).assertEqual(-1);
      expect(controller.getActiveTier() === PoolTier.NEAR).assertTrue();
      expect(controller.getStage()).assertEqual('near-only');
    });

    it('fastBootFallsBackToFarOnlyWhenEveryNearNodeFails', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('jp', 'h1', 'p1'),
        nearMeta('hk', 'h3', 'p3')
      ], [farMeta('us', 'h2', 'p2')]);
      const probed: Array<string> = [];
      const probe: StickyProbeFn = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed.push(name);
        return Promise.resolve(name === 'us' ? 60 : STICKY_PROBE_FAIL);
      };
      const result: InitialPickResult = await controller.selectInitialBestFast(
        probe, 8, 3, 50, 2500);
      expect(result.selected).assertEqual('us');
      expect(result.tier === PoolTier.FAR).assertTrue();
      // Every near candidate was exhausted before the FAR emergency pass.
      expect(probed.indexOf('jp') >= 0).assertTrue();
      expect(probed.indexOf('hk') >= 0).assertTrue();
      expect(probed.indexOf('us') > probed.indexOf('hk')).assertTrue();
    });

    it('coldStartWarmReserveProbesOnlyNear', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('n1', 'h1', 'p1'),
        nearMeta('n2', 'h2', 'p2')
      ], [
        farMeta('f1', 'h3', 'p3'),
        farMeta('f2', 'h4', 'p4')
      ]);
      controller.observeActive('active', PoolTier.NEAR);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 80;
      });
      const rows: Array<WarmReserveResult> = await controller.tickWarmReserveBatch(probe, 2);
      expect(rows.length).assertEqual(2);
      for (const row of rows) {
        expect(row.tier === PoolTier.NEAR).assertTrue();
      }
      expect(probed.indexOf('f1')).assertEqual(-1);
      expect(probed.indexOf('f2')).assertEqual(-1);
      expect(controller.getStage()).assertEqual('near-only');
    });

    it('stageNeedsAProvenNearOutageAndRestoreWaitToRecover', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      const near: Array<NodeTopologyMeta> = [];
      for (let index = 0; index < 8; index++) {
        near.push(nearMeta('n' + index.toString(), 'h' + index.toString(),
          'p' + (index % 3).toString()));
      }
      controller.setTopology(near, [farMeta('us', 'fh', 'fp')]);
      // 7 of 8 proven dead: NOT enough to declare a near outage.
      for (let index = 0; index < 7; index++) {
        controller.recordProbe('n' + index.toString(), STICKY_PROBE_FAIL);
        controller.recordProbe('n' + index.toString(), STICKY_PROBE_FAIL);
      }
      expect(controller.updateStage()).assertEqual('near-only');
      // The 8th near node proves it too: now the outage is PROVEN.
      controller.recordProbe('n7', STICKY_PROBE_FAIL);
      controller.recordProbe('n7', STICKY_PROBE_FAIL);
      expect(controller.updateStage()).assertEqual('reserve-probing');
      // Near recovers after the dead samples age out of the window.
      clock.advance(1801);
      for (let index = 0; index < 3; index++) {
        controller.recordProbe('n' + index.toString(), 100);
        controller.recordProbe('n' + index.toString(), 110);
      }
      expect(controller.updateStage()).assertEqual('reserve-probing');
      clock.advance(179);
      expect(controller.updateStage()).assertEqual('reserve-probing');
      clock.advance(1);
      expect(controller.updateStage()).assertEqual('near-only');
    });

    it('promotesFarToNearAfterEmergencyGapEvenDuringProactiveCooldown', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('near1', 'h1', 'p1')], [farMeta('far1', 'h2', 'p2')]);
      controller.observeActive('far1', PoolTier.FAR);
      seedFlat(controller, clock, 'near1', 90, 4, 1000040, 10);
      // 100 s since the switch: past the 30 s emergency gap, but well inside
      // the 180 s proactive cooldown. FAR -> NEAR must still promote.
      clock.seconds = 1000100;
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.evaluateProactiveOrPromote(
        probeFrom((name: string, url: string, timeoutMs: number): number => 85),
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_PROMOTED);
      expect(decision.switched).assertTrue();
      expect(decision.switchedTo).assertEqual('near1');
      expect(decision.switchedTier === PoolTier.NEAR).assertTrue();
      expect(decision.isEmergencyFailover).assertFalse();
      expect(recorder.calls.length).assertEqual(1);
      expect(controller.getActiveTier() === PoolTier.NEAR).assertTrue();
    });
  });

  // ----------------------------------------------------------- persistence

  describe('stickyHealthPersistence', () => {
    it('exportImportExportIsByteIdenticalAndRestoresReputation', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      clock.advance(60);
      const failing: Set<string> = new Set<string>();
      failing.add('a');
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return failing.has(name) ? STICKY_PROBE_FAIL : 100;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      expect(controller.getActiveNode()).assertEqual('b');

      // Give the new active a non-trivial failure reputation too.
      controller.recordProbe('b', STICKY_PROBE_FAIL);
      controller.recordProbe('b', STICKY_PROBE_FAIL);

      const exported: string = controller.exportStateJson();
      expect(exported.indexOf('"version"') > 0).assertTrue();
      expect(exported.indexOf('"nodeState"') > 0).assertTrue();
      expect(exported.indexOf('"hostState"') > 0).assertTrue();

      const restored = controllerAt(clock);
      restored.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2')
      ], []);
      restored.importStateJson(exported);
      const reExported: string = restored.exportStateJson();
      expect(reExported).assertEqual(exported);
      expect(restored.isQuarantined('a')).assertTrue();
      expect(restored.isAbandoned('a')).assertTrue();

      // Imported EWMA is applied to the next recorded sample: 0.3276 * 0.90.
      restored.recordProbe('b', 100);
      const stats: NodeHealthStats | null = restored.computeStats('b');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(nearlyEqual(stats.ewmaFail, 0.3276 * 0.90, EPS)).assertTrue();
      }
    });

    it('malformedJsonIsIgnoredWithoutThrowing', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.importStateJson('{this is not json');
      controller.importStateJson('');
      controller.importStateJson('null');
      const exported: string = controller.exportStateJson();
      expect(exported.length > 0).assertTrue();
    });

    it('sanitizesHostileFieldsOnImport', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('n1', 'h1', 'p1'),
        nearMeta('q1', 'h2', 'p2')
      ], []);
      const raw: string = '{"version":1,"savedAt":1000000,"lastSwitchAt":999999999999,' +
        '"nodeState":[{"name":"n1","ewmaFail":2.5,"failStreak":-3,"lastFailureAt":-5},' +
        '{"ewmaFail":0.5}],' +
        '"hostState":[{"host":"h1","ewmaFail":-1,"failStreak":2,"lastFailureAt":3}],' +
        '"abandoned":[{"name":"old","at":1}],' +
        '"quarantine":[{"name":"q1","at":999900}]}';
      controller.importStateJson(raw);
      expect(controller.isQuarantined('q1')).assertTrue();
      expect(controller.isAbandoned('old')).assertFalse();
      const exported: string = controller.exportStateJson();
      // EWMA clamped to 1.0, future lastSwitchAt clamped to "now".
      expect(exported.indexOf('"ewmaFail":1') > 0).assertTrue();
      expect(exported.indexOf('"lastSwitchAt":1000000') > 0).assertTrue();
      expect(exported.indexOf('"host":"h1"') > 0).assertTrue();
      expect(exported.indexOf('"name":"old"') > 0).assertFalse();
    });

    it('roundTripsTheTop4FastPackAcrossColdStarts', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(10), []);
      // Five verified routes over the session; only the four most recent are
      // remembered, most recently verified first.
      rememberLastGoodPack(controller, ['n4p1', 'n5p2', 'n6p0', 'n7p1', 'n8p2']);
      const pack: Array<string> = controller.getLastGoodNodes();
      expect(pack.length).assertEqual(FAST_BOOT_TOP_GOOD_MAX);
      expect(pack[0]).assertEqual('n8p2');
      expect(pack[1]).assertEqual('n7p1');
      expect(pack[2]).assertEqual('n6p0');
      expect(pack[3]).assertEqual('n5p2');
      // The legacy single-route accessor always mirrors the pack head.
      expect(controller.getLastGoodNode()).assertEqual(pack[0]);

      const exported: string = controller.exportStateJson();
      expect(exported.indexOf('"lastGoodNode":"n8p2"') > 0).assertTrue();
      expect(exported.indexOf('"lastGoodNodes":["n8p2","n7p1","n6p0","n5p2"]') > 0).assertTrue();

      // Cold start: a brand-new controller restores the whole pack.
      const restored = controllerAt(clock);
      restored.setTopology(fastBootNearPool(10), []);
      restored.importStateJson(exported);
      expect(restored.getLastGoodNodes().join(',')).assertEqual(pack.join(','));
      expect(restored.getLastGoodNode()).assertEqual(pack[0]);
      // Export -> import -> export stays byte-identical.
      expect(restored.exportStateJson()).assertEqual(exported);
    });

    it('restoresLegacySingleLastGoodNodeBlobsAsAOneEntryPack', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(10), []);
      // Iteration 31 and earlier persisted only the single lastGoodNode.
      controller.importStateJson('{"version":1,"savedAt":1000000,' +
        '"lastGoodNode":"n7p1"}');
      expect(controller.getLastGoodNode()).assertEqual('n7p1');
      const pack: Array<string> = controller.getLastGoodNodes();
      expect(pack.length).assertEqual(1);
      expect(pack[0]).assertEqual('n7p1');
      // The next export upgrades the blob to the array shape.
      expect(controller.exportStateJson().indexOf('"lastGoodNodes":["n7p1"]') > 0).assertTrue();
    });

    it('evictsFailedRoutesFromTheFastPack', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(10), []);
      rememberLastGoodPack(controller, ['n4p1', 'n5p2', 'n6p0']);
      expect(controller.getLastGoodNodes().join(',')).assertEqual('n6p0,n5p2,n4p1');
      // A live probe failure evicts the route from the pack immediately.
      controller.recordProbe('n5p2', STICKY_PROBE_FAIL);
      expect(controller.getLastGoodNodes().join(',')).assertEqual('n6p0,n4p1');
      expect(controller.getLastGoodNode()).assertEqual('n6p0');
      // Evicting the head promotes the next remembered route.
      controller.recordProbe('n6p0', STICKY_PROBE_FAIL);
      expect(controller.getLastGoodNodes().join(',')).assertEqual('n4p1');
      expect(controller.getLastGoodNode()).assertEqual('n4p1');
      controller.recordProbe('n4p1', STICKY_PROBE_FAIL);
      expect(controller.getLastGoodNodes().length).assertEqual(0);
      expect(controller.getLastGoodNode()).assertEqual('');
    });

    it('sanitizesHostileLastGoodNodeListsOnImport', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology(fastBootNearPool(10), []);
      // Trimmed, deduplicated, string-only, capped at FAST_BOOT_TOP_GOOD_MAX.
      controller.importStateJson('{"version":1,"savedAt":1000000,' +
        '"lastGoodNodes":["  n1p0  ","n1p0","","n2p1",7,null,"n3p2","n4p0","n5p1"]}');
      expect(controller.getLastGoodNodes().join(',')).assertEqual('n1p0,n2p1,n3p2,n4p0');
      expect(controller.getLastGoodNode()).assertEqual('n1p0');
      // A non-array field is ignored instead of throwing.
      controller.importStateJson('{"version":1,"savedAt":1000000,"lastGoodNodes":"n1p0"}');
      expect(controller.getLastGoodNodes().length).assertEqual(0);
      expect(controller.getLastGoodNode()).assertEqual('');
    });
  });

  // ------------------------------------------------------- attribution 1/2 hop

  describe('stickyHealthAttribution', () => {
    it('twoHopChainFailWithFrontOkIsExitFaultAndSparesFrontHost', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        chainMeta('chain', 'front', 'shared-front-host', 'p1', PoolTier.NEAR),
        nearMeta('other', 'h2', 'p2')
      ], []);
      controller.observeActive('chain', PoolTier.NEAR);
      clock.advance(60);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        // The 2-hop chain always fails; its 1-hop front is healthy.
        return name === 'front' ? 90 : STICKY_PROBE_FAIL;
      });
      const recorder = new SwitchRecorder();
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(recorder));
      expect(decision.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(decision.attributionStatus).assertEqual(STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL);
      expect(decision.frontDelayMs).assertEqual(90);
      expect(decision.failRounds).assertEqual(1);
      // 2-hop probe (primary + secondary) then the 1-hop front probe.
      expect(probed.length).assertEqual(3);
      expect(probed[0]).assertEqual('chain');
      expect(probed[1]).assertEqual('chain');
      expect(probed[2]).assertEqual('front');

      const chainStats: NodeHealthStats | null = controller.computeStats('chain');
      expect(chainStats !== null).assertTrue();
      if (chainStats !== null) {
        // The NODE still carries the failure…
        expect(chainStats.samples).assertEqual(1);
        expect(chainStats.lastDelay === null).assertTrue();
        expect(chainStats.ewmaFail > 0).assertTrue();
        // …but the shared front host EWMA is NOT inflated.
        expect(nearlyEqual(chainStats.hostEwmaFail, 0, EPS)).assertTrue();
        expect(nearlyEqual(chainStats.hostPenalty, 0, EPS)).assertTrue();
      }
      expect(controller.getActiveFailRounds()).assertEqual(1);
    });

    it('frontFailAttributionRunsTheNormalHostPenaltyPath', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        chainMeta('chain', 'front', 'shared-front-host', 'p1', PoolTier.NEAR)
      ], []);
      controller.observeActive('chain', PoolTier.NEAR);
      clock.advance(60);
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return STICKY_PROBE_FAIL;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(decision.attributionStatus).assertEqual(STICKY_ATTRIBUTION_FRONT_FAIL);
      expect(decision.frontDelayMs).assertEqual(0);
      const stats: NodeHealthStats | null = controller.computeStats('chain');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        // Front genuinely failed: the shared host reputation IS penalised.
        expect(stats.hostEwmaFail > 0).assertTrue();
        expect(nearlyEqual(stats.hostEwmaFail, 0.25, EPS)).assertTrue();
      }
    });

    it('healthyOneHopNodeNeverProbesAFront', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return 120;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_KEEP);
      expect(decision.attributionStatus).assertEqual(STICKY_ATTRIBUTION_OK);
      expect(decision.frontDelayMs).assertEqual(0);
      expect(calls).assertEqual(1);
    });

    it('explicitFrontProbeFnIsUsedForTheOneHopCheck', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        chainMeta('chain', 'front', 'h1', 'p1', PoolTier.NEAR)
      ], []);
      controller.observeActive('chain', PoolTier.NEAR);
      clock.advance(60);
      const chainProbe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return STICKY_PROBE_FAIL;
      });
      let frontCalls: number = 0;
      const frontProbe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        frontCalls++;
        expect(name).assertEqual('front');
        return 70;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(chainProbe,
        switchFnOf(new SwitchRecorder()), frontProbe);
      expect(decision.attributionStatus).assertEqual(STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL);
      expect(decision.frontDelayMs).assertEqual(70);
      expect(frontCalls).assertEqual(1);
    });
  });

  // ---------------------------------------------------- network handoff reset

  describe('stickyHealthNetworkHandoff', () => {
    it('offlineShortCircuitsWithoutProbingOrPenalising', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      controller.onNetworkChanged(false);
      expect(controller.isNetworkOffline()).assertTrue();
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return STICKY_PROBE_FAIL;
      });
      // Three "failing" ticks while offline must never quarantine the node.
      for (let round = 0; round < 3; round++) {
        const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
          switchFnOf(new SwitchRecorder()));
        expect(decision.action).assertEqual(STICKY_ACTION_OFFLINE);
        expect(decision.attributionStatus).assertEqual(STICKY_ATTRIBUTION_OFFLINE);
      }
      expect(calls).assertEqual(0);
      expect(controller.getActiveFailRounds()).assertEqual(0);
      expect(controller.isQuarantined('n1')).assertFalse();
      expect(controller.computeStats('n1') === null).assertTrue();
    });

    it('handoffResetsTheFailureStreakAndRecoversCleanly', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      clock.advance(60);
      const failing: Set<string> = new Set<string>();
      failing.add('a');
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        return failing.has(name) ? STICKY_PROBE_FAIL : 100;
      });
      const recorder = new SwitchRecorder();
      const switchFn = switchFnOf(recorder);
      await controller.tickActiveHealth(probe, switchFn);
      await controller.tickActiveHealth(probe, switchFn);
      expect(controller.getActiveFailRounds()).assertEqual(2);

      // Wi-Fi -> 5G handoff: the streak resets, so the next failing round is
      // round 1 again and no failover fires.
      controller.onNetworkChanged(true);
      expect(controller.getActiveFailRounds()).assertEqual(0);
      expect(controller.isNetworkOffline()).assertFalse();
      const afterHandoff: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(afterHandoff.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(afterHandoff.failRounds).assertEqual(1);
      expect(recorder.calls.length).assertEqual(0);
      expect(controller.getActiveNode()).assertEqual('a');

      // Network settles: the node recovers on its own.
      failing.delete('a');
      const recovered: StickyTickDecision = await controller.tickActiveHealth(probe, switchFn);
      expect(recovered.action).assertEqual(STICKY_ACTION_RECOVERED);
      expect(controller.getActiveFailRounds()).assertEqual(0);
    });

    it('offlineHandoffThenOnlineResumesProbing', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      controller.onNetworkChanged(false);
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return 130;
      });
      await controller.tickActiveHealth(probe, switchFnOf(new SwitchRecorder()));
      expect(calls).assertEqual(0);
      controller.onNetworkChanged(true);
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_KEEP);
      expect(calls).assertEqual(1);
    });
  });

  // --------------------------------------------------------- warm reserve

  describe('stickyHealthWarmReserve', () => {
    it('picksTheStalestCandidateAndSkipsActive', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2'),
        nearMeta('c', 'h3', 'p3')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      // a and b were probed recently; c never was (stalest of all).
      clock.seconds = 999000;
      controller.recordProbe('a', 100);
      controller.recordProbe('b', 100);
      clock.seconds = 1000000;
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 80;
      });
      const result: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(result.skipped).assertFalse();
      expect(result.ok).assertTrue();
      expect(result.nodeName).assertEqual('c');
      expect(result.delayMs).assertEqual(80);
      expect(result.tier === PoolTier.NEAR).assertTrue();
      // Exactly ONE dual-URL round (a success stops after the first URL).
      expect(probed.length).assertEqual(1);
      expect(probed[0]).assertEqual('c');
      const stats: NodeHealthStats | null = controller.computeStats('c');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(stats.samples).assertEqual(1);
      }
    });

    it('neverProbesTheActiveNode', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('b', 'h2', 'p2')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 80;
      });
      const result: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(result.nodeName).assertEqual('b');
      expect(probed.indexOf('active')).assertEqual(-1);
    });

    it('skipsQuarantinedAndBackedOffNodes', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('quarantined', 'h1', 'p1'),
        nearMeta('backedoff', 'h2', 'p2'),
        nearMeta('healthy', 'h3', 'p3')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      // quarantine 'quarantined' via a hostile import envelope.
      controller.importStateJson('{"version":1,"savedAt":1000000,' +
        '"quarantine":[{"name":"quarantined","at":1000000}]}');
      // three consecutive failures back off 'backedoff'.
      controller.recordProbe('backedoff', STICKY_PROBE_FAIL);
      controller.recordProbe('backedoff', STICKY_PROBE_FAIL);
      controller.recordProbe('backedoff', STICKY_PROBE_FAIL);
      expect(controller.isQuarantined('quarantined')).assertTrue();
      expect(controller.isBackedOff('backedoff')).assertTrue();
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 90;
      });
      const result: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(result.nodeName).assertEqual('healthy');
      expect(probed.indexOf('quarantined')).assertEqual(-1);
      expect(probed.indexOf('backedoff')).assertEqual(-1);
    });

    it('capsWarmReservesPerSharedFrontHost', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      // Three nodes on the SAME front host, one on an independent host.
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('shared1', 'shared-host', 'p1'),
        nearMeta('shared2', 'shared-host', 'p1'),
        nearMeta('shared3', 'shared-host', 'p1'),
        nearMeta('indep', 'h9', 'p9')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      // Two warm reserves already exist on the shared host (the cap).
      clock.seconds = 999000;
      controller.recordProbe('shared1', 100);
      controller.recordProbe('shared2', 100);
      clock.seconds = 1000000;
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 85;
      });
      // shared3 is the stalest never-probed node, but its host is capped.
      const result: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(result.nodeName).assertEqual('indep');
      expect(probed.indexOf('shared3')).assertEqual(-1);
    });

    it('coldStartWarmsNearOnlyEvenWithZeroConfirmedNear', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('near1', 'h1', 'p1'),
        nearMeta('near2', 'h3', 'p3')
      ], [
        farMeta('far1', 'h2', 'p2')
      ]);
      controller.observeActive('near1', PoolTier.NEAR);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 75;
      });
      const result: WarmReserveResult = await controller.tickWarmReserve(probe);
      // Zero confirmed near samples is NOT a near outage: the cold-start
      // reserve stays near-only and never touches the US/FAR pool.
      expect(controller.getStage()).assertEqual('near-only');
      expect(result.tier === PoolTier.NEAR).assertTrue();
      expect(result.nodeName).assertEqual('near2');
      expect(probed.indexOf('far1')).assertEqual(-1);
    });

    it('batchProbesTwoCandidatesAndReturnsEveryRow', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2'),
        nearMeta('c', 'h3', 'p3')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 90;
      });
      const rows: Array<WarmReserveResult> = await controller.tickWarmReserveBatch(probe, 2);
      expect(rows.length).assertEqual(2);
      // One standby + one round-robin explorer, never the same node twice.
      expect(rows[0].nodeName !== rows[1].nodeName).assertTrue();
      expect(probed.length).assertEqual(2);
      for (const row of rows) {
        expect(row.ok).assertTrue();
        expect(row.delayMs).assertEqual(90);
        expect(row.skipped).assertFalse();
        expect(row.tier !== null).assertTrue();
        expect(probed.indexOf(row.nodeName)).assertLarger(-1);
      }
      const delays: Map<string, number> = controller.getLatestDelays();
      expect(delays.get(rows[0].nodeName)).assertEqual(90);
      expect(delays.get(rows[1].nodeName)).assertEqual(90);
    });

    it('batchExplorerStaysNearOnlyAndNeverProbesFar', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('n1', 'h1', 'p1'),
        nearMeta('n2', 'h4', 'p4')
      ], [
        farMeta('f1', 'h2', 'p2'),
        farMeta('f2', 'h3', 'p3')
      ]);
      controller.observeActive('active', PoolTier.NEAR);
      const probed: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        probed.push(name);
        return 70;
      });
      const rows: Array<WarmReserveResult> = await controller.tickWarmReserveBatch(probe, 2);
      expect(rows.length).assertEqual(2);
      // Cold-start near-only stage: BOTH slots stay in the near pool.
      expect(rows[0].tier === PoolTier.NEAR).assertTrue();
      expect(rows[1].tier === PoolTier.NEAR).assertTrue();
      expect(probed.indexOf('f1')).assertEqual(-1);
      expect(probed.indexOf('f2')).assertEqual(-1);
      expect(controller.getStage()).assertEqual('near-only');
    });

    it('getLatestDelaysReportsLatestSampleAndFailure', 0, () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('ok', 'h1', 'p1'),
        nearMeta('bad', 'h2', 'p2'),
        nearMeta('none', 'h3', 'p3')
      ], []);
      controller.recordProbe('ok', 120);
      controller.recordProbe('ok', 80);
      controller.recordProbe('bad', 100);
      controller.recordProbe('bad', STICKY_PROBE_FAIL);
      const delays: Map<string, number> = controller.getLatestDelays();
      expect(delays.get('ok')).assertEqual(80);
      expect(delays.get('bad')).assertEqual(-1);
      // A node that was never probed carries no fabricated latency.
      expect(delays.has('none')).assertFalse();
    });

    it('skipsWhenOfflineOrWhenEveryCandidateIsExcluded', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      let calls: number = 0;
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        calls++;
        return 90;
      });
      // Only the active node exists -> nothing to probe.
      const empty: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(empty.skipped).assertTrue();
      expect(empty.nodeName).assertEqual('');
      expect(calls).assertEqual(0);

      controller.onNetworkChanged(false);
      const offline: WarmReserveResult = await controller.tickWarmReserve(probe);
      expect(offline.skipped).assertTrue();
      expect(offline.delayMs).assertEqual(STICKY_PROBE_OFFLINE);
      expect(calls).assertEqual(0);
    });
  });

  // ------------------------------------------- iter31b muse edge probe URL

  /**
   * iter31b contract: every probe path ranks transit nodes on the REAL
   * `muse.ai` Meta-edge TTFB, with the neutral `generate_204` endpoint kept as
   * the fail-closed fallback.
   *
   * mihomo's `/proxies/<name>/delay` is called WITHOUT `expected=`, so
   * `expectedStatus` is nil and ANY HTTP response counts as alive (verified
   * against mihomo v1.19.34 `adapter/adapter.go`: `satisfied = resp != nil &&
   * (expectedStatus == nil || expectedStatus.Check(...))`, HEAD request, no
   * redirect following). `https://muse.ai/favicon.ico` answers HEAD 200 with
   * no redirect, so the reported delay is the true TCP + TLS + HTTP TTFB to
   * the edge the app browses.
   */
  describe('iter31bMuseEdgeProbeUrl', () => {
    it('pinsMusePrimaryAndGenerate204FallbackContract', 0, () => {
      // Literal pins: a silent URL regression must fail this test, not just
      // degrade menu latency.
      expect(PRIMARY_PROBE_URL).assertEqual('https://muse.ai/favicon.ico');
      expect(FALLBACK_PROBE_URL).assertEqual('https://www.gstatic.com/generate_204');
      expect(PRIMARY_PROBE_URL.indexOf('https://muse.ai/') === 0).assertTrue();
      expect(FALLBACK_PROBE_URL.indexOf('generate_204') > 0).assertTrue();
      expect(PRIMARY_PROBE_URL === FALLBACK_PROBE_URL).assertFalse();
      // ProxyManager's default `/delay` URL and the sticky policy MUST agree:
      // auto-select, preflight and the sticky ranking then all measure the
      // same real Meta edge.
      expect(DEFAULT_MOBILE_STICKY_POLICY.primaryUrl).assertEqual(PRIMARY_PROBE_URL);
      expect(DEFAULT_MOBILE_STICKY_POLICY.secondaryUrl).assertEqual(FALLBACK_PROBE_URL);
    });

    it('musePrimaryFailureFallsBackToGenerate204', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], []);
      controller.observeActive('n1', PoolTier.NEAR);
      clock.advance(60);
      const urls: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        return url === PRIMARY_PROBE_URL ? STICKY_PROBE_FAIL : 120;
      });
      const decision: StickyTickDecision = await controller.tickActiveHealth(probe,
        switchFnOf(new SwitchRecorder()));
      expect(decision.action).assertEqual(STICKY_ACTION_KEEP);
      expect(decision.delayMs).assertEqual(120);
      expect(urls.length).assertEqual(2);
      expect(urls[0]).assertEqual('https://muse.ai/favicon.ico');
      expect(urls[1]).assertEqual('https://www.gstatic.com/generate_204');
    });

    it('fastBootRanksOnMuseEdgePrimaryUrl', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('jp', 'h1', 'p1'),
        nearMeta('hk', 'h2', 'p2'),
        nearMeta('sg', 'h3', 'p3')
      ], []);
      const urls: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        return 150;
      });
      const result: InitialPickResult =
        await controller.selectInitialBestFast(probe, 2, 1, 5, 200, undefined, 3, 2000, 10);
      expect(result.selected !== null).assertTrue();
      expect(result.succeeded > 0).assertTrue();
      expect(urls.length > 0).assertTrue();
      // The boot race that decides auto-select must measure the real Meta edge.
      for (const url of urls) {
        expect(url).assertEqual(PRIMARY_PROBE_URL);
      }
    });

    it('museOutageUsesGenerate204NearWaveBeforeFarEmergency', 0, async () => {
      const clock = new FakeClock(1000000);
      const controller = controllerAt(clock);
      controller.setTopology([
        nearMeta('jp', 'h1', 'p1'),
        nearMeta('hk', 'h2', 'p2')
      ], [
        farMeta('us', 'h4', 'p4')
      ]);
      const urls: Array<string> = [];
      const names: Array<string> = [];
      const probe = probeFrom((name: string, url: string, timeoutMs: number): number => {
        urls.push(url);
        names.push(name);
        // The Meta edge is unreachable on every near route: the secondary
        // generate_204 near wave must rescue the boot before any FAR probe.
        return url === PRIMARY_PROBE_URL ? STICKY_PROBE_FAIL : 140;
      });
      const result: InitialPickResult =
        await controller.selectInitialBestFast(probe, 2, 1, 5, 200, undefined, 2, 3000, 10);
      expect(result.selected !== null).assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
      expect(urls[0]).assertEqual(PRIMARY_PROBE_URL);
      expect(urls.indexOf(FALLBACK_PROBE_URL) >= 0).assertTrue();
      // Fail-closed order: the US emergency backup was never touched.
      expect(names.indexOf('us')).assertEqual(-1);
    });
  });
}
