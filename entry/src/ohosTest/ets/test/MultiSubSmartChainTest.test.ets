/**
 * MultiSubSmartChainTest.test.ets — multi-subscription redundant pool,
 * automatic junk-node filtering, and concurrent auto-probe/select.
 *
 * Covers:
 *  - mergeSubscriptionPools: 3 subscriptions merged, airport tags preserved,
 *    duplicate node names disambiguated in BOTH node.name and node.lines,
 *    groups merged with remapped members + dangling refs dropped;
 *  - isInfoOrJunkNode / filterRealProxyNodes: banner keywords (剩余流量 /
 *    套餐到期 / 官网 …), loopback/placeholder servers, invalid ports, and
 *    the keep-everything safety fallback;
 *  - resolveTransitNameForChain: `Webshare | …` and `落地 | …` -> `前置 | …`;
 *  - ChainValidator.yamlScalar: `q()`-escaped double-quoted scalars (`\"`,
 *    `\\`, `\n`, `\r`, `\t`) and single-quoted `''` decode correctly, so a
 *    quote/backslash in a node name never raises a false dangling-ref issue;
 *  - ChainBuilder + ConfigBuilder: junk excluded from the chained pool,
 *    candidates spread across ALL airports, uniform 2-space YAML output;
 *  - bounded concurrent auto-select: CONCURRENCY respected, lowest positive
 *    latency wins, failures ignored, region/airport prioritisation;
 *  - secret-safe logging: redactUrlSecrets strips userinfo, query values and
 *    >=16-char path tokens while preserving host + safe text;
 *  - subscriptionDue edge cases (never-fetched, custom and default intervals);
 *  - filter defaults: an empty ispFilter keeps untagged nodes, and the legacy
 *    persisted 'any' / 'all' placeholders heal to "no ISP restriction";
 *  - batch summary: all-success, partial failure with names, cache fallback
 *    (ok:true + error) counted as failed, and the empty-input zero summary;
 *  - partially empty subscription inputs never erase the merged pool;
 *  - ProxySettingsStore memoization: repeated loadAll() is an O(1) cache hit
 *    with zero preference reads, forceReload bypasses it, every save*() keeps
 *    the cached snapshot in lock-step, and a save through a SIBLING store
 *    (AppCoordinator vs ProxyManager) invalidates this store's snapshot;
 *  - chained landing UDP policy: SOCKS5/VLESS/Trojan landing blocks emit
 *    `udp: false` (TCP-only 2-hop exit), the verified HTTP shape stays
 *    untouched, and no emitted proxy ever enables UDP;
 *  - large-pool determinism: 180 nodes across 3 airports mint 360 unique
 *    names with byte-identical YAML across runs (mint-cache parity).
 *
 * NO real subscription URLs, airports, hosts or credentials appear here —
 * every fixture uses reserved `.test` hostnames and fictional names.
 */

import { describe, it, expect } from '@ohos/hypium';
import { IPreferencesStore, ISecureVault } from '../../../main/ets/contracts/CoreContracts';
import {
  ChainAdvancedConfig,
  LandingExitConfig,
  LandingProtocol,
  NodeFilterConfig,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyTraffic,
  RegionTier,
  TransitSelectionMode
} from '../../../main/ets/contracts/ProxyContracts';
import { ProxySettingsStore } from '../../../main/ets/proxy/core/ProxySettings';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import {
  BatchRefreshSummary,
  DEFAULT_REFRESH_CONCURRENCY,
  mergeSubscriptionPools,
  PooledSubscriptionInput,
  redactUrlSecrets,
  Subscriptions,
  SubscriptionOpResult,
  summarizeBatchResults
} from '../../../main/ets/proxy/subscription/Subscriptions';
import { subscriptionDue } from '../../../main/ets/proxy/subscription/SubscriptionUpdater';
import {
  applyStaticFilters,
  defaultFilterConfig,
  REASON_ISP,
  StaticFilterReport
} from '../../../main/ets/proxy/filter/FilterEngine';
import {
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  filterRealProxyNodes,
  isInfoOrJunkNode,
  isInfoOrJunkText,
  q
} from '../../../main/ets/proxy/config/ConfigBuilder';
import {
  buildChainedPool,
  buildLandingProxyLines,
  resolveTransitNameForChain
} from '../../../main/ets/proxy/chain/ChainBuilder';
import {
  ChainBuildOutput,
  ChainPair,
  decodeYamlUnicodeEscapes,
  isNearRegionLabel,
  parseStructuredName,
  resolveSourceNodeIdentity,
  SourceNodeIdentity,
  StructuredNodeName
} from '../../../main/ets/proxy/chain/ChainModel';
import {
  composeFallbackOrder,
  FallbackRow,
  POOL_SCORE_DEAD,
  POOL_SCORE_UNPROBED,
  scoreTransitForPool
} from '../../../main/ets/proxy/chain/FallbackComposer';
import { ISSUE_DUPLICATE_NAME, validateChainPool, yamlScalar } from '../../../main/ets/proxy/chain/ChainValidator';
import {
  autoSelectRegionRank,
  NodeProbeOutcome,
  pickFastestProbe,
  prioritizeAutoSelectNodes,
  probeConcurrently,
  ProxyManagerImpl,
  shouldReplenishChainedPool,
  trafficAfterProbe
} from '../../../main/ets/proxy/core/ProxyManager';
import { PROBE_TIMEOUT_MS as SCREENING_PROBE_TIMEOUT_MS } from '../../../main/ets/proxy/filter/ScreeningPipeline';
import { DEFAULT_MOBILE_STICKY_POLICY } from '../../../main/ets/proxy/chain/StickyHealthController';

// ---------------------------------------------------------------- fixtures

function makeNode(name: string, server: string, port: number, airport: string): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: server,
    port: port,
    lines: [
      '- name: ' + name,
      '  type: vless',
      '  server: ' + server,
      '  port: ' + port.toString(),
      '  uuid: 00000000-0000-4000-8000-000000000000',
      '  tls: true',
      '  reality-opts:',
      '    public-key: REDACTED-PUBLIC-KEY'
    ],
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

/** Typed FallbackRow fixture for the near-only composer tests. */
function composerRow(name: string, server: string, port: number, country: string,
  isNear: boolean, isTrojan: boolean, health: number, degraded: boolean,
  airport: string): FallbackRow {
  const row: FallbackRow = {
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
  return row;
}

function makeGroup(name: string, type: string, members: Array<string>): ProxyGroup {
  const group: ProxyGroup = {
    name: name,
    type: type,
    members: members,
    now: ''
  };
  return group;
}

function makeData(proxies: Array<ProxyNode>, groups: Array<ProxyGroup>): ParsedSubscriptionData {
  const data: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: [],
    rules: []
  };
  return data;
}

function makePoolInput(subscriptionName: string,
  data: ParsedSubscriptionData): PooledSubscriptionInput {
  const input: PooledSubscriptionInput = {
    subscriptionName: subscriptionName,
    data: data
  };
  return input;
}

/** Clone the shipped default filter and override only the ISP field. */
function filterConfigWithIsp(value: string): NodeFilterConfig {
  const config: NodeFilterConfig = defaultFilterConfig();
  config.ispFilter = value;
  return config;
}

/** A subscription batch outcome that updated successfully. */
function okOutcome(): SubscriptionOpResult {
  const result: SubscriptionOpResult = { ok: true };
  return result;
}

/** A hard failure (fetch/parse error, nothing updated). */
function failedOutcome(error: string): SubscriptionOpResult {
  const result: SubscriptionOpResult = { ok: false, error: error };
  return result;
}

/** Cache fallback: ok + error means "previous cache kept", i.e. NOT updated. */
function cacheFallbackOutcome(): SubscriptionOpResult {
  const result: SubscriptionOpResult = {
    ok: true,
    error: 'fetch failed, using local cache (HTTP 500)'
  };
  return result;
}

function landingExit(): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: true,
    name: 'exit',
    protocol: LandingProtocol.HTTP,
    server: 'exit.example.test',
    port: 8080,
    username: 'muse',
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  return landing;
}

/** Landing fixture for any protocol (UDP-flag + dialer-shape assertions). */
function landingWithProtocol(protocol: LandingProtocol, sni: string,
  skipCertVerify: boolean): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: true,
    name: 'exit',
    protocol: protocol,
    server: 'exit.example.test',
    port: 8080,
    username: 'muse',
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: sni,
    skipCertVerify: skipCertVerify
  };
  return landing;
}

/**
 * In-memory IPreferencesStore that counts reads/writes, so the loadAll()
 * memoization contract (repeat load = zero preference reads) is observable.
 */
class CountingPrefs implements IPreferencesStore {
  strings: Map<string, string> = new Map<string, string>();
  numbers: Map<string, number> = new Map<string, number>();
  booleans: Map<string, boolean> = new Map<string, boolean>();
  reads: number = 0;
  writes: number = 0;

  init(context: Object): Promise<void> {
    return Promise.resolve();
  }

  getString(key: string, fallback: string): string {
    this.reads++;
    return this.strings.has(key) ? this.strings.get(key)! : fallback;
  }

  putString(key: string, value: string): Promise<void> {
    this.writes++;
    this.strings.set(key, value);
    return Promise.resolve();
  }

  getNumber(key: string, fallback: number): number {
    this.reads++;
    return this.numbers.has(key) ? this.numbers.get(key)! : fallback;
  }

  putNumber(key: string, value: number): Promise<void> {
    this.writes++;
    this.numbers.set(key, value);
    return Promise.resolve();
  }

  getBoolean(key: string, fallback: boolean): boolean {
    this.reads++;
    return this.booleans.has(key) ? this.booleans.get(key)! : fallback;
  }

  putBoolean(key: string, value: boolean): Promise<void> {
    this.writes++;
    this.booleans.set(key, value);
    return Promise.resolve();
  }

  remove(key: string): Promise<void> {
    this.writes++;
    this.strings.delete(key);
    this.numbers.delete(key);
    this.booleans.delete(key);
    return Promise.resolve();
  }
}

/**
 * Reversible ISecureVault stub for the idle-tap manager tests: subscriptions
 * are stored through the vault, but no real subscription URL or secret is
 * involved (the fixture node is pasted YAML with a reserved `.test` host).
 */
class MemoryVault implements ISecureVault {
  init(): Promise<void> {
    return Promise.resolve();
  }

  encryptString(plainText: string): Promise<string> {
    return Promise.resolve('v1:' + plainText);
  }

  decryptString(cipherPayload: string): Promise<string> {
    return Promise.resolve(cipherPayload.startsWith('v1:')
      ? cipherPayload.substring('v1:'.length) : cipherPayload);
  }

  encryptBytes(plain: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(plain);
  }

  decryptBytes(cipher: Uint8Array): Promise<Uint8Array> {
    return Promise.resolve(cipher);
  }
}

/** One-node pasted subscription YAML (reserved `.test` host only). */
function nodeYaml(name: string, server: string): string {
  return 'proxies:\n' +
    '  - name: "' + name + '"\n' +
    '    type: vless\n' +
    '    server: ' + server + '\n' +
    '    port: 443\n' +
    '    uuid: 00000000-0000-4000-8000-000000000000\n' +
    '    tls: true\n';
}

/** Read a string preference with a deterministic '' fallback. */
function prefString(prefs: CountingPrefs, key: string): string {
  const value: string | undefined = prefs.strings.get(key);
  return value !== undefined ? value : '';
}

