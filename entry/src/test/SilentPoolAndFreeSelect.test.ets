/**
 * SilentPoolAndFreeSelect.test.ets — Hypium unit tests for the iter51 proxy
 * pool lifecycle work:
 *
 *  1. SILENT LOW-CONCURRENCY SCREENING (`< 10` confirmed alive auto-trigger):
 *     - the exported threshold / concurrency contract;
 *     - `isSilentScreenBelowThreshold` fail-closed decision;
 *     - `silentScreenBatchSize` (foreground ≤2, background 1);
 *     - `orderSilentScreenCandidates` (unprobed -> dead -> alive, cycle skips);
 *     - `countAliveChainMembers` / `countAliveLoadedNodes` (positive only);
 *     - `shouldTopUpChainedPoolForSilentScreen` (spares required);
 *     - one full cycle never re-probes the same candidate and stops once the
 *       alive floor is restored.
 *
 *  2. FREE OUT-OF-POOL PING / SELECT (`pingNode` / `selectNode`):
 *     - `planOutOfPoolProbe` NEVER yields an unprobed refusal for a loaded
 *       node: live chain -> hot-admit -> plain 1-hop fallback;
 *     - `resolveLoadedNodeName` (exact + YAML-Unicode-decoded);
 *     - `resolveChainedSelectionTarget` resolves a loaded out-of-pool row to a
 *       strict 2-hop chain, never a plain 1-hop name;
 *     - `resolveDeadPreferredTap` keeps the fail-closed gate semantics;
 *     - `shouldReplenishChainedPool` policy stays pinned;
 *     - `shouldRecordPingSample` never records a transient group-read failure.
 *
 *  3. STICKY COORDINATION:
 *     - `recordChainProbe` updates the node reputation WITHOUT poisoning the
 *       shared front-host EWMA, and ignores controller-offline (-2).
 *
 * Pure logic only: no Kit API, no device, no network.
 */

import { describe, it, expect } from '@ohos/hypium';
import { ProxyMode, ProxyNode, ProxyRuntimeState, RegionTier } from '../main/ets/contracts/ProxyContracts';
import {
  buildNodeLookupIndexes,
  countAliveChainMembers,
  countAliveLoadedNodes,
  DeadPreferredTapDecision,
  isSilentScreenBelowThreshold,
  isStrictLandingChainName,
  MIN_ALIVE_AUTO_SCREEN_THRESHOLD,
  NodeLookupIndexes,
  orderSilentScreenCandidates,
  OutOfPoolProbePlan,
  OUT_OF_POOL_TIMEOUT_ERROR,
  planOutOfPoolProbe,
  POOL_REPLENISH_COOLDOWN_MS,
  POST_BOOT_SILENT_WARMUP_DELAY_MS,
  POST_BOOT_SILENT_WARMUP_INTERVAL_MS,
  POST_BOOT_SILENT_WARMUP_MAX_PASSES,
  resolveChainedSelectionTarget,
  resolveDeadPreferredTap,
  resolveLoadedNodeName,
  resolvePreferredBootChain,
  shouldRecordPingSample,
  shouldReplenishChainedPool,
  shouldSkipSilentScreenForOffline,
  shouldTopUpChainedPoolForSilentScreen,
  SILENT_SCREEN_CYCLE_RESTART_MS,
  SILENT_SCREEN_MAX_CONCURRENCY,
  SILENT_SCREEN_MIN_GAP_MS,
  silentScreenBatchSize
} from '../main/ets/proxy/core/ProxyManager';
import {
  NodeTopologyMeta,
  PoolTier,
  StickyHealthController,
  STICKY_PROBE_OFFLINE
} from '../main/ets/proxy/chain/StickyHealthController';

/** Canonical landing role used by the fixtures (any non-`前置` role parses). */
const LANDING_ROLE: string = '203.0.113.7';
/** One airport tag shared by the fixtures. */
const AIRPORT: string = 'ExampleAirport';

/** Structured strict 2-hop landing chain for one label. */
function chainNameOf(label: string): string {
  return LANDING_ROLE + ' | ' + AIRPORT + ' | ' + label;
}

/** 1-hop transit (front) name mints as `前置 | <airport> | <label>`. */
function transitNameOf(label: string): string {
  return '前置 | ' + AIRPORT + ' | ' + label;
}

