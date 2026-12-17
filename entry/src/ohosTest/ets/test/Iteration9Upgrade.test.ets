/**
 * Iteration9Upgrade.test.ets — regression suite for the Iteration 9 overhaul.
 *
 * Coverage:
 *  - RegionDict CJK-glued names (`V新加坡 01`, `AWS-JP10`, `IEPL香港02`) and
 *    the full CN / EN / IATA city alias vocabulary;
 *  - NodeListModel 3-state delay partition (alive / 未测速 / 超时), effective
 *    region fallback, alias search and 仅看可用 hiding both dead states;
 *  - StickyHealthController.applyAutoSchedule: cooldown + strict fixed-IP
 *    master gate (自动切换 OFF blocks BOTH proactive upgrade and failover
 *    while the active node keeps being probed);
 *  - ProxyManagerImpl.updateAutoSchedule persistence + clamping (no kernel);
 *  - formatHopAttributionDetail for all four actionable verdicts.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  HopAttributionResult,
  HopAttributionStatus,
  ProxyNode,
  RegionTier
} from '../../../main/ets/contracts/ProxyContracts';
import { IPreferencesStore, ISecureVault } from '../../../main/ets/contracts/CoreContracts';
import {
  classifyNodeRegion,
  regionSearchAliases
} from '../../../main/ets/proxy/filter/RegionDict';
import {
  buildNodeRowKey,
  computeBucketCountsSinglePass,
  countNodesForBucket,
  effectiveRegionCode,
  filterNodesAndCountBuckets,
  NodeRowPartition,
  nodeMatchesListFilter,
  nodeMatchesListFilterNormalized,
  partitionNodeRows
} from '../../../main/ets/ui/proxy/NodeListModel';
import {
  formatHopAttributionDetail,
  NodeRegionBadge,
  nodeRegionBadge,
  stripInvisibleTwFlag,
  TW_FLAG_EMOJI
} from '../../../main/ets/ui/proxy/ProxyUiModels';
import {
  buildPurityScoreMap,
  filterAndSortNodes,
  NodePurityEntry,
  NodeSortMode,
  NODE_LIST_MAX_COUNT
} from '../../../main/ets/ui/proxy/NodeExplorerView';
import {
  NodeTopologyMeta,
  PoolTier,
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_SWITCHED,
  STICKY_ACTION_KEEP,
  STICKY_ACTION_SKIPPED,
  STICKY_PROBE_FAIL,
  StickyHealthController,
  StickyProbeFn,
  StickySwitchFn,
  StickyTickDecision
} from '../../../main/ets/proxy/chain/StickyHealthController';
import {
  clampAutoProbeIntervalSec,
  clampAutoSwitchCooldownSec,
  ProxySettingsStore
} from '../../../main/ets/proxy/core/ProxySettings';
import { ProxyManagerImpl } from '../../../main/ets/proxy/core/ProxyManager';
import { applyDelaysToNodes } from '../../../main/ets/app/CoordinatorHelpers';
import { mergeSubscriptionPools, PooledSubscriptionInput } from '../../../main/ets/proxy/subscription/Subscriptions';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';

// ------------------------------------------------------------------ helpers

class FakeClock {
  seconds: number;

  constructor(start: number) {
    this.seconds = start;
  }

  advance(seconds: number): void {
    this.seconds += seconds;
  }
}

function controllerAt(clock: FakeClock): StickyHealthController {
  return new StickyHealthController((): number => clock.seconds);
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
}

function switchFnOf(recorder: SwitchRecorder): StickySwitchFn {
  return (nodeName: string, tier: PoolTier, reason: string): Promise<boolean> => {
    const call: SwitchCall = { nodeName: nodeName, tier: tier, reason: reason };
    recorder.calls.push(call);
    return Promise.resolve(true);
  };
}

function makeNode(name: string, regionCode: string, delayMs: number): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: name.toLowerCase() + '.example.com',
    port: 443,
    lines: [],
    airport: 'unit-test',
    regionCode: regionCode,
    regionLabel: '',
    regionTier: RegionTier.SUPPORTED,
    isNativeTag: false,
    delayMs: delayMs,
    alive: delayMs > 0
  };
  return node;
}

function makeAttr(status: HopAttributionStatus, front: number, chain: number,
  overhead: number): HopAttributionResult {
  const attr: HopAttributionResult = {
    status: status,
    chainDelayMs: chain,
    frontDelayMs: front,
    overheadMs: overhead,
    activeChainName: 'Webshare | A | 🇺🇸 V美国 01',
    activeFrontName: '🇺🇸 V美国 01',
    checkedAt: 1
  };
  return attr;
}

/** In-memory preferences + pass-through vault for the settings round-trip. */
class MemoryPrefs implements IPreferencesStore {
  strings: Map<string, string> = new Map<string, string>();
  numbers: Map<string, number> = new Map<string, number>();
  booleans: Map<string, boolean> = new Map<string, boolean>();

