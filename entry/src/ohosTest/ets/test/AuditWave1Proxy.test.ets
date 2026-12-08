/**
 * AuditWave1Proxy.test.ets — regression coverage for the Audit Fix Wave 1
 * proxy/native hardening pass.
 *
 * Covers (audit IDs):
 *  - P0-PROXY-1: bypass-host validation (`ai`/`com`/`localhost` rejected),
 *    emitted-pair-only bypass collection, exact `DOMAIN,<host>,DIRECT`
 *    emission, muse.ai pin ABOVE the bypass block.
 *  - P0-PROXY-2: pair-level validation errors prune offending pairs; a
 *    non-empty `validationErrors` makes the injection unusable (fail closed).
 *  - P0-APP-5: DIRECT/GLOBAL/REJECT nodes dropped from the merged pool and
 *    refused by selectNode/pingNode/probeDelay.
 *  - P1-PROXY-1: HK01/JP01/SG01/TW01/KR01/JP2/HK_03 + IATA codes are NEAR;
 *    UK/US/RUS/shop/skip are not.
 *  - P1-PROXY-2: HK survives the default region filter.
 *  - P1-PROXY-3: SINGLE_NODE pinned transit (present -> one pair; missing ->
 *    `pinned_transit_missing` error and an empty, fail-closed pool).
 *  - P1-PROXY-6: chain-only probes never touch hostState.ewmaFail.
 *  - P1-PROXY-7: rotated credentials change computePoolSignature.
 *  - P1-PROXY-8: no plain auto-select group in the chained exit.
 *  - P2-PROXY-2: per-row configured shared-host cap in Pass 4.
 *  - P2-PROXY-4: Russia/Australia are not reordered as US.
 *  - P2-PROXY-9: all-junk fallback keeps only usable server/port entries.
 *  - P2-PROXY-10: YAML block-scalar name continuations are consumed.
 *  - P2-PROXY-11: subscription MATCH/PASS rules dropped, MATCH guaranteed.
 *  - P2-PROXY-12: remote `type: http` rule-providers (and their RULE-SET
 *    references) dropped.
 *  - P2-PROXY-15/16/17: tiny near pool exits reserve-probing, setTopology
 *    clears a vanished active, secondary-URL near wave prevents a FAR pick.
 *  - P2-PROXY-24: VLESS+TCP+TLS passes the strict protocol gate.
 *  - P1-APP-10: provider URL SSRF validation.
 *
 * Mirrored pair: entry/src/test/AuditWave1Proxy.test.ets and
 * entry/src/ohosTest/ets/test/AuditWave1Proxy.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  RegionTier,
  TransitSelectionMode
} from '../../../main/ets/contracts/ProxyContracts';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import {
  isAllowedProviderUrl
} from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import {
  mergeSubscriptionPools,
  PooledSubscriptionInput
} from '../../../main/ets/proxy/subscription/Subscriptions';
import {
  applyStaticFilters,
  defaultFilterConfig,
  StaticFilterReport
} from '../../../main/ets/proxy/filter/FilterEngine';
import { DEFAULT_BLOCKED_REGIONS } from '../../../main/ets/proxy/filter/RegionDict';
import {
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  filterRealProxyNodes
} from '../../../main/ets/proxy/config/ConfigBuilder';
import {
  buildChainedPool,
  isValidBypassHost,
  sanitizeTransitLinesForMobile
} from '../../../main/ets/proxy/chain/ChainBuilder';
import { ChainBuildOutput, isNearRegionLabel } from '../../../main/ets/proxy/chain/ChainModel';
import { passesProtocolGate } from '../../../main/ets/proxy/chain/ChainValidator';
import { composeFallbackOrder, FallbackRow } from '../../../main/ets/proxy/chain/FallbackComposer';
import {
  isUsableChainInjection,
  ProxyManagerImpl
} from '../../../main/ets/proxy/core/ProxyManager';
import { computePoolSignature } from '../../../main/ets/proxy/core/ProxyRecoveryPolicy';
import {
  CandidateVerifyResult,
  DEFAULT_MOBILE_STICKY_POLICY,
  InitialPickResult,
  NodeHealthStats,
  NodeTopologyMeta,
  PoolTier,
  StickyHealthController,
  WarmReserveResult
} from '../../../main/ets/proxy/chain/StickyHealthController';

// ---------------------------------------------------------------- fixtures

function makeNode(name: string, type: string, server: string, port: number,
  airport: string, lines?: Array<string>): ProxyNode {
  const nodeLines: Array<string> = lines !== undefined ? lines : [
    '- name: ' + name,
    '  type: ' + type,
    '  server: ' + server,
    '  port: ' + port.toString(),
    '  uuid: 00000000-0000-4000-8000-000000000000',
    '  tls: true',
    '  reality-opts:',
    '    public-key: REDACTED-PUBLIC-KEY'
  ];
  const node: ProxyNode = {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: nodeLines,
    airport: airport,
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: true
  };
  return node;
}

function landingExit(server: string): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: true,
    name: 'exit',
    protocol: LandingProtocol.HTTP,
    server: server,
    port: 8080,
    username: 'muse',
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return landing;
}

function chainConfig(transitMode: TransitSelectionMode, pinned: string,
  bypass: boolean, landingServer: string): ChainAdvancedConfig {
  const cfg: ChainAdvancedConfig = {
    enabled: true,
    transitMode: transitMode,
    pinnedTransitNode: pinned,
    landing: landingExit(landingServer),
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 1800,
    fallbackPoolSize: 20,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: bypass
  };
  return cfg;
}

function defaultChainConfig(): ChainAdvancedConfig {
  return chainConfig(TransitSelectionMode.AUTO_FALLBACK_POOL, '', true, 'exit.example.test');
}

function makeData(proxies: Array<ProxyNode>, groups: Array<ProxyGroup>,
  ruleProviders: Array<string>, rules: Array<string>): ParsedSubscriptionData {
  const data: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: ruleProviders,
    rules: rules
  };
  return data;
}

function makeBuildInput(data: ParsedSubscriptionData, mode: ProxyMode,
  chain: ChainConfigInjection | undefined): BuildConfigInput {
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'test-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: data,
    groupSelections: new Map<string, string>(),
    mode: mode,
    chainInjection: chain,
    preferUsOrder: true
  };
  return input;
}

function injectionOf(pool: ChainBuildOutput): ChainConfigInjection {
  const injection: ChainConfigInjection = {
    enabled: true,
    extraProxiesYaml: pool.extraProxiesYaml,
    extraGroupsYaml: pool.extraGroupsYaml,
    primaryExitGroupName: pool.primaryExitGroupName,
    airportBypassDomains: pool.airportBypassDomains,
    rejectOverseasQuic: true
  };
  return injection;
}

/** Rule lines (`  - "..."`) under `rules:` in emission order. */
function ruleLinesOf(yaml: string): Array<string> {
  const lines: Array<string> = yaml.split('\n');
  const out: Array<string> = [];
  let inside: boolean = false;
  for (let i = 0; i < lines.length; i++) {
    const t: string = lines[i].trim();
    if (t === 'rules:') {
      inside = true;
      continue;
    }
    if (inside && t.startsWith('- ')) {
      out.push(t);
    }
  }
  return out;
}