/** Contract-shaped loaded pool node. */
function makeNode(name: string, airport: string = AIRPORT): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'ss',
    server: '198.51.100.10',
    port: 443,
    lines: [],
    airport: airport,
    regionCode: 'JP',
    regionLabel: '日本',
    regionTier: RegionTier.JAPAN,
    isNativeTag: false,
    delayMs: -1,
    alive: false
  };
  return node;
}

/** Typed topology metadata for one chain candidate. */
function makeMeta(name: string, frontName: string, frontHost: string,
  tier: PoolTier): NodeTopologyMeta {
  const meta: NodeTopologyMeta = {
    name: name,
    frontName: frontName,
    frontHost: frontHost,
    provider: AIRPORT,
    tier: tier
  };
  return meta;
}

/** Map builder helper (ArkTS has no object/Map literal spread). */
function delaysOf(entries: Array<Array<string>>): Map<string, number> {
  const map: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < entries.length; i++) {
    map.set(entries[i][0], parseInt(entries[i][1], 10));
  }
  return map;
}

/** Names of a plan candidate list (assertion helper). */
function joinNames(names: Array<string>): string {
  return names.join(',');
}

export default function silentPoolAndFreeSelectTest() {
  describe('silentPoolScreenContract', () => {
    // ------------------------------------------------------------------
    // Exported constants — the product contract
    // ------------------------------------------------------------------
    it('pinsThresholdAndConcurrencyConstants', 0, () => {
      expect(MIN_ALIVE_AUTO_SCREEN_THRESHOLD).assertEqual(10);
      expect(SILENT_SCREEN_MAX_CONCURRENCY).assertEqual(2);
      // The staggered post-boot warm-up must stay gentle: a positive first
      // delay, a positive inter-pass gap and a small pass cap.
      expect(POST_BOOT_SILENT_WARMUP_DELAY_MS > 0).assertTrue();
      expect(POST_BOOT_SILENT_WARMUP_INTERVAL_MS > 0).assertTrue();
      expect(POST_BOOT_SILENT_WARMUP_MAX_PASSES).assertEqual(4);
      expect(SILENT_SCREEN_MIN_GAP_MS >= 1000).assertTrue();
      expect(SILENT_SCREEN_CYCLE_RESTART_MS >= 60000).assertTrue();
      // The existing chained-pool anti-loop cooldown is untouched.
      expect(POOL_REPLENISH_COOLDOWN_MS).assertEqual(15000);
    });

    // ------------------------------------------------------------------
    // isSilentScreenBelowThreshold
    // ------------------------------------------------------------------
    it('triggersOnlyBelowTheAliveFloor', 0, () => {
      expect(isSilentScreenBelowThreshold(0)).assertTrue();
      expect(isSilentScreenBelowThreshold(1)).assertTrue();
      expect(isSilentScreenBelowThreshold(9)).assertTrue();
      expect(isSilentScreenBelowThreshold(10)).assertFalse();
      expect(isSilentScreenBelowThreshold(11)).assertFalse();
      expect(isSilentScreenBelowThreshold(60)).assertFalse();
    });

    it('honoursACustomThresholdAndClampsItToOne', 0, () => {
      expect(isSilentScreenBelowThreshold(2, 3)).assertTrue();
      expect(isSilentScreenBelowThreshold(3, 3)).assertFalse();
      // A zero/negative threshold clamps to 1: only a fully dead pool triggers.
      expect(isSilentScreenBelowThreshold(0, 0)).assertTrue();
      expect(isSilentScreenBelowThreshold(1, 0)).assertFalse();
    });

    it('failsClosedOnMalformedCounters', 0, () => {
      expect(isSilentScreenBelowThreshold(Number.NaN)).assertFalse();
      expect(isSilentScreenBelowThreshold(Number.POSITIVE_INFINITY)).assertFalse();
      expect(isSilentScreenBelowThreshold(5, Number.NaN)).assertFalse();
    });

    it('neverScreensDuringATransportHandoff', 0, () => {
      // Offline is not a node verdict: a pass must never record false
      // timeouts while the device or the sticky controller reports offline.
      expect(shouldSkipSilentScreenForOffline(false, false)).assertFalse();
      expect(shouldSkipSilentScreenForOffline(true, false)).assertTrue();
      expect(shouldSkipSilentScreenForOffline(false, true)).assertTrue();
      expect(shouldSkipSilentScreenForOffline(true, true)).assertTrue();
    });

    // ------------------------------------------------------------------
    // silentScreenBatchSize — foreground ≤2, background 1
    // ------------------------------------------------------------------
    it('capsForegroundPassesAtTwoAndBackgroundAtOne', 0, () => {
      expect(silentScreenBatchSize(0, false)).assertEqual(0);
      expect(silentScreenBatchSize(1, false)).assertEqual(1);
      expect(silentScreenBatchSize(2, false)).assertEqual(2);
      expect(silentScreenBatchSize(9, false)).assertEqual(2);
      expect(silentScreenBatchSize(60, false)).assertEqual(2);
      // Background: exactly one probe per pass, whatever the candidate count.
      expect(silentScreenBatchSize(1, true)).assertEqual(1);
      expect(silentScreenBatchSize(60, true)).assertEqual(1);
      // A caller-supplied cap can only TIGHTEN the hard 2-probe ceiling.
      expect(silentScreenBatchSize(9, false, 1)).assertEqual(1);
      expect(silentScreenBatchSize(9, false, 5)).assertEqual(2);
      // Non-finite counts never start a pass.
      expect(silentScreenBatchSize(Number.NaN, false)).assertEqual(0);
      expect(silentScreenBatchSize(-3, false)).assertEqual(0);
    });

    // ------------------------------------------------------------------
    // orderSilentScreenCandidates
    // ------------------------------------------------------------------
    it('ordersUnprobedThenDeadThenAliveAndSkipsTheCycle', 0, () => {
      const candidates: Array<string> = ['alive', 'dead', 'unprobed1', 'skip',
        'unprobed2', 'alive'];
      const measured: Map<string, number> = delaysOf([
        ['alive', '120'],
        ['dead', '0'],
        ['skip', '80']
      ]);
      const exclude: Set<string> = new Set<string>();
      exclude.add('skip');
      const ordered: Array<string> = orderSilentScreenCandidates(candidates, measured, exclude);
      // Unprobed (input order) -> confirmed dead -> already alive; duplicates
      // and cycle-excluded rows are dropped.
      expect(joinNames(ordered)).assertEqual('unprobed1,unprobed2,dead,alive');
    });

    it('neverScreensBuiltinNames', 0, () => {
      const ordered: Array<string> = orderSilentScreenCandidates(
        ['DIRECT', 'REJECT', 'GLOBAL', 'real'], new Map<string, number>(),
        new Set<string>());
      expect(joinNames(ordered)).assertEqual('real');
    });

    it('screensACycleWithoutRepeatingCandidates', 0, () => {
      // Five never-probed candidates, foreground cap 2: the first pass takes
      // two, the next pass the next two, the last pass the final one, and an
      // exhausted cycle yields nothing.
      const candidates: Array<string> = ['n1', 'n2', 'n3', 'n4', 'n5'];
      const measured: Map<string, number> = new Map<string, number>();
      const probed: Set<string> = new Set<string>();
      const pass1: Array<string> = orderSilentScreenCandidates(candidates, measured, probed)
        .slice(0, silentScreenBatchSize(candidates.length, false));
      expect(joinNames(pass1)).assertEqual('n1,n2');
      probed.add('n1');
      probed.add('n2');
      const pass2: Array<string> = orderSilentScreenCandidates(candidates, measured, probed)
        .slice(0, silentScreenBatchSize(candidates.length, false));
      expect(joinNames(pass2)).assertEqual('n3,n4');
      probed.add('n3');
      probed.add('n4');
      const pass3: Array<string> = orderSilentScreenCandidates(candidates, measured, probed)
        .slice(0, silentScreenBatchSize(candidates.length, false));
      expect(joinNames(pass3)).assertEqual('n5');
      probed.add('n5');
      expect(orderSilentScreenCandidates(candidates, measured, probed).length).assertEqual(0);
    });
  });

  describe('silentPoolAliveCounting', () => {
    it('countsChainsByChainTransitOrPlainMirror', 0, () => {
      const labelA: string = '日本 01';
      const labelB: string = '日本 02';
      const labelC: string = '日本 03';
      const chainA: string = chainNameOf(labelA);
      const chainB: string = chainNameOf(labelB);
      const chainC: string = chainNameOf(labelC);
      const nodes: Array<ProxyNode> = [makeNode(labelA), makeNode(labelB), makeNode(labelC)];
      const indexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
      const measured: Map<string, number> = new Map<string, number>();
      // A: measured by its REAL chain name.
      measured.set(chainA, 180);
      // B: only its 1-hop transit name was measured.
      measured.set(transitNameOf(labelB), 95);
      // C: only its plain pool row carries a sample — and it timed out.
      measured.set(labelC, 0);
      const members: Array<string> = [chainA, chainB, chainC, chainA];
      expect(countAliveChainMembers(members, measured, indexes)).assertEqual(2);
      // A fully alive pool counts every member.
      measured.set(chainC, 60);
      expect(countAliveChainMembers(members, measured, indexes)).assertEqual(3);
      // No samples at all: nothing is confirmed alive.
      expect(countAliveChainMembers(members, new Map<string, number>(), indexes)).assertEqual(0);
    });

    it('countsOnlyRealPositiveLoadedNodes', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('日本 01'), makeNode('日本 02'), makeNode('日本 03'), makeNode('DIRECT')
      ];
      const measured: Map<string, number> = delaysOf([
        ['日本 01', '120'],
        ['日本 02', '0'],
        ['DIRECT', '50']
      ]);
      expect(countAliveLoadedNodes(nodes, measured)).assertEqual(1);
      measured.set('日本 03', 300);
      expect(countAliveLoadedNodes(nodes, measured)).assertEqual(2);
    });

    it('requiresSpareCapacityBeforeToppingUpThePool', 0, () => {
      expect(shouldTopUpChainedPoolForSilentScreen(5, 10, 3)).assertTrue();
      expect(shouldTopUpChainedPoolForSilentScreen(0, 10, 1)).assertTrue();
      // Alive floor already restored: no rebuild churn.
      expect(shouldTopUpChainedPoolForSilentScreen(10, 10, 3)).assertFalse();
      // No unused spare: nothing to admit, screen the existing pool instead.
      expect(shouldTopUpChainedPoolForSilentScreen(5, 10, 0)).assertFalse();
      expect(shouldTopUpChainedPoolForSilentScreen(Number.NaN, 10, 3)).assertFalse();
      expect(shouldTopUpChainedPoolForSilentScreen(5, 10, Number.NaN)).assertFalse();
    });
  });

  describe('freeOutOfPoolPingResolution', () => {
    it('resolvesALoadedNodeNameExactlyAndByDecodedEscapes', 0, () => {
      const nodes: Array<ProxyNode> = [makeNode('日本 01'), makeNode('美国 02')];
      expect(resolveLoadedNodeName('日本 01', nodes)).assertEqual('日本 01');
      // A YAML-Unicode-escaped tap still resolves to the canonical row.
      expect(resolveLoadedNodeName('\\u65e5\\u672c 01', nodes)).assertEqual('日本 01');
      expect(resolveLoadedNodeName('不存在', nodes)).assertEqual('');
      expect(resolveLoadedNodeName('', nodes)).assertEqual('');
    });

    it('prefersTheLiveStrictChainForAnInPoolRow', 0, () => {
      const label: string = '日本 01';
      const chain: string = chainNameOf(label);
      const loaded: Array<ProxyNode> = [makeNode(label)];
      const plan: OutOfPoolProbePlan = planOutOfPoolProbe(label, [chain], loaded, LANDING_ROLE);
      expect(plan.chainName).assertEqual(chain);
      expect(plan.needsAdmission).assertFalse();
      expect(isStrictLandingChainName(plan.chainName)).assertTrue();
    });

    it('hotAdmitsALoadedOutOfPoolRowInsteadOfRefusingIt', 0, () => {
      const label: string = '日本 09';
      const loaded: Array<ProxyNode> = [makeNode(label)];
      // The live pool holds a DIFFERENT chain, so this row is outside it.
      const fallback: Array<string> = [chainNameOf('日本 01')];
      const plan: OutOfPoolProbePlan = planOutOfPoolProbe(label, fallback, loaded, LANDING_ROLE);
      expect(plan.chainName).assertEqual('');
      expect(plan.needsAdmission).assertTrue();
      // The plain 1-hop proxy is emitted verbatim in `proxies:` and is the
      // clean zero-disconnect fallback if the hot-admit is unavailable.
      expect(plan.plainProbeName).assertEqual(label);
    });

    it('reusesAnAlreadyAdmittedChain', 0, () => {
      const label: string = '日本 09';
      const chain: string = chainNameOf(label);
      const loaded: Array<ProxyNode> = [makeNode(label)];
      const plan: OutOfPoolProbePlan = planOutOfPoolProbe(label, [chain], loaded,
        LANDING_ROLE, chain);
      expect(plan.chainName).assertEqual(chain);
      expect(plan.needsAdmission).assertFalse();
      // A stale admission cache entry (chain no longer live) is ignored.
      const stale: OutOfPoolProbePlan = planOutOfPoolProbe(label,
        [chainNameOf('日本 01')], loaded, LANDING_ROLE, chain);
      expect(stale.chainName).assertEqual('');
      expect(stale.needsAdmission).assertTrue();
    });

    it('probesUnknownNamesInsteadOfInventingAFailure', 0, () => {
      const plan: OutOfPoolProbePlan = planOutOfPoolProbe('未知节点',
        [chainNameOf('日本 01')], [makeNode('日本 01')], LANDING_ROLE);
      // No chain can be minted and no plain proxy is known: the caller still
      // issues a REAL probe (the controller answers or 404s), never a refusal.
      expect(plan.chainName).assertEqual('');
      expect(plan.needsAdmission).assertFalse();
      expect(plan.plainProbeName).assertEqual('');
    });

    it('resolvesAStructuredTapAlreadyInThePoolToItself', 0, () => {
      const chain: string = chainNameOf('日本 01');
      const plan: OutOfPoolProbePlan = planOutOfPoolProbe(chain, [chain],
        [makeNode('日本 01')], LANDING_ROLE);
      expect(plan.chainName).assertEqual(chain);
      expect(plan.needsAdmission).assertFalse();
    });
  });

  describe('freeOutOfPoolSelectInvariants', () => {
    it('resolvesAPlainTapToAStrictLandingChainOnly', 0, () => {
      const label: string = '日本 01';
      const chain: string = chainNameOf(label);
      const loaded: Array<ProxyNode> = [makeNode(label)];
      // Exact airport+label match inside the live pool.
      expect(resolveChainedSelectionTarget(label, [chain], loaded, LANDING_ROLE))
        .assertEqual(chain);
      // A plain 1-hop member is never a valid chained selection target.
      expect(isStrictLandingChainName(label)).assertFalse();
      expect(isStrictLandingChainName(transitNameOf(label))).assertFalse();
      expect(isStrictLandingChainName(chain)).assertTrue();
      // No live members: nothing can be resolved without a rebuild.
      expect(resolveChainedSelectionTarget(label, [], loaded, LANDING_ROLE)).assertEqual('');
      // A node outside the loaded pool can never be selected.
      expect(resolveChainedSelectionTarget('不存在', [chain], loaded, LANDING_ROLE))
        .assertEqual('');
    });

    it('survivesALandingRoleRenameByAirportLabel', 0, () => {
      const label: string = '日本 01';
      const renamed: string = '198.51.100.99 | ' + AIRPORT + ' | ' + label;
      const loaded: Array<ProxyNode> = [makeNode(label)];
      expect(resolveChainedSelectionTarget(label, [renamed], loaded, LANDING_ROLE))
        .assertEqual(renamed);
    });

    it('honoursAnIdleOutOfPoolTapOnTheNextVerifiedBoot', 0, () => {
      const label: string = '日本 09';
      const chain: string = chainNameOf(label);
      const loaded: Array<ProxyNode> = [makeNode(label)];
      // The boot race re-verifies the minted strict 2-hop chain FIRST.
      expect(resolvePreferredBootChain(label, [chain], loaded, LANDING_ROLE))
        .assertEqual(chain);
      // A plain 1-hop name can never satisfy the CHAINED boot preference.
      expect(resolvePreferredBootChain(label, [label], loaded, LANDING_ROLE))
        .assertEqual('');
      // A vanished preference is ignored (normal verified race proceeds).
      expect(resolvePreferredBootChain('不存在', [chain], loaded, LANDING_ROLE))
        .assertEqual('');
      expect(resolvePreferredBootChain('', [chain], loaded, LANDING_ROLE))
        .assertEqual('');
    });

    it('keepsTheFailClosedDeadTapDecision', 0, () => {
      const chain: string = chainNameOf('日本 01');
      const dead: DeadPreferredTapDecision =
        resolveDeadPreferredTap(-1, chain, true);
      expect(dead.fallback).assertTrue();
      expect(dead.clearPreferred).assertTrue();
      expect(dead.state).assertEqual(ProxyRuntimeState.RUNNING);
      expect(dead.verifiedExitReady).assertTrue();
      expect(dead.lastError).assertEqual(OUT_OF_POOL_TIMEOUT_ERROR);
      // A verified plain 1-hop fallback must NEVER keep the gate open.
      const unsafe: DeadPreferredTapDecision =
        resolveDeadPreferredTap(-1, '日本 01', true);
      expect(unsafe.state).assertEqual(ProxyRuntimeState.ERROR);
      expect(unsafe.verifiedExitReady).assertFalse();
      // A live tap is not a dead tap.
      const alive: DeadPreferredTapDecision =
        resolveDeadPreferredTap(120, chain, true);
      expect(alive.fallback).assertFalse();
      expect(alive.state).assertEqual(ProxyRuntimeState.RUNNING);
    });

    it('keepsTheChainedReplenishPolicyPinned', 0, () => {
      // 30 alive / 30 dead / 121 spares: the reported "nothing refilled" case.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 30, 30, 121))
        .assertTrue();
      // Below the 48/60 healthy floor even with few dead slots.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 47, 1, 10))
        .assertTrue();
      // No confirmed-dead slot: screen the unprobed pool instead of rebuilding.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 5, 0, 20))
        .assertFalse();
      // No unused spare: a rebuild could not improve the pool.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 5, 10, 0))
        .assertFalse();
      // STANDARD pools are never rebuilt by this path.
      expect(shouldReplenishChainedPool(ProxyMode.STANDARD, 60, 60, 5, 10, 20))
        .assertFalse();
      // A shrunken pool below its configured target always qualifies.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 40, 40, 1, 1))
        .assertTrue();
    });

    it('neverRecordsATimeoutForAnUnreadableGroup', 0, () => {
      // P2-14: a transient controller read failure must not fake a timeout.
      expect(shouldRecordPingSample(false, false)).assertFalse();
      // A real probe always records (positive or timeout).
      expect(shouldRecordPingSample(true, true)).assertTrue();
      expect(shouldRecordPingSample(true, false)).assertTrue();
      // A successful read with no chain resolved keeps the legacy verdict.
      expect(shouldRecordPingSample(false, true)).assertTrue();
    });
  });

  describe('silentScreenStickyCoordination', () => {
    it('chainProbeDoesNotPoisonTheSharedFrontHost', 0, () => {
      const controller: StickyHealthController =
        new StickyHealthController((): number => 1000);
      const chainA: string = chainNameOf('日本 01');
      const chainB: string = chainNameOf('日本 02');
      controller.setTopology([
        makeMeta(chainA, transitNameOf('日本 01'), '198.51.100.10', PoolTier.NEAR),
        makeMeta(chainB, transitNameOf('日本 02'), '198.51.100.10', PoolTier.NEAR)
      ], []);
      // A silent screening failure is chain-only: node reputation updates...
      controller.recordChainProbe(chainA, -1);
      const statsA = controller.computeStats(chainA);
      expect(statsA !== null).assertTrue();
      if (statsA !== null) {
        expect(statsA.failStreak).assertEqual(1);
        expect(statsA.hostEwmaFail).assertEqual(0);
      }
      // ...while an ordinary probe failure DOES penalise the shared host.
      controller.recordProbe(chainB, -1);
      const statsB = controller.computeStats(chainB);
      expect(statsB !== null).assertTrue();
      if (statsB !== null) {
        expect(statsB.hostEwmaFail > 0).assertTrue();
      }
    });

    it('ignoresControllerOfflineSentinels', 0, () => {
      const controller: StickyHealthController =
        new StickyHealthController((): number => 1000);
      const chain: string = chainNameOf('日本 01');
      controller.setTopology([
        makeMeta(chain, transitNameOf('日本 01'), '198.51.100.10', PoolTier.NEAR)
      ], []);
      controller.recordChainProbe(chain, STICKY_PROBE_OFFLINE);
      // -2 is not a node verdict: no history sample, no reputation change.
      expect(controller.computeStats(chain)).assertNull();
      const latest: Map<string, number> = controller.getLatestDelays();
      expect(latest.has(chain)).assertFalse();
    });
  });
}