  init(context: Object): Promise<void> {
    return Promise.resolve();
  }

  getString(key: string, fallback: string): string {
    return this.strings.has(key) ? this.strings.get(key)! : fallback;
  }

  putString(key: string, value: string): Promise<void> {
    this.strings.set(key, value);
    return Promise.resolve();
  }

  getNumber(key: string, fallback: number): number {
    return this.numbers.has(key) ? this.numbers.get(key)! : fallback;
  }

  putNumber(key: string, value: number): Promise<void> {
    this.numbers.set(key, value);
    return Promise.resolve();
  }

  getBoolean(key: string, fallback: boolean): boolean {
    return this.booleans.has(key) ? this.booleans.get(key)! : fallback;
  }

  putBoolean(key: string, value: boolean): Promise<void> {
    this.booleans.set(key, value);
    return Promise.resolve();
  }

  remove(key: string): Promise<void> {
    this.strings.delete(key);
    this.numbers.delete(key);
    this.booleans.delete(key);
    return Promise.resolve();
  }
}

class PassthroughVault implements ISecureVault {
  init(): Promise<void> {
    return Promise.resolve();
  }

  encryptString(plainText: string): Promise<string> {
    return Promise.resolve(plainText);
  }

  decryptString(cipherPayload: string): Promise<string> {
    return Promise.resolve(cipherPayload);
  }

  encryptBytes(plain: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(plain);
  }

  decryptBytes(cipher: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(cipher);
  }
}

function makePurityEntry(nodeName: string, score: number): NodePurityEntry {
  const entry: NodePurityEntry = {
    nodeName: nodeName,
    compositeScore: score
  };
  return entry;
}

function purityEntriesForReuse(): Array<NodePurityEntry> {
  const entries: Array<NodePurityEntry> = [
    makePurityEntry('alpha', 30),
    makePurityEntry('bravo', 90),
    makePurityEntry('charlie', 60)
  ];
  return entries;
}

function reuseSampleNodes(): Array<ProxyNode> {
  const nodes: Array<ProxyNode> = [
    makeNode('alpha', 'US', 120),
    makeNode('bravo', 'US', 300),
    makeNode('charlie', 'US', 200)
  ];
  return nodes;
}

/** One node per bucket (plus `其他`) with mixed 3-state delays. */
function bucketScanNodes(): Array<ProxyNode> {
  const nodes: Array<ProxyNode> = [
    makeNode('V美国 01', '', 120),
    makeNode('V美国 02', '', 0),
    makeNode('V日本 01', '', -1),
    makeNode('V-HK 01', '', 90),
    makeNode('V-TW 01', '', 200),
    makeNode('V新加坡 01', '', 0),
    makeNode('V韩国 01', '', 150),
    makeNode('V英国 01', '', -1),
    makeNode('V德国 01', '', 180),
    makeNode('神秘节点', '', 60),
    makeNode('raw lowercase US', 'us', 250),
    makeNode('raw GB', 'GB', 65),
    makeNode('raw unknown code', 'ZZ', 55)
  ];
  return nodes;
}

/** Typed read of the single-pass tally (-1 flags a missing bucket). */
function bucketCountOf(counts: Map<string, number>, key: string): number {
  const value: number | undefined = counts.get(key);
  return value === undefined ? -1 : value;
}

// ------------------------------------------------------------------ suites