function indexOfRule(rules: Array<string>, needle: string): number {
  for (let i = 0; i < rules.length; i++) {
    if (rules[i].indexOf(needle) >= 0) {
      return i;
    }
  }
  return -1;
}

function stripQuotes(value: string): string {
  let v: string = value.trim();
  if (v.startsWith('"') && v.endsWith('"') && v.length >= 2) {
    v = v.substring(1, v.length - 1);
    v = v.replace(/\\"/g, '"').replace(/\\\\/g, '\\');
  }
  return v;
}

/** Member list of a named generated group (inline or block list form). */
function groupMembersOf(yaml: string, name: string): Array<string> {
  const lines: Array<string> = yaml.split('\n');
  let start: number = -1;
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].trim() === '- name: "' + name + '"') {
      start = i;
      break;
    }
  }
  const out: Array<string> = [];
  if (start < 0) {
    return out;
  }
  let inProxies: boolean = false;
  for (let i = start + 1; i < lines.length; i++) {
    const t: string = lines[i].trim();
    if (t.startsWith('- name:')) {
      break;
    }
    if (t.startsWith('proxies:')) {
      const body: string = t.substring('proxies:'.length).trim();
      if (body.startsWith('[')) {
        const open: number = body.indexOf('[');
        const close: number = body.lastIndexOf(']');
        const inner: string = close > open ? body.substring(open + 1, close) : '';
        const parts: Array<string> = inner.split(',');
        for (let k = 0; k < parts.length; k++) {
          const member: string = stripQuotes(parts[k]);
          if (member.length > 0) {
            out.push(member);
          }
        }
        return out;
      }
      inProxies = true;
      continue;
    }
    if (inProxies) {
      if (t.startsWith('- ')) {
        out.push(stripQuotes(t.substring(2)));
      } else if (t.length > 0) {
        break;
      }
    }
  }
  return out;
}

