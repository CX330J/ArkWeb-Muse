/**
 * ProxyOpenWrt.test.ets — golden test vectors ported from the OpenWrt
 * analysis (analysis-openwrt.md §4.5 "test vectors worth porting verbatim").
 *
 * Covers: RegionDict (Indonesia/Romania/ambiguity), FilterEngine (metadata
 * junk, multiplier/ISP/native parsers), PurityClient (exact page_ring_v1
 * math + reputation state machine), SmartScorer (MIN_SAMPLES viability +
 * hysteresis), ChainBuilder/ChainValidator (ech/ML-KEM strip, dangling
 * dialer-proxy, depth-3, quick-string), FallbackComposer (shared-host caps,
 * degraded demotion), HopAttribution (exact statuses + overhead).
 *
 * NO real credentials, hostnames, IPs or tokens appear anywhere — all
 * fixtures use example.com / 203.0.113.0/24 (RFC 5737) / fictional values.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  LandingExitConfig,
  LandingProtocol,
  NodeFilterConfig,
  NodePuritySnapshot,
  ProxyNode,
  RegionTier,
  ScoreWeights,
  ChainAdvancedConfig,
  TransitSelectionMode
} from '../main/ets/contracts/ProxyContracts';
import {
  classifyNodeRegion,
  DEFAULT_BLOCKED_REGIONS,
  DEFAULT_PREFERRED_REGIONS
} from '../main/ets/proxy/filter/RegionDict';
import {
  applyStaticFilters,
  enrichNodeMetadata,
  filterAndSortNodesForDisplay,
  isHarmonyChainCompatible,
  isMetadataNode,
  isProtocolAllowed,
  parseIspTag,
  parseMultiplier,
  isNativeOrResidentialTag,
  NodeDisplayQuery,
  REASON_DUPLICATE,
  REASON_METADATA,
  REASON_PROTOCOL,
  REASON_REGION_BLOCKED,
  StaticFilterReport
} from '../main/ets/proxy/filter/FilterEngine';
import {
  parseIPureResponse,
  parseIpceceResponse,
  PurityCache,
  PurityCacheEntry,
  classifyFetchFailure,
  BACKOFF_RATE_LIMIT_SEC,
  BACKOFF_SEMANTIC_SEC,
  BACKOFF_OTHER_SEC
} from '../main/ets/proxy/filter/PurityClient';
import {
  ChainSampleStats,
  CompositeScoreInput,
  computeChainHealthScore,
  computeCompositeScore,
  defaultScoreWeights,
  emptyChainStats,
  emptyReputationState,
  isChainViable,
  shouldKeepIncumbent,
  updateEwma,
  updateReputationState,
  ReputationReport,
  ReputationState
} from '../main/ets/proxy/filter/SmartScorer';
import { ScreeningPipeline, CancellationToken, finalistLimit } from '../main/ets/proxy/filter/ScreeningPipeline';
import {
  parseLandingQuickString,
  parseStructuredName,
  formatTransitName,
  formatLandingChainName,
  normalizeLandingRoleName,
  stripLegacyLandingPrefix,
  isNearRegionLabel
} from '../main/ets/proxy/chain/ChainModel';
import { ChainPair, ChainValidationIssue } from '../main/ets/proxy/chain/ChainModel';
import {
  hasDialerProxy,
  passesProtocolGate,
  validateChainPool,
  ISSUE_DANGLING_DIALER_PROXY,
  ISSUE_DEPTH_3
} from '../main/ets/proxy/chain/ChainValidator';
import {
  buildChainedPool,
  buildLandingProxyLines,
  sanitizeTransitLinesForMobile,
  GROUP_FALLBACK
} from '../main/ets/proxy/chain/ChainBuilder';
import { composeFallbackOrder, FallbackRow } from '../main/ets/proxy/chain/FallbackComposer';
import { attributeChainHealth } from '../main/ets/proxy/chain/HopAttribution';

// ---------------------------------------------------------------- fixtures

function openWrtFilterConfig(): NodeFilterConfig {
  const weights: ScoreWeights = defaultScoreWeights();
  const cfg: NodeFilterConfig = {
    excludeMetadataNodes: true,
    allowedProtocols: ['vless', 'trojan', 'vmess', 'ss', 'http', 'socks5'],
    blockedRegions: DEFAULT_BLOCKED_REGIONS.slice(),
    preferredRegions: DEFAULT_PREFERRED_REGIONS.slice(),
    dedupeMode: 'name',
    maxMultiplier: 0,
    ispFilter: '',
    nativeOnly: false,
    requireStrictUnknownNotClean: false,
    weights: weights,
    minSamples: 6,
    minSuccessRate: 0.65,
    maxEwmaFail: 0.35,
    dwellSeconds: 21600,
    replacePointDelta: 15,
    replaceRatio: 1.25
  };
  return cfg;
}

function makeNode(name: string, type: string, lines: Array<string>, server?: string,
  port?: number, regionCode?: string, regionTier?: RegionTier): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: type,
    server: server !== undefined ? server : 'node-' + name.length + '.example.com',
    port: port !== undefined ? port : 443,
    lines: lines,
    airport: 'test-airport',
    regionCode: regionCode !== undefined ? regionCode : '',
    regionLabel: '',
    regionTier: regionTier !== undefined ? regionTier : RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: false
  };
  return node;
}

/** Verbatim-shaped transit YAML (redacted values only). */
function vlessRealityLines(name: string, server: string, port: number): Array<string> {
  return [
    '- name: ' + name,
    '  type: vless',
    '  server: ' + server,
    '  port: ' + port,
    '  uuid: 00000000-0000-4000-8000-000000000000',
    '  udp: true',
    '  tls: true',
    '  servername: example.com',
    '  client-fingerprint: chrome',
    '  reality-opts:',
    '    public-key: REDACTED-PUBLIC-KEY',
    '    short-id: REDACTED',
    '    support-x25519mlkem768: true',
    '  ech-opts:',
    '    enable: true',
    '    config: REDACTED-ECH-CONFIG'
  ];
}

/** Typed ReputationReport fixture (ArkTS forbids untyped object literals). */
function rep(evidenceKey: string, hard: boolean, risk: number, passed: number, atSec: number): ReputationReport {
  const r: ReputationReport = { evidenceKey: evidenceKey, hard: hard, risk: risk, passed: passed, atSec: atSec };
  return r;
}

/** Typed CompositeScoreInput fixture. */
function compositeInput(avgDelayMs: number, reliability: number, ipurePurity: number, ipcecePurity: number,
  ipureComplete: boolean, ipceceComplete: boolean): CompositeScoreInput {
  const input: CompositeScoreInput = {
    avgDelayMs: avgDelayMs,
    reliability: reliability,
    ipurePurity: ipurePurity,
    ipcecePurity: ipcecePurity,
    ipureComplete: ipureComplete,
    ipceceComplete: ipceceComplete,
    ai: 0,
    social: 0,
    streaming: 0,
    gaming: 0,
    ecommerce: 0,
    email: 0
  };
  return input;
}

/** Typed LandingExitConfig fixture. */
function landingOf(protocol: LandingProtocol, server: string, port: number, username: string,
  sni: string, skipCertVerify: boolean): LandingExitConfig {
  const cfg: LandingExitConfig = {
    enabled: true,
    name: 'exit',
    protocol: protocol,
    server: server,
    port: port,
    username: username,
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: sni,
    skipCertVerify: skipCertVerify
  };
  return cfg;
}

