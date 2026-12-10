/**
 * ScreeningAndFilterToggles.test.ets — Iter 51 relaxed screening engine.
 *
 * Covers:
 * - relaxed `defaultFilterConfig()` defaults (advanced rules / scoring /
 *   multi-verify off, auto silent screen on, threshold 10);
 * - `enableAdvancedRules` ON / OFF / absent (legacy) behavior for blocked
 *   regions, ambiguous-region drop, multiplier cap and ISP restriction;
 * - structured chained candidates (`<role> | <airport> | <label>`) never
 *   falsely rejected as duplicates / ambiguous;
 * - `applyStaticFiltersNeverEmpty` fallback ladder (relaxed rules, then
 *   non-metadata nodes) so the pool never collapses to zero;
 * - ScreeningPipeline low concurrency, fast vs multi-verify qualification,
 *   single fallback-URL retry on transient (-1) failure, no retry on -2,
 *   scoring ON/OFF ranking and latency-derived display scores.
 *
 * All fixtures use RFC 5737 / example.com values — no real hosts or secrets.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  NodeFilterConfig,
  ProxyNode,
  RegionTier
} from '../main/ets/contracts/ProxyContracts';
import {
  applyStaticFilters,
  applyStaticFiltersNeverEmpty,
  defaultFilterConfig,
  isAdvancedRulesEnabled,
  REASON_ISP,
  REASON_METADATA,
  REASON_MULTIPLIER,
  REASON_NOT_NATIVE,
  REASON_PROTOCOL,
  REASON_REGION_AMBIGUOUS,
  REASON_REGION_BLOCKED,
  StaticFilterReport
} from '../main/ets/proxy/filter/FilterEngine';
import {
  CancellationToken,
  DEFAULT_CONCURRENCY,
  isMultiVerifyEnabled,
  isScoringEnabled,
  ScreeningPipeline,
  ScreeningReport
} from '../main/ets/proxy/filter/ScreeningPipeline';

const FALLBACK_PROBE_URL = 'https://fallback.example.test/generate_204';

// ---------------------------------------------------------------- fixtures

function makeNode(name: string, type: string, server?: string, port?: number,
  tier?: RegionTier): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: type,
    server: server !== undefined ? server : 'node-' + name.length + '.example.com',
    port: port !== undefined ? port : 443,
    lines: ['- name: ' + name, '  type: ' + type],
    airport: 'test-airport',
    regionCode: '',
    regionLabel: '',
    regionTier: tier !== undefined ? tier : RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: false
  };
  return node;
}

/** Shipped relaxed defaults with advanced rules explicitly switched ON. */
function advancedConfig(): NodeFilterConfig {
  const config: NodeFilterConfig = defaultFilterConfig();
  config.enableAdvancedRules = true;
  return config;
}

/** Legacy pre-toggle config: the optional field is absent (undefined). */
function legacyConfig(): NodeFilterConfig {
  const config: NodeFilterConfig = defaultFilterConfig();
  config.enableAdvancedRules = undefined;
  return config;
}

/** Map name -> rejection reason for compact assertions. */
function rejectionReasons(report: StaticFilterReport): Map<string, string> {
  const reasons: Map<string, string> = new Map<string, string>();
  for (const entry of report.rejected) {
    reasons.set(entry.node.name, entry.reason);
  }
  return reasons;
}

function probeCounting(sequence: Array<number>): (name: string, url: string,
  timeoutMs: number) => Promise<number> {
  let index = 0;
  return (name: string, url: string, timeoutMs: number): Promise<number> => {
    const value: number = index < sequence.length ? sequence[index] : -1;
    index++;
    return Promise.resolve(value);
  };
}

// ------------------------------------------------------------------ suites