function chainConfigOf(poolSize: number, maxSlots: number): ChainAdvancedConfig {
  const cfg: ChainAdvancedConfig = {
    enabled: true,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landingExit(),
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 1800,
    fallbackPoolSize: poolSize,
    maxSlotsPerSharedHost: maxSlots,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return cfg;
}

/**
 * Wire a manager over `prefs`, add ONE pasted node ("JP 01") and load the
 * settings snapshot (what `enable()` does before the first config build).
 * No controller / kernel / network call is ever made by the IDLE tap path.
 */
async function managerWithOneNode(prefs: CountingPrefs, chainEnabled: boolean,
  mode: ProxyMode): Promise<ProxyManagerImpl> {
  if (chainEnabled) {
    prefs.strings.set('proxy.chain_advanced', JSON.stringify(chainConfigOf(60, 4)));
  }
  prefs.strings.set('proxy.mode', mode);
  const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
  manager.wireDependencies(prefs, new MemoryVault(), null);
  const subs: Subscriptions | null = manager.getSubscriptions();
  if (subs !== null) {
    await subs.addSubscriptionFromText(nodeYaml('JP 01', 'jp1.beta.test'), '机场B');
  }
  await manager.getAutomationConfig();
  return manager;
}

/**
 * 181 unique-host NEAR nodes spread across 4 airports — the iter31d
 * "60-slot pool, 30 dead, 121 unused" replenishment fixture. Every node has
 * its own host, so the shared-host caps never interfere with the assertion
 * that dead slots are evicted rather than shuffled around.
 */
function makeRefillPool(): Array<ProxyNode> {
  const candidates: Array<ProxyNode> = [];
  const airports: Array<string> = ['机场A', '机场B', '机场C', '机场D'];
  const perAirport: Array<number> = [46, 45, 45, 45];
  for (let a = 0; a < airports.length; a++) {
    for (let i = 0; i < perAirport[a]; i++) {
      const name: string = 'JP ' + airports[a] + '-' + i.toString();
      const server: string = 'r' + a.toString() + '-' + i.toString() + '.refill.test';
      candidates.push(makeNode(name, server, 443, airports[a]));
    }
  }
  return candidates;
}

function makeBuildInput(data: ParsedSubscriptionData, mode: ProxyMode,
  chain: ChainConfigInjection | undefined): BuildConfigInput {
  const selections: Map<string, string> = new Map<string, string>();
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'test-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: data,
    groupSelections: selections,
    mode: mode,
    chainInjection: chain,
    preferUsOrder: true
  };
  return input;
}

/** Unique-name check helper (ArkTS-safe Set construction). */
function uniqueCount(names: Array<string>): number {
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < names.length; i++) {
    seen.add(names[i]);
  }
  return seen.size;
}

/** In-flight counter for the bounded-concurrency assertion. */
class ProbeCounter {
  inFlight: number = 0;
  maxInFlight: number = 0;
}

/** Count `- name: <group>` occurrences inside the `proxy-groups:` section. */
function countGroupDefinitions(yaml: string, groupName: string): number {
  const lines: Array<string> = yaml.split('\n');
  let inGroups: boolean = false;
  let count: number = 0;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    const trimmed: string = line.trim();
    if (trimmed === 'proxy-groups:') {
      inGroups = true;
      continue;
    }
    if (inGroups && line.length > 0 && line.charAt(0) !== ' ') {
      inGroups = false;
    }
    if (!inGroups) {
      continue;
    }
    // Accept both quoted (`- name: "X"`) and bare (`- name: X`) forms.
    if (trimmed === '- name: ' + groupName || trimmed === '- name: "' + groupName + '"') {
      count++;
    }
  }
  return count;
}

/** The `proxies: [...]` line of the group block that starts at `groupName`. */
function groupProxiesLineOf(yaml: string, groupName: string): string {
  const lines: Array<string> = yaml.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const trimmedLine: string = lines[i].trim();
    // Accept both quoted (`- name: "X"`) and bare (`- name: X`) forms.
    if (trimmedLine === '- name: ' + groupName ||
      trimmedLine === '- name: "' + groupName + '"') {
      for (let j = i + 1; j < lines.length; j++) {
        if (lines[j].trim().startsWith('proxies:')) {
          return lines[j].trim();
        }
        if (lines[j].trim().startsWith('- name:')) {
          break;
        }
      }
    }
  }
  return '';
}

/** Probe fn resolving after a tiny delay so worker overlap is observable. */
function delayedProbe(delays: Map<string, number>,
  counter: ProbeCounter): (name: string) => Promise<number> {
  return (name: string): Promise<number> => {
    counter.inFlight++;
    if (counter.inFlight > counter.maxInFlight) {
      counter.maxInFlight = counter.inFlight;
    }
    return new Promise<number>((resolve) => {
      setTimeout((): void => {
        counter.inFlight--;
        const delay: number | undefined = delays.get(name);
        resolve(delay !== undefined ? delay : -1);
      }, 2);
    });
  };
}

// ------------------------------------------------------------------ suites