function nearMeta(name: string, host: string, provider: string): NodeTopologyMeta {
  const meta: NodeTopologyMeta = {
    name: name,
    frontName: name,
    frontHost: host,
    provider: provider,
    tier: PoolTier.NEAR
  };
  return meta;
}

function farMeta(name: string, host: string, provider: string): NodeTopologyMeta {
  const meta: NodeTopologyMeta = {
    name: name,
    frontName: name,
    frontHost: host,
    provider: provider,
    tier: PoolTier.FAR
  };
  return meta;
}

function composerRow(name: string, server: string, port: number, country: string,
  isNear: boolean, health: number, airport: string): FallbackRow {
  const row: FallbackRow = {
    name: name,
    server: server,
    port: port,
    country: country,
    isNear: isNear,
    isTrojan: false,
    healthScore: health,
    degraded: false,
    airport: airport
  };
  return row;
}

function controllerAt(seconds: number): StickyHealthController {
  const clockFn = (): number => seconds;
  return new StickyHealthController(clockFn);
}

// ------------------------------------------------------------------ suites

export default function auditWave1ProxyTest() {
  describe('auditP0Proxy1BypassValidation', () => {
    it('rejectsSingleLabelAndProtectedParentSuffixes', 0, () => {
      expect(isValidBypassHost('ai')).assertFalse();
      expect(isValidBypassHost('com')).assertFalse();
      expect(isValidBypassHost('localhost')).assertFalse();
      expect(isValidBypassHost('muse.ai')).assertFalse();
      expect(isValidBypassHost('google.com')).assertFalse();
      expect(isValidBypassHost('cloudflare.com')).assertFalse();
      expect(isValidBypassHost('')).assertFalse();
      expect(isValidBypassHost('-bad.example.com')).assertFalse();
      expect(isValidBypassHost('bad_host.example.com')).assertFalse();
      // Valid transit hosts / IP literals survive.
      expect(isValidBypassHost('hk1.example.com')).assertTrue();
      expect(isValidBypassHost('203.0.113.7')).assertTrue();
      expect(isValidBypassHost('2001:db8::1')).assertTrue();
    });

    it('collectsBypassOnlyFromEmittedValidPairs', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'ai', 443, '机场A'),
        makeNode('JP 01', 'vless', 'hk1.example.com', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, defaultChainConfig(), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(2);
      expect(out.airportBypassDomains.indexOf('ai')).assertEqual(-1);
      expect(out.airportBypassDomains.indexOf('hk1.example.com')).assertLarger(-1);
      // Explicit opt-out emits zero bypass domains.
      const noBypass = buildChainedPool(candidates,
        chainConfig(TransitSelectionMode.AUTO_FALLBACK_POOL, '', false, 'exit.example.test'),
        'secret', new Map<string, number>(), new Set<string>(), '');
      expect(noBypass.airportBypassDomains.length).assertEqual(0);
    });

    it('emitsExactDomainAndPinsMuseAboveBypass', 0, () => {
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: ['- name: transit-node\n  type: vless'],
        extraGroupsYaml: [
          '- name: "Muse · 链式出口"',
          '  type: select',
          '  proxies: ["自动容灾优选"]'
        ],
        primaryExitGroupName: 'Muse · 链式出口',
        airportBypassDomains: ['hk1.example.com'],
        rejectOverseasQuic: true
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData([makeNode('US 01', 'vless', 'us1.example.com', 443, 'A')],
          [], [], []), ProxyMode.CHAINED, injection));
      // Exact DOMAIN rule, NEVER DOMAIN-SUFFIX (a suffix for `ai`/`com`
      // would hand protected domains a DIRECT real-IP route).
      expect(yaml.indexOf('DOMAIN,hk1.example.com,DIRECT')).assertLarger(-1);
      expect(yaml.indexOf('DOMAIN-SUFFIX,hk1.example.com')).assertEqual(-1);
      const rules: Array<string> = ruleLinesOf(yaml);
      const museIdx: number = indexOfRule(rules, 'DOMAIN-SUFFIX,muse.ai');
      const bypassIdx: number = indexOfRule(rules, 'DOMAIN,hk1.example.com');
      const lanIdx: number = indexOfRule(rules, '192.168.0.0/16');
      expect(museIdx).assertLarger(-1);
      expect(bypassIdx).assertLarger(-1);
      expect(lanIdx).assertLarger(-1);
      expect(lanIdx < bypassIdx).assertTrue();
      expect(museIdx < bypassIdx).assertTrue();
    });

    it('skipsTheWholeBypassBlockWhenDisabled', 0, () => {
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: ['- name: transit-node\n  type: vless'],
        extraGroupsYaml: [
          '- name: "Muse · 链式出口"',
          '  type: select',
          '  proxies: ["自动容灾优选"]'
        ],
        primaryExitGroupName: 'Muse · 链式出口',
        airportBypassDomains: ['hk1.example.com'],
        rejectOverseasQuic: true,
        bypassAirportDomains: false
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData([makeNode('US 01', 'vless', 'us1.example.com', 443, 'A')],
          [], [], []), ProxyMode.CHAINED, injection));
      expect(yaml.indexOf('hk1.example.com')).assertEqual(-1);
    });
  });

  describe('auditP0Proxy2ChainValidation', () => {
    it('prunesDuplicatePairsOnceAndRevalidatesClean', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A'),
        makeNode('US 01', 'vless', 'us2.example.com', 443, '机场A')
      ];
      const out = buildChainedPool(candidates, defaultChainConfig(), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      // Identical structured names -> duplicate_name -> ONE pair pruned.
      expect(out.pairs.length).assertEqual(1);
      expect(out.validationIssues.length).assertEqual(0);
      expect(out.extraProxiesYaml.length > 0).assertTrue();
    });

    it('prunesProtocolGateFailuresToAnEmptyFailClosedPool', 0, () => {
      const lines: Array<string> = [
        '- name: SS 01',
        '  type: ss',
        '  server: ss1.example.com',
        '  port: 443',
        '  cipher: aes-128-gcm',
        '  password: redacted'
      ];
      const candidates: Array<ProxyNode> = [
        makeNode('SS 01', 'ss', 'ss1.example.com', 443, '机场A', lines)
      ];
      const out = buildChainedPool(candidates, defaultChainConfig(), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(0);
      expect(out.extraProxiesYaml.length).assertEqual(0);
      // The empty pool fails closed (ProxyManager refuses the injection).
      expect(isUsableChainInjection(injectionOf(out))).assertFalse();
    });

    it('validationErrorsMakeTheInjectionUnusable', 0, () => {
      const invalidLanding = buildChainedPool(
        [makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A')],
        chainConfig(TransitSelectionMode.AUTO_FALLBACK_POOL, '', true, ''),
        'secret', new Map<string, number>(), new Set<string>(), '');
      expect(invalidLanding.validationIssues.length > 0).assertTrue();
      const injection = injectionOf(invalidLanding);
      const errors: Array<string> = [];
      for (let i = 0; i < invalidLanding.validationIssues.length; i++) {
        errors.push(invalidLanding.validationIssues[i].code);
      }
      injection.validationErrors = errors;
      expect(isUsableChainInjection(injection)).assertFalse();
      // A clean injection stays usable.
      expect(isUsableChainInjection(injectionOf(buildChainedPool(
        [makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A')],
        defaultChainConfig(), 'secret', new Map<string, number>(), new Set<string>(), ''))))
        .assertTrue();
    });
  });

  describe('auditP0App5BuiltinNames', () => {
    it('dropsBuiltinNamedNodesFromTheMergedPool', 0, () => {
      const direct = makeNode('DIRECT', 'vless', 'd.example.com', 443, 'A');
      const reject = makeNode(' reject ', 'vless', 'r.example.com', 443, 'A');
      const real = makeNode('NodeA', 'vless', 'a.example.com', 443, 'A');
      const group: ProxyGroup = {
        name: 'Pool',
        type: 'select',
        members: ['DIRECT', ' reject ', 'NodeA'],
        now: ''
      };
      const input: PooledSubscriptionInput = {
        subscriptionName: 'A',
        data: makeData([direct, reject, real], [group], [], [])
      };
      const merged: ParsedSubscriptionData = mergeSubscriptionPools([input]);
      expect(merged.proxies.length).assertEqual(1);
      expect(merged.proxies[0].name).assertEqual('NodeA');
      expect(merged.groups.length).assertEqual(1);
      expect(merged.groups[0].members.length).assertEqual(1);
      expect(merged.groups[0].members[0]).assertEqual('NodeA');
    });

    it('refusesBuiltinNamesAtTheManagerSurface', 0, async () => {
      const manager = new ProxyManagerImpl(null);
      expect(await manager.selectNode('', 'DIRECT')).assertFalse();
      expect(await manager.selectNode('', 'GLOBAL')).assertFalse();
      expect(await manager.pingNode('REJECT')).assertEqual(-1);
      expect(await manager.pingNode('COMPATIBLE')).assertEqual(-1);
      expect(await manager.probeDelay('PASS')).assertEqual(-1);
    });
  });

  describe('auditP1Proxy1NearLabels', () => {
    it('recognisesAirportSuffixesAndIataCodes', 0, () => {
      expect(isNearRegionLabel('HK01')).assertTrue();
      expect(isNearRegionLabel('JP01')).assertTrue();
      expect(isNearRegionLabel('SG01')).assertTrue();
      expect(isNearRegionLabel('TW01')).assertTrue();
      expect(isNearRegionLabel('KR01')).assertTrue();
      expect(isNearRegionLabel('JP2')).assertTrue();
      expect(isNearRegionLabel('HK_03')).assertTrue();
      expect(isNearRegionLabel('SGP')).assertTrue();
      expect(isNearRegionLabel('HKG')).assertTrue();
      expect(isNearRegionLabel('NRT')).assertTrue();
    });

    it('doesNotMatchWordsContainingTheLetters', 0, () => {
      expect(isNearRegionLabel('UK')).assertFalse();
      expect(isNearRegionLabel('US')).assertFalse();
      expect(isNearRegionLabel('RUS')).assertFalse();
      expect(isNearRegionLabel('shop')).assertFalse();
      expect(isNearRegionLabel('skip')).assertFalse();
    });
  });

  describe('auditP1Proxy2RegionFilter', () => {
    it('hongKongSurvivesDefaultFilter', 0, () => {
      expect(DEFAULT_BLOCKED_REGIONS.indexOf('HK')).assertEqual(-1);
      expect(defaultFilterConfig().blockedRegions.indexOf('HK')).assertEqual(-1);
      const node = makeNode('🇭🇰 香港 01', 'vless', 'hk1.example.com', 443, 'A');
      const report: StaticFilterReport =
        applyStaticFilters([node], defaultFilterConfig());
      expect(report.kept.length).assertEqual(1);
      expect(report.kept[0].regionCode).assertEqual('HK');
      expect(report.kept[0].regionTier === RegionTier.BLOCKED).assertFalse();
    });

    it('shortEnglishWordsNoLongerMisclassify', 0, () => {
      const node = makeNode('No.1 Premium', 'vless', 'n1.example.com', 443, 'A');
      const report: StaticFilterReport =
        applyStaticFilters([node], defaultFilterConfig());
      expect(report.kept.length).assertEqual(1);
      expect(report.kept[0].regionCode).assertEqual('OTHER');
      // Uppercase ISO tokens still classify.
      const norway = makeNode('NO 01', 'vless', 'no1.example.com', 443, 'A');
      const report2: StaticFilterReport =
        applyStaticFilters([norway], defaultFilterConfig());
      expect(report2.kept[0].regionCode).assertEqual('NO');
    });
  });

  describe('auditP1Proxy3SingleNodeTransit', () => {
    it('pinsTheRequestedTransitAsTheOnlyPair', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A'),
        makeNode('JP 01', 'vless', 'jp1.example.com', 443, '机场B'),
        makeNode('SG 01', 'vless', 'sg1.example.com', 443, '机场C')
      ];
      const cfg = chainConfig(TransitSelectionMode.SINGLE_NODE, 'JP 01', true,
        'exit.example.test');
      const out = buildChainedPool(candidates, cfg, 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(1);
      expect(out.pairs[0].transitName).assertEqual('前置 | 机场B | JP 01');
      // The landing role is the user-configured `landing.name` ('exit' here),
      // never a hardcoded personal brand.
      expect(out.fallbackMembers[0]).assertEqual('exit | 机场B | JP 01');
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('failsClosedWhenThePinnedTransitIsMissing', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A')
      ];
      const cfg = chainConfig(TransitSelectionMode.SINGLE_NODE, '不存在节点', true,
        'exit.example.test');
      const out = buildChainedPool(candidates, cfg, 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(0);
      expect(out.extraProxiesYaml.length).assertEqual(0);
      let found: boolean = false;
      for (let i = 0; i < out.validationIssues.length; i++) {
        if (out.validationIssues[i].code === 'pinned_transit_missing' &&
          out.validationIssues[i].severity === 'error') {
          found = true;
        }
      }
      expect(found).assertTrue();
    });
  });

  describe('auditP1Proxy6ChainOnlyHostPolicy', () => {
    it('verifyCandidateNeverPoisonsTheSharedHostEwma', 0, async () => {
      const controller = controllerAt(1000000);
      controller.setTopology([nearMeta('c1', 'shared-host', 'p1')], []);
      const probe = (name: string, url: string, timeoutMs: number): Promise<number> =>
        Promise.resolve(-1);
      const result: CandidateVerifyResult = await controller.verifyCandidate('c1', probe);
      expect(result.ok).assertFalse();
      const stats: NodeHealthStats | null = controller.computeStats('c1');
      expect(stats !== null).assertTrue();
      if (stats !== null) {
        expect(stats.ewmaFail > 0).assertTrue();
        expect(stats.hostEwmaFail).assertEqual(0);
      }
    });

    it('warmReserveProbesNeverPoisonTheSharedHostEwma', 0, async () => {
      const controller = controllerAt(1000000);
      controller.setTopology([
        nearMeta('active', 'h0', 'p0'),
        nearMeta('n1', 'shared-host', 'p1')
      ], []);
      controller.observeActive('active', PoolTier.NEAR);
      const probe = (name: string, url: string, timeoutMs: number): Promise<number> =>
        Promise.resolve(-1);
      const rows: Array<WarmReserveResult> = await controller.tickWarmReserveBatch(probe, 1);
      expect(rows.length).assertEqual(1);
      const stats: NodeHealthStats | null = controller.computeStats(rows[0].nodeName);
      if (stats !== null) {
        expect(stats.hostEwmaFail).assertEqual(0);
      }
    });
  });

  describe('auditP1Proxy7PoolSignature', () => {
    it('credentialRotationChangesTheSignature', 0, () => {
      const base = makeNode('US 01', 'vless', 'us1.example.com', 443, 'A', [
        '- name: US 01',
        '  type: vless',
        '  server: us1.example.com',
        '  port: 443',
        '  uuid: 11111111-1111-4111-8111-111111111111',
        '  tls: true'
      ]);
      const rotated = makeNode('US 01', 'vless', 'us1.example.com', 443, 'A', [
        '- name: US 01',
        '  type: vless',
        '  server: us1.example.com',
        '  port: 443',
        '  uuid: 22222222-2222-4222-8222-222222222222',
        '  tls: true'
      ]);
      const same = makeNode('US 01', 'vless', 'us1.example.com', 443, 'A', base.lines);
      const baseSig: string = computePoolSignature([base]);
      expect(computePoolSignature([same])).assertEqual(baseSig);
      expect(computePoolSignature([rotated]) === baseSig).assertFalse();
    });
  });

  describe('auditP1Proxy8NoPlainExitMember', () => {
    it('chainedExitOnlyListsChainPools', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'vless', 'us1.example.com', 443, '机场A'),
        makeNode('JP 01', 'vless', 'jp1.example.com', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, defaultChainConfig(), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const input: BuildConfigInput = makeBuildInput(
        makeData(candidates, [], [], []), ProxyMode.CHAINED, injectionOf(out));
      // A stale persisted plain-node selection must be ignored.
      input.groupSelections.set('Muse · 链式出口', 'US 01');
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      const members: Array<string> = groupMembersOf(yaml, 'Muse · 链式出口');
      expect(members.length).assertEqual(3);
      expect(members[0]).assertEqual('自动容灾优选');
      expect(members.indexOf('Muse · 自动选择')).assertEqual(-1);
      expect(members.indexOf('US 01')).assertEqual(-1);
    });
  });

  describe('auditP2Proxy2ComposerCaps', () => {
    it('passFourRespectsTheConfiguredPerHostCap', 0, () => {
      const rows: Array<FallbackRow> = [
        composerRow('near-1', 'shared.example.com', 5001, 'JP', true, 100, 'A'),
        composerRow('near-2', 'shared.example.com', 5002, 'TW', true, 110, 'A'),
        composerRow('far-1', 'shared.example.com', 5003, 'US', false, 120, 'A')
      ];
      const picked = composeFallbackOrder(rows, 20, 2, '');
      const shared = picked.filter((r: FallbackRow): boolean =>
        r.server === 'shared.example.com');
      // Configured cap 2 applies to Pass 3 AND Pass 4 (the old Pass 4 used
      // the healthy default 4 and admitted a third slot).
      expect(shared.length).assertEqual(2);
    });
  });

  describe('auditP2Proxy4UsWordBoundary', () => {
    it('russiaAndAustraliaAreNotReorderedAsUs', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('Russia 01', 'vless', 'ru1.example.com', 443, 'A'),
        makeNode('Australia 01', 'vless', 'au1.example.com', 443, 'A'),
        makeNode('US 01', 'vless', 'us1.example.com', 443, 'A'),
        makeNode('JP 01', 'vless', 'jp1.example.com', 443, 'A')
      ];
      const out = buildChainedPool(nodes, defaultChainConfig(), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData(nodes, [], [], []), ProxyMode.CHAINED, injectionOf(out)));
      const autoMembers: Array<string> = groupMembersOf(yaml, 'Muse · 自动选择');
      expect(autoMembers.length).assertEqual(4);
      expect(autoMembers[0]).assertEqual('US 01');
      expect(autoMembers.indexOf('Russia 01') > 0).assertTrue();
      expect(autoMembers.indexOf('Australia 01') > 0).assertTrue();
    });
  });

  describe('auditP2Proxy9JunkFallback', () => {
    it('allJunkFallbackKeepsOnlyUsableEntries', 0, () => {
      const emptyServer = makeNode('剩余流量：1TB', 'vless', '', 443, 'A');
      const zeroPort = makeNode('套餐到期', 'vless', 'x.example.com', 0, 'A');
      expect(filterRealProxyNodes([emptyServer, zeroPort]).length).assertEqual(0);
      const usable = makeNode('剩余流量：1TB', 'vless', 'x.example.com', 443, 'A');
      expect(filterRealProxyNodes([usable]).length).assertEqual(1);
    });
  });

  describe('auditP2Proxy10BlockScalarNames', () => {
    it('consumesBlockScalarNameContinuations', 0, () => {
      const lines: Array<string> = [
        '- name: |',
        '    Multi',
        '    Line Name',
        '  type: vless',
        '  server: a.example.com',
        '  port: 443'
      ];
      const out: Array<string> = sanitizeTransitLinesForMobile(lines, 'Renamed');
      expect(out.indexOf('- name: "Renamed"')).assertLarger(-1);
      expect(out.indexOf('    Multi')).assertEqual(-1);
      expect(out.indexOf('    Line Name')).assertEqual(-1);
      expect(out.indexOf('  type: vless')).assertLarger(-1);
    });
  });

  describe('auditP2Proxy11MatchAndPass', () => {
    it('dropsSubscriptionMatchAndPassAndGuaranteesMatch', 0, () => {
      const data = makeData([makeNode('US 01', 'vless', 'us1.example.com', 443, 'A')],
        [], [], [
          'MATCH,AI',
          'DOMAIN-SUFFIX,pass.example.com,PASS',
          'DOMAIN-SUFFIX,keep.example.com,Muse · 出口'
        ]);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(data, ProxyMode.STANDARD, undefined));
      expect(yaml.indexOf('MATCH,AI')).assertEqual(-1);
      expect(yaml.indexOf(',PASS"')).assertEqual(-1);
      expect(yaml.indexOf('DOMAIN-SUFFIX,keep.example.com,Muse · 出口')).assertLarger(-1);
      expect(yaml.indexOf('MATCH,Muse · 出口"')).assertLarger(-1);
      let matches: number = 0;
      const rules: Array<string> = ruleLinesOf(yaml);
      for (let i = 0; i < rules.length; i++) {
        if (rules[i].indexOf('MATCH,') >= 0) {
          matches++;
        }
      }
      expect(matches).assertEqual(1);
    });
  });

  describe('auditP2Proxy12RemoteProviders', () => {
    it('dropsHttpProvidersAndTheirRuleSetRules', 0, () => {
      const providers: Array<string> = [
        'remote-prov:',
        '  type: http',
        '  behavior: domain',
        '  url: http://rules.example.com/set.yaml',
        'local-prov:',
        '  type: file',
        '  behavior: domain',
        '  path: ./rules/local.yaml'
      ];
      const data = makeData([makeNode('US 01', 'vless', 'us1.example.com', 443, 'A')],
        [], providers, [
          'RULE-SET,remote-prov,Muse · 出口',
          'RULE-SET,local-prov,Muse · 出口'
        ]);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(data, ProxyMode.STANDARD, undefined));
      expect(yaml.indexOf('remote-prov')).assertEqual(-1);
      expect(yaml.indexOf('local-prov')).assertLarger(-1);
      expect(yaml.indexOf('RULE-SET,remote-prov')).assertEqual(-1);
      expect(yaml.indexOf('RULE-SET,local-prov')).assertLarger(-1);
      expect(yaml.indexOf('type: http')).assertEqual(-1);
    });
  });

  describe('auditP2Proxy15TinyNearPoolStage', () => {
    it('aSingleHealthyNearNodeExitsReserveProbing', 0, () => {
      const controller = controllerAt(1000000);
      controller.setTopology([nearMeta('n1', 'h1', 'p1')], [farMeta('us', 'h2', 'p2')]);
      controller.recordProbe('n1', 100);
      controller.recordProbe('n1', 110);
      // min(3, nearPool.length) => 1 confirmed node is enough.
      expect(controller.updateStage()).assertEqual('near-only');
    });
  });

  describe('auditP2Proxy16TopologyActivePrune', () => {
    it('clearsAnActiveNodeThatLeftTheTopology', 0, () => {
      const controller = controllerAt(1000000);
      controller.setTopology([nearMeta('a', 'h1', 'p1')], []);
      controller.observeActive('a', PoolTier.NEAR);
      expect(controller.getActiveNode()).assertEqual('a');
      controller.setTopology([nearMeta('b', 'h2', 'p2')], []);
      expect(controller.getActiveNode()).assertEqual('');
      expect(controller.getActiveTier() === null).assertTrue();
    });
  });

  describe('auditP2Proxy17SecondaryNearWave', () => {
    it('usesTheSecondaryUrlBeforeFallingBackToFar', 0, async () => {
      const controller = controllerAt(1000000);
      controller.setTopology([
        nearMeta('jp', 'h1', 'p1'),
        nearMeta('hk', 'h2', 'p2'),
        nearMeta('sg', 'h3', 'p3')
      ], [farMeta('us', 'h4', 'p4')]);
      const probed: Array<string> = [];
      const primary: string = DEFAULT_MOBILE_STICKY_POLICY.primaryUrl;
      const probe = (name: string, url: string, timeoutMs: number): Promise<number> => {
        probed.push(name);
        if (name === 'us') {
          return Promise.resolve(60);
        }
        return Promise.resolve(url === primary ? -1 : 150);
      };
      const result: InitialPickResult =
        await controller.selectInitialBestFast(probe, 4, 2, 20, 200);
      expect(result.selected !== null).assertTrue();
      expect(result.tier === PoolTier.NEAR).assertTrue();
      // The FAR emergency backup was never touched.
      expect(probed.indexOf('us')).assertEqual(-1);
    });
  });

  describe('auditP2Proxy24VlessTcpTlsGate', () => {
    it('acceptsVlessTcpTlsAndRejectsPlainVless', 0, () => {
      expect(passesProtocolGate([
        '- name: a', '  type: vless', '  server: a.example.com', '  port: 443',
        '  tls: true'
      ])).assertTrue();
      expect(passesProtocolGate([
        '- name: a', '  type: vless', '  server: a.example.com', '  port: 443',
        '  network: tcp', '  tls: true'
      ])).assertTrue();
      expect(passesProtocolGate([
        '- name: a', '  type: vless', '  server: a.example.com', '  port: 443',
        '  tls: false'
      ])).assertFalse();
    });
  });

  describe('auditP1App10ProviderUrlValidation', () => {
    it('rejectsLoopbackAndPrivateProviderUrls', 0, () => {
      expect(isAllowedProviderUrl('https://sub.example.com/a.yaml')).assertTrue();
      expect(isAllowedProviderUrl('http://sub.example.com/a.yaml')).assertTrue();
      expect(isAllowedProviderUrl('ftp://sub.example.com/a.yaml')).assertFalse();
      expect(isAllowedProviderUrl('http://127.0.0.1:8080/a')).assertFalse();
      expect(isAllowedProviderUrl('http://localhost/a')).assertFalse();
      expect(isAllowedProviderUrl('http://[::1]/a')).assertFalse();
      expect(isAllowedProviderUrl('http://10.1.2.3/a')).assertFalse();
      expect(isAllowedProviderUrl('http://172.16.0.1/a')).assertFalse();
      expect(isAllowedProviderUrl('http://192.168.1.1/a')).assertFalse();
      expect(isAllowedProviderUrl('http://169.254.1.1/a')).assertFalse();
    });
  });
}