export default function screeningAndFilterTogglesTest() {
  describe('relaxedFilterDefaults', () => {
    it('defaultFilterConfigShipsRelaxedToggles', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      expect(config.autoSilentScreen === true).assertTrue();
      expect(config.minAliveThreshold === 10).assertTrue();
      expect(config.enableMultiVerify === false).assertTrue();
      expect(config.enableScoring === false).assertTrue();
      expect(config.enableAdvancedRules === false).assertTrue();
      expect(config.requireStrictUnknownNotClean).assertFalse();
      // Region lists still exist for classification / display.
      expect(config.blockedRegions.length > 0).assertTrue();
      expect(config.preferredRegions.indexOf('US')).assertLarger(-1);
    });

    it('toggleHelpersDefaultOffAndHonorExplicitTrue', 0, () => {
      const defaults: NodeFilterConfig = defaultFilterConfig();
      expect(isAdvancedRulesEnabled(defaults)).assertFalse();
      expect(isMultiVerifyEnabled(defaults)).assertFalse();
      expect(isScoringEnabled(defaults)).assertFalse();

      const enabled: NodeFilterConfig = defaultFilterConfig();
      enabled.enableAdvancedRules = true;
      enabled.enableMultiVerify = true;
      enabled.enableScoring = true;
      expect(isAdvancedRulesEnabled(enabled)).assertTrue();
      expect(isMultiVerifyEnabled(enabled)).assertTrue();
      expect(isScoringEnabled(enabled)).assertTrue();
    });

    it('legacyConfigWithoutToggleKeepsStrictRules', 0, () => {
      // A persisted config that predates the toggle omits the field; the
      // historical strict behavior must survive (backward compatibility).
      const legacy: NodeFilterConfig = legacyConfig();
      expect(isAdvancedRulesEnabled(legacy)).assertFalse();
      const blocked = makeNode('🇷🇺 俄罗斯 01', 'vless', 'ru.example.com');
      const report: StaticFilterReport = applyStaticFilters([blocked], legacy);
      expect(report.kept.length).assertEqual(0);
      expect(rejectionReasons(report).get('🇷🇺 俄罗斯 01'))
        .assertEqual(REASON_REGION_BLOCKED);
    });
  });

  describe('advancedRulesToggle', () => {
    it('relaxedDefaultsKeepBlockedAmbiguousAndMultiplierNodes', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.maxMultiplier = 0.2;
      const nodes: Array<ProxyNode> = [
        makeNode('🇷🇺 俄罗斯 01', 'vless', 'ru.example.com'),
        makeNode('🇭🇰香港-🇯🇵日本中转', 'vless', 'hk.example.com'),
        makeNode('🇯🇵 东京 0.5倍', 'vless', 'jp.example.com'),
        makeNode('US 01', 'vless', 'us.example.com')
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, config);
      // Advanced rules OFF: only basic hygiene runs, so every node survives.
      expect(report.kept.length).assertEqual(4);
      expect(report.rejected.length).assertEqual(0);
    });

    it('nativeOnlyIsBasicHygieneEvenWhenRelaxed', 0, () => {
      // `nativeOnly` is a basic hygiene rule (like metadata / protocol), not
      // one of the advanced bonus gates: it applies whenever explicitly true.
      const config: NodeFilterConfig = defaultFilterConfig();
      config.nativeOnly = true;
      const report: StaticFilterReport = applyStaticFilters(
        [makeNode('机房 01', 'vless', 'dc.example.com')], config);
      expect(report.kept.length).assertEqual(0);
      expect(rejectionReasons(report).get('机房 01')).assertEqual(REASON_NOT_NATIVE);
    });

    it('advancedRulesOnRejectsEachStrictRule', 0, () => {
      const config: NodeFilterConfig = advancedConfig();
      config.maxMultiplier = 0.2;
      config.nativeOnly = true;
      const nodes: Array<ProxyNode> = [
        makeNode('🇷🇺 俄罗斯 01', 'vless', 'ru.example.com'),
        makeNode('🇭🇰香港-🇯🇵日本中转', 'vless', 'hk.example.com'),
        makeNode('🇯🇵 东京 0.5倍', 'vless', 'jp.example.com'),
        makeNode('机房 01', 'vless', 'dc.example.com')
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, config);
      const reasons: Map<string, string> = rejectionReasons(report);
      expect(reasons.get('🇷🇺 俄罗斯 01')).assertEqual(REASON_REGION_BLOCKED);
      expect(reasons.get('🇭🇰香港-🇯🇵日本中转')).assertEqual(REASON_REGION_AMBIGUOUS);
      expect(reasons.get('🇯🇵 东京 0.5倍')).assertEqual(REASON_MULTIPLIER);
      expect(reasons.get('机房 01')).assertEqual(REASON_NOT_NATIVE);
      expect(report.kept.length).assertEqual(0);
    });

    it('basicHygieneAlwaysRunsRegardlessOfAdvancedRules', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const nodes: Array<ProxyNode> = [
        makeNode('剩余流量：120GB', 'vless', 'meta.example.com'),
        makeNode('Hysteria Node', 'hysteria2', 'hy.example.com')
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, config);
      const reasons: Map<string, string> = rejectionReasons(report);
      expect(reasons.get('剩余流量：120GB')).assertEqual(REASON_METADATA);
      expect(reasons.get('Hysteria Node')).assertEqual(REASON_PROTOCOL);
      expect(report.kept.length).assertEqual(0);
    });

    it('concreteIspFilterStaysAnExplicitConstraintWhenRelaxed', 0, () => {
      // A CONCRETE ISP filter is an explicit user choice, not a silent strict
      // bonus rule: it keeps excluding untagged nodes even with advanced
      // rules off (older callers rely on this).
      const config: NodeFilterConfig = defaultFilterConfig();
      config.ispFilter = 'CN2';
      const untagged = makeNode('US 01', 'vless', 'us.example.com');
      const report: StaticFilterReport = applyStaticFilters([untagged], config);
      expect(report.kept.length).assertEqual(0);
      expect(rejectionReasons(report).get('US 01')).assertEqual(REASON_ISP);
    });
  });

  describe('chainedStructuredCandidates', () => {
    it('sharedFrontEndpointIsNotADuplicateForChainedNames', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.dedupeMode = 'server_port';
      const nodes: Array<ProxyNode> = [
        makeNode('落地出口 | test-airport | 🇺🇸 US 01', 'vless', 'front.example.com', 443),
        makeNode('落地出口 | test-airport | 🇯🇵 东京 01', 'vless', 'front.example.com', 443)
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, config);
      expect(report.kept.length).assertEqual(2);
      expect(report.rejected.length).assertEqual(0);
    });

    it('plainNodesStillDedupeBySharedEndpoint', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.dedupeMode = 'server_port';
      const nodes: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'front.example.com', 443),
        makeNode('US 02', 'vless', 'front.example.com', 443)
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, config);
      expect(report.kept.length).assertEqual(1);
      expect(report.rejected.length).assertEqual(1);
    });

    it('ambiguousStructuredNameSurvivesAdvancedRules', 0, () => {
      const config: NodeFilterConfig = advancedConfig();
      const chained = makeNode('落地出口 | 机场A | 🇭🇰香港-🇯🇵日本中转', 'vless',
        'front.example.com', 443);
      const report: StaticFilterReport = applyStaticFilters([chained], config);
      expect(report.kept.length).assertEqual(1);
      expect(report.rejected.length).assertEqual(0);
      // Control: the SAME ambiguous text as a plain name is rejected.
      const plain = makeNode('🇭🇰香港-🇯🇵日本中转', 'vless', 'plain.example.com', 443);
      const plainReport: StaticFilterReport = applyStaticFilters([plain], config);
      expect(plainReport.kept.length).assertEqual(0);
      expect(rejectionReasons(plainReport).get('🇭🇰香港-🇯🇵日本中转'))
        .assertEqual(REASON_REGION_AMBIGUOUS);
    });
  });

  describe('neverEmptyStaticFilter', () => {
    it('normalPathReturnsRegularReport', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const node = makeNode('US 01', 'vless', 'us.example.com');
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty([node], config);
      expect(report.kept.length).assertEqual(1);
      expect(report.rejected.length).assertEqual(0);
    });

    it('emptyInputStaysEmpty', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty([], config);
      expect(report.kept.length).assertEqual(0);
      expect(report.rejected.length).assertEqual(0);
    });

    it('fallsBackWhenAdvancedRulesRejectEverything', 0, () => {
      const config: NodeFilterConfig = advancedConfig();
      const nodes: Array<ProxyNode> = [
        makeNode('🇷🇺 俄罗斯 01', 'vless', 'ru.example.com'),
        makeNode('🇨🇳 中国 01', 'vless', 'cn.example.com')
      ];
      const strictReport: StaticFilterReport = applyStaticFilters(nodes, config);
      expect(strictReport.kept.length).assertEqual(0);
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty(nodes, config);
      expect(report.kept.length).assertEqual(2);
    });

    it('fallsBackWhenNativeOnlyAndIspRejectEverything', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.nativeOnly = true;
      config.ispFilter = 'CN2';
      const nodes: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'us1.example.com'),
        makeNode('US 02', 'vless', 'us2.example.com')
      ];
      expect(applyStaticFilters(nodes, config).kept.length).assertEqual(0);
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty(nodes, config);
      expect(report.kept.length).assertEqual(2);
    });

    it('lastResortKeepsNonMetadataNodesWithUnlistedProtocols', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const nodes: Array<ProxyNode> = [
        makeNode('Hysteria Node', 'hysteria2', 'hy.example.com'),
        makeNode('剩余流量：120GB', 'vless', 'meta.example.com')
      ];
      expect(applyStaticFilters(nodes, config).kept.length).assertEqual(0);
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty(nodes, config);
      // The protocol-rejected node is rescued; metadata/junk never is.
      expect(report.kept.length).assertEqual(1);
      expect(report.kept[0].name).assertEqual('Hysteria Node');
      expect(rejectionReasons(report).get('剩余流量：120GB')).assertEqual(REASON_METADATA);
    });

    it('allMetadataPoolCannotBeResurrected', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const nodes: Array<ProxyNode> = [
        makeNode('剩余流量：120GB', 'vless', 'meta.example.com'),
        makeNode('套餐到期：2026-12', 'vless', 'meta2.example.com')
      ];
      const report: StaticFilterReport = applyStaticFiltersNeverEmpty(nodes, config);
      expect(report.kept.length).assertEqual(0);
      expect(report.rejected.length).assertEqual(2);
    });
  });

  describe('screeningPipelineToggles', () => {
    it('lowConcurrencyDefaultIsTwo', 0, () => {
      expect(DEFAULT_CONCURRENCY).assertEqual(2);
    });

    it('fastVerifyProbesOnlyOncePerNode', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      expect(isMultiVerifyEnabled(config)).assertFalse();
      const nodeA = makeNode('US-alpha', 'vless', 'a.example.com', 443, RegionTier.UNITED_STATES);
      const nodeB = makeNode('JP-beta', 'vless', 'b.example.com', 443, RegionTier.JAPAN);
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('US-alpha', 100);
      delays.set('JP-beta', 150);
      let calls = 0;
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          calls++;
          const d = delays.get(name);
          return Promise.resolve(d !== undefined ? d : -1);
        }, new CancellationToken());
      const report: ScreeningReport = await pipeline.run([nodeA, nodeB], []);
      expect(report.evaluated.length).assertEqual(2);
      // NETWORK phase only: no VERIFY re-probe in fast mode.
      expect(calls).assertEqual(2);
      // Default ranking: US tier before JP tier.
      expect(report.evaluated[0].node.name).assertEqual('US-alpha');
      // Latency-derived display score: round(100 - 100/25) = 96.
      expect(report.evaluated[0].compositeScore).assertEqual(96);
      expect(report.evaluated[1].compositeScore).assertEqual(94);
    });

    it('multiVerifyRunsThreeSamplesAndQualifiesOnTwo', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.enableMultiVerify = true;
      expect(isMultiVerifyEnabled(config)).assertTrue();
      const node = makeNode('US-alpha', 'vless', 'a.example.com', 443, RegionTier.UNITED_STATES);
      // network 100, then verify: 100, -1, 100 -> oks = 2 -> qualified.
      const pipeline = new ScreeningPipeline(config,
        probeCounting([100, 100, -1, 100]), new CancellationToken());
      const report: ScreeningReport = await pipeline.run([node], []);
      expect(report.evaluated.length).assertEqual(1);
      expect(report.evaluated[0].node.delayMs).assertEqual(100);
    });

    it('multiVerifyRejectsSingleSampleSuccess', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.enableMultiVerify = true;
      const node = makeNode('US-alpha', 'vless', 'a.example.com', 443, RegionTier.UNITED_STATES);
      // network 100, then verify: 100, -1, -1 -> oks = 1 -> rejected.
      const pipeline = new ScreeningPipeline(config,
        probeCounting([100, 100, -1, -1]), new CancellationToken());
      const report: ScreeningReport = await pipeline.run([node], []);
      expect(report.evaluated.length).assertEqual(0);
      expect(report.preservedPrevious).assertFalse();
    });

    it('transientFailureRetriesOnceOnFallbackUrl', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const node = makeNode('US-alpha', 'vless', 'a.example.com', 443, RegionTier.UNITED_STATES);
      let calls = 0;
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          calls++;
          return Promise.resolve(url === FALLBACK_PROBE_URL ? 120 : -1);
        }, new CancellationToken(), undefined, undefined, undefined, undefined, undefined,
        FALLBACK_PROBE_URL);
      const report: ScreeningReport = await pipeline.run([node], []);
      expect(calls).assertEqual(2);
      expect(report.evaluated.length).assertEqual(1);
      expect(report.evaluated[0].node.delayMs).assertEqual(120);
    });

    it('offlineResultIsNotRetried', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      const node = makeNode('US-alpha', 'vless', 'a.example.com', 443, RegionTier.UNITED_STATES);
      let calls = 0;
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          calls++;
          return Promise.resolve(-2);
        }, new CancellationToken(), undefined, undefined, undefined, undefined, undefined,
        FALLBACK_PROBE_URL);
      const report: ScreeningReport = await pipeline.run([node], []);
      expect(calls).assertEqual(1);
      expect(report.evaluated.length).assertEqual(0);
    });

    it('defaultRankingPrefersTierBeforeLatency', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      expect(isScoringEnabled(config)).assertFalse();
      const fastJp = makeNode('JP-fast', 'vless', 'jp.example.com', 443, RegionTier.JAPAN);
      const slowUs = makeNode('US-slow', 'vless', 'us.example.com', 443, RegionTier.UNITED_STATES);
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('JP-fast', 50);
      delays.set('US-slow', 300);
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          const d = delays.get(name);
          return Promise.resolve(d !== undefined ? d : -1);
        }, new CancellationToken());
      const report: ScreeningReport = await pipeline.run([fastJp, slowUs], []);
      expect(report.evaluated.length).assertEqual(2);
      // US tier wins even though the JP node is faster.
      expect(report.evaluated[0].node.name).assertEqual('US-slow');
      expect(report.evaluated[0].compositeScore).assertEqual(88);
    });

    it('scoringToggleRanksByCompositeScore', 0, async () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      config.enableScoring = true;
      expect(isScoringEnabled(config)).assertTrue();
      const slowUs = makeNode('US-slow', 'vless', 'us.example.com', 443, RegionTier.UNITED_STATES);
      const fastUs = makeNode('US-fast', 'vless', 'us2.example.com', 443, RegionTier.UNITED_STATES);
      const delays: Map<string, number> = new Map<string, number>();
      delays.set('US-slow', 200);
      delays.set('US-fast', 100);
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          const d = delays.get(name);
          return Promise.resolve(d !== undefined ? d : -1);
        }, new CancellationToken(),
        (name: string): Promise<boolean> => {
          // The slower node is Muse-reachable: the AI weight (40) flips it
          // ahead of the faster but unreachable node.
          return Promise.resolve(name === 'US-slow');
        });
      const report: ScreeningReport = await pipeline.run([fastUs, slowUs], []);
      expect(report.evaluated.length).assertEqual(2);
      expect(report.evaluated[0].node.name).assertEqual('US-slow');
      // Composite scores are used verbatim (not the latency-derived display
      // value), so the winner is far above the 92 a 200 ms latency maps to.
      expect(report.evaluated[0].compositeScore > 50).assertTrue();
    });

    it('chainedCandidatesAllReachEvaluation', 0, async () => {
      const config: NodeFilterConfig = advancedConfig();
      const chainA = makeNode('落地出口 | test-airport | 🇺🇸 US 01', 'vless',
        'front.example.com', 443);
      const chainB = makeNode('落地出口 | test-airport | 🇯🇵 东京 01', 'vless',
        'front.example.com', 443);
      const pipeline = new ScreeningPipeline(config,
        (name: string, url: string, timeoutMs: number): Promise<number> => {
          return Promise.resolve(120);
        }, new CancellationToken());
      const report: ScreeningReport = await pipeline.run([chainA, chainB], []);
      // Same front server:port and multi-region labels: neither dedupe nor
      // the ambiguous-region rule may drop them.
      expect(report.evaluated.length).assertEqual(2);
    });
  });
}