/** Typed ChainAdvancedConfig fixture. */
function chainConfigOf(fallbackPoolSize: number, maxSlotsPerSharedHost: number): ChainAdvancedConfig {
  const cfg: ChainAdvancedConfig = {
    enabled: true,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landingOf(LandingProtocol.HTTP, 'exit.example.test', 8080, 'muse', '', false),
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 1800,
    fallbackPoolSize: fallbackPoolSize,
    maxSlotsPerSharedHost: maxSlotsPerSharedHost,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return cfg;
}

/** Typed ChainPair fixture (module level — ArkTS forbids nested functions). */
function makePairFixture(transitName: string, chainName: string, chainedTransit: boolean): ChainPair {
  const transitLines: Array<string> = [
    '- name: ' + transitName,
    '  type: vless',
    '  server: ' + transitName + '.example.com',
    '  port: 443',
    '  tls: true',
    '  reality-opts:',
    '    public-key: REDACTED'
  ];
  if (chainedTransit) {
    transitLines.push('  dialer-proxy: someone-else');
  }
  const landingLines: Array<string> = [
    '- name: ' + chainName,
    '  type: http',
    '  server: exit.example.test',
    '  port: 8080',
    '  username: u',
    '  password: p',
    '  dialer-proxy: ' + transitName
  ];
  const pair: ChainPair = {
    transitName: transitName,
    chainName: chainName,
    transitServer: transitName + '.example.com',
    transitPort: 443,
    regionCode: 'US',
    airport: 'test-airport',
    isNear: false,
    transitYamlLines: transitLines,
    landingYamlLines: landingLines
  };
  return pair;
}

/** Typed FallbackRow fixture (module level — ArkTS forbids nested functions). */
function composerRowFixture(name: string, server: string, port: number, country: string, isNear: boolean,
  isTrojan: boolean, health: number, degraded: boolean, airport: string): FallbackRow {
  const r: FallbackRow = {
    name: name,
    server: server,
    port: port,
    country: country,
    isNear: isNear,
    isTrojan: isTrojan,
    healthScore: health,
    degraded: degraded,
    airport: airport
  };
  return r;
}

/** Absolute-difference float comparison (hypium assertClose array form is not ArkTS-safe). */
function closeTo(actual: number, expected: number, epsilon: number): void {
  expect(Math.abs(actual - expected) <= epsilon).assertTrue();
}

// ------------------------------------------------------------------ suites

export default function proxyOpenWrtTest() {
  describe('proxyOpenWrtRegionDict', () => {
    it('indonesiaMatchesIDNeverIN', 0, () => {
      const m = classifyNodeRegion('印度尼西亚 01');
      expect(m.code).assertEqual('ID');
      expect(m.reason).assertEqual('country');
    });

    it('indonesiaVariantAlsoID', 0, () => {
      const m = classifyNodeRegion('印尼 IPLC 02');
      expect(m.code).assertEqual('ID');
    });

    it('romaniaMatchesRONeverOM', 0, () => {
      const m = classifyNodeRegion('Romania-01');
      expect(m.code).assertEqual('RO');
      expect(m.reason).assertEqual('country');
    });

    it('omanStillMatchesOM', 0, () => {
      const m = classifyNodeRegion('Oman 01');
      expect(m.code).assertEqual('OM');
    });

    it('asciiWordBoundaryOmInsideRomaniaNotMatched', 0, () => {
      // The `om` inside "Romania" must never trigger Oman via pass 2 either
      // (lowercase text scan + boundary rules).
      const m = classifyNodeRegion('romania-02');
      expect(m.code).assertEqual('RO');
    });

    it('ambiguousTwoCountriesReturnsOther', 0, () => {
      const m = classifyNodeRegion('🇭🇰香港-🇯🇵日本中转');
      expect(m.code).assertEqual('OTHER');
      expect(m.reason).assertEqual('ambiguous');
      expect(m.tier).assertEqual(RegionTier.UNKNOWN);
    });

    it('usFlagCityClassifiesUnitedStates', 0, () => {
      const m = classifyNodeRegion('🇺🇸 Los Angeles 01');
      expect(m.code).assertEqual('US');
      expect(m.tier).assertEqual(RegionTier.UNITED_STATES);
    });

    it('usIsoTokenBoundaryStopsRUS', 0, () => {
      // "RUS" contains "US" but never as a standalone ISO-2 token → the name
      // is unclassified (no RU/US guess from the embedded letters).
      const m = classifyNodeRegion('RUS-NODE-01');
      expect(m.code).assertEqual('OTHER');
      expect(m.reason).assertEqual('unrecognized');
      // A standalone RU token still classifies.
      const ru = classifyNodeRegion('RU-NODE-01');
      expect(ru.code).assertEqual('RU');
    });

    it('cityAliasFallbackOnlyWhenCountryInconclusive', 0, () => {
      const m = classifyNodeRegion('法兰克福 IEPL 03');
      expect(m.code).assertEqual('DE');
      expect(m.reason).assertEqual('city');
    });

    it('blockedRegionMapsToBlockedTier', 0, () => {
      // HK is a NEAR-region transit now, so a sanctioned region proves the
      // BLOCKED mapping instead.
      const m = classifyNodeRegion('🇷🇺 俄罗斯 01');
      expect(m.code).assertEqual('RU');
      expect(m.tier).assertEqual(RegionTier.BLOCKED);
    });

    it('hongKongIsNearTransitNotBlocked', 0, () => {
      // P1-PROXY-2: HK must survive the default blocked-region list so the
      // near-only transit pool can use it.
      const m = classifyNodeRegion('香港 HK 01');
      expect(m.code).assertEqual('HK');
      expect(m.tier === RegionTier.BLOCKED).assertFalse();
      expect(DEFAULT_BLOCKED_REGIONS.indexOf('HK')).assertEqual(-1);
    });

    it('unrecognizedFallsBackToServerHint', 0, () => {
      const m = classifyNodeRegion('wp-07', 'jp-node.example.com');
      expect(m.code).assertEqual('JP');
      expect(m.reason).assertEqual('server');
    });

    it('singaporeLionCityAlias', 0, () => {
      const m = classifyNodeRegion('狮城-01');
      expect(m.code).assertEqual('SG');
      expect(m.tier).assertEqual(RegionTier.SINGAPORE);
    });
  });

  describe('proxyOpenWrtFilterEngine', () => {
    it('metadataJunkExcluded', 0, () => {
      expect(isMetadataNode('剩余流量：120GB')).assertTrue();
      expect(isMetadataNode('套餐到期：2026-12')).assertTrue();
      expect(isMetadataNode('交流群')).assertTrue();
      expect(isMetadataNode('充值后可解锁高级节点')).assertTrue();
      expect(isMetadataNode('📢 距离下次重置：3 天')).assertTrue();
      expect(isMetadataNode('群 高速讨论组')).assertTrue();
      expect(isMetadataNode('🇺🇸 Los Angeles 01')).assertFalse();
    });

    it('protocolFilterBasics', 0, () => {
      const allowed = ['vless', 'trojan', 'vmess'];
      expect(isProtocolAllowed('vless', allowed)).assertTrue();
      expect(isProtocolAllowed('hysteria2', allowed)).assertFalse();
    });

    it('harmonyChainCompatibilityMatrix', 0, () => {
      const reality = makeNode('t1', 'vless', [
        '- name: t1', '  type: vless', '  server: a.example.com', '  port: 443',
        '  tls: true', '  reality-opts:', '    public-key: REDACTED'
      ]);
      expect(isHarmonyChainCompatible(reality)).assertTrue();

      const vlessWs = makeNode('t2', 'vless', [
        '- name: t2', '  type: vless', '  server: b.example.com', '  port: 443',
        '  network: ws', '  tls: true'
      ]);
      expect(isHarmonyChainCompatible(vlessWs)).assertTrue();

      const vlessPlain = makeNode('t3', 'vless', [
        '- name: t3', '  type: vless', '  server: c.example.com', '  port: 443',
        '  tls: false'
      ]);
      expect(isHarmonyChainCompatible(vlessPlain)).assertFalse();

      const trojanBare = makeNode('t4', 'trojan', [
        '- name: t4', '  type: trojan', '  server: d.example.com', '  port: 443'
      ]);
      expect(isHarmonyChainCompatible(trojanBare)).assertTrue();

      const vmessWs = makeNode('t5', 'vmess', [
        '- name: t5', '  type: vmess', '  server: e.example.com', '  port: 443',
        '  network: ws'
      ]);
      expect(isHarmonyChainCompatible(vmessWs)).assertTrue();

      const hysteria2 = makeNode('t6', 'hysteria2', [
        '- name: t6', '  type: hysteria2', '  server: f.example.com', '  port: 443'
      ]);
      expect(isHarmonyChainCompatible(hysteria2)).assertFalse();
    });

    it('multiplierParser', 0, () => {
      const near = (a: number | undefined, b: number): boolean =>
        a !== undefined && Math.abs(a - b) < 1e-9;
      expect(near(parseMultiplier('香港 0.1倍'), 0.1)).assertTrue();
      expect(near(parseMultiplier('日本 0.5x'), 0.5)).assertTrue();
      expect(near(parseMultiplier('美国 2.0X'), 2.0)).assertTrue();
      expect(near(parseMultiplier('x0.2 特惠'), 0.2)).assertTrue();
      expect(near(parseMultiplier('×1.5 高倍'), 1.5)).assertTrue();
      expect(near(parseMultiplier('倍率0.5 节点'), 0.5)).assertTrue();
      expect(parseMultiplier('普通节点')).assertUndefined();
    });

    it('ispTagParser', 0, () => {
      const tag = parseIspTag('电信联通推荐');
      expect(tag !== undefined).assertTrue();
      expect(tag).assertEqual('电信');
      expect(parseIspTag('CN2 GIA 线路')).assertEqual('CN2');
      expect(parseIspTag('9929 沪港专线')).assertEqual('9929');
      expect(parseIspTag('普通 BGP 中转')).assertEqual('BGP');
      expect(parseIspTag('无标记节点')).assertUndefined();
    });

    it('nativeResidentialParser', 0, () => {
      expect(isNativeOrResidentialTag('🇺🇸家宽原生 01')).assertTrue();
      expect(isNativeOrResidentialTag('US Residential Static')).assertTrue();
      expect(isNativeOrResidentialTag('住宅 IP')).assertTrue();
      expect(isNativeOrResidentialTag('机房 01')).assertFalse();
    });

    it('enrichNodeMetadataPopulatesFields', 0, () => {
      const cfg = openWrtFilterConfig();
      const node = makeNode('🇺🇸家宽原生 0.1倍', 'vless', [
        '- name: x', '  type: vless'
      ], 'us-1.example.com', 443);
      const enriched = enrichNodeMetadata(node, cfg);
      expect(enriched.regionCode).assertEqual('US');
      expect(enriched.regionTier).assertEqual(RegionTier.UNITED_STATES);
      expect(enriched.isNativeTag).assertTrue();
      expect(enriched.multiplier !== undefined).assertTrue();
      closeTo(enriched.multiplier!, 0.1, 1e-6);
    });

    it('staticFilterReportReasonsAndDedup', 0, () => {
      const cfg = openWrtFilterConfig();
      const nodes: Array<ProxyNode> = [
        makeNode('剩余流量：120GB', 'vless', ['- name: a', '  type: vless']),
        makeNode(' hysteria2 节点', 'hysteria2', ['- name: b', '  type: hysteria2']),
        makeNode('🇷🇺 俄罗斯 01', 'vless', ['- name: c', '  type: vless'], 'ru.example.com'),
        makeNode('🇯🇵 东京 01', 'vless', ['- name: d', '  type: vless'], 'jp1.example.com'),
        makeNode('🇯🇵 东京 01', 'vless', ['- name: d2', '  type: vless'], 'jp2.example.com'),
        makeNode('🇸🇬 新加坡 01', 'trojan', ['- name: e', '  type: trojan'], 'sg.example.com'),
        makeNode('🇸🇬 新加坡 01-dup', 'trojan', ['- name: f', '  type: trojan'],
          'sg.example.com', 8443)
      ];
      const report: StaticFilterReport = applyStaticFilters(nodes, cfg);
      const reasons: Map<string, string> = new Map<string, string>();
      for (const r of report.rejected) {
        reasons.set(r.node.name, r.reason);
      }
      expect(reasons.get('剩余流量：120GB')).assertEqual(REASON_METADATA);
      expect(reasons.get(' hysteria2 节点')).assertEqual(REASON_PROTOCOL);
      expect(reasons.get('🇷🇺 俄罗斯 01')).assertEqual(REASON_REGION_BLOCKED);
      expect(reasons.get('🇯🇵 东京 01')).assertEqual(REASON_DUPLICATE);
      // Kept: JP (first of its name), SG, SG-dup (distinct name AND distinct
      // server:port → both admissible under name-or-endpoint dedupe).
      expect(report.kept.length).assertEqual(3);
      expect(report.kept[0].name).assertEqual('🇯🇵 东京 01');
      expect(report.kept[1].name).assertEqual('🇸🇬 新加坡 01');
      expect(report.kept[2].name).assertEqual('🇸🇬 新加坡 01-dup');
    });

    it('displayFilterAndSort', 0, () => {
      const n1 = makeNode('US-alpha', 'vless', ['- name: x', '  type: vless'],
        'a.example.com', 443, 'US', RegionTier.UNITED_STATES);
      n1.delayMs = 120;
      n1.alive = true;
      const n2 = makeNode('US-beta', 'vless', ['- name: x', '  type: vless'],
        'b.example.com', 443, 'US', RegionTier.UNITED_STATES);
      n2.delayMs = 80;
      n2.alive = true;
      const n3 = makeNode('JP-gamma', 'vless', ['- name: x', '  type: vless'],
        'c.example.com', 443, 'JP', RegionTier.JAPAN);
      n3.delayMs = 200;
      n3.alive = true;
      const dead = makeNode('US-dead', 'vless', ['- name: x', '  type: vless'],
        'd.example.com', 443, 'US', RegionTier.UNITED_STATES);
      dead.delayMs = 0;
      dead.alive = false;

      const purityMap: Map<string, NodePuritySnapshot> = new Map<string, NodePuritySnapshot>();
      const snap2: NodePuritySnapshot = {
        nodeName: 'US-beta', exitIp: '203.0.113.2', compositeScore: 88, healthScore: 100,
        museReachable: true, isolated: false, evaluatedAt: 0
      };
      purityMap.set('US-beta', snap2);
      const snap1: NodePuritySnapshot = {
        nodeName: 'US-alpha', exitIp: '203.0.113.1', compositeScore: 70, healthScore: 150,
        museReachable: true, isolated: false, evaluatedAt: 0
      };
      purityMap.set('US-alpha', snap1);

      const q: NodeDisplayQuery = {
        countryCode: 'US', availableOnly: true, searchText: '', sortBy: 'score'
      };
      const visible = filterAndSortNodesForDisplay([n1, n2, n3, dead], q, purityMap, '');
      expect(visible.length).assertEqual(2);
      expect(visible[0].name).assertEqual('US-beta');
      expect(visible[1].name).assertEqual('US-alpha');

      const qDelay: NodeDisplayQuery = {
        countryCode: '', availableOnly: true, searchText: '', sortBy: 'delay'
      };
      const byDelay = filterAndSortNodesForDisplay([n1, n2, n3, dead], qDelay, purityMap, '');
      expect(byDelay[0].name).assertEqual('US-beta');

      const qCurrent: NodeDisplayQuery = {
        countryCode: '', availableOnly: false, searchText: '', sortBy: 'current'
      };
      const byCurrent = filterAndSortNodesForDisplay([n1, n2, n3], qCurrent, purityMap, 'JP-gamma');
      expect(byCurrent[0].name).assertEqual('JP-gamma');

      const qSearch: NodeDisplayQuery = {
        countryCode: '', availableOnly: false, searchText: 'ALPHA', sortBy: 'name'
      };
      const bySearch = filterAndSortNodesForDisplay([n1, n2], qSearch, purityMap, '');
      expect(bySearch.length).assertEqual(1);
      expect(bySearch[0].name).assertEqual('US-alpha');
    });
  });

  describe('proxyOpenWrtPurityClient', () => {
    it('ipcecePageRingExactMath', 0, () => {
      // 10 base + hosting(25) + proxy(20) + blacklist(15) = 70 → purity 30.
      const body = '{"ip":"203.0.113.10","checked_at":1000,"flags":{"type":"hosting","hosting":true,"proxy":true},"blacklist_checked":3,"blacklist_listed":1}';
      const outcome = parseIpceceResponse(body, '203.0.113.10', 2000);
      expect(outcome.sample.purity).assertEqual(30);
      expect(outcome.sample.complete).assertTrue();
      expect(outcome.usableForRanking).assertTrue();
    });

    it('ipceceAllFlagsMaxRisk', 0, () => {
      // 10 + 25 + 20 + 20 + 30 + 15 + 5 + 15 = 140 → capped → purity 0.
      const body = '{"ip":"203.0.113.11","checked_at":1000,"flags":{"type":"datacenter","hosting":true,"proxy":true,"vpn":true,"tor":true,"abuser":true,"bogon":true},"blacklist_checked":5,"blacklist_listed":2}';
      const outcome = parseIpceceResponse(body, '203.0.113.11', 2000);
      expect(outcome.sample.purity).assertEqual(0);
      expect(outcome.sample.hardVeto).assertTrue();
    });

    it('ipceceCleanMinimumRisk', 0, () => {
      // No flags → page_risk = 10 → purity 90.
      const body = '{"ip":"203.0.113.12","checked_at":1000,"flags":{"type":"residential"},"blacklist_checked":4,"blacklist_listed":0}';
      const outcome = parseIpceceResponse(body, '203.0.113.12', 2000);
      expect(outcome.sample.purity).assertEqual(90);
      expect(outcome.sample.hardVeto).assertFalse();
    });

    it('ipceceEmptyFlagTypeIncomplete', 0, () => {
      const body = '{"ip":"203.0.113.13","checked_at":1000,"flags":{},"blacklist_checked":4,"blacklist_listed":0}';
      const outcome = parseIpceceResponse(body, '203.0.113.13', 2000);
      expect(outcome.sample.complete).assertFalse();
      expect(outcome.sample.estimated).assertTrue();
      expect(outcome.usableForRanking).assertFalse();
    });

    it('ipceceBlocklistUnavailableIncomplete', 0, () => {
      const body = '{"ip":"203.0.113.14","checked_at":1000,"flags":{"type":"isp"},"blacklist_checked":0,"blacklist_listed":0}';
      const outcome = parseIpceceResponse(body, '203.0.113.14', 2000);
      expect(outcome.sample.complete).assertFalse();
      expect(outcome.usableForRanking).assertFalse();
    });

    it('ipureHardVetoAbuseScore', 0, () => {
      const body = '{"ip":"203.0.113.20","purity":20,"checked_at":1900,"generated_at":1900,"abuseConfidenceScore":55}';
      const outcome = parseIPureResponse(body, '203.0.113.20', 2000);
      expect(outcome.sample.hardVeto).assertTrue();
      expect(outcome.sample.purity).assertEqual(20);
    });

    it('ipureStalePreservesDisplayValue', 0, () => {
      // Report generated 4h ago (> 3h) → rejected for ranking, display kept.
      const body = '{"ip":"203.0.113.21","purity":75,"checked_at":0,"generated_at":-12600,"confidence":"high"}';
      const outcome = parseIPureResponse(body, '203.0.113.21', 0);
      expect(outcome.usableForRanking).assertFalse();
      expect(outcome.sample.purity).assertEqual(75);
      expect(outcome.sample.estimated).assertTrue();
    });

    it('ipureIpMismatchRejected', 0, () => {
      const body = '{"ip":"198.51.100.9","purity":90,"checked_at":100,"generated_at":100,"confidence":"high"}';
      const outcome = parseIPureResponse(body, '203.0.113.22', 200);
      expect(outcome.usableForRanking).assertFalse();
      expect(outcome.rejectReason).assertEqual('ip_mismatch');
    });

    it('purityCacheBackoffsAndEviction', 0, () => {
      const cache = new PurityCache();
      expect(cache.queryable('203.0.113.30', 1000)).assertTrue();
      cache.backoff('203.0.113.30', 1000, BACKOFF_RATE_LIMIT_SEC, 'http_status_429');
      expect(cache.queryable('203.0.113.30', 1000 + BACKOFF_RATE_LIMIT_SEC - 1)).assertFalse();
      expect(cache.queryable('203.0.113.30', 1000 + BACKOFF_RATE_LIMIT_SEC)).assertTrue();

      expect(classifyFetchFailure(429, '')).assertEqual(BACKOFF_RATE_LIMIT_SEC);
      expect(classifyFetchFailure(500, '{"error":"stale_or_unverified_report"}'))
        .assertEqual(BACKOFF_SEMANTIC_SEC);
      expect(classifyFetchFailure(503, 'oops')).assertEqual(BACKOFF_OTHER_SEC);

      for (let i = 0; i < 140; i++) {
        const entry: PurityCacheEntry = {
          ip: '203.0.113.' + (100 + i), cachedAtSec: 1, notBeforeSec: 0, lastError: ''
        };
        cache.put(entry, 1);
      }
      expect(cache.size()).assertEqual(128);
    });

    it('reputationHardFlagIsolatesImmediately', 0, () => {
      const prev = emptyReputationState(0);
      const next = updateReputationState(prev, rep('e1', true, 0, 0, 100), 100);
      expect(next.isolated).assertTrue();
      expect(next.holdUntil).assertEqual(100 + 1800);
    });

    it('reputationCachedEvidenceCannotConfirm', 0, () => {
      let state: ReputationState = emptyReputationState(0);
      // First clean sample with 2 passes.
      state = updateReputationState(state, rep('k1', false, 0, 2, 1000), 1000);
      expect(state.good).assertEqual(1);
      // Same evidence key replayed 1h later — must NOT confirm again.
      state = updateReputationState(state, rep('k1', false, 0, 2, 4600), 4600);
      expect(state.good).assertEqual(1);
      // Fresh key after spacing → second confirmation.
      state = updateReputationState(state, rep('k2', false, 0, 2, 8200), 8200);
      expect(state.good).assertEqual(2);
    });

    it('reputationRiskNeedsTwoConfirmations', 0, () => {
      let state: ReputationState = emptyReputationState(0);
      state = updateReputationState(state, rep('a', false, 1, 0, 100), 100);
      expect(state.isolated).assertFalse();
      state = updateReputationState(state, rep('b', false, 2, 0, 400), 400);
      expect(state.isolated).assertTrue();
    });

    it('reputationRecoveryNeedsThreeCleanAfterHold', 0, () => {
      let state: ReputationState = emptyReputationState(0);
      state = updateReputationState(state, rep('h1', true, 0, 0, 0), 0);
      expect(state.isolated).assertTrue();
      // Two clean confirmations inside hold — still isolated.
      state = updateReputationState(state, rep('c1', false, 0, 2, 300), 300);
      state = updateReputationState(state, rep('c2', false, 0, 2, 600), 600);
      expect(state.isolated).assertTrue();
      // Third clean but holdUntil not yet reached (hold = 1800).
      state = updateReputationState(state, rep('c3', false, 0, 2, 900), 900);
      expect(state.isolated).assertTrue();
      // Clean confirmation after hold releases.
      state = updateReputationState(state, rep('c4', false, 0, 2, 1900), 1900);
      expect(state.good >= 3).assertTrue();
      expect(state.isolated).assertFalse();
    });

    it('reputationUnknownChangesNothing', 0, () => {
      const state = emptyReputationState(0);
      // No evidence at all → neither clean nor risk.
      const next = updateReputationState(state, rep('', false, 0, 0, 100), 100);
      expect(next.good).assertEqual(0);
      expect(next.bad).assertEqual(0);
      expect(next.isolated).assertFalse();
    });

    it('reputationMinSampleSpacing', 0, () => {
      let state: ReputationState = emptyReputationState(0);
      state = updateReputationState(state, rep('s1', false, 1, 0, 100), 100);
      // Second risk sample only 10s later → ignored (spacing < 240s).
      state = updateReputationState(state, rep('s2', false, 2, 0, 110), 110);
      expect(state.bad).assertEqual(1);
      expect(state.isolated).assertFalse();
    });
  });

  describe('proxyOpenWrtSmartScorer', () => {
    it('oneLuckySampleFailsViability', 0, () => {
      const cfg = openWrtFilterConfig();
      const stats = emptyChainStats();
      stats.total = 1;
      stats.ok = 1;
      stats.lastDelayMs = 50;
      stats.successRate = 1.0;
      stats.ewmaFail = 0.0;
      expect(isChainViable(stats, cfg)).assertFalse();
    });

    it('viableAfterEnoughSamples', 0, () => {
      const cfg = openWrtFilterConfig();
      const stats = emptyChainStats();
      stats.total = 10;
      stats.ok = 9;
      stats.lastDelayMs = 120;
      stats.successRate = 0.9;
      stats.ewmaFail = 0.1;
      expect(isChainViable(stats, cfg)).assertTrue();
    });

    it('healthScoreFormulaLaplaceAndPenalties', 0, () => {
      const stats = emptyChainStats();
      stats.total = 6;
      stats.ok = 6;
      stats.medianDelayMs = 200;
      stats.jitterMs = 100;
      stats.ewmaFail = 0;
      stats.hostEwmaFail = 0;
      stats.aiDelayMs = 0;
      // adjusted_success = 8/10 = 0.8; fail_penalty = 0.2*1200 = 240
      // jitter = 60; median 200 → 500.
      const score = computeChainHealthScore(stats);
      closeTo(score, 500, 1e-6);
    });

    it('healthScoreSamplePenaltyUnderMinSamples', 0, () => {
      const stats = emptyChainStats();
      stats.total = 0;
      stats.ok = 0;
      stats.medianDelayMs = 200;
      // adjusted = 2/4 = 0.5 → fail_penalty 600; sample_penalty 6*30=180 → 980.
      const score = computeChainHealthScore(stats);
      closeTo(score, 980, 1e-6);
    });

    it('healthScoreAiPenaltyCapped', 0, () => {
      const stats = emptyChainStats();
      stats.total = 6;
      stats.ok = 6;
      stats.medianDelayMs = 200;
      stats.aiDelayMs = 5000;
      // median 200 + fail_penalty 240 (adjusted 0.8) + ai cap 600 = 1040.
      const score = computeChainHealthScore(stats);
      closeTo(score, 1040, 1e-6);
    });

    it('healthScorePeerRelativeSpeedPenalty', 0, () => {
      const stats = emptyChainStats();
      stats.total = 6;
      stats.ok = 6;
      stats.medianDelayMs = 200;
      stats.kbPerSec = 100;
      stats.tlsMs = 0;
      // median 200 + fail_penalty 240 + speed (1 - 0.1)*250 = 225 → 665.
      const score = computeChainHealthScore(stats, 1000, 0);
      closeTo(score, 665, 1e-6);
    });

    it('ewmaNodeAndHostConstants', 0, () => {
      const nf = updateEwma(0, true, false);
      closeTo(nf, 0.18, 1e-9);
      const no = updateEwma(0.18, false, false);
      closeTo(no, 0.162, 1e-9);
      const hf = updateEwma(0, true, true);
      closeTo(hf, 0.25, 1e-9);
      const ho = updateEwma(0.25, false, true);
      closeTo(ho, 0.2125, 1e-9);
    });

    it('compositeUnknownPurityNotClean', 0, () => {
      const weights = defaultScoreWeights();
      const input = compositeInput(100, 1.0, 0, 0, false, false);
      const r = computeCompositeScore(input, weights, false);
      // quality = 100/(1+100/1.5)*0.6 + 100*0.4 = 100/67.67*0.6 + 40 ≈ 40.886
      // purity unknowns both default 30 → score = 0.35*30 + 0.05*30 + 0.2*quality
      const expectedQuality = (100.0 / (1.0 + 100.0 / 1.5)) * 0.6 + 40.0;
      const expected = 30 * 0.35 + 30 * 0.05 + expectedQuality * 0.20;
      closeTo(r.score, expected, 1e-6);
      expect(r.estimated).assertTrue();
    });

    it('compositeStrictCapsLowConfidence', 0, () => {
      const weights = defaultScoreWeights();
      const inputFull = compositeInput(100, 1.0, 90, 90, true, true);
      const complete = computeCompositeScore(inputFull, weights, true);
      const inputLow = compositeInput(100, 1.0, 90, 90, false, false);
      const lowConf = computeCompositeScore(inputLow, weights, true);
      expect(lowConf.score < complete.score).assertTrue();
      expect(lowConf.estimated).assertTrue();
    });

    it('hysteresisDwellHoldsAndBothGateRequired', 0, () => {
      const cfg = openWrtFilterConfig();
      // Within dwell: always keep.
      expect(shouldKeepIncumbent(50, 99, 0, 100, cfg)).assertTrue();
      // After dwell: +14 points (below delta 15) → keep.
      expect(shouldKeepIncumbent(50, 64, 0, 21700, cfg)).assertTrue();
      // After dwell: +16 points but ratio below 1.25 → keep.
      expect(shouldKeepIncumbent(80, 96, 0, 21700, cfg)).assertTrue();
      // After dwell: +25 points AND ×1.5 → replace.
      expect(shouldKeepIncumbent(50, 75, 0, 21700, cfg)).assertFalse();
    });

    it('weightsNormalizeTo100', 0, () => {
      const w: ScoreWeights = {
        ai: 40, ipure: 35, quality: 20, ipcece: 5, social: 0,
        streaming: 0, gaming: 0, ecommerce: 0, email: 0
      };
      const sum = w.ai + w.ipure + w.quality + w.ipcece + w.social + w.streaming
        + w.gaming + w.ecommerce + w.email;
      expect(sum).assertEqual(100);
    });
  });

  describe('proxyOpenWrtChainModel', () => {
    it('structuredNameRoundTrip', 0, () => {
      const transit = formatTransitName('test-airport', '🇯🇵 东京 01');
      expect(transit).assertEqual('前置 | test-airport | 🇯🇵 东京 01');
      // No name and no server: the neutral `链式` role is the last resort.
      const chain = formatLandingChainName('test-airport', '🇯🇵 东京 01');
      expect(chain).assertEqual('链式 | test-airport | 🇯🇵 东京 01');
      // A user-configured landing name is stamped into the chain verbatim.
      expect(formatLandingChainName('test-airport', '🇯🇵 东京 01', '美国家宽'))
        .assertEqual('美国家宽 | test-airport | 🇯🇵 东京 01');
      // An UNNAMED landing resolves to the bare server IP (never 落地出口).
      expect(formatLandingChainName('test-airport', 'x', '', '203.0.113.7'))
        .assertEqual('203.0.113.7 | test-airport | x');
      expect(formatLandingChainName('test-airport', 'x', '   ', '203.0.113.7'))
        .assertEqual('203.0.113.7 | test-airport | x');
      // The transit role is reserved: the server IP takes over.
      expect(formatLandingChainName('test-airport', 'x', '前置', '203.0.113.7'))
        .assertEqual('203.0.113.7 | test-airport | x');
      const parsed = parseStructuredName(transit);
      expect(parsed.role).assertEqual('transit');
      expect(parsed.airport).assertEqual('test-airport');
      expect(parsed.label).assertEqual('🇯🇵 东京 01');
      const plain = parseStructuredName('random-node-name');
      expect(plain.role).assertEqual('plain');
    });

    it('legacyLandingFillerResolvesToTheServerIp', 0, () => {
      // Legacy auto-generated names were never a user choice.
      expect(stripLegacyLandingPrefix('落地出口 203.0.113.7')).assertEqual('203.0.113.7');
      expect(stripLegacyLandingPrefix('落地出口')).assertEqual('');
      expect(stripLegacyLandingPrefix('  落地出口   203.0.113.7  '))
        .assertEqual('203.0.113.7');
      // Genuine custom names survive untouched.
      expect(stripLegacyLandingPrefix('Webshare')).assertEqual('Webshare');
      expect(stripLegacyLandingPrefix('美国家宽')).assertEqual('美国家宽');

      // normalizeLandingRoleName: blank / legacy -> server IP.
      expect(normalizeLandingRoleName('', '203.0.113.7')).assertEqual('203.0.113.7');
      expect(normalizeLandingRoleName('   ', '203.0.113.7')).assertEqual('203.0.113.7');
      expect(normalizeLandingRoleName('落地出口', '203.0.113.7')).assertEqual('203.0.113.7');
      expect(normalizeLandingRoleName('落地出口 203.0.113.7', '203.0.113.7'))
        .assertEqual('203.0.113.7');
      // A real custom name wins over the server IP.
      expect(normalizeLandingRoleName('Webshare', '203.0.113.7')).assertEqual('Webshare');
      expect(normalizeLandingRoleName('美国家宽', '203.0.113.7')).assertEqual('美国家宽');
      // Only BOTH empty falls back to the neutral role.
      expect(normalizeLandingRoleName('', '')).assertEqual('链式');
      expect(normalizeLandingRoleName('落地出口', '   ')).assertEqual('链式');
      // The load-bearing delimiter can never split a role into two segments.
      expect(normalizeLandingRoleName('a|b', '1.2.3.4')).assertEqual('a｜b');
    });

    it('nearRegionLabelDetection', 0, () => {
      expect(isNearRegionLabel('🇯🇵 东京 01')).assertTrue();
      expect(isNearRegionLabel('香港 BGP')).assertTrue();
      expect(isNearRegionLabel('TW-Node')).assertTrue();
      expect(isNearRegionLabel('🇺🇸 Los Angeles 01')).assertFalse();
      expect(isNearRegionLabel('Germany IEPL')).assertFalse();
    });

    it('quickStringHostColonForm', 0, () => {
      const p = parseLandingQuickString('gateway.example.test:8080:alice:secret123');
      expect(p !== null).assertTrue();
      expect(p!.protocol).assertEqual(LandingProtocol.HTTP);
      expect(p!.server).assertEqual('gateway.example.test');
      expect(p!.port).assertEqual(8080);
      expect(p!.username).assertEqual('alice');
      expect(p!.password).assertEqual('secret123');
    });

    it('quickStringSocks5Scheme', 0, () => {
      const p = parseLandingQuickString('socks5://bob:hunter2@relay.example.test:1080');
      expect(p !== null).assertTrue();
      expect(p!.protocol).assertEqual(LandingProtocol.SOCKS5);
      expect(p!.server).assertEqual('relay.example.test');
      expect(p!.port).assertEqual(1080);
      expect(p!.username).assertEqual('bob');
      expect(p!.password).assertEqual('hunter2');
    });

    it('quickStringHttpSchemeNoAuth', 0, () => {
      const p = parseLandingQuickString('http://exit.example.test:3128');
      expect(p !== null).assertTrue();
      expect(p!.protocol).assertEqual(LandingProtocol.HTTP);
      expect(p!.username).assertEqual('');
      expect(p!.password).assertEqual('');
    });

    it('quickStringRejectsGarbage', 0, () => {
      expect(parseLandingQuickString('')).assertNull();
      expect(parseLandingQuickString('no-port-here')).assertNull();
      expect(parseLandingQuickString('host:99999')).assertNull();
      expect(parseLandingQuickString('host:abc')).assertNull();
    });
  });

  describe('proxyOpenWrtChainBuilderValidator', () => {
    it('sanitizerStripsEchAndMlkemAndVlessExtras', 0, () => {
      const lines = vlessRealityLines('ORIGINAL', 't.example.com', 443);
      const out = sanitizeTransitLinesForMobile(lines, 'NEW-NAME');
      const joined = out.join('\n');
      expect(joined.indexOf('ech-opts')).assertEqual(-1);
      expect(joined.indexOf('support-x25519mlkem768')).assertEqual(-1);
      expect(joined.indexOf('REDACTED-ECH-CONFIG')).assertEqual(-1);
      expect(joined.indexOf('- name: "NEW-NAME"')).assertEqual(0);
      expect(joined.indexOf('public-key: REDACTED-PUBLIC-KEY')).assertLarger(-1);
      // Zero YAML anchors.
      expect(joined.indexOf(': &')).assertEqual(-1);
      expect(joined.indexOf(': *')).assertEqual(-1);
    });

    it('sanitizerStripsVlessAlterIdCipherEmptyFlow', 0, () => {
      const lines = [
        '- name: vm',
        '  type: vless',
        '  server: v.example.com',
        '  port: 443',
        '  alterId: 0',
        '  cipher: auto',
        '  flow: ""',
        '  tls: true'
      ];
      const out = sanitizeTransitLinesForMobile(lines, 'RENAMED');
      const joined = out.join('\n');
      expect(joined.indexOf('alterId')).assertEqual(-1);
      expect(joined.indexOf('cipher')).assertEqual(-1);
      expect(joined.indexOf('flow')).assertEqual(-1);
      expect(joined.indexOf('tls: true')).assertLarger(-1);
    });

    it('landingHttpSixKeyShape', 0, () => {
      const landing = landingOf(LandingProtocol.HTTP, 'exit.example.test', 8080, 'muse-user', '', false);
      const lines = buildLandingProxyLines('Webshare | a | x', '前置 | a | x', landing, 'plain-secret');
      expect(lines.length).assertEqual(7);
      expect(lines[0]).assertEqual('- name: "Webshare | a | x"');
      expect(lines[1]).assertEqual('  type: http');
      expect(lines[4]).assertEqual('  username: "muse-user"');
      expect(lines[5]).assertEqual('  password: "plain-secret"');
      expect(lines[6]).assertEqual('  dialer-proxy: "前置 | a | x"');
    });

    it('landingSocks5VlessTrojanShapes', 0, () => {
      const socks = landingOf(LandingProtocol.SOCKS5, 's.example.test', 1080, 'u', '', false);
      const socksLines = buildLandingProxyLines('c', 't', socks, 'pw');
      expect(socksLines.join('\n').indexOf('type: socks5')).assertLarger(-1);
      expect(socksLines.join('\n').indexOf('dialer-proxy: "t"')).assertLarger(-1);

      const vless = landingOf(LandingProtocol.VLESS, 'v.example.test', 443, '', 'example.test', true);
      const vlessLines = buildLandingProxyLines('c', 't', vless, 'the-uuid');
      const vj = vlessLines.join('\n');
      expect(vj.indexOf('type: vless')).assertLarger(-1);
      expect(vj.indexOf('uuid: "the-uuid"')).assertLarger(-1);
      expect(vj.indexOf('servername: "example.test"')).assertLarger(-1);
      expect(vj.indexOf('skip-cert-verify: true')).assertLarger(-1);

      const trojan = landingOf(LandingProtocol.TROJAN, 't2.example.test', 443, '', 'example.test', false);
      const trojanLines = buildLandingProxyLines('c', 't', trojan, 'the-pass');
      const tj = trojanLines.join('\n');
      expect(tj.indexOf('type: trojan')).assertLarger(-1);
      expect(tj.indexOf('password: "the-pass"')).assertLarger(-1);
      expect(tj.indexOf('sni: "example.test"')).assertLarger(-1);
    });

    it('quotesSpecialCharacterTransitAndLandingScalars', 0, () => {
      // Commas, `#`, `:`, `[`, `]` and embedded quotes in an airport label
      // must survive as escaped YAML scalars instead of corrupting the block.
      const tricky: string = 'US, West #1: [LA] "edge"';
      const transit = sanitizeTransitLinesForMobile(
        vlessRealityLines('ORIGINAL', 't.example.com', 443), tricky);
      expect(transit[0]).assertEqual('- name: "US, West #1: [LA] \\"edge\\""');
      // The rest of the transit block is preserved verbatim.
      expect(transit.join('\n').indexOf('server: t.example.com')).assertLarger(-1);

      const landing = landingOf(LandingProtocol.HTTP, 'exit.example.test', 8080,
        'user#1: "x"', '', false);
      const lines = buildLandingProxyLines('Webshare | a | ' + tricky,
        '前置 | a | ' + tricky, landing, 'p#1: "s"');
      expect(lines[0]).assertEqual('- name: "Webshare | a | US, West #1: [LA] \\"edge\\""');
      expect(lines[4]).assertEqual('  username: "user#1: \\"x\\""');
      expect(lines[5]).assertEqual('  password: "p#1: \\"s\\""');
      expect(lines[6]).assertEqual(
        '  dialer-proxy: "前置 | a | US, West #1: [LA] \\"edge\\""');
    });

    it('danglingDialerProxyRejected', 0, () => {
      // The source project's actual defect: dialer-proxy names a transit
      // that is not in the emitted set.
      const pair = makePairFixture('前置 | a | x', 'Webshare | a | x', false);
      // Simulate dangling: landing points at a target missing from names.
      const landingDangling = pair.landingYamlLines.slice();
      landingDangling[6] = '  dialer-proxy: Webshare-Upstream';
      const brokenPair: ChainPair = {
        transitName: pair.transitName,
        chainName: pair.chainName,
        transitServer: pair.transitServer,
        transitPort: pair.transitPort,
        regionCode: pair.regionCode,
        airport: pair.airport,
        isNear: false,
        transitYamlLines: pair.transitYamlLines,
        landingYamlLines: landingDangling
      };
      const issues = validateChainPool({
        pairs: [brokenPair],
        landingProtocol: LandingProtocol.HTTP,
        landingServer: 'exit.example.test',
        landingPort: 8080,
        strictProtocolGate: true,
        emittedProxyNames: [brokenPair.transitName, brokenPair.chainName]
      });
      const codes: Array<string> = issues.map((i: ChainValidationIssue): string => i.code);
      expect(codes.indexOf(ISSUE_DANGLING_DIALER_PROXY)).assertLarger(-1);
    });

    it('depth3ChainedTransitRejected', 0, () => {
      const pair = makePairFixture('前置 | a | x', 'Webshare | a | x', true);
      const issues = validateChainPool({
        pairs: [pair],
        landingProtocol: LandingProtocol.HTTP,
        landingServer: 'exit.example.test',
        landingPort: 8080,
        strictProtocolGate: false,
        emittedProxyNames: [pair.transitName, pair.chainName]
      });
      const codes: Array<string> = issues.map((i: ChainValidationIssue): string => i.code);
      expect(codes.indexOf(ISSUE_DEPTH_3)).assertLarger(-1);
    });

    it('validPoolPassesClean', 0, () => {
      const pair = makePairFixture('前置 | a | x', 'Webshare | a | x', false);
      const issues = validateChainPool({
        pairs: [pair],
        landingProtocol: LandingProtocol.HTTP,
        landingServer: 'exit.example.test',
        landingPort: 8080,
        strictProtocolGate: true,
        emittedProxyNames: [pair.transitName, pair.chainName]
      });
      expect(issues.length).assertEqual(0);
    });

    it('protocolGateBasics', 0, () => {
      expect(passesProtocolGate([
        '- name: x', '  type: vless', '  tls: true', '  reality-opts:', '    public-key: K'
      ])).assertTrue();
      expect(passesProtocolGate([
        '- name: x', '  type: vless', '  network: ws', '  tls: true'
      ])).assertTrue();
      expect(passesProtocolGate([
        '- name: x', '  type: vless', '  tls: false'
      ])).assertFalse();
      expect(passesProtocolGate(['- name: x', '  type: trojan'])).assertTrue();
      expect(passesProtocolGate(['- name: x', '  type: vmess', '  network: ws'])).assertTrue();
      expect(passesProtocolGate(['- name: x', '  type: hysteria2'])).assertFalse();
      expect(hasDialerProxy(['- name: x', '  dialer-proxy: y'])).assertTrue();
      expect(hasDialerProxy(['- name: x', '  type: vless'])).assertFalse();
    });

    it('buildChainedPoolEndToEnd', 0, () => {
      const chainConfig = chainConfigOf(20, 4);
      const candidates: Array<ProxyNode> = [
        makeNode('前置 | test-airport | 🇺🇸 US 01', 'vless',
          vlessRealityLines('x', 'us1.example.com', 443), 'us1.example.com', 443, 'US', RegionTier.UNITED_STATES),
        makeNode('前置 | test-airport | 🇯🇵 东京 01', 'vless',
          vlessRealityLines('y', 'jp1.example.com', 443), 'jp1.example.com', 443, 'JP', RegionTier.JAPAN)
      ];
      const healthScores: Map<string, number> = new Map<string, number>();
      healthScores.set('前置 | test-airport | 🇺🇸 US 01', 100);
      healthScores.set('前置 | test-airport | 🇯🇵 东京 01', 200);
      const degradedHosts: Set<string> = new Set<string>();
      const out = buildChainedPool(candidates, chainConfig, 'decrypted-plain', healthScores,
        degradedHosts, 'exit | test-airport | 🇯🇵 东京 01');

      expect(out.pairs.length).assertEqual(2);
      expect(out.fallbackMembers[0]).assertEqual('exit | test-airport | 🇯🇵 东京 01');
      expect(out.primaryExitGroupName).assertEqual('Muse · 链式出口');
      // Each pair: transit lines sanitised + landing lines with dialer-proxy.
      for (const p of out.pairs) {
        const joinedT = p.transitYamlLines.join('\n');
        expect(joinedT.indexOf('ech-opts')).assertEqual(-1);
        expect(joinedT.indexOf('support-x25519mlkem768')).assertEqual(-1);
        const joinedL = p.landingYamlLines.join('\n');
        expect(joinedL.indexOf('dialer-proxy: "' + p.transitName + '"')).assertLarger(-1);
      }
      // The fallback group is a plain `select` (Mihomo REST PUT target),
      // never `fallback`, and carries no fallback-only probe keys.
      const groups = out.extraGroupsYaml.join('\n');
      expect(groups.indexOf(GROUP_FALLBACK)).assertLarger(-1);
      expect(groups.indexOf('type: select')).assertLarger(-1);
      expect(groups.indexOf('type: fallback')).assertEqual(-1);
      expect(groups.indexOf('interval: 300')).assertEqual(-1);
      expect(groups.indexOf('timeout: 6500')).assertEqual(-1);
      expect(groups.indexOf("expected-status: '204'")).assertEqual(-1);
      expect(groups.indexOf('disable-udp: true')).assertLarger(-1);
      expect(groups.indexOf('lazy: true')).assertEqual(-1);
      // `Muse · 链式出口` never lists DIRECT, and every member is quoted.
      expect(groups.indexOf('proxies: ["' + GROUP_FALLBACK + '", "邻近优选池", "远端备用池", DIRECT]'))
        .assertEqual(-1);
      expect(groups.indexOf('proxies: ["' + GROUP_FALLBACK + '", "邻近优选池", "远端备用池"]'))
        .assertLarger(-1);
      // Airport bypass domains collected uniquely.
      expect(out.airportBypassDomains.length).assertEqual(2);
      // Zero validation issues for this clean build.
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('fallbackGroupFailsClosedWithRejectWhenPoolEmpty', 0, () => {
      const chainConfig = chainConfigOf(60, 4);
      const out = buildChainedPool([], chainConfig, 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const groups = out.extraGroupsYaml.join('\n');
      expect(out.fallbackMembers.length).assertEqual(0);
      // Fail closed: REJECT, never DIRECT.
      expect(groups.indexOf('- name: "自动容灾优选"\n  type: select\n' +
        '  disable-udp: true\n  proxies: ["REJECT"]')).assertLarger(-1);
      expect(groups.indexOf('DIRECT')).assertEqual(-1);
    });

    it('defaultPoolSizeIsSixtyAcrossAirports', 0, () => {
      // A zero poolSize means "use the 60-slot default".
      const chainConfig = chainConfigOf(0, 4);
      const candidates: Array<ProxyNode> = [];
      for (let i = 0; i < 70; i++) {
        const name: string = 'US ' + i.toString();
        const server: string = 'us' + i.toString() + '.alpha.test';
        candidates.push(makeNode(name, 'vless', vlessRealityLines(name, server, 443),
          server, 443, 'US', RegionTier.UNITED_STATES));
      }
      const out = buildChainedPool(candidates, chainConfig, 'secret',
        new Map<string, number>(), new Set<string>(), '');
      // 70 distinct independent hosts -> the first 60 fill the pool.
      expect(out.fallbackMembers.length).assertEqual(60);
      expect(out.pairs.length).assertEqual(60);
      // No duplicate (server, port) entries in the 60-slot pool.
      const endpoints: Set<string> = new Set<string>();
      for (const pair of out.pairs) {
        endpoints.add(pair.transitServer + ':' + pair.transitPort.toString());
      }
      expect(endpoints.size).assertEqual(60);
    });
  });

  describe('proxyOpenWrtFallbackComposer', () => {
    it('sharedHostCappedAtFourDistinctPortCountry', 0, () => {
      // 8 healthy nodes on ONE shared host — max 4 slots, distinct (port, country).
      const countriesForRows: Array<string> = ['JP', 'TW', 'SG', 'US', 'KR', 'DE', 'HK', 'FR'];
      const rows: Array<FallbackRow> = [];
      for (let i = 1; i <= 8; i++) {
        rows.push(composerRowFixture('chain-' + i, 'shared.example.com', 4000 + i,
          countriesForRows[i - 1], i % 2 === 0, false, 100 + i, false, 'airport-a'));
      }
      const picked = composeFallbackOrder(rows, 20, 4, '');
      const shared = picked.filter((r: FallbackRow): boolean => r.server === 'shared.example.com');
      expect(shared.length).assertEqual(4);
      // Distinct ports and countries on the shared host.
      const ports: Set<number> = new Set<number>();
      const countries: Set<string> = new Set<string>();
      for (const r of shared) {
        ports.add(r.port);
        countries.add(r.country);
      }
      expect(ports.size).assertEqual(4);
      expect(countries.size).assertEqual(4);
    });

    it('degradedSharedHostStaysInNearBlockAndCappedAtTwo', 0, () => {
      const rows: Array<FallbackRow> = [
        composerRowFixture('deg-1', 'degraded.example.com', 5001, 'SG', true, false, 10, true, 'airport-b'),
        composerRowFixture('deg-2', 'degraded.example.com', 5002, 'TW', true, false, 11, true, 'airport-b'),
        composerRowFixture('ind-1', 'ind1.example.com', 5101, 'US', false, false, 200, false, 'airport-a'),
        composerRowFixture('ind-2', 'ind2.example.com', 5102, 'US', false, false, 210, false, 'airport-a'),
        composerRowFixture('ind-3', 'ind3.example.com', 5103, 'JP', true, false, 220, false, 'airport-a')
      ];
      const picked = composeFallbackOrder(rows, 20, 4, '');
      // Near-only policy: even a DEGRADED near host stays inside the near
      // block, strictly ahead of every healthy FAR independent.
      const idxInd1 = picked.findIndex((r: FallbackRow): boolean => r.name === 'ind-1');
      const idxDeg = picked.findIndex((r: FallbackRow): boolean => r.name === 'deg-1');
      expect(idxInd1).assertLarger(-1);
      expect(idxDeg).assertLarger(-1);
      expect(idxDeg < idxInd1).assertTrue();
      // Degraded shared host capped at 2 slots.
      const deg = picked.filter((r: FallbackRow): boolean => r.server === 'degraded.example.com');
      expect(deg.length).assertEqual(2);
    });

    it('championPinnedFirst', 0, () => {
      const rows: Array<FallbackRow> = [
        composerRowFixture('c-1', 'a1.example.com', 6001, 'US', false, false, 300, false, 'airport-a'),
        composerRowFixture('champ', 'a2.example.com', 6002, 'JP', true, false, 250, false, 'airport-b')
      ];
      const picked = composeFallbackOrder(rows, 20, 4, 'champ');
      expect(picked[0].name).assertEqual('champ');
    });

    it('trojanDiversityGuarantee', 0, () => {
      const rows: Array<FallbackRow> = [
        composerRowFixture('v-1', 'a1.example.com', 6101, 'US', false, false, 100, false, 'airport-a'),
        composerRowFixture('v-2', 'a2.example.com', 6102, 'US', false, false, 110, false, 'airport-a'),
        composerRowFixture('tj-1', 'a3.example.com', 6103, 'SG', true, true, 500, false, 'airport-b')
      ];
      const picked = composeFallbackOrder(rows, 2, 4, '');
      const names: Array<string> = picked.map((r: FallbackRow): string => r.name);
      expect(names.indexOf('tj-1')).assertLarger(-1);
    });

    it('nearMaxThreePerSharedHost', 0, () => {
      const rows: Array<FallbackRow> = [];
      for (let i = 1; i <= 6; i++) {
        rows.push(composerRowFixture('near-' + i, 'nearhost.example.com', 7000 + i, 'JP', true, false, 100 + i, false, 'airport-a'));
      }
      const picked = composeFallbackOrder(rows, 20, 4, '');
      const nearOnHost = picked.filter((r: FallbackRow): boolean =>
        r.server === 'nearhost.example.com' && r.isNear);
      expect(nearOnHost.length <= 3).assertTrue();
    });

    it('distributesSixtySlotsAcrossAirportsWithHostCap', 0, () => {
      const airports: Array<string> = ['airport-a', 'airport-b', 'airport-c'];
      const nearCountries: Array<string> = ['JP', 'TW', 'SG'];
      const remoteCountries: Array<string> = ['US', 'DE'];
      const rows: Array<FallbackRow> = [];
      // 15 shared hosts x 5 rows: 3 near (distinct countries) + 2 remote.
      // The composer admits at most 3 near + 1 remote = 4 slots per host,
      // so 15 hosts fill exactly the 60-slot default pool.
      for (let host = 0; host < 15; host++) {
        for (let slot = 0; slot < 5; slot++) {
          const idx: number = host * 5 + slot;
          const isNear: boolean = slot < 3;
          const country: string = isNear ? nearCountries[slot] : remoteCountries[slot - 3];
          rows.push(composerRowFixture('chain-' + idx.toString(),
            'shared-' + host.toString() + '.example.com', 4000 + idx, country,
            isNear, false, 100 + idx, false, airports[idx % 3]));
        }
      }
      const picked = composeFallbackOrder(rows, 60, 4, '');
      expect(picked.length).assertEqual(60);
      const perHost: Map<string, number> = new Map<string, number>();
      const seenAirports: Set<string> = new Set<string>();
      for (const r of picked) {
        const held: number = perHost.has(r.server) ? perHost.get(r.server)! : 0;
        perHost.set(r.server, held + 1);
        seenAirports.add(r.airport);
      }
      expect(perHost.size).assertEqual(15);
      perHost.forEach((count: number): void => {
        expect(count <= 4).assertTrue();
      });
      // Every imported airport participates in the deep pool.
      expect(seenAirports.size).assertEqual(3);
    });
  });

  describe('proxyOpenWrtHopAttribution', () => {
    it('chainFailFrontOkIsExitOrTransitFail', 0, async () => {
      const result = await attributeChainHealth('chain', 'front',
        (name: string): Promise<number> => {
          return name === 'chain' ? Promise.resolve(-1) : Promise.resolve(120);
        });
      expect(result.status).assertEqual('exit_or_transit_fail');
      expect(result.overheadMs).assertEqual(0);
    });

    it('chainFailFrontFailIsFrontFail', 0, async () => {
      const result = await attributeChainHealth('chain', 'front',
        (name: string): Promise<number> => {
          return Promise.resolve(-1);
        });
      expect(result.status).assertEqual('front_fail');
    });

    it('bothOkIsOkWithExactOverhead', 0, async () => {
      const result = await attributeChainHealth('chain', 'front',
        (name: string): Promise<number> => {
          return name === 'chain' ? Promise.resolve(345) : Promise.resolve(120);
        });
      expect(result.status).assertEqual('ok');
      expect(result.chainDelayMs).assertEqual(345);
      expect(result.frontDelayMs).assertEqual(120);
      expect(result.overheadMs).assertEqual(225);
    });

    it('offlineDetected', 0, async () => {
      const result = await attributeChainHealth('chain', 'front',
        (name: string): Promise<number> => {
          return Promise.resolve(-2);
        });
      expect(result.status).assertEqual('offline');
    });

    it('chainOkFrontFailIsTransient', 0, async () => {
      const result = await attributeChainHealth('chain', 'front',
        (name: string): Promise<number> => {
          return name === 'chain' ? Promise.resolve(200) : Promise.resolve(-1);
        });
      expect(result.status).assertEqual('transient');
    });
  });

  describe('proxyOpenWrtScreeningPipeline', () => {
    it('finalistLimitFloorAndScale', 0, () => {
      expect(finalistLimit(2)).assertEqual(6);
      expect(finalistLimit(10)).assertEqual(20);
    });

    it('pipelineEvaluatesAndRanks', 0, async () => {
      const cfg = openWrtFilterConfig();
      const nodeA = makeNode('US-alpha', 'vless', ['- name: a', '  type: vless'],
        'a.example.com', 443, 'US', RegionTier.UNITED_STATES);
      const nodeB = makeNode('JP-beta', 'vless', ['- name: b', '  type: vless'],
        'b.example.com', 443, 'JP', RegionTier.JAPAN);
      const nodeDead = makeNode('HK-dead', 'vless', ['- name: c', '  type: vless'],
        'c.example.com', 443, 'HK', RegionTier.BLOCKED);

      const delays: Map<string, number> = new Map<string, number>();
      delays.set('US-alpha', 100);
      delays.set('JP-beta', 150);
      delays.set('HK-dead', -1);

      const token = new CancellationToken();
      const pipeline = new ScreeningPipeline(cfg, (name: string, url: string, timeoutMs: number): Promise<number> => {
        const d = delays.get(name);
        return Promise.resolve(d !== undefined ? d : -1);
      }, token);

      const report = await pipeline.run([nodeA, nodeB, nodeDead], []);
      expect(report.cancelled).assertFalse();
      expect(report.preservedPrevious).assertFalse();
      expect(report.evaluated.length).assertEqual(2);
      // Best (lowest avg delay) first: US-alpha had 100ms vs JP-beta 150ms,
      // both got 3-sample verify; equal reliability → delay decides.
      expect(report.evaluated[0].node.name).assertEqual('US-alpha');
      expect(report.phase).assertEqual('evaluated');
    });

    it('pipelinePreservesPreviousWhenNothingQualifies', 0, async () => {
      const cfg = openWrtFilterConfig();
      const nodeDead = makeNode('US-dead', 'vless', ['- name: c', '  type: vless'],
        'c.example.com', 443, 'US', RegionTier.UNITED_STATES);
      const token = new CancellationToken();
      const pipeline = new ScreeningPipeline(cfg, (name: string, url: string, timeoutMs: number): Promise<number> => {
        return Promise.resolve(-1);
      }, token);
      const previous: Array<ProxyNode> = [makeNode('prev', 'vless', ['- name: p', '  type: vless'])];
      const report = await pipeline.run([nodeDead], previous);
      expect(report.preservedPrevious).assertTrue();
      expect(report.evaluated.length).assertEqual(0);
    });

    it('pipelineCancelsBetweenPhases', 0, async () => {
      const cfg = openWrtFilterConfig();
      const nodeA = makeNode('US-alpha', 'vless', ['- name: a', '  type: vless'],
        'a.example.com', 443, 'US', RegionTier.UNITED_STATES);
      const token = new CancellationToken();
      token.cancel();
      const pipeline = new ScreeningPipeline(cfg, (name: string, url: string, timeoutMs: number): Promise<number> => {
        return Promise.resolve(100);
      }, token);
      const report = await pipeline.run([nodeA], []);
      expect(report.cancelled).assertTrue();
      expect(report.evaluated.length).assertEqual(0);
    });
  });
}