export default function iteration9UpgradeTest() {
  describe('iteration9RegionGluedNames', () => {
    it('asciiPrefixGluedCjkNamesMatchTheirRegion', 0, () => {
      expect(classifyNodeRegion('V新加坡 01').code).assertEqual('SG');
      expect(classifyNodeRegion('V-HK 01').code).assertEqual('HK');
      expect(classifyNodeRegion('V日本 01').code).assertEqual('JP');
      expect(classifyNodeRegion('V-TW 01').code).assertEqual('TW');
      expect(classifyNodeRegion('V美国 01').code).assertEqual('US');
      expect(classifyNodeRegion('AWS-JP10').code).assertEqual('JP');
      expect(classifyNodeRegion('IEPL香港02').code).assertEqual('HK');
    });

    it('usCityAndIataAliases', 0, () => {
      expect(classifyNodeRegion('LAX 01').code).assertEqual('US');
      expect(classifyNodeRegion('洛杉矶 01').code).assertEqual('US');
      expect(classifyNodeRegion('阿什本 01').code).assertEqual('US');
      expect(classifyNodeRegion('IAD 01').code).assertEqual('US');
      expect(classifyNodeRegion('圣何塞 01').code).assertEqual('US');
      expect(classifyNodeRegion('SJC 01').code).assertEqual('US');
    });

    it('jpSgKrGbDeAliases', 0, () => {
      expect(classifyNodeRegion('东京 01').code).assertEqual('JP');
      expect(classifyNodeRegion('NRT 01').code).assertEqual('JP');
      expect(classifyNodeRegion('大阪 01').code).assertEqual('JP');
      expect(classifyNodeRegion('KIX 01').code).assertEqual('JP');
      expect(classifyNodeRegion('狮城 01').code).assertEqual('SG');
      expect(classifyNodeRegion('SIN 01').code).assertEqual('SG');
      expect(classifyNodeRegion('首尔 01').code).assertEqual('KR');
      expect(classifyNodeRegion('ICN 01').code).assertEqual('KR');
      expect(classifyNodeRegion('法兰克福 01').code).assertEqual('DE');
      expect(classifyNodeRegion('FRA 01').code).assertEqual('DE');
      expect(classifyNodeRegion('伦敦 01').code).assertEqual('GB');
      expect(classifyNodeRegion('LHR 01').code).assertEqual('GB');
    });

    it('regionSearchAliasesCoverCnEnIata', 0, () => {
      const us: string = regionSearchAliases('US').toLowerCase();
      expect(us.indexOf('lax') >= 0).assertTrue();
      expect(us.indexOf('洛杉矶') >= 0).assertTrue();
      expect(us.indexOf('美国') >= 0).assertTrue();
      const jp: string = regionSearchAliases('JP').toLowerCase();
      expect(jp.indexOf('nrt') >= 0).assertTrue();
      expect(jp.indexOf('东京') >= 0).assertTrue();
      const sg: string = regionSearchAliases('SG').toLowerCase();
      expect(sg.indexOf('sin') >= 0).assertTrue();
      expect(sg.indexOf('狮城') >= 0).assertTrue();
    });

    it('mergeEnrichesEmptyRegionAndKeepsUntestedState', 0, () => {
      const data: ParsedSubscriptionData = {
        proxies: [makeNode('V美国 01', '', -1)],
        groups: [],
        ruleProviders: [],
        rules: []
      };
      const input: PooledSubscriptionInput = { subscriptionName: 'A', data: data };
      const merged: ParsedSubscriptionData = mergeSubscriptionPools([input]);
      expect(merged.proxies.length).assertEqual(1);
      expect(merged.proxies[0].regionCode).assertEqual('US');
      expect(merged.proxies[0].regionLabel).assertEqual('美国');
      expect(merged.proxies[0].delayMs).assertEqual(-1);
      expect(merged.proxies[0].alive).assertFalse();
    });
  });

  describe('iteration9NodeListModel', () => {
    it('effectiveRegionCodeNeverEmpty', 0, () => {
      expect(effectiveRegionCode(makeNode('V-HK 01', '', 100))).assertEqual('HK');
      expect(effectiveRegionCode(makeNode('神秘节点', '', 100)).length > 0).assertTrue();
      expect(effectiveRegionCode(makeNode('raw lowercase us', 'us', 100))).assertEqual('US');
      expect(effectiveRegionCode(makeNode('raw GB', 'GB', 100))).assertEqual('GB');
      expect(effectiveRegionCode(makeNode('raw unknown code', 'ZZ', 100))).assertEqual('ZZ');
    });

    it('partitionsThreeDelayStates', 0, () => {
      const rows: Array<ProxyNode> = [
        makeNode('slow', 'US', 300),
        makeNode('fast', 'US', 90),
        makeNode('untested', 'US', -1),
        makeNode('timeout-a', 'US', 0),
        makeNode('timeout-b', 'US', 0)
      ];
      const partition: NodeRowPartition = partitionNodeRows(rows, false);
      expect(partition.primaryRows.length).assertEqual(3);
      expect(partition.primaryRows[0].name).assertEqual('fast');
      expect(partition.primaryRows[1].name).assertEqual('slow');
      expect(partition.primaryRows[2].name).assertEqual('untested');
      expect(partition.timedOutRows.length).assertEqual(2);
    });

    it('applyDelaysMarksZeroAsTimeoutNotAlive', 0, () => {
      const nodes: Array<ProxyNode> = [makeNode('a', 'US', -1)];
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('a', 0);
      const next: Array<ProxyNode> = applyDelaysToNodes(nodes, delays);
      expect(next[0].delayMs).assertEqual(0);
      expect(next[0].alive).assertFalse();
      // Never-probed stays negative and is a fresh copy only when applied.
      const untouched: Array<ProxyNode> = [makeNode('b', 'US', -1)];
      expect(applyDelaysToNodes(untouched, new Map<string, number>())[0].delayMs).assertEqual(-1);
    });

    it('availableOnlyHidesUntestedAndTimedOut', 0, () => {
      const rows: Array<ProxyNode> = [
        makeNode('live', 'US', 120),
        makeNode('untested', 'US', -1),
        makeNode('timeout', 'US', 0)
      ];
      const partition: NodeRowPartition = partitionNodeRows(rows, true);
      expect(partition.primaryRows.length).assertEqual(1);
      expect(partition.primaryRows[0].name).assertEqual('live');
      expect(partition.timedOutRows.length).assertEqual(0);
      expect(nodeMatchesListFilter(makeNode('untested', 'US', -1), 'all', '', true)).assertFalse();
      expect(nodeMatchesListFilter(makeNode('timeout', 'US', 0), 'all', '', true)).assertFalse();
    });

    it('regionFilterUsesEffectiveCodeAndLiveCounts', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('V美国 01', '', 100),
        makeNode('V美国 02', '', 0),
        makeNode('V日本 01', '', 100),
        makeNode('V-HK 01', '', -1),
        makeNode('V德国 01', '', 100)
      ];
      expect(countNodesForBucket(nodes, 'US', '', false)).assertEqual(2);
      expect(countNodesForBucket(nodes, 'JP', '', false)).assertEqual(1);
      expect(countNodesForBucket(nodes, 'HK', '', false)).assertEqual(1);
      expect(countNodesForBucket(nodes, 'DE', '', false)).assertEqual(1);
      expect(countNodesForBucket(nodes, 'other', '', false)).assertEqual(0);
      expect(countNodesForBucket(nodes, 'all', '', true)).assertEqual(3);
    });

    it('cityAndIataSearchMatchesWholeRegion', 0, () => {
      expect(nodeMatchesListFilter(makeNode('🇺🇸 V美国 01', '', 100), 'all', 'LAX', false))
        .assertTrue();
      expect(nodeMatchesListFilter(makeNode('🇯🇵 V日本 01', '', 100), 'all', '东京', false))
        .assertTrue();
      expect(nodeMatchesListFilter(makeNode('🇸🇬 V新加坡 01', '', 100), 'all', 'SIN', false))
        .assertTrue();
      expect(nodeMatchesListFilter(makeNode('🇭🇰 V-HK 01', '', 100), 'all', 'HKG', false))
        .assertTrue();
      expect(nodeMatchesListFilter(makeNode('🇺🇸 V美国 01', '', 100), 'all', '东京', false))
        .assertFalse();
    });
  });

  describe('iteration9AutoSchedule', () => {
    it('clampsProbeAndCooldown', 0, () => {
      expect(clampAutoProbeIntervalSec(5)).assertEqual(15);
      expect(clampAutoProbeIntervalSec(60)).assertEqual(60);
      expect(clampAutoProbeIntervalSec(5000)).assertEqual(1800);
      expect(clampAutoSwitchCooldownSec(10)).assertEqual(30);
      expect(clampAutoSwitchCooldownSec(300)).assertEqual(300);
      expect(clampAutoSwitchCooldownSec(9999)).assertEqual(3600);
    });

    it('stickyAutoSwitchOffBlocksProactiveAndFailover', 0, async () => {
      const clock = new FakeClock(2000000);
      const controller: StickyHealthController = controllerAt(clock);
      controller.applyAutoSchedule(20, 300, false);
      expect(controller.isProactiveEnabled()).assertFalse();
      expect(controller.isAutoSwitchEnabled()).assertFalse();
      expect(controller.getSwitchCooldownSec()).assertEqual(300);
      expect(controller.getProactiveCooldownSec()).assertEqual(300);

      controller.setTopology([
        nearMeta('a', 'h1', 'p1'),
        nearMeta('b', 'h2', 'p2'),
        nearMeta('c', 'h3', 'p3')
      ], []);
      controller.observeActive('a', PoolTier.NEAR);
      const proactiveProbe = probeFrom((name: string): number => 100);
      const recorder: SwitchRecorder = new SwitchRecorder();
      const skipped: StickyTickDecision =
        await controller.evaluateProactiveOrPromote(proactiveProbe, switchFnOf(recorder));
      expect(skipped.action).assertEqual(STICKY_ACTION_SKIPPED);
      expect(recorder.calls.length).assertEqual(0);

      // The fixed node is STILL probed every heartbeat: live latency/status
      // keeps updating even though no switch may happen.
      const healthy: StickyTickDecision =
        await controller.tickActiveHealth(proactiveProbe, switchFnOf(recorder));
      expect(healthy.action).assertEqual(STICKY_ACTION_KEEP);
      expect(healthy.delayMs).assertEqual(100);
      expect(recorder.calls.length).assertEqual(0);

      // 自动切换 OFF = strict fixed IP: even 3+ consecutive dead rounds NEVER
      // fail over to another node.
      clock.advance(60);
      const probe = probeFrom((name: string): number =>
        name === 'a' ? STICKY_PROBE_FAIL : 100);
      await controller.tickActiveHealth(probe, switchFnOf(recorder));
      await controller.tickActiveHealth(probe, switchFnOf(recorder));
      const held: StickyTickDecision =
        await controller.tickActiveHealth(probe, switchFnOf(recorder));
      expect(held.action).assertEqual(STICKY_ACTION_ACTIVE_FAILING);
      expect(held.switched).assertFalse();
      expect(held.delayMs).assertEqual(STICKY_PROBE_FAIL);
      expect(controller.getActiveNode()).assertEqual('a');
      expect(recorder.calls.length).assertEqual(0);

      // Toggling 自动切换 back ON restores the emergency failover path.
      controller.applyAutoSchedule(20, 300, true);
      expect(controller.isAutoSwitchEnabled()).assertTrue();
      clock.advance(60);
      const failover: StickyTickDecision =
        await controller.tickActiveHealth(probe, switchFnOf(recorder));
      expect(failover.action).assertEqual(STICKY_ACTION_FAILOVER_SWITCHED);
      expect(recorder.calls.length).assertEqual(1);
    });

    it('managerUpdateAutoSchedulePersistsWithoutKernel', 0, async () => {
      const prefs: MemoryPrefs = new MemoryPrefs();
      const vault: PassthroughVault = new PassthroughVault();
      const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
      manager.wireDependencies(prefs, vault, null);
      await manager.updateAutoSchedule(30, 300, false);
      expect(manager.getAutoSchedule().probeIntervalSec).assertEqual(30);
      expect(manager.getAutoSchedule().switchCooldownSec).assertEqual(300);
      expect(manager.getAutoSchedule().autoSwitchEnabled).assertFalse();

      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      const snap = await store.loadAll();
      expect(snap.autoProbeIntervalSec).assertEqual(30);
      expect(snap.autoSwitchCooldownSec).assertEqual(300);
      expect(snap.autoSwitchEnabled).assertFalse();
      // The chain cooldown stays in lock-step with the auto schedule.
      expect(snap.chainAdvanced.switchCooldownSeconds).assertEqual(300);
    });
  });

  describe('iteration9HopAttributionDetail', () => {
    it('okWithBothHopsStaysOnOneShortLine', 0, () => {
      const text: string = formatHopAttributionDetail(
        makeAttr(HopAttributionStatus.OK, 120, 280, 160));
      // The ✓ glyph alone carries the verdict: no `链路正常`, no `跨洋 +XXms`.
      expect(text).assertEqual('✓ 前置 120ms → 总计 280ms');
      expect(text.indexOf('链路正常') >= 0).assertFalse();
      expect(text.indexOf('跨洋') >= 0).assertFalse();
    });

    it('okWithoutFrontShowsTotalOnly', 0, () => {
      expect(formatHopAttributionDetail(makeAttr(HopAttributionStatus.OK, -1, 300, 0)))
        .assertEqual('✓ 总计 300ms');
      // Neither hop measured: the bare ✓ verdict.
      expect(formatHopAttributionDetail(makeAttr(HopAttributionStatus.OK, -1, -1, 0)))
        .assertEqual('✓ 正常');
    });

    it('frontFailIsActionable', 0, () => {
      expect(formatHopAttributionDetail(makeAttr(HopAttributionStatus.FRONT_FAIL, -1, -1, 0)))
        .assertEqual('✗ 前置节点不通');
    });

    it('exitFailNamesTheLandingHop', 0, () => {
      expect(formatHopAttributionDetail(
        makeAttr(HopAttributionStatus.EXIT_OR_TRANSIT_FAIL, 90, -1, 0)))
        .assertEqual('✗ 落地不通（前置 90ms）');
      expect(formatHopAttributionDetail(
        makeAttr(HopAttributionStatus.EXIT_OR_TRANSIT_FAIL, -1, -1, 0)))
        .assertEqual('✗ 落地出口不通');
    });

    it('transientIsClear', 0, () => {
      expect(formatHopAttributionDetail(makeAttr(HopAttributionStatus.TRANSIENT, -1, -1, 0)))
        .assertEqual('⚠ 网络波动，请重试');
      expect(formatHopAttributionDetail(makeAttr(HopAttributionStatus.OFFLINE, -1, -1, 0)))
        .assertEqual('⚠ 当前离线');
    });
  });

  describe('iteration20PurityMapReuse', () => {
    it('prebuiltMapProducesIdenticalOrdering', 0, () => {
      const nodes: Array<ProxyNode> = reuseSampleNodes();
      const entries: Array<NodePurityEntry> = purityEntriesForReuse();
      const rebuilt: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.IPURE, '', NODE_LIST_MAX_COUNT);
      const prebuilt: Map<string, number> = buildPurityScoreMap(entries);
      const reused: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.IPURE, '', NODE_LIST_MAX_COUNT, prebuilt);
      expect(reused.length).assertEqual(rebuilt.length);
      for (let i = 0; i < rebuilt.length; i++) {
        expect(reused[i].name).assertEqual(rebuilt[i].name);
      }
      // Purity desc: bravo (90) → charlie (60) → alpha (30).
      expect(reused[0].name).assertEqual('bravo');
      expect(reused[2].name).assertEqual('alpha');
    });

    it('prebuiltMapIsUsedInsteadOfRebuilding', 0, () => {
      const nodes: Array<ProxyNode> = reuseSampleNodes();
      // An empty prebuilt map must win over the passed entries (proving the
      // caller-supplied lookup is reused, not silently rebuilt).
      const emptyMap: Map<string, number> = new Map<string, number>();
      const rows: Array<ProxyNode> = filterAndSortNodes(nodes, purityEntriesForReuse(), 'all', '',
        false, NodeSortMode.IPURE, '', NODE_LIST_MAX_COUNT, emptyMap);
      // Missing purity sorts last by name: alpha → bravo → charlie.
      expect(rows[0].name).assertEqual('alpha');
      expect(rows[1].name).assertEqual('bravo');
      expect(rows[2].name).assertEqual('charlie');
    });

    it('prebuiltMapMatchesScoreModeOrdering', 0, () => {
      const nodes: Array<ProxyNode> = reuseSampleNodes();
      const entries: Array<NodePurityEntry> = purityEntriesForReuse();
      const rebuilt: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.SCORE, '', NODE_LIST_MAX_COUNT);
      const prebuilt: Map<string, number> = buildPurityScoreMap(entries);
      const reused: Array<ProxyNode> = filterAndSortNodes(nodes, entries, 'all', '', false,
        NodeSortMode.SCORE, '', NODE_LIST_MAX_COUNT, prebuilt);
      expect(reused.length).assertEqual(rebuilt.length);
      for (let i = 0; i < rebuilt.length; i++) {
        expect(reused[i].name).assertEqual(rebuilt[i].name);
      }
    });
  });

  describe('iteration9InvisibleTwFlag', () => {
    it('stripInvisibleTwFlagRemovesOnlyTheTwPair', 0, () => {
      // CN ROM paints the raw pair as a blank gap: the display copy drops it
      // AND the separator space, while other flags / plain names stay intact.
      expect(stripInvisibleTwFlag('🇹🇼 V-TW 01')).assertEqual('V-TW 01');
      expect(stripInvisibleTwFlag('V-TW 🇹🇼 01')).assertEqual('V-TW 01');
      expect(stripInvisibleTwFlag('V-TW 01')).assertEqual('V-TW 01');
      expect(stripInvisibleTwFlag('🇭🇰 V-HK 01')).assertEqual('🇭🇰 V-HK 01');
      expect(stripInvisibleTwFlag('🇯🇵 V日本 01')).assertEqual('🇯🇵 V日本 01');
      // Idempotent — the row re-runs it on every rebuild.
      const once: string = stripInvisibleTwFlag('🇹🇼 V-TW 01');
      expect(stripInvisibleTwFlag(once)).assertEqual('V-TW 01');
      // Inline pair inside a composite chain name (hero card / smart-filter
      // winner row): every ` | ` separator survives, only the pair and the
      // space it leaves behind are dropped.
      const chained: string = '203.0.113.7 | example-airport | ' + TW_FLAG_EMOJI + ' V-TW 01';
      expect(stripInvisibleTwFlag(chained))
        .assertEqual('203.0.113.7 | example-airport | V-TW 01');
    });

    it('twFlaggedNameGetsTwPillInsteadOfInvisibleGlyph', 0, () => {
      // A carried 🇹🇼 pair must no longer suppress the compact pill...
      const carried: NodeRegionBadge = nodeRegionBadge('TW', '🇹🇼 V-TW 01');
      expect(carried.text).assertEqual('TW');
      expect(carried.pill).assertTrue();
      // ...even when the code is only inferable from the name itself.
      const inferred: NodeRegionBadge = nodeRegionBadge('', '🇹🇼 V-TW 01');
      expect(inferred.text).assertEqual('TW');
      expect(inferred.pill).assertTrue();
      // Visible flags still suppress the badge entirely.
      const hk: NodeRegionBadge = nodeRegionBadge('HK', '🇭🇰 V-HK 01');
      expect(hk.text).assertEqual('');
      expect(hk.pill).assertFalse();
    });
  });

  describe('iteration24NodeExplorerHotPath', () => {
    it('singlePassBucketCountsMatchPerBucketScans', 0, () => {
      const nodes: Array<ProxyNode> = bucketScanNodes();
      const buckets: Array<string> = [
        'all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'
      ];
      const searches: Array<string> = ['', '美国', '东京'];
      for (let s = 0; s < searches.length; s++) {
        for (let a = 0; a < 2; a++) {
          const availableOnly: boolean = a === 1;
          const counts: Map<string, number> = computeBucketCountsSinglePass(
            nodes, searches[s], availableOnly);
          for (let b = 0; b < buckets.length; b++) {
            const expected: number = countNodesForBucket(nodes, buckets[b],
              searches[s], availableOnly);
            expect(bucketCountOf(counts, buckets[b])).assertEqual(expected);
          }
        }
      }
    });

    it('fusedFilterMatchesLegacyRowsAndBucketTallies', 0, () => {
      const nodes: Array<ProxyNode> = bucketScanNodes();
      nodes.push(makeNode('raw lower-case region', 'us', 250));
      const countryKeys: Array<string> = [
        'all', 'HK', 'TW', 'JP', 'SG', 'KR', 'US', 'GB', 'DE', 'other', 'XX'
      ];
      const searches: Array<string> = ['', ' 美国 ', '东京', 'usa', '英国'];
      const bucketCounts: Map<string, number> = new Map<string, number>();
      const purityByName: Map<string, number> = new Map<string, number>();
      const regionMemo: Map<string, string> = new Map<string, string>();

      for (let c = 0; c < countryKeys.length; c++) {
        for (let s = 0; s < searches.length; s++) {
          for (let a = 0; a < 2; a++) {
            const countryKey: string = countryKeys[c];
            const searchText: string = searches[s];
            const availableOnly: boolean = a === 1;
            const expectedInputRows: Array<ProxyNode> = [];
            for (let n = 0; n < nodes.length; n++) {
              if (nodeMatchesListFilter(nodes[n], countryKey, searchText, availableOnly,
                regionMemo)) {
                expectedInputRows.push(nodes[n]);
              }
            }
            bucketCounts.set('stale', 99);
            const directRows: Array<ProxyNode> = filterNodesAndCountBuckets(nodes, countryKey,
              searchText, availableOnly, bucketCounts, regionMemo);
            expect(directRows.length).assertEqual(expectedInputRows.length);
            for (let i = 0; i < expectedInputRows.length; i++) {
              expect(directRows[i].name).assertEqual(expectedInputRows[i].name);
            }

            const baseline: Array<ProxyNode> = filterAndSortNodes(nodes, [], countryKey,
              searchText, availableOnly, NodeSortMode.DELAY, '', -1, purityByName, regionMemo);
            const fused: Array<ProxyNode> = filterAndSortNodes(nodes, [], countryKey,
              searchText, availableOnly, NodeSortMode.DELAY, '', -1, purityByName,
              regionMemo, bucketCounts);

            expect(fused.length).assertEqual(baseline.length);
            for (let i = 0; i < baseline.length; i++) {
              expect(fused[i].name).assertEqual(baseline[i].name);
            }
            expect(bucketCountOf(bucketCounts, 'stale')).assertEqual(-1);

            const bucketKeys: Array<string> = [
              'all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'
            ];
            for (let b = 0; b < bucketKeys.length; b++) {
              expect(bucketCountOf(bucketCounts, bucketKeys[b]))
                .assertEqual(countNodesForBucket(nodes, bucketKeys[b], searchText,
                  availableOnly, regionMemo));
            }
          }
        }
      }
    });

    it('fusedBucketTalliesMatchFixedRegionExpectations', 0, () => {
      const nodes: Array<ProxyNode> = bucketScanNodes();
      const keys: Array<string> = [
        'all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'
      ];
      const expectedAll: Array<number> = [13, 1, 1, 1, 1, 3, 2, 1, 1, 2];
      const expectedAvailable: Array<number> = [9, 1, 1, 0, 0, 2, 1, 1, 1, 2];
      const counts: Map<string, number> = new Map<string, number>();

      filterNodesAndCountBuckets(nodes, 'all', '', false, counts);
      for (let i = 0; i < keys.length; i++) {
        expect(bucketCountOf(counts, keys[i])).assertEqual(expectedAll[i]);
      }

      filterNodesAndCountBuckets(nodes, 'all', '', true, counts);
      for (let i = 0; i < keys.length; i++) {
        expect(bucketCountOf(counts, keys[i])).assertEqual(expectedAvailable[i]);
      }
    });

    it('regionMemoReusesClassificationsWithoutChangingCounts', 0, () => {
      const nodes: Array<ProxyNode> = bucketScanNodes();
      const memo: Map<string, string> = new Map<string, string>();
      const cold: Map<string, number> = computeBucketCountsSinglePass(nodes, '', false, memo);
      const memoSize: number = memo.size;
      expect(memoSize > 0).assertTrue();
      const warm: Map<string, number> = computeBucketCountsSinglePass(nodes, '', false, memo);
      // Every raw regionCode is empty here, so all rows must have been memoised
      // exactly once — the warm pass reuses them and grows nothing.
      expect(memo.size).assertEqual(memoSize);
      const buckets: Array<string> = [
        'all', 'HK', 'TW', 'JP', 'SG', 'US', 'GB', 'DE', 'KR', 'other'
      ];
      for (let b = 0; b < buckets.length; b++) {
        expect(bucketCountOf(warm, buckets[b])).assertEqual(bucketCountOf(cold, buckets[b]));
        expect(bucketCountOf(warm, buckets[b]))
          .assertEqual(countNodesForBucket(nodes, buckets[b], '', false));
      }
    });

    it('normalizedSearchKeepsFilterResultsAndReusesRegionMemo', 0, () => {
      const nodes: Array<ProxyNode> = bucketScanNodes();
      const memo: Map<string, string> = new Map<string, string>();
      const rawSearch: string = '  东京  ';
      const normalizedSearch: string = rawSearch.trim().toLowerCase();
      for (let i = 0; i < nodes.length; i++) {
        const legacy: boolean = nodeMatchesListFilter(nodes[i], 'all', rawSearch, false, memo);
        const normalized: boolean = nodeMatchesListFilterNormalized(nodes[i], 'all',
          normalizedSearch, false, memo);
        expect(normalized).assertEqual(legacy);
      }
      // The shared memo remains bounded and stable across the two equivalent scans.
      const memoSize: number = memo.size;
      expect(memoSize > 0).assertTrue();
      for (let i = 0; i < nodes.length; i++) {
        nodeMatchesListFilterNormalized(nodes[i], 'all', normalizedSearch, false, memo);
      }
      expect(memo.size).assertEqual(memoSize);
    });

    it('rowKeyIgnoresFiltersAndTracksRowVisuals', 0, () => {
      // Same row under country='all'/availableOnly=false...
      const base: string = buildNodeRowKey('V美国 01', 120, true, false, false, 88, '-');
      // ...and under country='HK'/availableOnly=true: the filter state is NOT
      // an input, so surviving rows are reused instead of torn down.
      const filtered: string = buildNodeRowKey('V美国 01', 120, true, false, false, 88, '-');
      expect(filtered).assertEqual(base);
      expect(base.indexOf('all') < 0).assertTrue();
      // Every visual input participates in the key.
      expect(buildNodeRowKey('V美国 01', 121, true, false, false, 88, '-') === base)
        .assertFalse();
      expect(buildNodeRowKey('V美国 01', 120, false, false, false, 88, '-') === base)
        .assertFalse();
      expect(buildNodeRowKey('V美国 01', 120, true, true, false, 88, '-') === base)
        .assertFalse();
      expect(buildNodeRowKey('V美国 01', 120, true, false, true, 88, '-') === base)
        .assertFalse();
      expect(buildNodeRowKey('V美国 01', 120, true, false, false, 70, '-') === base)
        .assertFalse();
      // Chained-pool membership bit: hidden / 链式池 / 池外.
      expect(buildNodeRowKey('V美国 01', 120, true, false, false, 88, 'e') === base)
        .assertFalse();
      expect(buildNodeRowKey('V美国 01', 120, true, false, false, 88, 'o') === base)
        .assertFalse();
    });

    it('partitionSortsAliveAndUntestedDeterministically', 0, () => {
      const rows: Array<ProxyNode> = [
        makeNode('bravo', 'US', 120),
        makeNode('alpha', 'US', 120),
        makeNode('charlie', 'US', 120),
        makeNode('node-b', 'US', -1),
        makeNode('node-a', 'US', -1)
      ];
      const partition: NodeRowPartition = partitionNodeRows(rows, false);
      expect(partition.primaryRows.length).assertEqual(5);
      expect(partition.primaryRows[0].name).assertEqual('alpha');
      expect(partition.primaryRows[1].name).assertEqual('bravo');
      expect(partition.primaryRows[2].name).assertEqual('charlie');
      // Alive rows always precede never-tested rows; those tie-break by name.
      expect(partition.primaryRows[3].name).assertEqual('node-a');
      expect(partition.primaryRows[4].name).assertEqual('node-b');
      // Code-unit ordering (localeCompare would order `alpha` before `Bravo`).
      const cased: Array<ProxyNode> = [
        makeNode('alpha', 'US', 90),
        makeNode('Bravo', 'US', 90)
      ];
      const sorted: NodeRowPartition = partitionNodeRows(cased, false);
      expect(sorted.primaryRows[0].name).assertEqual('Bravo');
      expect(sorted.primaryRows[1].name).assertEqual('alpha');
    });
  });
}