export default function multiSubSmartChainTest() {
  describe('multiSubPoolMerge', () => {
    it('mergesThreeSubscriptionsWithAirportTags', 0, () => {
      const airportA: PooledSubscriptionInput = makePoolInput('机场A', makeData([
        makeNode('US 01', 'us1.alpha.test', 443, ''),
        makeNode('JP 01', 'jp1.alpha.test', 443, '')
      ], []));
      const airportB: PooledSubscriptionInput = makePoolInput('机场B', makeData([
        makeNode('US 01', 'us2.beta.test', 443, ''),
        makeNode('SG 01', 'sg1.beta.test', 443, '')
      ], []));
      const vps: PooledSubscriptionInput = makePoolInput('我的VPS', makeData([
        makeNode('VPS LA', 'vps.gamma.test', 8443, 'airport')
      ], []));

      const merged: ParsedSubscriptionData =
        mergeSubscriptionPools([airportA, airportB, vps]);

      expect(merged.proxies.length).assertEqual(5);
      // Airport tags: every node knows which subscription it came from.
      expect(merged.proxies[0].airport).assertEqual('机场A');
      expect(merged.proxies[1].airport).assertEqual('机场A');
      expect(merged.proxies[2].airport).assertEqual('机场B');
      expect(merged.proxies[3].airport).assertEqual('机场B');
      // Generic 'airport' tag is replaced by the subscription name.
      expect(merged.proxies[4].airport).assertEqual('我的VPS');
      // Duplicate name disambiguated in BOTH node.name and node.lines.
      expect(merged.proxies[0].name).assertEqual('US 01');
      expect(merged.proxies[2].name).assertEqual('[机场B] US 01');
      expect(merged.proxies[2].lines[0]).assertEqual('- name: "[机场B] US 01"');
      // Pooling clones: the per-subscription cache stays pristine.
      expect(airportB.data.proxies[0].name).assertEqual('US 01');
      // All pooled names are unique.
      const names: Array<string> = [];
      for (let i = 0; i < merged.proxies.length; i++) {
        names.push(merged.proxies[i].name);
      }
      expect(uniqueCount(names)).assertEqual(5);
    });

    it('preservesExplicitAirportTagsAndRenamesRepeatedDuplicates', 0, () => {
      const subA: PooledSubscriptionInput = makePoolInput('订阅A', makeData([
        makeNode('Node X', 'x1.alpha.test', 443, '个人专线'),
        makeNode('Node X', 'x2.alpha.test', 443, 'unknown')
      ], []));
      const subB: PooledSubscriptionInput = makePoolInput('订阅B', makeData([
        makeNode('Node X', 'x3.beta.test', 443, 'default')
      ], []));

      const merged: ParsedSubscriptionData = mergeSubscriptionPools([subA, subB]);
      expect(merged.proxies.length).assertEqual(3);
      // Real explicit tag survives; generic placeholders are replaced.
      expect(merged.proxies[0].airport).assertEqual('个人专线');
      expect(merged.proxies[1].airport).assertEqual('订阅A');
      expect(merged.proxies[2].airport).assertEqual('订阅B');
      // First duplicate keeps its name; later ones are numbered uniquely.
      expect(merged.proxies[1].name).assertEqual('[订阅A] Node X');
      expect(merged.proxies[2].name).assertEqual('[订阅B] Node X');
      expect(merged.proxies[1].lines[0]).assertEqual('- name: "[订阅A] Node X"');
      expect(merged.proxies[2].lines[0]).assertEqual('- name: "[订阅B] Node X"');
    });

    it('mergesGroupsRemapsMembersAndDropsDangling', 0, () => {
      const subA: PooledSubscriptionInput = makePoolInput('机场A', makeData([
        makeNode('US 01', 'us1.alpha.test', 443, '')
      ], [
        makeGroup('Auto', 'url-test', ['US 01', '剩余流量：98GB']),
        makeGroup('Empty', 'select', ['ghost-node']),
        makeGroup('Muse · 出口', 'select', ['US 01'])
      ]));
      const subB: PooledSubscriptionInput = makePoolInput('机场B', makeData([
        makeNode('US 01', 'us2.beta.test', 443, '')
      ], [
        makeGroup('Auto', 'url-test', ['US 01'])
      ]));

      const merged: ParsedSubscriptionData = mergeSubscriptionPools([subA, subB]);
      // Reserved generated group name skipped; dangling-only group dropped.
      expect(merged.groups.length).assertEqual(1);
      expect(merged.groups[0].name).assertEqual('Auto');
      // Member remapped to the disambiguated name; junk reference removed.
      expect(merged.groups[0].members.length).assertEqual(2);
      expect(merged.groups[0].members[0]).assertEqual('US 01');
      expect(merged.groups[0].members[1]).assertEqual('[机场B] US 01');
    });

    it('stripsDirectFromMergedGroupsAndDropsDirectOnlyGroups', 0, () => {
      const subA: PooledSubscriptionInput = makePoolInput('机场A', makeData([
        makeNode('NodeA', 'a1.alpha.test', 443, ''),
        // Adversarial: a node literally named DIRECT must never resolve.
        makeNode('DIRECT', 'd1.alpha.test', 443, '')
      ], [
        makeGroup('Leaky', 'select', ['DIRECT', 'NodeA']),
        makeGroup('OnlyDirect', 'select', ['DIRECT']),
        makeGroup('RejectKeep', 'select', ['REJECT']),
        makeGroup('RefLeaky', 'select', ['Leaky', 'OnlyDirect']),
        // Adversarial: a group named DIRECT would shadow the builtin.
        makeGroup('DIRECT', 'select', ['NodeA'])
      ]));

      const merged: ParsedSubscriptionData = mergeSubscriptionPools([subA]);
      const names: Array<string> = [];
      for (let i = 0; i < merged.groups.length; i++) {
        names.push(merged.groups[i].name);
      }
      // DIRECT-only group and the DIRECT-named shadow group are dropped.
      expect(names.indexOf('OnlyDirect')).assertEqual(-1);
      expect(names.indexOf('DIRECT')).assertEqual(-1);
      expect(names.indexOf('Leaky')).assertLarger(-1);
      expect(names.indexOf('RejectKeep')).assertLarger(-1);
      expect(names.indexOf('RefLeaky')).assertLarger(-1);
      // No group may carry DIRECT after the merge.
      for (let i = 0; i < merged.groups.length; i++) {
        const members: Array<string> = merged.groups[i].members;
        for (let m = 0; m < members.length; m++) {
          expect(members[m].toUpperCase() !== 'DIRECT').assertTrue();
        }
      }
      // Leaky keeps its real node; the dangling ref to the dropped group goes.
      const leakyIdx: number = names.indexOf('Leaky');
      expect(merged.groups[leakyIdx].members.length).assertEqual(1);
      expect(merged.groups[leakyIdx].members[0]).assertEqual('NodeA');
      const refIdx: number = names.indexOf('RefLeaky');
      expect(merged.groups[refIdx].members.length).assertEqual(1);
      expect(merged.groups[refIdx].members[0]).assertEqual('Leaky');
    });

    it('preservesPoolWhenSomeInputsAreEmpty', 0, () => {
      const empty: PooledSubscriptionInput = makePoolInput('空订阅', makeData([], []));
      const airportA: PooledSubscriptionInput = makePoolInput('机场A', makeData([
        makeNode('US 01', 'us1.alpha.test', 443, '')
      ], [
        makeGroup('Auto', 'url-test', ['US 01'])
      ]));
      const airportB: PooledSubscriptionInput = makePoolInput('机场B', makeData([
        makeNode('US 01', 'us2.beta.test', 443, '')
      ], [
        makeGroup('Auto', 'url-test', ['US 01'])
      ]));

      // Empty subscriptions interleaved before/between real ones must never
      // erase nodes or groups contributed by the non-empty providers.
      const merged: ParsedSubscriptionData =
        mergeSubscriptionPools([empty, airportA, empty, airportB]);
      expect(merged.proxies.length).assertEqual(2);
      expect(merged.proxies[0].airport).assertEqual('机场A');
      expect(merged.proxies[1].airport).assertEqual('机场B');
      expect(merged.groups.length).assertEqual(1);
      expect(merged.groups[0].members.length).assertEqual(2);
      expect(merged.groups[0].members[0]).assertEqual('US 01');
      expect(merged.groups[0].members[1]).assertEqual('[机场B] US 01');

      // An all-empty input set yields a valid empty pool (never a crash).
      const none: ParsedSubscriptionData = mergeSubscriptionPools([empty, empty]);
      expect(none.proxies.length).assertEqual(0);
      expect(none.groups.length).assertEqual(0);
    });
  });

  describe('filterDefaults', () => {
    it('defaultFilterConfigUsesEmptyIspFilterAndKeepsUntaggedNodes', 0, () => {
      const config: NodeFilterConfig = defaultFilterConfig();
      // Single source of truth: no ISP restriction on a fresh install.
      expect(config.ispFilter).assertEqual('');
      // An untagged US node (no ISP marker in its name) must survive.
      const usNode: ProxyNode = makeNode('US 01', 'us1.alpha.test', 443, '机场A');
      const report: StaticFilterReport = applyStaticFilters([usNode], config);
      expect(report.kept.length).assertEqual(1);
      expect(report.rejected.length).assertEqual(0);
      expect(report.kept[0].name).assertEqual('US 01');
    });

    it('healsPersistedLegacyAnyAndAllIspFilters', 0, () => {
      const usNode: ProxyNode = makeNode('US 01', 'us1.alpha.test', 443, '机场A');
      // Devices that persisted the old broken default must heal automatically.
      expect(applyStaticFilters([usNode], filterConfigWithIsp('any')).kept.length)
        .assertEqual(1);
      expect(applyStaticFilters([usNode], filterConfigWithIsp(' ALL ')).kept.length)
        .assertEqual(1);
      expect(applyStaticFilters([usNode], filterConfigWithIsp('')).kept.length)
        .assertEqual(1);
    });

    it('concreteIspFilterStillExcludesUntaggedNodes', 0, () => {
      const usNode: ProxyNode = makeNode('US 01', 'us1.alpha.test', 443, '机场A');
      const report: StaticFilterReport =
        applyStaticFilters([usNode], filterConfigWithIsp('CN2'));
      expect(report.kept.length).assertEqual(0);
      expect(report.rejected.length).assertEqual(1);
      expect(report.rejected[0].reason).assertEqual(REASON_ISP);
    });
  });

  describe('secretRedaction', () => {
    it('redactsUserInfoQueryValuesAndLongPathTokens', 0, () => {
      const dirty: string = 'fetch failed: https://alice:s3cret@sub.example.test/api/v1/' +
        'abcdef0123456789abcdef?token=SECRET123&flag=1';
      // Scheme + host + safe path survive; every secret becomes <redacted>.
      expect(redactUrlSecrets(dirty)).assertEqual(
        'fetch failed: https://<redacted>@sub.example.test/api/v1/<redacted>' +
        '?token=<redacted>&flag=<redacted>');
    });

    it('redactsQueryValuesButKeepsParameterNames', 0, () => {
      expect(redactUrlSecrets('https://sub.example.test/sub?token=abc123&name=muse'))
        .assertEqual('https://sub.example.test/sub?token=<redacted>&name=<redacted>');
      expect(redactUrlSecrets('https://sub.example.test/sub?token='))
        .assertEqual('https://sub.example.test/sub?token=<redacted>');
    });

    it('redactsOnlyPathTokensOfSixteenOrMoreChars', 0, () => {
      // 15 alphanumeric chars: an ordinary path segment, kept verbatim.
      const shortToken: string = 'https://sub.example.test/t/abcdefghijklmno';
      expect(redactUrlSecrets(shortToken)).assertEqual(shortToken);
      // 16 chars: treated as a subscription secret.
      expect(redactUrlSecrets('https://sub.example.test/t/abcdefghijklmnop'))
        .assertEqual('https://sub.example.test/t/<redacted>');
    });

    it('redactionIsIdempotentForAlreadyRedactedUrls', 0, () => {
      // persist() re-redacts on EVERY write, and migrateLegacyUrls() uses the
      // literal `<redacted>` marker to tell "already sanitized" from "real
      // secret". Double redaction must therefore be a no-op.
      const once: string =
        redactUrlSecrets('https://sub.example.test/sub/abcdef0123456789?token=SECRET123');
      expect(once).assertEqual('https://sub.example.test/sub/<redacted>?token=<redacted>');
      expect(redactUrlSecrets(once)).assertEqual(once);
    });

    it('preservesHostsAndNonUrlErrorText', 0, () => {
      expect(redactUrlSecrets('https://sub.example.test/path/to/sub'))
        .assertEqual('https://sub.example.test/path/to/sub');
      expect(redactUrlSecrets('fetch failed: HTTP 500'))
        .assertEqual('fetch failed: HTTP 500');
      expect(redactUrlSecrets('subscription not found')).assertEqual('subscription not found');
      expect(redactUrlSecrets('')).assertEqual('');
    });
  });

  describe('subscriptionDueCheck', () => {
    it('neverDueWithoutLastFetchTimestamp', 0, () => {
      const now: number = 1700000000000;
      expect(subscriptionDue(0, 1, now)).assertFalse();
      expect(subscriptionDue(-1, 1, now)).assertFalse();
    });

    it('respectsCustomIntervalAndDefaultFallback', 0, () => {
      const now: number = 1700000000000;
      const hour: number = 3600000;
      // Custom interval: 2h-old data is due at 1h, not due at 3h.
      expect(subscriptionDue(now - 2 * hour, 1, now)).assertTrue();
      expect(subscriptionDue(now - 2 * hour, 3, now)).assertFalse();
      // Exactly at the boundary counts as due.
      expect(subscriptionDue(now - hour, 1, now)).assertTrue();
      // intervalHours <= 0 falls back to the 24h default.
      expect(subscriptionDue(now - 23 * hour, 0, now)).assertFalse();
      expect(subscriptionDue(now - 24 * hour, 0, now)).assertTrue();
      expect(subscriptionDue(now - 23 * hour, -5, now)).assertFalse();
    });
  });

  describe('batchRefresh', () => {
    it('returnsZeroSummaryWithoutUrlSubscriptions', 0, async () => {
      const subs: Subscriptions =
        new Subscriptions(null, '/data/storage/el2/base/files', null);
      const summary: BatchRefreshSummary = await subs.refreshAllSubscriptions();
      expect(summary.total).assertEqual(0);
      expect(summary.succeeded).assertEqual(0);
      expect(summary.failed).assertEqual(0);
      expect(summary.failedNames.length).assertEqual(0);
    });

    it('summarizesAllSuccess', 0, () => {
      const summary: BatchRefreshSummary = summarizeBatchResults(
        ['机场A', '机场B', '机场C'],
        [okOutcome(), okOutcome(), okOutcome()]);
      expect(summary.total).assertEqual(3);
      expect(summary.succeeded).assertEqual(3);
      expect(summary.failed).assertEqual(0);
      expect(summary.failedNames.length).assertEqual(0);
    });

    it('recordsTheFailedNameForPartialFailure', 0, () => {
      const summary: BatchRefreshSummary = summarizeBatchResults(
        ['机场A', '机场B'],
        [okOutcome(), failedOutcome('HTTP 500')]);
      expect(summary.total).assertEqual(2);
      expect(summary.succeeded).assertEqual(1);
      expect(summary.failed).assertEqual(1);
      expect(summary.failedNames.length).assertEqual(1);
      expect(summary.failedNames[0]).assertEqual('机场B');
    });

    it('countsCacheFallbackAsFailed', 0, () => {
      // ok:true + error = the previous cache was kept, so the provider did
      // NOT update and must be retried on the next round.
      const summary: BatchRefreshSummary = summarizeBatchResults(
        ['机场A'], [cacheFallbackOutcome()]);
      expect(summary.succeeded).assertEqual(0);
      expect(summary.failed).assertEqual(1);
      expect(summary.failedNames[0]).assertEqual('机场A');
    });

    it('returnsZeroSummaryForEmptyInput', 0, () => {
      const summary: BatchRefreshSummary = summarizeBatchResults([], []);
      expect(summary.total).assertEqual(0);
      expect(summary.succeeded).assertEqual(0);
      expect(summary.failed).assertEqual(0);
      expect(summary.failedNames.length).assertEqual(0);
      // The exported worker bound is the documented default (3).
      expect(DEFAULT_REFRESH_CONCURRENCY).assertEqual(3);
    });
  });

  describe('infoJunkFilter', () => {
    it('matchesBannerKeywordsAndPlaceholderServers', 0, () => {
      expect(isInfoOrJunkText('剩余流量：98.36 GB')).assertTrue();
      expect(isInfoOrJunkText('套餐到期：2026-12-31')).assertTrue();
      expect(isInfoOrJunkText('距离下次重置：3 天')).assertTrue();
      expect(isInfoOrJunkText('永久官网 https://foo.test')).assertTrue();
      expect(isInfoOrJunkText('TG群 @somechannel')).assertTrue();
      expect(isInfoOrJunkText('公告：今晚维护')).assertTrue();
      expect(isInfoOrJunkText('失联节点')).assertTrue();
      // ExampleAirport2-style dummy announcement nodes carry no server: filter them.
      expect(isInfoOrJunkText('-若无法使用请更新节点-')).assertTrue();
      expect(isInfoOrJunkText('若无法使用请更新客户端')).assertTrue();
      expect(isInfoOrJunkText('更新节点')).assertTrue();
      expect(isInfoOrJunkText('更新客户端')).assertTrue();
      expect(isInfoOrJunkText('traffic reset notice')).assertTrue();
      expect(isInfoOrJunkText('🇺🇸 Los Angeles 01')).assertFalse();
      // Our own `[subscription]` annotation never triggers junk keywords…
      expect(isInfoOrJunkText('[交流群] US 01')).assertFalse();
      // …but a banner hiding behind it is still detected.
      expect(isInfoOrJunkText('[交流群] 剩余流量：1TB')).assertTrue();

      // Loopback / placeholder servers and invalid ports are junk.
      expect(isInfoOrJunkNode(makeNode('Loopback', '127.0.0.1', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('Local', 'localhost', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('Any', '0.0.0.0', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('V6Loop', '::1', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('Placeholder', 'example.com', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('Empty', '', 443, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('BadPortZero', 'ok.alpha.test', 0, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('BadPortHigh', 'ok.alpha.test', 70000, 'A'))).assertTrue();
      expect(isInfoOrJunkNode(makeNode('UrlServer', 'https://banner.test', 443, 'A'))).assertTrue();
      // A real node is never junk.
      expect(isInfoOrJunkNode(makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, 'A'))).assertFalse();
    });

    it('filtersMixedListAndKeepsAllWhenEverythingIsJunk', 0, () => {
      const junkA: ProxyNode = makeNode('剩余流量：1TB', 'junk1.alpha.test', 443, 'A');
      const junkB: ProxyNode = makeNode('套餐到期', 'junk2.alpha.test', 443, 'A');
      const real: ProxyNode = makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, 'A');

      const mixed: Array<ProxyNode> = filterRealProxyNodes([junkA, real, junkB]);
      expect(mixed.length).assertEqual(1);
      expect(mixed[0].name).assertEqual('🇺🇸 US 01');

      // Safety fallback: never return an empty pool for a tiny subscription.
      const allJunk: Array<ProxyNode> = filterRealProxyNodes([junkA, junkB]);
      expect(allJunk.length).assertEqual(2);
    });
  });

  describe('chainNameResolution', () => {
    it('mapsLandingChainToTransitName', 0, () => {
      expect(resolveTransitNameForChain('Webshare | 机场A | 🇺🇸 US 01'))
        .assertEqual('前置 | 机场A | 🇺🇸 US 01');
      expect(resolveTransitNameForChain('落地 | 机场A | 🇯🇵 JP 01'))
        .assertEqual('前置 | 机场A | 🇯🇵 JP 01');
      // Labels may themselves contain the delimiter.
      expect(resolveTransitNameForChain('Webshare | 机场A | US | 01'))
        .assertEqual('前置 | 机场A | US | 01');
      // Non-chain names resolve to ''.
      expect(resolveTransitNameForChain('前置 | 机场A | 🇺🇸 US 01')).assertEqual('');
      expect(resolveTransitNameForChain('plain-node')).assertEqual('');
      expect(resolveTransitNameForChain('')).assertEqual('');
    });
  });

  describe('chainValidatorQuoteParsing', () => {
    it('decodesEscapedQuotesAndBackslashesInDoubleQuotedScalars', 0, () => {
      expect(yamlScalar(['- name: "A \\"quoted\\" node"'], 'name'))
        .assertEqual('A "quoted" node');
      // q() escapes `\` as `\\`; yamlScalar must decode it back.
      expect(yamlScalar(['dialer-proxy: "前置 | A | x \\\\ y"'], 'dialer-proxy'))
        .assertEqual('前置 | A | x \\ y');
      // \n / \r / \t round-trip with ConfigBuilder.q().
      expect(yamlScalar(['name: "a\\nb\\tc"'], 'name')).assertEqual('a\nb\tc');
    });

    it('decodesSingleQuotedDoubledApostrophes', 0, () => {
      expect(yamlScalar(["name: 'O''Brien'"], 'name')).assertEqual("O'Brien");
    });

    it('validatesEscapedDialerProxyWithoutDanglingIssues', 0, () => {
      // A chain/transit name containing quotes AND a backslash must survive
      // the q() -> yamlScalar() round-trip so reference integrity holds.
      const transitName: string = '前置 | 机场A | US "West" \\ 01';
      const chainName: string = 'Webshare | 机场A | US "West" \\ 01';
      const transitLines: Array<string> = [
        '- name: ' + q(transitName),
        '  type: vless'
      ];
      const landingLines: Array<string> = [
        '- name: ' + q(chainName),
        '  type: http',
        '  dialer-proxy: ' + q(transitName)
      ];
      const pair: ChainPair = {
        transitName: transitName,
        chainName: chainName,
        transitServer: 'us1.alpha.test',
        transitPort: 443,
        regionCode: 'US',
        airport: '机场A',
        isNear: false,
        transitYamlLines: transitLines,
        landingYamlLines: landingLines
      };
      const issues = validateChainPool({
        pairs: [pair],
        landingProtocol: LandingProtocol.HTTP,
        landingServer: 'exit.example.test',
        landingPort: 8080,
        strictProtocolGate: false,
        emittedProxyNames: [transitName, chainName]
      });
      expect(issues.length).assertEqual(0);
    });
  });

  describe('chainPoolFiltering', () => {
    it('dropsJunkCandidatesAndSpreadsAllAirports', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('DE 01', 'de1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('SG 01', 'sg1.beta.test', 443, '机场B'),
        makeNode('US 02', 'us1.gamma.test', 443, 'VPS'),
        makeNode('TW 01', 'tw1.delta.test', 443, '机场D'),
        makeNode('剩余流量：98GB', 'junk1.alpha.test', 443, '机场A'),
        makeNode('套餐到期', '127.0.0.1', 443, '机场B')
      ];
      const healthScores: Map<string, number> = new Map<string, number>();
      const degradedHosts: Set<string> = new Set<string>();

      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        healthScores, degradedHosts, '');

      // 8 candidates - 2 junk = 6 minted transit/chain pairs.
      expect(out.pairs.length).assertEqual(6);
      for (let i = 0; i < out.pairs.length; i++) {
        expect(out.pairs[i].transitName.indexOf('剩余流量')).assertEqual(-1);
        expect(out.pairs[i].transitName.indexOf('套餐到期')).assertEqual(-1);
      }
      // ALL four imported airports are represented in the pool.
      const airports: Array<string> = [];
      for (let i = 0; i < out.pairs.length; i++) {
        airports.push(out.pairs[i].airport);
      }
      expect(uniqueCount(airports)).assertEqual(4);
      // Near-only policy: the NEAR block leads and alternates its airports,
      // and every admitted near chain precedes every far chain.
      let nearCount = 0;
      let farSeen = false;
      for (let i = 0; i < out.fallbackMembers.length; i++) {
        const parsed = parseStructuredName(out.fallbackMembers[i]);
        if (isNearRegionLabel(parsed.label)) {
          expect(farSeen).assertFalse();
          nearCount++;
        } else {
          farSeen = true;
        }
      }
      expect(nearCount).assertEqual(3);
      const firstNearRound: Array<string> = [];
      for (let i = 0; i < 2 && i < out.fallbackMembers.length; i++) {
        const parsed = parseStructuredName(out.fallbackMembers[i]);
        firstNearRound.push(parsed.airport);
      }
      expect(uniqueCount(firstNearRound)).assertEqual(2);
      // Junk servers never become bypass domains.
      expect(out.airportBypassDomains.indexOf('junk1.alpha.test')).assertEqual(-1);
      expect(out.airportBypassDomains.length).assertEqual(6);
      // Clean pool: zero validation issues.
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('chainedConfigIsUniformTwoSpaceYaml', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('剩余流量：98GB', 'junk1.alpha.test', 443, '机场A')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: out.extraProxiesYaml,
        extraGroupsYaml: out.extraGroupsYaml,
        primaryExitGroupName: out.primaryExitGroupName,
        airportBypassDomains: out.airportBypassDomains,
        rejectOverseasQuic: true
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData(candidates, []), ProxyMode.CHAINED, injection));

      // Junk nodes are absent from the whole generated config.
      expect(yaml.indexOf('剩余流量')).assertEqual(-1);
      // Chain groups + real transit names are present (quoted scalars).
      expect(yaml.indexOf('自动容灾优选')).assertLarger(0);
      expect(yaml.indexOf('\n  - name: "前置 | 机场A | US 01"')).assertLarger(0);
      // Uniform 2-space grid: no tabs, no odd leading indent anywhere.
      const lines: Array<string> = yaml.split('\n');
      let oddIndent: number = 0;
      let tabLines: number = 0;
      for (let i = 0; i < lines.length; i++) {
        const line: string = lines[i];
        if (line.trim().length === 0) {
          continue;
        }
        if (line.indexOf('\t') >= 0) {
          tabLines++;
        }
        const indent: number = line.length - line.trimStart().length;
        if (indent % 2 !== 0) {
          oddIndent++;
        }
      }
      expect(oddIndent).assertEqual(0);
      expect(tabLines).assertEqual(0);
    });

    it('emitsTheChainedExitGroupExactlyOnce', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: out.extraProxiesYaml,
        extraGroupsYaml: out.extraGroupsYaml,
        primaryExitGroupName: out.primaryExitGroupName,
        airportBypassDomains: out.airportBypassDomains,
        rejectOverseasQuic: true
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData(candidates, []), ProxyMode.CHAINED, injection));

      // The composer's `Muse · 链式出口` is the ONLY definition of that name.
      expect(countGroupDefinitions(yaml, 'Muse · 链式出口')).assertEqual(1);
      // The synthetic standard exit group is absent in chained mode.
      expect(countGroupDefinitions(yaml, 'Muse · 出口')).assertEqual(0);
      // Other composer groups stay single-instance.
      expect(countGroupDefinitions(yaml, '自动容灾优选')).assertEqual(1);
      expect(countGroupDefinitions(yaml, '邻近优选池')).assertEqual(1);
      expect(countGroupDefinitions(yaml, '远端备用池')).assertEqual(1);
      // The auto-select group is still emitted exactly once.
      expect(countGroupDefinitions(yaml, 'Muse · 自动选择')).assertEqual(1);
      // Composer pool wiring survives: the exit group routes through the
      // fallback pool, and the fast auto-select path is spliced in.
      const exitProxies: string = groupProxiesLineOf(yaml, 'Muse · 链式出口');
      expect(exitProxies.indexOf('自动容灾优选') > 0).assertTrue();
      // P1-PROXY-8: the plain 1-hop url-test group is NEVER a chained-exit
      // member (it would expose plain airport nodes / DIRECT-adjacent routes).
      expect(exitProxies.indexOf('Muse · 自动选择')).assertEqual(-1);
      // The chained exit group must never offer a DIRECT bypass.
      expect(exitProxies.indexOf('DIRECT')).assertEqual(-1);
      // `自动容灾优选` is a plain select group (Mihomo REST PUT target),
      // never a mihomo `fallback` group.
      expect(yaml.indexOf('- name: "自动容灾优选"\n    type: select')).assertLarger(0);
      expect(yaml.indexOf('type: fallback')).assertEqual(-1);
      // Rules still MATCH into the deduplicated exit group.
      expect(yaml.indexOf('MATCH,Muse · 链式出口"')).assertLarger(0);
    });

    it('appliesPersistedSelectionToTheComposerExitGroup', 0, () => {
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: out.extraProxiesYaml,
        extraGroupsYaml: out.extraGroupsYaml,
        primaryExitGroupName: out.primaryExitGroupName,
        airportBypassDomains: out.airportBypassDomains,
        rejectOverseasQuic: true
      };
      const input: BuildConfigInput =
        makeBuildInput(makeData(candidates, []), ProxyMode.CHAINED, injection);
      // Persisted user choice inside the deduplicated exit group.
      input.groupSelections.set('Muse · 链式出口', '邻近优选池');
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      expect(countGroupDefinitions(yaml, 'Muse · 链式出口')).assertEqual(1);
      const exitProxies: string = groupProxiesLineOf(yaml, 'Muse · 链式出口');
      // Selection hoisted to the head of the composer group's member list
      // (members stay double-quoted through the rewrite).
      expect(exitProxies.indexOf('proxies: ["邻近优选池"')).assertEqual(0);
    });

    it('quotesSpecialCharacterNamesAndRoundTripsTheExitGroup', 0, () => {
      // Commas, `#`, `:`, `[`, `]` and embedded quotes in an airport label
      // and a landing password must survive every emission + rewrite pass.
      const trickyLabel: string = 'US, West #1: [LA] "edge"';
      const candidates: Array<ProxyNode> = [
        makeNode(trickyLabel, 'us1.alpha.test', 443, '机场A')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'p#1: "s"',
        new Map<string, number>(), new Set<string>(), '');
      const injection: ChainConfigInjection = {
        enabled: true,
        extraProxiesYaml: out.extraProxiesYaml,
        extraGroupsYaml: out.extraGroupsYaml,
        primaryExitGroupName: out.primaryExitGroupName,
        airportBypassDomains: out.airportBypassDomains,
        rejectOverseasQuic: true
      };
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData(candidates, []), ProxyMode.CHAINED, injection));

      // ChainBuilder transit/landing scalars: quoted and escape-safe.
      expect(yaml.indexOf('- name: "前置 | 机场A | US, West #1: [LA] \\"edge\\""'))
        .assertLarger(-1);
      expect(yaml.indexOf('- name: "exit | 机场A | US, West #1: [LA] \\"edge\\""'))
        .assertLarger(-1);
      expect(yaml.indexOf('password: "p#1: \\"s\\""')).assertLarger(-1);
      expect(yaml.indexOf('dialer-proxy: "前置 | 机场A | US, West #1: [LA] \\"edge\\""'))
        .assertLarger(-1);

      // ConfigBuilder.rewriteChainGroupBlock re-emits every inline member
      // quoted; the quote-aware parser kept commas INSIDE names intact.
      expect(countGroupDefinitions(yaml, 'Muse · 链式出口')).assertEqual(1);
      const exitProxies: string = groupProxiesLineOf(yaml, 'Muse · 链式出口');
      expect(exitProxies).assertEqual(
        'proxies: ["自动容灾优选", "邻近优选池", "远端备用池"]');
    });
  });

  describe('configBuilderJunkFiltering', () => {
    it('dropsJunkNodesAndDanglingGroupMembers', 0, () => {
      const real: ProxyNode = makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, '机场A');
      const junk: ProxyNode = makeNode('剩余流量：98GB', 'junk.alpha.test', 443, '机场A');
      const group: ProxyGroup = makeGroup('Auto', 'select',
        ['剩余流量：98GB', '🇺🇸 US 01', 'ghost-node']);
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData([real, junk], [group]), ProxyMode.STANDARD, undefined));

      expect(yaml.indexOf('剩余流量')).assertEqual(-1);
      expect(yaml.indexOf('ghost-node')).assertEqual(-1);
      expect(yaml.indexOf('- name: "Auto"')).assertLarger(0);
      expect(yaml.indexOf('"🇺🇸 US 01"')).assertLarger(0);
    });

    it('keepsNodesWhenEveryNodeLooksLikeJunk', 0, () => {
      const junkOnly: Array<ProxyNode> = [
        makeNode('剩余流量：1TB', 'junk.alpha.test', 443, '机场A')
      ];
      const yaml: string = ConfigBuilder.buildMihomoConfig(
        makeBuildInput(makeData(junkOnly, []), ProxyMode.STANDARD, undefined));
      // Safety fallback keeps the original list instead of 0 proxies.
      expect(yaml.indexOf('剩余流量')).assertLarger(0);
    });
  });

  describe('concurrentAutoSelect', () => {
    it('probesWithBoundedConcurrencyAndPicksFastest', 0, async () => {
      const names: Array<string> = [];
      const delays: Map<string, number> = new Map<string, number>();
      for (let i = 0; i < 12; i++) {
        const name: string = 'Node-' + i.toString();
        names.push(name);
        delays.set(name, 100 + i);
      }
      delays.set('Node-3', -1);
      delays.set('Node-7', 40);
      const counter: ProbeCounter = new ProbeCounter();

      const outcomes: Array<NodeProbeOutcome> =
        await probeConcurrently(names, delayedProbe(delays, counter), 6);

      expect(outcomes.length).assertEqual(12);
      // Never more than 6 probes in flight; with 12 names it reaches the cap.
      expect(counter.maxInFlight <= 6).assertTrue();
      expect(counter.maxInFlight).assertEqual(6);
      // Lowest POSITIVE delay wins; failures are ignored.
      const best: NodeProbeOutcome | null = pickFastestProbe(outcomes);
      expect(best !== null).assertTrue();
      expect(best!.name).assertEqual('Node-7');
      expect(best!.delay).assertEqual(40);
    });

    it('pickFastestIgnoresFailuresAndBreaksTiesByInputOrder', 0, () => {
      const first: NodeProbeOutcome = { name: 'A', delay: 120, index: 0 };
      const second: NodeProbeOutcome = { name: 'B', delay: 120, index: 1 };
      const failed: NodeProbeOutcome = { name: 'C', delay: -1, index: 2 };
      const zero: NodeProbeOutcome = { name: 'D', delay: 0, index: 3 };
      const best: NodeProbeOutcome | null = pickFastestProbe([failed, second, zero, first]);
      expect(best !== null).assertTrue();
      expect(best!.name).assertEqual('A');
      expect(pickFastestProbe([failed, zero])).assertNull();
    });

    it('prioritizesPreferredRegionsAndAirportDiversity', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('DE 01', 'de1.alpha.test', 443, 'Alpha'),
        makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, 'Alpha'),
        makeNode('🇯🇵 JP 01', 'jp1.beta.test', 443, 'Beta'),
        makeNode('🇸🇬 SG 01', 'sg1.gamma.test', 443, 'Gamma'),
        makeNode('剩余流量：1TB', 'junk.alpha.test', 443, 'Alpha')
      ];
      const names: Array<string> = prioritizeAutoSelectNodes(nodes, 3);
      expect(names.length).assertEqual(3);
      expect(names.indexOf('剩余流量：1TB')).assertEqual(-1);
      // One node per airport in the first round (true provider diversity).
      expect(names[0]).assertEqual('🇺🇸 US 01');
      expect(names[1]).assertEqual('🇯🇵 JP 01');
      expect(names[2]).assertEqual('🇸🇬 SG 01');
      // Region ranks: US < JP < SG < TW < HK < other.
      expect(autoSelectRegionRank('🇺🇸 US 01')).assertEqual(0);
      expect(autoSelectRegionRank('🇯🇵 JP 01')).assertEqual(1);
      expect(autoSelectRegionRank('🇸🇬 SG 01')).assertEqual(2);
      expect(autoSelectRegionRank('🇹🇼 TW 01')).assertEqual(3);
      expect(autoSelectRegionRank('🇭🇰 HK 01')).assertEqual(4);
      expect(autoSelectRegionRank('Germany 01')).assertEqual(5);
    });
  });

  /**
   * P4 follow-up: the 5 s live-traffic poll must not blank the hero card when
   * a single `/connections` probe fails transiently.
   */
  describe('trafficProbeReconciliation', () => {
    it('preservesCountersOnTransientProbeFailure', 0, () => {
      const previous: ProxyTraffic = {
        uploadBytes: 1024,
        downloadBytes: 4096,
        activeConnections: 3
      };
      const kept: ProxyTraffic = trafficAfterProbe(previous, null);
      expect(kept.uploadBytes).assertEqual(1024);
      expect(kept.downloadBytes).assertEqual(4096);
      expect(kept.activeConnections).assertEqual(3);
    });

    it('adoptsSuccessfulSampleIncludingGenuineZeros', 0, () => {
      const previous: ProxyTraffic = {
        uploadBytes: 1024,
        downloadBytes: 4096,
        activeConnections: 3
      };
      const sample: ProxyTraffic = {
        uploadBytes: 2048,
        downloadBytes: 8192,
        activeConnections: 5
      };
      const next: ProxyTraffic = trafficAfterProbe(previous, sample);
      expect(next.uploadBytes).assertEqual(2048);
      expect(next.downloadBytes).assertEqual(8192);
      expect(next.activeConnections).assertEqual(5);
      const resetSample: ProxyTraffic = {
        uploadBytes: 0,
        downloadBytes: 0,
        activeConnections: 0
      };
      const reset: ProxyTraffic = trafficAfterProbe(previous, resetSample);
      expect(reset.uploadBytes).assertEqual(0);
      expect(reset.downloadBytes).assertEqual(0);
      expect(reset.activeConnections).assertEqual(0);
    });
  });

  // ------------------------------------------------ near-only chain policy

  describe('chainNearOnlyPolicy', () => {
    it('parsesMultiSegmentLandingLabelAndClassifiesNear', 0, () => {
      const parsed = parseStructuredName('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
      expect(parsed.role).assertEqual('landing');
      expect(parsed.airport).assertEqual('ExampleAirport');
      expect(parsed.label).assertEqual('🇯🇵AWS-JP10 | ISP-Recommended');
      expect(isNearRegionLabel(parsed.label)).assertTrue();
      const us = parseStructuredName('Webshare | ExampleAirport | 🇺🇸美国Trojan1');
      expect(us.role).assertEqual('landing');
      expect(us.label).assertEqual('🇺🇸美国Trojan1');
      expect(isNearRegionLabel(us.label)).assertFalse();
      // Plain subscription names still parse as plain.
      expect(parseStructuredName('🇸🇬 V新加坡 01').role).assertEqual('plain');
    });

    it('composerKeepsEveryNearNodeAheadOfFarAndIgnoresStaleFarChampion', 0, () => {
      const rows: Array<FallbackRow> = [
        composerRow('Webshare | ExampleAirport | 🇺🇸美国Trojan1', 'us1.example.com', 443, 'US',
          false, true, 50, false, 'ExampleAirport'),
        composerRow('Webshare | ExampleAirport | 🇺🇸美国Trojan2', 'us2.example.com', 443, 'US',
          false, false, 60, false, 'ExampleAirport'),
        composerRow('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended', 'jp1.example.com', 443,
          'JP', true, false, 120, false, 'ExampleAirport'),
        composerRow('Webshare | example-airport | 🇭🇰香港01', 'hk1.example.com', 443,
          'HK', true, false, 140, false, 'example-airport'),
        composerRow('Webshare | ExampleAirport2 | 🇸🇬新加坡01', 'sg1.example.com', 443,
          'SG', true, false, 160, false, 'ExampleAirport2')
      ];
      // The stale US Trojan is the persisted champion AND the fastest raw
      // score; near-only policy must still lead with the healthy NEAR block.
      const picked = composeFallbackOrder(rows, 60, 4,
        'Webshare | ExampleAirport | 🇺🇸美国Trojan1');
      expect(picked.length).assertEqual(5);
      expect(picked[0].name).assertEqual('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
      expect(isNearRegionLabel(parseStructuredName(picked[0].name).label)).assertTrue();
      let farSeen = false;
      let nearCount = 0;
      for (const row of picked) {
        if (row.isNear) {
          expect(farSeen).assertFalse();
          nearCount++;
        } else {
          farSeen = true;
        }
      }
      expect(nearCount).assertEqual(3);
    });
  });

  // ------------------- iter31d: dead-slot pool replenishment

  describe('chainedPoolReplenishment', () => {
    it('screeningProbeBudgetCoversTwoHopWallClock', 0, () => {
      // P1-13: the screening probe budget was raised 4000 -> 6000 ms so a
      // healthy but slow 2-hop chain (3.6-5.8 s dial + TLS) is not marked dead
      // before it can answer.
      expect(SCREENING_PROBE_TIMEOUT_MS).assertEqual(6000);
      // P1-13's other half: the sticky heartbeat / promotion budgets must
      // cover the SAME 2-hop wall clock (the old 4000 ms floor produced false
      // emergency failovers away from a healthy but slow chain).
      expect(DEFAULT_MOBILE_STICKY_POLICY.probeMinBudgetMs >= 5500).assertTrue();
      expect(DEFAULT_MOBILE_STICKY_POLICY.promoteProbeBudgetMs >= 5500).assertTrue();
      expect(DEFAULT_MOBILE_STICKY_POLICY.probeMaxBudgetMs >= 6000).assertTrue();
      expect(DEFAULT_MOBILE_STICKY_POLICY.probeMaxBudgetMs >=
        DEFAULT_MOBILE_STICKY_POLICY.probeMinBudgetMs).assertTrue();
    });

    it('scoresAliveBelowUnprobedBelowDead', 0, () => {
      // Three-tier semantics: real delay < fresh/unprobed < timed-out.
      expect(scoreTransitForPool(180)).assertEqual(180);
      expect(scoreTransitForPool(1)).assertEqual(1);
      expect(scoreTransitForPool(undefined)).assertEqual(POOL_SCORE_UNPROBED);
      expect(scoreTransitForPool(-1)).assertEqual(POOL_SCORE_UNPROBED);
      expect(scoreTransitForPool(0)).assertEqual(POOL_SCORE_DEAD);
      expect(scoreTransitForPool(180) < scoreTransitForPool(undefined)).assertTrue();
      expect(scoreTransitForPool(undefined) < scoreTransitForPool(0)).assertTrue();
    });

    it('evictsConfirmedDeadSlotsAndRefillsFromRemainingAirports', 0, () => {
      const candidates: Array<ProxyNode> = makeRefillPool();
      expect(candidates.length).assertEqual(181);
      // Boot pool: 60 slots composed with zero probe samples (all unprobed).
      const initial: ChainBuildOutput = buildChainedPool(candidates,
        chainConfigOf(60, 4), 'secret', new Map<string, number>(),
        new Set<string>(), '');
      expect(initial.fallbackMembers.length).assertEqual(60);
      // 30 of the initial 60 slots now probe as timed out (delay === 0).
      const deadChains: Set<string> = new Set<string>();
      const measured: Map<string, number> = new Map<string, number>();
      for (let i = 0; i < 30; i++) {
        deadChains.add(initial.fallbackMembers[i]);
        measured.set(initial.fallbackMembers[i], 0);
      }
      // Replenishment rebuild: dead slots must be evicted, not merely reordered.
      const rebuilt: ChainBuildOutput = buildChainedPool(candidates,
        chainConfigOf(60, 4), 'secret', new Map<string, number>(),
        new Set<string>(), '', '', measured);
      expect(rebuilt.fallbackMembers.length).assertEqual(60);
      let deadAdmitted: number = 0;
      for (let i = 0; i < rebuilt.fallbackMembers.length; i++) {
        if (deadChains.has(rebuilt.fallbackMembers[i])) {
          deadAdmitted++;
        }
      }
      expect(deadAdmitted).assertEqual(0);
      // The 30 freed seats are refilled by fresh nodes from ALL other airports.
      const initialSet: Set<string> = new Set<string>();
      for (let i = 0; i < initial.fallbackMembers.length; i++) {
        initialSet.add(initial.fallbackMembers[i]);
      }
      const freshAirports: Array<string> = [];
      let freshCount: number = 0;
      for (let i = 0; i < rebuilt.fallbackMembers.length; i++) {
        const member: string = rebuilt.fallbackMembers[i];
        if (initialSet.has(member)) {
          continue;
        }
        freshCount++;
        freshAirports.push(parseStructuredName(member).airport);
      }
      expect(freshCount).assertEqual(30);
      expect(uniqueCount(freshAirports)).assertEqual(4);
      // A clean rebuild: no structural validation errors were introduced.
      expect(rebuilt.validationIssues.length).assertEqual(0);
    });

    it('triggersOnlyForDepletedChainedPoolsWithSpares', 0, () => {
      // The user-reported case: 30 alive / 30 dead / 121 unused spares.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 30, 30, 121))
        .assertTrue();
      // No fresh node outside the pool: nothing to replenish with.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 30, 30, 0))
        .assertFalse();
      // Never outside CHAINED mode.
      expect(shouldReplenishChainedPool(ProxyMode.STANDARD, 60, 60, 30, 30, 121))
        .assertFalse();
      expect(shouldReplenishChainedPool(ProxyMode.DIRECT, 60, 60, 30, 30, 121))
        .assertFalse();
      // Healthy full pool: zero dead slots means zero rebuild churn.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 60, 0, 121))
        .assertFalse();
      // 6+ dead slots always justify a pass, even at 54/60 alive.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 54, 6, 121))
        .assertTrue();
      // 55 alive / 5 dead / full pool stays below every trigger.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 60, 55, 5, 121))
        .assertFalse();
      // A pool that shrank below its configured target is replenished too.
      expect(shouldReplenishChainedPool(ProxyMode.CHAINED, 60, 55, 50, 5, 121))
        .assertTrue();
    });
  });

  // ------------------------------------ rendered-name dedupe + escape decode

  describe('renderedNameDedupeAndEscapeNormalization', () => {
    it('decodesEightHexAndFourHexUnicodeEscapes', 0, () => {
      // `\U0001F1EF\U0001F1F5 日本01` must become the same string as the
      // airport's raw-emoji sibling so dedupe can catch the collision.
      expect(decodeYamlUnicodeEscapes('\\U0001F1EF\\U0001F1F5 日本01'))
        .assertEqual('🇯🇵 日本01');
      // Two 4-hex surrogate escapes reconstruct the same flag.
      expect(decodeYamlUnicodeEscapes('\\uD83C\\uDDEF\\uD83C\\uDDF5 日本01'))
        .assertEqual('🇯🇵 日本01');
      expect(decodeYamlUnicodeEscapes('\\x41\\x42')).assertEqual('AB');
      // Raw names and unknown/incomplete escapes are preserved verbatim.
      expect(decodeYamlUnicodeEscapes('🇯🇵 日本01')).assertEqual('🇯🇵 日本01');
      expect(decodeYamlUnicodeEscapes('C:\\path\\node')).assertEqual('C:\\path\\node');
      expect(decodeYamlUnicodeEscapes('\\U0001F1E')).assertEqual('\\U0001F1E');
      expect(decodeYamlUnicodeEscapes('')).assertEqual('');
    });

    it('stripsRepeatedRolePrefixesAndKeepsInnermostAirport', 0, () => {
      const single: SourceNodeIdentity = resolveSourceNodeIdentity('前置 | ExampleAirport2 | 台湾1');
      expect(single.structured).assertTrue();
      expect(single.airport).assertEqual('ExampleAirport2');
      expect(single.label).assertEqual('台湾1');
      const landing: SourceNodeIdentity =
        resolveSourceNodeIdentity('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
      expect(landing.structured).assertTrue();
      expect(landing.airport).assertEqual('ExampleAirport');
      expect(landing.label).assertEqual('🇯🇵AWS-JP10 | ISP-Recommended');
      // Legacy `落地 |` prefix is stripped too.
      const legacy: SourceNodeIdentity = resolveSourceNodeIdentity('落地 | example-airport | 🇭🇰香港01');
      expect(legacy.structured).assertTrue();
      expect(legacy.airport).assertEqual('example-airport');
      expect(legacy.label).assertEqual('🇭🇰香港01');
      // REPEATED prefixes: the innermost airport + fully stripped label win.
      const repeated: SourceNodeIdentity =
        resolveSourceNodeIdentity('前置 | A | Webshare | B | 台湾1');
      expect(repeated.structured).assertTrue();
      expect(repeated.airport).assertEqual('B');
      expect(repeated.label).assertEqual('台湾1');
      const plain: SourceNodeIdentity = resolveSourceNodeIdentity('台湾1');
      expect(plain.structured).assertFalse();
      expect(plain.airport).assertEqual('');
      expect(plain.label).assertEqual('台湾1');
    });

    it('mintsUniqueOneToOnePairsForPrefixedAndPlainSiblings', 0, () => {
      // Live E2E §3: a source node literally named `前置 | ExampleAirport2 | 台湾1`
      // alongside the plain `台湾1` sibling used to mint the SAME transit /
      // chain name and mihomo rejected the config with `duplicate name`.
      const candidates: Array<ProxyNode> = [
        makeNode('前置 | ExampleAirport2 | 台湾1', 'tw1.exampleairport2.test', 443, 'ExampleAirport2'),
        makeNode('台湾1', 'tw2.exampleairport2.test', 443, 'ExampleAirport2')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(2);
      expect(out.fallbackMembers.length).assertEqual(2);
      // Both pairs are unique and 1:1 paired (dialer-proxy -> its own transit).
      const names: Array<string> = [];
      for (let i = 0; i < out.pairs.length; i++) {
        const pair: ChainPair = out.pairs[i];
        names.push(pair.transitName);
        names.push(pair.chainName);
        const dialer: string = yamlScalar(pair.landingYamlLines, 'dialer-proxy');
        expect(dialer).assertEqual(pair.transitName);
        expect(pair.transitYamlLines.join('\n').indexOf(pair.transitName)).assertLarger(-1);
      }
      expect(uniqueCount(names)).assertEqual(4);
      // Minted names never collide with the plain pool emissions either.
      for (let i = 0; i < out.pairs.length; i++) {
        expect(candidates[0].name === out.pairs[i].transitName).assertFalse();
        expect(candidates[1].name === out.pairs[i].transitName).assertFalse();
      }
      // ZERO duplicate_name validation errors.
      for (let i = 0; i < out.validationIssues.length; i++) {
        expect(out.validationIssues[i].code === ISSUE_DUPLICATE_NAME).assertFalse();
      }
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('escapedAndRawEmojiSiblingsMintDistinctNames', 0, () => {
      // Live E2E §3: `\U0001F1EF\U0001F1F5 日本01` and its raw `🇯🇵 日本01`
      // sibling are the SAME rendered name and must be disambiguated.
      const escaped: ProxyNode = makeNode('\\U0001F1EF\\U0001F1F5 日本01',
        'jp1.alpha.test', 443, 'Alpha');
      const raw: ProxyNode = makeNode('🇯🇵 日本01', 'jp2.alpha.test', 443, 'Alpha');
      const out = buildChainedPool([escaped, raw], chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(2);
      const transitNames: Array<string> = [];
      for (let i = 0; i < out.pairs.length; i++) {
        transitNames.push(out.pairs[i].transitName);
        expect(out.pairs[i].transitName.indexOf('🇯🇵 日本01')).assertLarger(-1);
      }
      expect(uniqueCount(transitNames)).assertEqual(2);
      for (let i = 0; i < out.validationIssues.length; i++) {
        expect(out.validationIssues[i].code === ISSUE_DUPLICATE_NAME).assertFalse();
      }
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('legacyLandingRoleParsesAsLanding', 0, () => {
      // `落地 | …` is a first-class legacy landing prefix (not a plain name).
      const parsed = parseStructuredName('落地 | 机场A | 🇯🇵 JP 01');
      expect(parsed.role).assertEqual('landing');
      expect(parsed.airport).assertEqual('机场A');
      expect(parsed.label).assertEqual('🇯🇵 JP 01');
    });

    it('nestedPrefixesKeepInnermostAirportInPool', 0, () => {
      // `Webshare | ExampleAirport | 前置 | ExampleAirport2 | 台湾1` strips BOTH layers and
      // mints from the innermost airport + fully stripped label.
      const candidates: Array<ProxyNode> = [
        makeNode('Webshare | ExampleAirport | 前置 | ExampleAirport2 | 台湾1', 'tw1.exampleairport2.test', 443, 'ExampleAirport')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(1);
      // ChainPair.airport keeps the SUBSCRIPTION tag; the minted NAME uses
      // the innermost embedded airport (ExampleAirport2) + stripped label.
      expect(out.pairs[0].airport).assertEqual('ExampleAirport');
      expect(out.pairs[0].transitName).assertEqual('前置 | ExampleAirport2 | 台湾1');
      // The fixture's landing name is `exit`, which is a genuine custom name
      // (NOT the legacy `落地出口` filler), so it is stamped verbatim.
      expect(out.pairs[0].chainName).assertEqual('exit | ExampleAirport2 | 台湾1');
      expect(out.pairs[0].chainName.indexOf('落地出口') >= 0).assertFalse();
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('exactDuplicateSourceNodesAreDroppedNotSuffixed', 0, () => {
      // Two candidates with the SAME source name can never coexist in mihomo:
      // the first wins, the duplicate is dropped (the historical prune
      // contract), while DIFFERENT names rendering the same label are
      // suffixed instead.
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('US 01', 'us2.alpha.test', 443, '机场A')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(1);
      expect(out.fallbackMembers.length).assertEqual(1);
      expect(out.validationIssues.length).assertEqual(0);
    });
  });

  // ------------------------------- settings memoization (Iter 17D)

  describe('proxySettingsMemoization', () => {
    it('servesRepeatedLoadAllFromCacheWithoutPreferenceReads', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      await prefs.putString('proxy.mode', ProxyMode.STANDARD);
      await prefs.putBoolean('proxy.enabled', true);
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);

      const first = await store.loadAll();
      expect(first.mode).assertEqual(ProxyMode.STANDARD);
      expect(first.enabled).assertTrue();
      const readsAfterFirst: number = prefs.reads;
      expect(readsAfterFirst).assertLarger(0);

      // Cold boot loads the SAME snapshot from several call sites
      // (AppCoordinator.init, getAutomationConfig, buildActiveConfig): the
      // repeat call must be an O(1) cache hit with zero preference reads.
      const second = await store.loadAll();
      expect(prefs.reads).assertEqual(readsAfterFirst);
      expect(second.mode).assertEqual(ProxyMode.STANDARD);
      expect(second.enabled).assertTrue();
      // Same mutability contract as before: the returned snapshot IS the
      // cached snapshot (identical to getCached()).
      expect(second === store.getCached()).assertTrue();
    });

    it('forceReloadBypassesTheMemoizedSnapshot', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      const first = await store.loadAll();
      expect(first.mode).assertEqual(ProxyMode.DIRECT);
      const readsAfterFirst: number = prefs.reads;

      // A writer OUTSIDE the facade is invisible to the memoized snapshot…
      await prefs.putString('proxy.mode', ProxyMode.CHAINED);
      const memoized = await store.loadAll();
      expect(memoized.mode).assertEqual(ProxyMode.DIRECT);
      expect(prefs.reads).assertEqual(readsAfterFirst);

      // …until an explicit forceReload performs a real disk read.
      const forced = await store.loadAll(true);
      expect(forced.mode).assertEqual(ProxyMode.CHAINED);
      expect(prefs.reads).assertLarger(readsAfterFirst);
    });

    it('saveMethodsKeepTheCachedSnapshotFreshInPlace', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      await store.loadAll();
      const readsAfterLoad: number = prefs.reads;

      // EVERY save*() must keep `cached` in exact lock-step (the memoization
      // precondition): mode, enabled, schedule (+ chain cooldown lock-step),
      // ports, group selection, refresh/auto-select toggles.
      await store.saveMode(ProxyMode.CHAINED);
      await store.saveEnabled(true);
      await store.saveAutoSchedule(30, 300, false);
      await store.savePorts(20000, 20001);
      await store.saveGroupSelection('Muse · 链式出口', '邻近优选池');
      await store.saveRefreshAfterSwitch(false);
      await store.saveAutoSelectOnStart(false);

      // The saving instance stayed fresh, so this is still a cache hit.
      const snap = await store.loadAll();
      expect(prefs.reads).assertEqual(readsAfterLoad);
      expect(snap.mode).assertEqual(ProxyMode.CHAINED);
      expect(snap.enabled).assertTrue();
      expect(snap.autoProbeIntervalSec).assertEqual(30);
      expect(snap.autoSwitchCooldownSec).assertEqual(300);
      expect(snap.autoSwitchEnabled).assertFalse();
      // The chain cooldown stays in lock-step with the auto schedule.
      expect(snap.chainAdvanced.switchCooldownSeconds).assertEqual(300);
      expect(snap.mixedPort).assertEqual(20000);
      expect(snap.controllerPort).assertEqual(20001);
      expect(snap.refreshAfterSwitch).assertFalse();
      expect(snap.autoSelectOnStart).assertFalse();
      expect(snap.groupSelections.length).assertEqual(1);
      expect(snap.groupSelections[0].group).assertEqual('Muse · 链式出口');
      expect(snap.groupSelections[0].node).assertEqual('邻近优选池');
    });

    it('siblingStoreSaveInvalidatesThisStoresMemoizedSnapshot', 0, async () => {
      // AppCoordinator and ProxyManager each own a ProxySettingsStore over the
      // SAME preferences file. A chain-config save through the coordinator's
      // store must be visible to the runtime store's next loadAll() — a stale
      // cache here would let automation believe the chain is still disabled.
      const prefs: CountingPrefs = new CountingPrefs();
      const coordinatorStore: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      const runtimeStore: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      const coordinatorSnap = await coordinatorStore.loadAll();
      const runtimeSnap = await runtimeStore.loadAll();
      expect(coordinatorSnap.chainAdvanced.enabled).assertFalse();
      expect(runtimeSnap.chainAdvanced.enabled).assertFalse();

      const next: ChainAdvancedConfig = chainConfigOf(20, 4);
      await coordinatorStore.saveChainAdvanced(next);

      const refreshed = await runtimeStore.loadAll();
      expect(refreshed.chainAdvanced.enabled).assertTrue();
      expect(refreshed.chainAdvanced.fallbackPoolSize).assertEqual(20);
      expect(refreshed.chainAdvanced.maxSlotsPerSharedHost).assertEqual(4);
      // The writing store itself stays on its in-sync cache.
      const readsBefore: number = prefs.reads;
      const coordinatorAgain = await coordinatorStore.loadAll();
      expect(prefs.reads).assertEqual(readsBefore);
      expect(coordinatorAgain.chainAdvanced.enabled).assertTrue();
    });

    it('chainSaveNeverResurrectsAStaleCooldownDraft', 0, async () => {
      // P2-20: the chain editor's 切换冷却 and the auto schedule's cooldown are
      // the same value under two keys; the auto schedule is the single source
      // of truth (it always wins at runtime). A stale editor draft must NOT
      // override the live schedule on save, or the next build/load reverts it.
      const prefs: CountingPrefs = new CountingPrefs();
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      await store.loadAll();
      // User tunes the auto schedule to 300 s.
      await store.saveAutoSchedule(60, 300, true);
      expect(store.getCached().autoSwitchCooldownSec).assertEqual(300);

      // A chain save carrying a STALE draft (1800 s) is overridden to 300.
      const draft: ChainAdvancedConfig = chainConfigOf(20, 4);
      draft.switchCooldownSeconds = 1800;
      await store.saveChainAdvanced(draft);
      // The draft object itself is normalized in place (AppCoordinator clone).
      expect(draft.switchCooldownSeconds).assertEqual(300);

      // Both the cached snapshot and the persisted JSON agree.
      const snap = await store.loadAll();
      expect(snap.chainAdvanced.switchCooldownSeconds).assertEqual(300);
      expect(snap.autoSwitchCooldownSec).assertEqual(300);
      expect(prefs.numbers.get('proxy.auto_switch_cooldown_sec')).assertEqual(300);
    });

    it('chainSaveKeepsAutoAndChainCooldownInLockStep', 0, async () => {
      // No auto schedule was ever tuned: a chain save must still leave the two
      // representations identical so a later load cannot drift them apart.
      const prefs: CountingPrefs = new CountingPrefs();
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      await store.loadAll();
      const draft: ChainAdvancedConfig = chainConfigOf(20, 4);
      draft.switchCooldownSeconds = 90;
      await store.saveChainAdvanced(draft);
      const snap = await store.loadAll();
      // The default auto cooldown (180) wins; the two fields never disagree.
      expect(snap.chainAdvanced.switchCooldownSeconds)
        .assertEqual(snap.autoSwitchCooldownSec);
    });
  });

  // ------------------- P2-18: idle node taps apply on the next boot

  describe('idleNodeTapPersistence', () => {
    it('standardIdleTapPersistsTheExitGroupSelection', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const manager: ProxyManagerImpl =
        await managerWithOneNode(prefs, false, ProxyMode.STANDARD);
      const ok: boolean = await manager.selectNode('Muse · 出口', 'JP 01');
      expect(ok).assertTrue();
      const raw: string = prefString(prefs, 'proxy.group_selections');
      expect(raw.indexOf('"group":"Muse · 出口"') > -1).assertTrue();
      expect(raw.indexOf('"node":"JP 01"') > -1).assertTrue();
      // The same one-shot preference also feeds the verified boot race.
      expect(prefString(prefs, 'proxy.pending_preferred_node')).assertEqual('JP 01');
    });

    it('standardConfigHoistsThePersistedNodeToTheExitGroupHead', 0, () => {
      const nodes: Array<ProxyNode> = [
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('US 01', 'us1.alpha.test', 443, '机场A')
      ];
      const input: BuildConfigInput =
        makeBuildInput(makeData(nodes, []), ProxyMode.STANDARD, undefined);
      input.groupSelections.set('Muse · 出口', 'US 01');
      const yaml: string = ConfigBuilder.buildMihomoConfig(input);
      // `store-selected: false` boots a select group on its FIRST member: the
      // persisted idle tap must therefore be hoisted to the head.
      expect(yaml.indexOf('  - name: "Muse · 出口"\n' +
        '    type: select\n' +
        '    proxies:\n' +
        '      - "US 01"\n' +
        '      - "JP 01"')).assertLarger(-1);
      // A stale / unknown selection never reorders the boot default.
      const stale: BuildConfigInput =
        makeBuildInput(makeData(nodes, []), ProxyMode.STANDARD, undefined);
      stale.groupSelections.set('Muse · 出口', 'ghost-node');
      const staleYaml: string = ConfigBuilder.buildMihomoConfig(stale);
      expect(staleYaml.indexOf('  - name: "Muse · 出口"\n' +
        '    type: select\n' +
        '    proxies:\n' +
        '      - "JP 01"\n' +
        '      - "US 01"')).assertLarger(-1);
    });

    it('chainedIdleTapStoresAPendingTwoHopPreferenceNotAPlainMember', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const manager: ProxyManagerImpl =
        await managerWithOneNode(prefs, true, ProxyMode.CHAINED);
      const ok: boolean = await manager.selectNode('Muse · 链式出口', 'JP 01');
      expect(ok).assertTrue();
      // The pinned value is the PLAIN transit. The chain composer mints it as
      // a REAL 2-hop landing chain on the next config build — the fail-closed
      // CHAINED invariant is preserved because this is never emitted as a
      // group member by itself.
      expect(prefString(prefs, 'proxy.pending_preferred_node')).assertEqual('JP 01');
      // The chain exit group delegates to the chain pool; the plain node is
      // never persisted as a chained selection (that was the P2-18 bug).
      const raw: string = prefString(prefs, 'proxy.group_selections');
      expect(raw.indexOf('"group":"Muse · 链式出口"')).assertLarger(-1);
      expect(raw.indexOf('"node":"自动容灾优选"')).assertLarger(-1);
      expect(raw.indexOf('"node":"JP 01"')).assertEqual(-1);
      // A fresh manager over the same preferences (process relaunch) restores
      // the preference BEFORE the first config build.
      const relaunched: ProxyManagerImpl = new ProxyManagerImpl(null);
      relaunched.wireDependencies(prefs, new MemoryVault(), null);
      expect(relaunched.getPreferredChainNode()).assertEqual('JP 01');
    });

    it('chainedIdleTapRejectsANodeOutsideTheLoadedPool', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const manager: ProxyManagerImpl =
        await managerWithOneNode(prefs, true, ProxyMode.CHAINED);
      const ok: boolean = await manager.selectNode('Muse · 链式出口', 'ghost-node');
      expect(ok).assertFalse();
      expect(prefString(prefs, 'proxy.pending_preferred_node')).assertEqual('');
    });

    it('pendingPreferenceRoundTripsAndClearsThroughSettings', 0, async () => {
      const prefs: CountingPrefs = new CountingPrefs();
      const store: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      await store.savePendingPreferredNode('US 01');
      expect(store.getCached().pendingPreferredNode).assertEqual('US 01');
      expect(prefString(prefs, 'proxy.pending_preferred_node')).assertEqual('US 01');
      // A sibling store (AppCoordinator <-> ProxyManager) sees the value.
      const sibling: ProxySettingsStore = new ProxySettingsStore(prefs, null);
      const snap = await sibling.loadAll();
      expect(snap.pendingPreferredNode).assertEqual('US 01');
      await sibling.clearPendingPreferredNode();
      expect(prefString(prefs, 'proxy.pending_preferred_node')).assertEqual('');
      const after = await sibling.loadAll(true);
      expect(after.pendingPreferredNode).assertEqual('');
    });

    it('preferredIdleNodeIsMintedAsARealTwoHopChainNotAOneHopMember', 0, () => {
      // The persisted idle-tap preference is a PLAIN transit; ChainBuilder
      // must guarantee it as a strict `<landing> | <airport> | <label>` chain
      // and NEVER admit the plain 1-hop name into the chained pool.
      const candidates: Array<ProxyNode> = [
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('US 01', 'us1.alpha.test', 443, '机场A')
      ];
      const out = buildChainedPool(candidates, chainConfigOf(20, 4), 'secret',
        new Map<string, number>(), new Set<string>(), '', 'JP 01');
      expect(out.fallbackMembers.length > 0).assertTrue();
      const first: StructuredNodeName = parseStructuredName(out.fallbackMembers[0]);
      expect(first.role).assertEqual('landing');
      expect(first.label.indexOf('JP 01') > -1).assertTrue();
      expect(out.fallbackMembers.indexOf('JP 01')).assertEqual(-1);
      expect(out.validationIssues.length).assertEqual(0);
    });

    it('freshTimeoutSampleReplacesAStalePositiveMeasurement', 0, () => {
      // P2-15 regression: a fresh heartbeat-confirmed failure (recorded as 0)
      // must win over the older positive sample in the UI / pool-health view.
      const prefs: CountingPrefs = new CountingPrefs();
      const manager: ProxyManagerImpl = new ProxyManagerImpl(null);
      manager.wireDependencies(prefs, new MemoryVault(), null);
      const chainName: string = '落地出口 | 机场A | JP 01';
      manager.syncDelayFromExternalProbe(chainName, 220);
      expect(manager.getMeasuredDelays().get(chainName)).assertEqual(220);
      manager.syncDelayFromExternalProbe(chainName, -1);
      expect(manager.getMeasuredDelays().get(chainName)).assertEqual(0);
    });
  });

  // ------------------------- chained landing UDP policy (Iter 17D)

  describe('chainedLandingUdpPolicy', () => {
    it('disablesUdpOnEveryUdpCapableLandingProtocol', 0, () => {
      // SOCKS5 / VLESS / Trojan outbounds CAN relay UDP in mihomo, but this
      // 2-hop residential exit is TCP-only by policy (`disable-udp: true`
      // chain groups + UDP/QUIC kill rules), so no landing UDP relay buffer
      // may ever be allocated.
      const protocols: Array<LandingProtocol> = [
        LandingProtocol.SOCKS5, LandingProtocol.VLESS, LandingProtocol.TROJAN
      ];
      for (let i = 0; i < protocols.length; i++) {
        const lines: Array<string> = buildLandingProxyLines('chain', 'transit',
          landingWithProtocol(protocols[i], 'exit.example.test', true), 'secret');
        const joined: string = lines.join('\n');
        expect(joined.indexOf('udp: false')).assertLarger(-1);
        expect(joined.indexOf('udp: true')).assertEqual(-1);
        // The 1:1 dialer reference stays the LAST key of every block.
        expect(lines[lines.length - 1]).assertEqual('  dialer-proxy: "transit"');
      }
    });

    it('keepsTheVerifiedHttpShapeWithoutAUdpKey', 0, () => {
      // The mihomo HTTP outbound has no UDP relay at all, so there is nothing
      // to disable: the verified 6-key + dialer-proxy shape stays byte-exact.
      const lines: Array<string> = buildLandingProxyLines('chain', 'transit',
        landingWithProtocol(LandingProtocol.HTTP, '', false), 'secret');
      expect(lines.length).assertEqual(7);
      expect(lines.join('\n').indexOf('udp')).assertEqual(-1);
    });

    it('chainedPoolEmitsUdpFalseOnEveryLandingBlock', 0, () => {
      const cfg: ChainAdvancedConfig = chainConfigOf(20, 4);
      cfg.landing = landingWithProtocol(LandingProtocol.VLESS, 'exit.example.test', true);
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp1.beta.test', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, cfg, 'uuid-secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(2);
      for (let i = 0; i < out.pairs.length; i++) {
        const landingYaml: string = out.pairs[i].landingYamlLines.join('\n');
        expect(landingYaml.indexOf('udp: false')).assertLarger(-1);
        expect(landingYaml.indexOf('udp: true')).assertEqual(-1);
      }
      // No emitted proxy (transit fixture included) ever enables UDP.
      expect(out.extraProxiesYaml.join('\n').indexOf('udp: true')).assertEqual(-1);
    });
  });

  // --------------------- large-pool mint cache (Iter 17D)

  describe('largePoolMintDeterminism', () => {
    it('mintsUniquePairsFor180NodesAcrossThreeAirports', 0, () => {
      // Cold-boot scale: 3 airports x 60 nodes. The minted airport/label and
      // plain name are resolved ONCE per node and cached on the row.
      const candidates: Array<ProxyNode> = [];
      const airports: Array<string> = ['机场A', '机场B', '机场C'];
      for (let a = 0; a < airports.length; a++) {
        for (let i = 0; i < 60; i++) {
          const name: string = 'N' + a.toString() + '-' + i.toString();
          const server: string = 'h' + a.toString() + '-' + i.toString() + '.alpha.test';
          candidates.push(makeNode(name, server, 443, airports[a]));
        }
      }
      const out: ChainBuildOutput = buildChainedPool(candidates,
        chainConfigOf(180, 4), 'secret', new Map<string, number>(),
        new Set<string>(), '');
      expect(out.pairs.length).assertEqual(180);
      expect(out.fallbackMembers.length).assertEqual(180);
      const names: Array<string> = [];
      for (let i = 0; i < out.pairs.length; i++) {
        names.push(out.pairs[i].transitName);
        names.push(out.pairs[i].chainName);
      }
      expect(uniqueCount(names)).assertEqual(360);
      expect(out.validationIssues.length).assertEqual(0);
      // One bypass domain per unique transit host.
      expect(out.airportBypassDomains.length).assertEqual(180);
      // Output is 100% deterministic across runs (caching changed nothing).
      const again: ChainBuildOutput = buildChainedPool(candidates,
        chainConfigOf(180, 4), 'secret', new Map<string, number>(),
        new Set<string>(), '');
      expect(again.extraProxiesYaml.join('\n'))
        .assertEqual(out.extraProxiesYaml.join('\n'));
      expect(again.extraGroupsYaml.join('\n')).assertEqual(out.extraGroupsYaml.join('\n'));
      expect(again.fallbackMembers.join('|')).assertEqual(out.fallbackMembers.join('|'));
    });

    it('pinnedTransitMatchesStructuredAirportAndLabelFromTheMintCache', 0, () => {
      // SINGLE_NODE pinning resolves through the CACHED row airport/label
      // (not a re-parse of the source name): `Webshare | 机场B | JP 01`
      // matches the `JP 01` node of 机场B by airport + label.
      const cfg: ChainAdvancedConfig = chainConfigOf(20, 4);
      cfg.transitMode = TransitSelectionMode.SINGLE_NODE;
      cfg.pinnedTransitNode = 'Webshare | 机场B | JP 01';
      const candidates: Array<ProxyNode> = [
        makeNode('US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('JP 01', 'jp2.beta.test', 443, '机场B')
      ];
      const out = buildChainedPool(candidates, cfg, 'secret',
        new Map<string, number>(), new Set<string>(), '');
      expect(out.pairs.length).assertEqual(1);
      expect(out.pairs[0].transitName).assertEqual('前置 | 机场B | JP 01');
      expect(out.pairs[0].chainName).assertEqual('exit | 机场B | JP 01');
    });
  });
}
