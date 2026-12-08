/**
 * DualModeAndMultiPoolE2E.test.ets — exhaustive, deterministic end-to-end
 * stress suite for the dual-mode (普通 Clash / 链式 Webshare) proxy stack.
 *
 * Covers the full /goal surface:
 *  1. Pure-TS subscription fallback (native mihomo normalizer unavailable):
 *     direct Clash YAML (block + inline flow mappings), Base64-wrapped YAML,
 *     Base64-wrapped V2Ray URI lists (ss/vmess/vless/trojan), the 8 MB cap,
 *     reserved-builtin (DIRECT) and structural junk blocking.
 *  2. Standard Clash mode over a 3-airport merged pool: duplicate-name
 *     disambiguation, junk banners, credential-rotation signatures, and the
 *     generated YAML (UDP/STUN/QUIC rejects, ipv6 off, MATCH exit, DIRECT-free
 *     exit group).
 *  3. Chained proxy advanced settings for ALL FOUR landing protocols
 *     (HTTP/SOCKS5/VLESS/TROJAN): validation, special-character secrets,
 *     airport-bypass on/off + rule ordering after the muse.ai pin, single-node
 *     transit pinning (fail closed), and a DIRECT/auto-select-free exit group.
 *  4. OpenWrt v3.1 near-only lifecycle: cold start never probes FAR, warm
 *     reserve ticks stay NEAR, 2-hop exit outages never poison the shared
 *     front host, failover prefers verified NEAR (even against a 35 ms US
 *     node), a proven total NEAR outage falls back to FAR, and NEAR recovery
 *     promotes back to near-only after restoreWaitSec.
 *  5. Multi-account isolation: 5 unique fingerprint profiles (devices +
 *     timezones + hashes), delete/recreate timezone reuse, WebRTC/Intl/Date
 *     script hardening, one-shot storage replay guard, lastUrl sanitization,
 *     and the fail-closed gate across DISABLE_PROXY / cellular / STARTING /
 *     ERROR / verified RUNNING.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/DualModeAndMultiPoolE2E.test.ets and
 * entry/src/ohosTest/ets/test/DualModeAndMultiPoolE2E.test.ets — keep both in
 * sync; only the import paths differ. NO real credentials, hosts or IPs
 * appear here (reserved `.test` hostnames only).
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  ChainAdvancedConfig,
  HopAttributionResult,
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  RegionTier,
  TransitSelectionMode
} from '../../../main/ets/contracts/ProxyContracts';
import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType,
  SsidMatchMode,
  WifiSsidRule
} from '../../../main/ets/contracts/NetworkAutomationContracts';
import {
  MAX_SUBSCRIPTION_BODY_BYTES,
  normalizeSubscriptionFallback,
  ParsedSubscriptionData,
  parseSubscriptionTextFallback,
  SubscriptionLoader,
  SubscriptionParseResult
} from '../../../main/ets/proxy/subscription/SubscriptionLoader';
import {
  mergeSubscriptionPools,
  PooledSubscriptionInput
} from '../../../main/ets/proxy/subscription/Subscriptions';
import {
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  filterRealProxyNodes
} from '../../../main/ets/proxy/config/ConfigBuilder';
import {
  buildChainedPool,
  GROUP_FALLBACK,
  GROUP_NEAR,
  GROUP_PRIMARY,
  GROUP_REMOTE,
  isValidBypassHost
} from '../../../main/ets/proxy/chain/ChainBuilder';
import { ChainBuildOutput } from '../../../main/ets/proxy/chain/ChainModel';
import {
  NodeTopologyMeta,
  PoolTier,
  StickyHealthController,
  StickyProbeFn,
  StickySwitchFn
} from '../../../main/ets/proxy/chain/StickyHealthController';
import {
  computePoolSignature,
  computeProxyGateView,
  ProxyGateView
} from '../../../main/ets/proxy/core/ProxyRecoveryPolicy';
import { upgradeAutomationActionForChain } from '../../../main/ets/proxy/core/ProxyManager';
import { evaluateNetworkPolicy } from '../../../main/ets/proxy/core/NetworkAutoRuleEngine';
import {
  computeFingerprintHash,
  generateUniqueMobileFingerprint
} from '../../../main/ets/fingerprint/FingerprintGenerator';
import { buildFingerprintDocumentStartScript } from '../../../main/ets/fingerprint/FingerprintScriptBuilder';
import {
  buildStorageRestoreGuardKey,
  buildStorageRestoreScript
} from '../../../main/ets/profiles/SessionIsolator';
import { sanitizePersistedLastUrl } from '../../../main/ets/profiles/ProfileRepository';
import { MobileUsFingerprint, StorageSnapshot } from '../../../main/ets/contracts/ProfileContracts';

// ---------------------------------------------------------------- fixtures

/** Fixture node with protocol-shaped YAML lines. */
function makeNode(name: string, type: string, server: string, port: number,
  airport: string): ProxyNode {
  const lines: Array<string> = [];
  lines.push('- name: ' + name);
  lines.push('  type: ' + type);
  lines.push('  server: ' + server);
  lines.push('  port: ' + port.toString());
  if (type === 'vless') {
    lines.push('  uuid: 00000000-0000-4000-8000-000000000000');
    lines.push('  tls: true');
    lines.push('  reality-opts:');
    lines.push('    public-key: REDACTED-PUBLIC-KEY');
  } else if (type === 'trojan') {
    lines.push('  password: fixture-trojan-pass');
    lines.push('  sni: exit.webshare.test');
  } else if (type === 'ss') {
    lines.push('  cipher: aes-128-gcm');
    lines.push('  password: fixture-ss-pass');
  }
  const node: ProxyNode = {
    name: name,
    type: type,
    server: server,
    port: port,
    lines: lines,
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

/** Deep-enough clone so signature tests never touch the base fixture. */
function cloneNode(node: ProxyNode): ProxyNode {
  const copy: ProxyNode = {
    name: node.name,
    type: node.type,
    server: node.server,
    port: node.port,
    lines: node.lines.slice(),
    airport: node.airport,
    regionCode: node.regionCode,
    regionLabel: node.regionLabel,
    regionTier: node.regionTier,
    isNativeTag: node.isNativeTag,
    delayMs: node.delayMs,
    alive: node.alive
  };
  return copy;
}

/** Replace one exact line (credential rotation simulation). */
function replaceLine(lines: Array<string>, from: string, to: string): void {
  for (let i = 0; i < lines.length; i++) {
    if (lines[i] === from) {
      lines[i] = to;
      return;
    }
  }
}

function makeGroup(name: string, type: string, members: Array<string>): ProxyGroup {
  const group: ProxyGroup = { name: name, type: type, members: members, now: '' };
  return group;
}

function dataOf(proxies: Array<ProxyNode>, groups: Array<ProxyGroup>): ParsedSubscriptionData {
  const data: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: [],
    rules: []
  };
  return data;
}

function poolInput(subscriptionName: string,
  data: ParsedSubscriptionData): PooledSubscriptionInput {
  const input: PooledSubscriptionInput = {
    subscriptionName: subscriptionName,
    data: data
  };
  return input;
}

function landingOf(protocol: LandingProtocol, username: string, sni: string,
  skipCertVerify: boolean): LandingExitConfig {
  const landing: LandingExitConfig = {
    enabled: true,
    name: 'Webshare exit',
    protocol: protocol,
    server: protocol === LandingProtocol.HTTP ? 'exit.webshare.test' : 'exit2.webshare.test',
    port: protocol === LandingProtocol.SOCKS5 ? 1080 : 443,
    username: username,
    passwordEncrypted: 'vault://cipher-payload',
    uuidOrSecretEncrypted: '',
    sni: sni,
    skipCertVerify: skipCertVerify
  };
  return landing;
}

function chainConfigOf(landing: LandingExitConfig, mode: TransitSelectionMode,
  pinned: string, bypass: boolean): ChainAdvancedConfig {
  const cfg: ChainAdvancedConfig = {
    enabled: true,
    transitMode: mode,
    pinnedTransitNode: pinned,
    landing: landing,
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

/** Three near-region transits across two airports. */
function chainCandidates(): Array<ProxyNode> {
  const nodes: Array<ProxyNode> = [
    makeNode('🇭🇰香港01', 'vless', 'hk1.exampleairport.test', 443, 'ExampleAirport'),
    makeNode('🇯🇵AWS-JP10 | ISP-Recommended', 'vless', 'jp1.exampleairport.test', 443, 'ExampleAirport'),
    makeNode('🇸🇬新加坡01', 'vless', 'sg1.example-airport.test', 443, 'example-airport')
  ];
  return nodes;
}

function buildPoolWith(landing: LandingExitConfig, mode: TransitSelectionMode,
  pinned: string, bypass: boolean): ChainBuildOutput {
  return buildChainedPool(chainCandidates(), chainConfigOf(landing, mode, pinned, bypass),
    'fixture-landing-secret', new Map<string, number>(), new Set<string>(), '');
}

function injectionOf(out: ChainBuildOutput, bypass: boolean): ChainConfigInjection {
  const injection: ChainConfigInjection = {
    enabled: true,
    extraProxiesYaml: out.extraProxiesYaml,
    extraGroupsYaml: out.extraGroupsYaml,
    primaryExitGroupName: out.primaryExitGroupName,
    airportBypassDomains: out.airportBypassDomains,
    rejectOverseasQuic: true,
    bypassAirportDomains: bypass
  };
  return injection;
}

function buildInputOf(parsed: ParsedSubscriptionData,
  chain: ChainConfigInjection | undefined): BuildConfigInput {
  const selections: Map<string, string> = new Map<string, string>();
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'fixture-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: parsed,
    groupSelections: selections,
    mode: chain !== undefined ? ProxyMode.CHAINED : ProxyMode.STANDARD,
    chainInjection: chain,
    preferUsOrder: true
  };
  return input;
}

/** The `proxies:` line of the generated group block named `groupName`. */
function groupProxiesLine(yaml: string, groupName: string): string {
  const lines: Array<string> = yaml.split('\n');
  const marker: string = '- name: "' + groupName + '"';
  for (let i = 0; i < lines.length; i++) {
    if (lines[i].trim() === marker) {
      for (let j = i + 1; j < lines.length; j++) {
        const t: string = lines[j].trim();
        if (t.startsWith('proxies:')) {
          if (t.indexOf('[') >= 0) {
            return t;
          }
          // Block list: fold the following `- "member"` items into one line.
          let combined: string = t;
          for (let k = j + 1; k < lines.length; k++) {
            const member: string = lines[k].trim();
            if (member.startsWith('- ')) {
              combined += ' ' + member;
              continue;
            }
            break;
          }
          return combined;
        }
        if (t.startsWith('- name:')) {
          break;
        }
      }
    }
  }
  return '';
}

/** Number of unique names in a list. */
function uniqueCount(names: Array<string>): number {
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < names.length; i++) {
    seen.add(names[i]);
  }
  return seen.size;
}

function listContains(list: Array<string>, value: string): boolean {
  return list.indexOf(value) >= 0;
}

/** Find a merged group by exact name (null when absent). */
function findGroupByName(groups: Array<ProxyGroup>, name: string): ProxyGroup | null {
  for (let i = 0; i < groups.length; i++) {
    if (groups[i].name === name) {
      return groups[i];
    }
  }
  return null;
}

/** Sticky probe recorder. */
class ProbeLog {
  probed: Array<string> = [];
}

function probeFromDelays(delays: Map<string, number>, log: ProbeLog): StickyProbeFn {
  return (nodeName: string, url: string, timeoutMs: number): Promise<number> => {
    log.probed.push(nodeName);
    const delay: number | undefined = delays.get(nodeName);
    return Promise.resolve(delay !== undefined ? delay : -1);
  };
}

/** Sticky switch recorder. */
class SwitchLog {
  calls: number = 0;
  node: string = '';
  tier: PoolTier | null = null;
  reason: string = '';
}

function switchRecorder(log: SwitchLog): StickySwitchFn {
  return (nodeName: string, tier: PoolTier, reason: string): Promise<boolean> => {
    log.calls++;
    log.node = nodeName;
    log.tier = tier;
    log.reason = reason;
    return Promise.resolve(true);
  };
}

function topologyMeta(name: string, frontName: string, frontHost: string,
  provider: string): NodeTopologyMeta {
  const meta: NodeTopologyMeta = {
    name: name,
    frontName: frontName,
    frontHost: frontHost,
    provider: provider,
    tier: PoolTier.NEAR
  };
  return meta;
}

function farTopologyMeta(name: string): NodeTopologyMeta {
  const meta: NodeTopologyMeta = {
    name: name,
    frontName: '',
    frontHost: 'us1.exampleairport.test',
    provider: 'ExampleAirport',
    tier: PoolTier.FAR
  };
  return meta;
}

/** Gate snapshot fixture. */
function emptyTraffic(): ProxyTraffic {
  const traffic: ProxyTraffic = { uploadBytes: 0, downloadBytes: 0, activeConnections: 0 };
  return traffic;
}

function emptyAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: 0,
    frontDelayMs: 0,
    overheadMs: 0,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}

function snapshotOf(state: ProxyRuntimeState, mode: ProxyMode, verified: boolean,
  lastError: string): ProxySnapshot {
  const snapshot: ProxySnapshot = {
    state: state,
    mode: mode,
    activeSubscriptionId: '',
    activeGroup: GROUP_PRIMARY,
    activeNode: 'node-a',
    activeDelayMs: 120,
    mixedPort: 17890,
    controllerPort: 19090,
    traffic: emptyTraffic(),
    attribution: emptyAttribution(),
    lastError: lastError,
    verifiedExitReady: verified,
    gateReason: ''
  };
  return snapshot;
}

// Base64 fixtures (fictional `.test` hosts only; generated offline).
/** `aes-128-gcm:fixture-pass@ss.example.test:8388`. */
const SS_LEGACY_B64: string =
  'YWVzLTEyOC1nY206Zml4dHVyZS1wYXNzQHNzLmV4YW1wbGUudGVzdDo4Mzg4';
/** vmess JSON: VM Node / vm.example.test:443 / ws / tls. */
const VMESS_B64: string =
  'eyJ2IjoiMiIsInBzIjoiVk0gTm9kZSIsImFkZCI6InZtLmV4YW1wbGUudGVzdCIsInBvcnQiOiI0NDMiLCJpZCI6IjEx' +
  'MTExMTExLTExMTEtNDExMS04MTExLTExMTExMTExMTExMSIsImFpZCI6IjAiLCJuZXQiOiJ3cyIsImhvc3QiOiJ2bS5l' +
  'eGFtcGxlLnRlc3QiLCJwYXRoIjoiL3dzIiwidGxzIjoidGxzIn0=';
/** The 4-URI list (ss legacy + vmess + vless ws + trojan). */
const URI_LIST_B64: string =
  'c3M6Ly9ZV1Z6TFRFeU9DMW5ZMjA2Wm1sNGRIVnlaUzF3WVhOelFITnpMbVY0WVcxd2JHVXVkR1Z6ZERvNE16ZzQj' +
  'U1MlMjBOb2RlCnZtZXNzOi8vZXlKMklqb2lNaUlzSW5Ceklqb2lWazBnVG05a1pTSXNJbUZrWkNJNkluWnRMbVY0' +
  'WVcxd2JHVXVkR1Z6ZENJc0luQnZjblFpT2lJME5ETWlMQ0pwWkNJNklqRXhNVEV4TVRFeExURXhNVEV0TkRFeE1T' +
  'MDRNVEV4TFRFeE1URXhNVEV4TVRFeE1TSXNJbUZwWkNJNklqQWlMQ0p1WlhRaU9pSjNjeUlzSW1odmMzUWlPaUoy' +
  'YlM1bGVHRnRjR3hsTG5SbGMzUWlMQ0p3WVhSb0lqb2lMM2R6SWl3aWRHeHpJam9pZEd4ekluMD0Kdmxlc3M6Ly8y' +
  'MjIyMjIyMi0yMjIyLTQyMjItODIyMi0yMjIyMjIyMjIyMjJAdmwuZXhhbXBsZS50ZXN0OjQ0Mz9lbmNyeXB0aW9u' +
  'PW5vbmUmc2VjdXJpdHk9dGxzJnNuaT12bC5leGFtcGxlLnRlc3QmdHlwZT13cyZwYXRoPSUyRndzI1ZMJTIwTm9k' +
  'ZQp0cm9qYW46Ly9maXh0dXJlLXRyb2phbkB0ai5leGFtcGxlLnRlc3Q6NDQzP3NuaT10ai5leGFtcGxlLnRlc3Qm' +
  'YWxsb3dJbnNlY3VyZT0xI1RKJTIwTm9kZQ==';
/** Base64-wrapped 1-node Clash YAML. */
const YAML_B64: string =
  'cHJveGllczoKICAtIG5hbWU6ICJCNjQgSEsiCiAgICB0eXBlOiB2bGVzcwogICAgc2VydmVyOiBoazkuYjY0LnRl' +
  'c3QKICAgIHBvcnQ6IDQ0MwogICAgdXVpZDogMzMzMzMzMzMtMzMzMy00MzMzLTgzMzMtMzMzMzMzMzMzMzMzCiAg' +
  'ICB0bHM6IHRydWUK';

/**
 * P1-6 parity fixture (LF): block + inline flow proxy mappings, an inline
 * flow group list AND a block group list, a `rule-providers:` block and a
 * `rules:` list — i.e. every section `parseYaml` touches, in one body.
 */
const PARITY_YAML_LF: string =
  'mixed-port: 7890\n' +
  'allow-lan: false\n' +
  'proxies:\n' +
  '  - name: "🇭🇰 HK01"\n' +
  '    type: vless\n' +
  '    server: hk1.exampleairport.test\n' +
  '    port: 443\n' +
  '    uuid: 00000000-0000-4000-8000-000000000000\n' +
  '    tls: true\n' +
  '    reality-opts:\n' +
  '      public-key: REDACTED-PUBLIC-KEY\n' +
  '  - {name: SG-SS, type: ss, server: sg.bp.test, port: 8443, cipher: aes-128-gcm, ' +
  'password: "p#1: x"}\n' +
  '  - name: DIRECT\n' +
  '    type: ss\n' +
  '    server: bait.bp.test\n' +
  '    port: 443\n' +
  '    cipher: aes-128-gcm\n' +
  '    password: bait\n' +
  '  - name: 剩余流量：1TB\n' +
  '    type: ss\n' +
  '    server: ""\n' +
  '    port: 0\n' +
  'proxy-groups:\n' +
  '  - name: Auto\n' +
  '    type: url-test\n' +
  '    proxies: ["🇭🇰 HK01", "SG-SS", DIRECT]\n' +
  '  - name: Manual\n' +
  '    type: select\n' +
  '    proxies:\n' +
  '      - SG-SS\n' +
  '      - "🇭🇰 HK01"\n' +
  'rule-providers:\n' +
  '  reject:\n' +
  '    type: http\n' +
  '    behavior: domain\n' +
  '    url: "https://rules.example.test/reject.yaml"\n' +
  '    path: ./ruleset/reject.yaml\n' +
  '    interval: 86400\n' +
  'rules:\n' +
  '  - DOMAIN-SUFFIX,muse.ai,Manual\n' +
  '  - RULE-SET,reject,REJECT\n' +
  '  - MATCH,Auto\n';

/**
 * P1-6 parity fixture: 5 nodes across 3 airports (duplicate display name
 * across airports) with Go yaml.v3-style ZERO-INDENT group/rules lists.
 */
const PARITY_MULTI_AIRPORT_YAML: string =
  'proxies:\n' +
  '- name: "🇭🇰香港01"\n' +
  '  type: vless\n' +
  '  server: hk1.exampleairport.test\n' +
  '  port: 443\n' +
  '  uuid: 00000000-0000-4000-8000-000000000001\n' +
  '  tls: true\n' +
  '- name: "🇯🇵AWS-JP10 | ISP-Recommended"\n' +
  '  type: vless\n' +
  '  server: jp1.exampleairport.test\n' +
  '  port: 443\n' +
  '  uuid: 00000000-0000-4000-8000-000000000002\n' +
  '  tls: true\n' +
  '- name: "🇭🇰香港01"\n' +
  '  type: trojan\n' +
  '  server: hk2.example-airport.test\n' +
  '  port: 443\n' +
  '  password: fixture-trojan-pass\n' +
  '  sni: exit.webshare.test\n' +
  '- name: "🇸🇬新加坡01"\n' +
  '  type: trojan\n' +
  '  server: sg2.example-airport.test\n' +
  '  port: 443\n' +
  '  password: fixture-trojan-pass\n' +
  '  sni: exit.webshare.test\n' +
  '- name: "🇺🇸美国Trojan1"\n' +
  '  type: trojan\n' +
  '  server: us3.exampleairport2.test\n' +
  '  port: 443\n' +
  '  password: fixture-trojan-pass\n' +
  '  sni: exit.webshare.test\n' +
  'proxy-groups:\n' +
  '- name: ExampleAirport Auto\n' +
  '  type: url-test\n' +
  '  proxies:\n' +
  '  - "🇭🇰香港01"\n' +
  '  - "🇯🇵AWS-JP10 | ISP-Recommended"\n' +
  '- name: example-airport Auto\n' +
  '  type: url-test\n' +
  '  proxies:\n' +
  '  - "🇭🇰香港01"\n' +
  '  - "🇸🇬新加坡01"\n' +
  '- name: Merge\n' +
  '  type: select\n' +
  '  proxies: ["🇭🇰香港01", "🇸🇬新加坡01", "🇺🇸美国Trojan1"]\n' +
  'rules:\n' +
  '- DOMAIN-SUFFIX,muse.ai,Merge\n' +
  '- MATCH,Merge\n';

/** JSON signature of a parsed node — every parser-owned field included. */
function nodeSignature(node: ProxyNode): string {
  return JSON.stringify(node);
}

/** JSON signature of a parsed group (name, type, members, now). */
function groupSignature(group: ProxyGroup): string {
  return JSON.stringify(group);
}

/**
 * P1-6 parity assertion: `parseYaml(yaml)` must return bit-identical
 * proxies, groups, ruleProviders and rules compared to the four individual
 * section parsers (which now split the body themselves as thin wrappers).
 */
function expectParseYamlParity(yaml: string): ParsedSubscriptionData {
  const combined: ParsedSubscriptionData = SubscriptionLoader.parseYaml(yaml);
  const proxies: Array<ProxyNode> = SubscriptionLoader.parseProxies(yaml);
  const groups: Array<ProxyGroup> = SubscriptionLoader.parseGroups(yaml);
  const ruleProviders: Array<string> = SubscriptionLoader.parseRuleProviders(yaml);
  const rules: Array<string> = SubscriptionLoader.parseRules(yaml);

  expect(combined.proxies.length).assertEqual(proxies.length);
  for (let i = 0; i < proxies.length; i++) {
    expect(nodeSignature(combined.proxies[i])).assertEqual(nodeSignature(proxies[i]));
  }
  expect(combined.groups.length).assertEqual(groups.length);
  for (let i = 0; i < groups.length; i++) {
    expect(groupSignature(combined.groups[i])).assertEqual(groupSignature(groups[i]));
  }
  expect(JSON.stringify(combined.ruleProviders)).assertEqual(JSON.stringify(ruleProviders));
  expect(JSON.stringify(combined.rules)).assertEqual(JSON.stringify(rules));
  return combined;
}

// ------------------------------------------------------------------ suites

export default function dualModeAndMultiPoolE2ETest() {
  describe('dualModeAndMultiPoolE2E', () => {

    // ======================================================================
    // 1. Pure-TS subscription fallback
    // ======================================================================
    describe('pureTsClashFallback', () => {
      it('parsesBlockAndFlowMappingsAndBlocksBuiltinAndJunk', 0, () => {
        const yaml: string =
          'mixed-port: 7890\n' +
          'proxies:\n' +
          '  - name: "🇭🇰 HK01"\n' +
          '    type: vless\n' +
          '    server: hk1.exampleairport.test\n' +
          '    port: 443\n' +
          '    uuid: 00000000-0000-4000-8000-000000000000\n' +
          '    tls: true\n' +
          '    reality-opts:\n' +
          '      public-key: REDACTED-PUBLIC-KEY\n' +
          '  - {name: BP-SS, type: ss, server: sg.bp.test, port: 8443, cipher: aes-128-gcm, ' +
          'password: "p#1: x"}\n' +
          '  - name: DIRECT\n' +
          '    type: ss\n' +
          '    server: bait.bp.test\n' +
          '    port: 443\n' +
          '    cipher: aes-128-gcm\n' +
          '    password: bait\n' +
          '  - name: 剩余流量：1TB\n' +
          '    type: ss\n' +
          '    server: ""\n' +
          '    port: 0\n' +
          'proxy-groups:\n' +
          '  - name: Auto\n' +
          '    type: url-test\n' +
          '    proxies: ["🇭🇰 HK01", "BP-SS", DIRECT]\n' +
          '  - name: Manual\n' +
          '    type: select\n' +
          '    proxies:\n' +
          '      - BP-SS\n' +
          '      - "🇭🇰 HK01"\n';

        const result: SubscriptionParseResult = parseSubscriptionTextFallback(yaml);
        expect(result.ok).assertTrue();
        // DIRECT bait + empty-server banner node are dropped at parse time.
        expect(result.data.proxies.length).assertEqual(2);
        expect(result.data.proxies[0].name).assertEqual('🇭🇰 HK01');
        expect(result.data.proxies[0].type).assertEqual('vless');
        expect(result.data.proxies[1].name).assertEqual('BP-SS');
        expect(result.data.proxies[1].type).assertEqual('ss');
        expect(result.data.proxies[1].port).assertEqual(8443);
        // Flow mapping is canonicalized into a valid block for cache replay.
        const ssLines: string = result.data.proxies[1].lines.join('\n');
        expect(ssLines.indexOf('cipher: aes-128-gcm')).assertLarger(-1);
        expect(ssLines.indexOf('password: "p#1: x"')).assertLarger(-1);
        // Groups parse both shapes; DIRECT never survives as a member.
        expect(result.data.groups.length).assertEqual(2);
        expect(result.data.groups[0].name).assertEqual('Auto');
        expect(result.data.groups[0].members.length).assertEqual(2);
        expect(result.data.groups[0].members.indexOf('DIRECT')).assertEqual(-1);
        expect(result.data.groups[1].members.length).assertEqual(2);
        // The synthesized rawYaml is re-parseable by the strict parser.
        const reparsed: ParsedSubscriptionData =
          parseSubscriptionTextFallback(result.rawYaml).data;
        expect(reparsed.proxies.length).assertEqual(2);
      });

      it('parsePastedFallsBackCleanlyWhenNativeNormalizerFails', 0, async () => {
        // In the local JSVM (and on an x86_64 emulator) the native mihomo
        // normalizer is unavailable; `parsePasted` must silently fall back to
        // the pure-TS path and still return cacheable normalized YAML.
        const yaml: string =
          'proxies:\n' +
          '  - name: "Native Fallback"\n' +
          '    type: vless\n' +
          '    server: fb.example.test\n' +
          '    port: 443\n' +
          '    uuid: 55555555-5555-4555-8555-555555555555\n' +
          '    tls: true\n';
        const result: SubscriptionParseResult = await SubscriptionLoader.parsePasted(yaml);
        expect(result.ok).assertTrue();
        expect(result.data.proxies.length).assertEqual(1);
        expect(result.data.proxies[0].name).assertEqual('Native Fallback');
        expect(result.rawYaml.indexOf('proxies:')).assertLarger(-1);
      });

      it('decodesBase64UriListForAllFourProtocols', 0, () => {
        const result: SubscriptionParseResult = parseSubscriptionTextFallback(URI_LIST_B64);
        expect(result.ok).assertTrue();
        expect(result.data.proxies.length).assertEqual(4);
        const names: Array<string> = [];
        const types: Array<string> = [];
        for (let i = 0; i < result.data.proxies.length; i++) {
          names.push(result.data.proxies[i].name);
          types.push(result.data.proxies[i].type);
        }
        expect(listContains(names, 'SS Node')).assertTrue();
        expect(listContains(names, 'VM Node')).assertTrue();
        expect(listContains(names, 'VL Node')).assertTrue();
        expect(listContains(names, 'TJ Node')).assertTrue();
        expect(listContains(types, 'ss')).assertTrue();
        expect(listContains(types, 'vmess')).assertTrue();
        expect(listContains(types, 'vless')).assertTrue();
        expect(listContains(types, 'trojan')).assertTrue();
        // Protocol-critical keys survive into the canonical YAML.
        const joinedYaml: string = result.rawYaml;
        expect(joinedYaml.indexOf('cipher: "aes-128-gcm"')).assertLarger(-1);
        expect(joinedYaml.indexOf('network: ws')).assertLarger(-1);
        expect(joinedYaml.indexOf('servername: "vl.example.test"')).assertLarger(-1);
        expect(joinedYaml.indexOf('skip-cert-verify: true')).assertLarger(-1);
      });

      it('decodesBase64WrappedClashYaml', 0, () => {
        const result: SubscriptionParseResult = parseSubscriptionTextFallback(YAML_B64);
        expect(result.ok).assertTrue();
        expect(result.data.proxies.length).assertEqual(1);
        expect(result.data.proxies[0].name).assertEqual('B64 HK');
        expect(result.data.proxies[0].server).assertEqual('hk9.b64.test');
        expect(result.data.proxies[0].port).assertEqual(443);
      });

      it('enforcesBodyCapAndRejectsGarbage', 0, () => {
        expect(MAX_SUBSCRIPTION_BODY_BYTES).assertEqual(8 * 1024 * 1024);
        const oversized: string = 'x'.repeat(MAX_SUBSCRIPTION_BODY_BYTES + 1);
        const capped: SubscriptionParseResult = parseSubscriptionTextFallback(oversized);
        expect(capped.ok).assertFalse();
        expect(capped.error !== undefined &&
          capped.error.indexOf('8 MB') >= 0).assertTrue();

        const garbage: SubscriptionParseResult =
          parseSubscriptionTextFallback('this is not a subscription at all');
        expect(garbage.ok).assertFalse();

        const empty: SubscriptionParseResult = parseSubscriptionTextFallback('   ');
        expect(empty.ok).assertFalse();

        const badUri: SubscriptionParseResult =
          parseSubscriptionTextFallback('ss://!!!not-base64!!!#bad');
        expect(badUri.ok).assertFalse();

        const normalized = normalizeSubscriptionFallback('');
        expect(normalized.ok).assertFalse();
      });
    });

    // ======================================================================
    // 2. Standard mode + 3-airport multi-pool
    // ======================================================================
    describe('standardModeMultiPool', () => {
      it('mergesThreeAirportsDedupesAndDropsJunkAndBuiltins', 0, () => {
        const exampleairport: PooledSubscriptionInput = poolInput('ExampleAirport', dataOf([
          makeNode('🇭🇰香港01', 'vless', 'hk1.exampleairport.test', 443, ''),
          makeNode('🇯🇵AWS-JP10 | ISP-Recommended', 'vless', 'jp1.exampleairport.test', 443, ''),
          makeNode('剩余流量：98.36GB', 'vless', '', 0, ''),
          makeNode('DIRECT', 'vless', 'bait.exampleairport.test', 443, '')
        ], [makeGroup('ExampleAirport Auto', 'url-test',
          ['🇭🇰香港01', '🇯🇵AWS-JP10 | ISP-Recommended', '剩余流量：98.36GB']) ]));
        const example-airport: PooledSubscriptionInput = poolInput('example-airport', dataOf([
          makeNode('🇭🇰香港01', 'vless', 'hk2.example-airport.test', 443, ''),
          makeNode('🇸🇬新加坡01', 'trojan', 'sg2.example-airport.test', 443, ''),
          makeNode('若无法使用请更新节点', 'vless', '', 0, '')
        ], [makeGroup('example-airport Auto', 'url-test', ['🇭🇰香港01', '🇸🇬新加坡01']) ]));
        const exampleairport2: PooledSubscriptionInput = poolInput('ExampleAirport2', dataOf([
          makeNode('🇺🇸美国Trojan1', 'trojan', 'us3.exampleairport2.test', 443, ''),
          makeNode('🇯🇵日本02', 'vless', 'jp3.exampleairport2.test', 443, '')
        ], []));

        const merged: ParsedSubscriptionData =
          mergeSubscriptionPools([exampleairport, example-airport, exampleairport2]);
        // DIRECT bait dropped; duplicate HK renamed; junk banners retained
        // here (ConfigBuilder/ChainBuilder own keyword filtering).
        const names: Array<string> = [];
        let builtinNames: number = 0;
        for (let i = 0; i < merged.proxies.length; i++) {
          names.push(merged.proxies[i].name);
          const upper: string = merged.proxies[i].name.toUpperCase();
          if (upper === 'DIRECT' || upper === 'REJECT' || upper === 'PASS' ||
            upper === 'GLOBAL' || upper === 'COMPATIBLE') {
            builtinNames++;
          }
        }
        expect(merged.proxies.length).assertEqual(8);
        expect(uniqueCount(names)).assertEqual(8);
        expect(builtinNames).assertEqual(0);
        expect(listContains(names, '[example-airport] 🇭🇰香港01')).assertTrue();

        const real: Array<ProxyNode> = filterRealProxyNodes(merged.proxies);
        expect(real.length).assertEqual(6);
        const airports: Array<string> = [];
        for (let i = 0; i < real.length; i++) {
          airports.push(real[i].airport);
        }
        expect(uniqueCount(airports)).assertEqual(3);
      });

      it('normalizesYamlUnicodeEscapesBeforeDeduplicating', 0, () => {
        // Live E2E §3: one airport ships `\U0001F1EF\U0001F1F5 日本01` while
        // another ships the raw `🇯🇵 日本01`. Both decode to the SAME rendered
        // name, which used to reach the kernel as a `duplicate name` boot
        // failure. Merge must normalize + disambiguate up front.
        const escapedName: string = '\\U0001F1EF\\U0001F1F5 日本01';
        const alpha: PooledSubscriptionInput = poolInput('Alpha', dataOf([
          makeNode(escapedName, 'vless', 'jp1.alpha.test', 443, ''),
          makeNode('🇭🇰香港01', 'vless', 'hk1.alpha.test', 443, '')
        ], [makeGroup('Alpha Auto', 'url-test', [escapedName, '🇭🇰香港01']) ]));
        const beta: PooledSubscriptionInput = poolInput('ExampleAirport2', dataOf([
          makeNode('🇯🇵 日本01', 'vless', 'jp2.exampleairport2.test', 443, '')
        ], [makeGroup('ExampleAirport2 Auto', 'url-test', ['🇯🇵 日本01']) ]));
        const merged: ParsedSubscriptionData =
          mergeSubscriptionPools([alpha, beta]);
        expect(merged.proxies.length).assertEqual(3);
        const names: Array<string> = [];
        for (let i = 0; i < merged.proxies.length; i++) {
          names.push(merged.proxies[i].name);
          // No raw escape text survives into the pooled name.
          expect(merged.proxies[i].name.indexOf('\\U')).assertEqual(-1);
        }
        // Decoded once, then disambiguated exactly like any other duplicate.
        expect(names[0]).assertEqual('🇯🇵 日本01');
        expect(names[1]).assertEqual('🇭🇰香港01');
        expect(names[2]).assertEqual('[ExampleAirport2] 🇯🇵 日本01');
        expect(uniqueCount(names)).assertEqual(3);
        // The YAML `name:` scalar is rewritten to the final pooled name.
        expect(merged.proxies[0].lines[0]).assertEqual('- name: "🇯🇵 日本01"');
        expect(merged.proxies[2].lines[0]).assertEqual('- name: "[ExampleAirport2] 🇯🇵 日本01"');
        // Group members are remapped through the escape normalization too.
        const alphaGroup: ProxyGroup | null = findGroupByName(merged.groups, 'Alpha Auto');
        expect(alphaGroup !== null).assertTrue();
        if (alphaGroup !== null) {
          expect(alphaGroup.members.indexOf('🇯🇵 日本01')).assertLarger(-1);
          expect(alphaGroup.members.indexOf(escapedName)).assertEqual(-1);
        }
      });

      it('buildsStandardYamlWithAllRealNodesAndAntiLeakRules', 0, () => {
        const exampleairport: PooledSubscriptionInput = poolInput('ExampleAirport', dataOf([
          makeNode('🇭🇰香港01', 'vless', 'hk1.exampleairport.test', 443, ''),
          makeNode('🇯🇵AWS-JP10 | ISP-Recommended', 'vless', 'jp1.exampleairport.test', 443, '')
        ], []));
        const example-airport: PooledSubscriptionInput = poolInput('example-airport', dataOf([
          makeNode('🇭🇰香港01', 'vless', 'hk2.example-airport.test', 443, ''),
          makeNode('🇸🇬新加坡01', 'trojan', 'sg2.example-airport.test', 443, '')
        ], []));
        const exampleairport2: PooledSubscriptionInput = poolInput('ExampleAirport2', dataOf([
          makeNode('🇺🇸美国Trojan1', 'trojan', 'us3.exampleairport2.test', 443, '')
        ], []));
        const merged: ParsedSubscriptionData =
          mergeSubscriptionPools([exampleairport, example-airport, exampleairport2]);
        const real: Array<ProxyNode> = filterRealProxyNodes(merged.proxies);
        const yaml: string = ConfigBuilder.buildMihomoConfig(
          buildInputOf(dataOf(real, merged.groups), undefined));

        // Every real node reaches the kernel config.
        for (let i = 0; i < real.length; i++) {
          expect(yaml.indexOf(real[i].name)).assertLarger(-1);
        }
        // Anti-leak / hardening pins.
        expect(yaml.indexOf('ipv6: false')).assertLarger(-1);
        expect(yaml.indexOf('allow-lan: false')).assertLarger(-1);
        expect(yaml.indexOf('AND,((NETWORK,UDP),(DST-PORT,443)),REJECT')).assertLarger(-1);
        expect(yaml.indexOf('DST-PORT,3478')).assertLarger(-1);
        expect(yaml.indexOf('DST-PORT,5349')).assertLarger(-1);
        expect(yaml.indexOf('DST-PORT,19302')).assertLarger(-1);
        expect(yaml.indexOf('NETWORK,UDP,REJECT')).assertLarger(-1);
        expect(yaml.indexOf('MATCH,Muse · 出口"')).assertLarger(-1);
        // The exit group lists every real node and NEVER DIRECT.
        const exitLine: string = groupProxiesLine(yaml, 'Muse · 出口');
        expect(exitLine.length).assertLarger(0);
        expect(exitLine.indexOf('DIRECT')).assertEqual(-1);
        for (let i = 0; i < real.length; i++) {
          expect(exitLine.indexOf(real[i].name)).assertLarger(-1);
        }
      });

      it('credentialRotationChangesSignatureWhileIdenticalRefreshDoesNot', 0, () => {
        const base: ProxyNode = makeNode('🇭🇰香港01', 'vless', 'hk1.exampleairport.test', 443, 'ExampleAirport');
        // Add a credential scalar so rotation is observable.
        base.lines.push('  password: fixture-old-pass');
        const identical: ProxyNode = cloneNode(base);
        const rotated: ProxyNode = cloneNode(base);
        replaceLine(rotated.lines, '  password: fixture-old-pass',
          '  password: fixture-new-pass');
        const baseSig: string = computePoolSignature([base]);
        expect(computePoolSignature([identical])).assertEqual(baseSig);
        expect(computePoolSignature([rotated]) === baseSig).assertFalse();
        // Order-insensitivity still holds for identical multi-node pools.
        const second: ProxyNode = cloneNode(rotated);
        expect(computePoolSignature([base, rotated]))
          .assertEqual(computePoolSignature([second, identical]));
      });
    });

    // ======================================================================
    // 3. Chained proxy advanced settings — all four landing protocols
    // ======================================================================
    describe('chainedAdvancedSettings', () => {
      it('validatesAllFourLandingProtocolsWithZeroErrors', 0, () => {
        const cases: Array<LandingProtocol> = [
          LandingProtocol.HTTP, LandingProtocol.SOCKS5,
          LandingProtocol.VLESS, LandingProtocol.TROJAN
        ];
        const secrets: Array<string> = [
          'p#1: "special"', 'sock#:pass',
          '44444444-4444-4444-8444-444444444444', 'trojan#:pass'
        ];
        const usernames: Array<string> = ['muse-user', 'socks-user', '', ''];
        const snis: Array<string> = ['', '', 'vl.exit.test', 'tj.exit.test'];
        for (let i = 0; i < cases.length; i++) {
          const landing: LandingExitConfig =
            landingOf(cases[i], usernames[i], snis[i], cases[i] === LandingProtocol.VLESS ||
              cases[i] === LandingProtocol.TROJAN);
          const out: ChainBuildOutput =
            buildChainedPool(chainCandidates(), chainConfigOf(landing,
              TransitSelectionMode.AUTO_FALLBACK_POOL, '', true), secrets[i],
              new Map<string, number>(), new Set<string>(), '');
          expect(out.validationIssues.length).assertEqual(0);
          expect(out.pairs.length).assertEqual(3);
          // Every landing chain carries its own 1:1 transit reference.
          for (let k = 0; k < out.pairs.length; k++) {
            const landingYaml: string = out.pairs[k].landingYamlLines.join('\n');
            expect(landingYaml.indexOf('dialer-proxy: "' + out.pairs[k].transitName + '"'))
              .assertLarger(-1);
          }
          const allYaml: string = out.extraProxiesYaml.join('\n');
          // Special characters in secrets stay quoted/escaped, never corrupt
          // the YAML. HTTP/SOCKS5 secrets carry `# : "` on purpose.
          if (cases[i] === LandingProtocol.HTTP) {
            expect(allYaml.indexOf('password: "p#1: \\"special\\""')).assertLarger(-1);
          } else if (cases[i] === LandingProtocol.SOCKS5) {
            expect(allYaml.indexOf('password: "sock#:pass"')).assertLarger(-1);
            expect(allYaml.indexOf('username: "socks-user"')).assertLarger(-1);
          } else if (cases[i] === LandingProtocol.VLESS) {
            expect(allYaml.indexOf('uuid: "44444444-4444-4444-8444-444444444444"'))
              .assertLarger(-1);
            expect(allYaml.indexOf('servername: "vl.exit.test"')).assertLarger(-1);
            expect(allYaml.indexOf('skip-cert-verify: true')).assertLarger(-1);
          } else {
            expect(allYaml.indexOf('password: "trojan#:pass"')).assertLarger(-1);
            expect(allYaml.indexOf('sni: "tj.exit.test"')).assertLarger(-1);
            expect(allYaml.indexOf('skip-cert-verify: true')).assertLarger(-1);
          }
          expect(allYaml.indexOf('type: ' + cases[i].toString())).assertLarger(-1);
        }
      });

      it('emitsNoBypassRulesWhenDisabled', 0, () => {
        const landing: LandingExitConfig =
          landingOf(LandingProtocol.HTTP, 'muse-user', '', false);
        const out: ChainBuildOutput = buildPoolWith(landing,
          TransitSelectionMode.AUTO_FALLBACK_POOL, '', false);
        expect(out.validationIssues.length).assertEqual(0);
        expect(out.airportBypassDomains.length).assertEqual(0);
        const yaml: string = ConfigBuilder.buildMihomoConfig(
          buildInputOf(dataOf(chainCandidates(), []), injectionOf(out, false)));
        expect(yaml.indexOf('DOMAIN,hk1.exampleairport.test,DIRECT')).assertEqual(-1);
        expect(yaml.indexOf('DOMAIN,jp1.exampleairport.test,DIRECT')).assertEqual(-1);
        // The muse.ai pin still routes through the chained exit group.
        expect(yaml.indexOf('DOMAIN,muse.ai,Muse · 链式出口')).assertLarger(-1);
      });

      it('emitsBypassRulesAfterMusePinAndRejectsBadHosts', 0, () => {
        const landing: LandingExitConfig =
          landingOf(LandingProtocol.HTTP, 'muse-user', '', false);
        const out: ChainBuildOutput = buildPoolWith(landing,
          TransitSelectionMode.AUTO_FALLBACK_POOL, '', true);
        expect(out.validationIssues.length).assertEqual(0);
        // Unique transit hostnames only.
        expect(out.airportBypassDomains.length).assertEqual(3);
        expect(listContains(out.airportBypassDomains, 'hk1.exampleairport.test')).assertTrue();
        const yaml: string = ConfigBuilder.buildMihomoConfig(
          buildInputOf(dataOf(chainCandidates(), []), injectionOf(out, true)));
        const musePin: number = yaml.indexOf('DOMAIN,muse.ai,Muse · 链式出口');
        const bypass: number = yaml.indexOf('DOMAIN,hk1.exampleairport.test,DIRECT');
        expect(musePin).assertLarger(-1);
        expect(bypass).assertLarger(-1);
        expect(musePin < bypass).assertTrue();
        // Single-label and protected suffix hosts can never become bypasses.
        expect(isValidBypassHost('ai')).assertFalse();
        expect(isValidBypassHost('com')).assertFalse();
        expect(isValidBypassHost('muse.ai')).assertFalse();
        expect(isValidBypassHost('google.com')).assertFalse();
        expect(isValidBypassHost('localhost')).assertFalse();
        expect(isValidBypassHost('hk1.exampleairport.test')).assertTrue();
        expect(isValidBypassHost('203.0.113.10')).assertTrue();
      });

      it('singleNodeTransitPinsExactNodeAndFailsClosedWhenMissing', 0, () => {
        const landing: LandingExitConfig =
          landingOf(LandingProtocol.SOCKS5, 'socks-user', '', false);
        const pinned: ChainBuildOutput = buildPoolWith(landing,
          TransitSelectionMode.SINGLE_NODE, '🇯🇵AWS-JP10 | ISP-Recommended', true);
        expect(pinned.validationIssues.length).assertEqual(0);
        expect(pinned.pairs.length).assertEqual(1);
        expect(pinned.pairs[0].transitName)
          .assertEqual('前置 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
        expect(pinned.pairs[0].chainName)
          .assertEqual('Webshare exit | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');

        const missing: ChainBuildOutput = buildPoolWith(landing,
          TransitSelectionMode.SINGLE_NODE, '不存在的节点', true);
        expect(missing.pairs.length).assertEqual(0);
        expect(missing.extraProxiesYaml.length).assertEqual(0);
        let pinnedMissing: number = 0;
        for (let i = 0; i < missing.validationIssues.length; i++) {
          if (missing.validationIssues[i].code === 'pinned_transit_missing') {
            pinnedMissing++;
          }
        }
        expect(pinnedMissing).assertEqual(1);
      });

      it('exitGroupHasNoAutoSelectOrDirectEscapeHatch', 0, () => {
        const landing: LandingExitConfig =
          landingOf(LandingProtocol.HTTP, 'muse-user', '', false);
        const out: ChainBuildOutput = buildPoolWith(landing,
          TransitSelectionMode.AUTO_FALLBACK_POOL, '', true);
        const yaml: string = ConfigBuilder.buildMihomoConfig(
          buildInputOf(dataOf(chainCandidates(), []), injectionOf(out, true)));
        const exitLine: string = groupProxiesLine(yaml, GROUP_PRIMARY);
        expect(exitLine).assertEqual(
          'proxies: ["' + GROUP_FALLBACK + '", "' + GROUP_NEAR + '", "' + GROUP_REMOTE + '"]');
        expect(exitLine.indexOf('Muse · 自动选择')).assertEqual(-1);
        expect(exitLine.indexOf('DIRECT')).assertEqual(-1);
        // The fast plain-node auto-select group still exists for standard
        // traffic, but is NEVER a member of the chained exit.
        expect(yaml.indexOf('- name: "Muse · 自动选择"')).assertLarger(-1);
        expect(yaml.indexOf('MATCH,Muse · 链式出口"')).assertLarger(-1);
      });
    });

    // ======================================================================
    // 4. OpenWrt v3.1 near-only lifecycle
    // ======================================================================
    describe('openWrtNearOnlyLifecycle', () => {
      it('coldStartPicksNearAndNeverProbesFar', 0, async () => {
        const controller: StickyHealthController =
          new StickyHealthController((): number => 1000);
        const nearNames: Array<string> = [
          '🇭🇰 HK01', '🇯🇵 JP01', '🇸🇬 SGP', '🇭🇰 HKG', '🇹🇼 TW01',
          '🇰🇷 KR01', '🇯🇵AWS-JP10 | ISP-Recommended'
        ];
        for (let i = nearNames.length; i < 59; i++) {
          nearNames.push('🇭🇰 HK' + i.toString());
        }
        const farNames: Array<string> = ['🇺🇸美国Trojan1'];
        const nearMetas: Array<NodeTopologyMeta> = [];
        for (let i = 0; i < nearNames.length; i++) {
          nearMetas.push(topologyMeta(nearNames[i], '', 'host' + i.toString() + '.near.test',
            i % 2 === 0 ? 'ExampleAirport' : 'example-airport'));
        }
        const farMetas: Array<NodeTopologyMeta> = [];
        for (let i = 0; i < farNames.length; i++) {
          farMetas.push(farTopologyMeta(farNames[i]));
        }
        controller.setTopology(nearMetas, farMetas);

        const delays: Map<string, number> = new Map<string, number>();
        for (let i = 0; i < nearNames.length; i++) {
          delays.set(nearNames[i], 80 + i);
        }
        // The US node is the FASTEST in raw latency — it must still be ignored.
        delays.set(farNames[0], 35);
        const log: ProbeLog = new ProbeLog();
        const result = await controller.selectInitialBestFast(
          probeFromDelays(delays, log), 8, 3, 5, 1000);

        expect(result.selected !== null).assertTrue();
        expect(result.tier).assertEqual(PoolTier.NEAR);
        expect(listContains(nearNames, result.selected!)).assertTrue();
        let farProbes: number = 0;
        for (let i = 0; i < log.probed.length; i++) {
          if (listContains(farNames, log.probed[i])) {
            farProbes++;
          }
        }
        expect(farProbes).assertEqual(0);
        expect(controller.getStage()).assertEqual('near-only');
      });

      it('tenWarmReserveTicksStayOneHundredPercentNear', 0, async () => {
        const controller: StickyHealthController =
          new StickyHealthController((): number => 2000);
        const nearNames: Array<string> = [];
        for (let i = 0; i < 40; i++) {
          nearNames.push('🇭🇰 NEAR-' + i.toString());
        }
        const farNames: Array<string> = ['🇺🇸美国Trojan1'];
        const nearMetas: Array<NodeTopologyMeta> = [];
        for (let i = 0; i < nearNames.length; i++) {
          nearMetas.push(topologyMeta(nearNames[i], '',
            'warm' + i.toString() + '.near.test', 'ExampleAirport'));
        }
        const farMetas: Array<NodeTopologyMeta> = [farTopologyMeta(farNames[0])];
        controller.setTopology(nearMetas, farMetas);
        controller.observeActive(nearNames[0], PoolTier.NEAR);

        const delays: Map<string, number> = new Map<string, number>();
        for (let i = 0; i < nearNames.length; i++) {
          delays.set(nearNames[i], 90 + i);
        }
        delays.set(farNames[0], 35);
        const log: ProbeLog = new ProbeLog();
        const probe: StickyProbeFn = probeFromDelays(delays, log);
        let probedRows: number = 0;
        for (let tick = 0; tick < 10; tick++) {
          const rows = await controller.tickWarmReserveBatch(probe, 2);
          probedRows += rows.length;
          for (let r = 0; r < rows.length; r++) {
            expect(listContains(nearNames, rows[r].nodeName)).assertTrue();
            expect(rows[r].tier).assertEqual(PoolTier.NEAR);
          }
        }
        expect(probedRows).assertLarger(0);
        expect(log.probed.length).assertLarger(0);
        for (let i = 0; i < log.probed.length; i++) {
          expect(listContains(nearNames, log.probed[i])).assertTrue();
        }
        expect(controller.getStage()).assertEqual('near-only');
      });

      it('twoHopExitOutageDoesNotPoisonSharedFrontHost', 0, async () => {
        const controller: StickyHealthController =
          new StickyHealthController((): number => 3000);
        const chainName: string = 'Webshare | ExampleAirport | 🇭🇰香港01';
        const frontName: string = '前置 | ExampleAirport | 🇭🇰香港01';
        const meta: NodeTopologyMeta =
          topologyMeta(chainName, frontName, 'shared-hk.exampleairport.test', 'ExampleAirport');
        controller.setTopology([meta], []);
        controller.observeActive(chainName, PoolTier.NEAR);

        const delays: Map<string, number> = new Map<string, number>();
        delays.set(chainName, -1);
        const log: ProbeLog = new ProbeLog();
        const chainProbe: StickyProbeFn = probeFromDelays(delays, log);
        const frontProbe: StickyProbeFn =
          (nodeName: string, url: string, timeoutMs: number): Promise<number> => {
            return Promise.resolve(nodeName === frontName ? 120 : -1);
          };
        const switchLog: SwitchLog = new SwitchLog();
        const decision = await controller.tickActiveHealth(chainProbe,
          switchRecorder(switchLog), frontProbe);

        expect(decision.attributionStatus).assertEqual('exit_or_transit_fail');
        expect(decision.failRounds).assertEqual(1);
        const stats = controller.computeStats(chainName);
        expect(stats !== null).assertTrue();
        // The chain failure is the node's problem; the shared front host
        // keeps a spotless EWMA (no airport poisoning).
        expect(stats!.hostEwmaFail).assertEqual(0);
        expect(stats!.host).assertEqual('shared-hk.exampleairport.test');
      });

      it('threeActiveFailuresFailOverToVerifiedNearNotFastFar', 0, async () => {
        let clock: number = 4000;
        const controller: StickyHealthController =
          new StickyHealthController((): number => clock);
        const chainA: string = 'Webshare | ExampleAirport | 🇭🇰香港01';
        const frontA: string = '前置 | ExampleAirport | 🇭🇰香港01';
        const nearB: string = 'Webshare | ExampleAirport | 🇯🇵 JP01';
        const nearC: string = 'Webshare | example-airport | 🇸🇬 SGP';
        const farUs: string = 'Webshare | ExampleAirport | 🇺🇸美国Trojan1';
        controller.setTopology([
          topologyMeta(chainA, frontA, 'hk1.exampleairport.test', 'ExampleAirport'),
          topologyMeta(nearB, '', 'jp1.exampleairport.test', 'ExampleAirport'),
          topologyMeta(nearC, '', 'sg1.example-airport.test', 'example-airport')
        ], [topologyMeta(farUs, '', 'us1.exampleairport.test', 'ExampleAirport')]);
        controller.observeActive(chainA, PoolTier.NEAR);

        const delays: Map<string, number> = new Map<string, number>();
        delays.set(chainA, -1);
        delays.set(frontA, 120);
        delays.set(nearB, 90);
        delays.set(nearC, 95);
        delays.set(farUs, 35);
        const log: ProbeLog = new ProbeLog();
        const switchLog: SwitchLog = new SwitchLog();
        const probe: StickyProbeFn = probeFromDelays(delays, log);

        clock = 4060;
        let last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));
        expect(last.switched).assertFalse();
        clock = 4061;
        last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));
        expect(last.switched).assertFalse();
        clock = 4062;
        last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));

        expect(last.switched).assertTrue();
        expect(last.isEmergencyFailover).assertTrue();
        expect(last.switchedTier).assertEqual(PoolTier.NEAR);
        expect(last.switchedTo !== farUs).assertTrue();
        expect(listContains([nearB, nearC], last.switchedTo)).assertTrue();
        expect(switchLog.calls).assertEqual(1);
        expect(switchLog.tier).assertEqual(PoolTier.NEAR);
      });

      it('provenTotalNearOutageEntersReserveProbingAndFallsBackToFar', 0, async () => {
        let clock: number = 5000;
        const controller: StickyHealthController =
          new StickyHealthController((): number => clock);
        const nearNames: Array<string> = [];
        for (let i = 0; i < 8; i++) {
          nearNames.push('NEAR-' + i.toString());
        }
        const farName: string = '🇺🇸美国Trojan1';
        const nearMetas: Array<NodeTopologyMeta> = [];
        for (let i = 0; i < nearNames.length; i++) {
          nearMetas.push(topologyMeta(nearNames[i], '',
            'out' + i.toString() + '.near.test', 'ExampleAirport'));
        }
        controller.setTopology(nearMetas, [farTopologyMeta(farName)]);
        // Every near node fails twice -> a PROVEN total near outage.
        for (let i = 0; i < nearNames.length; i++) {
          controller.recordProbe(nearNames[i], -1);
          controller.recordProbe(nearNames[i], -1);
        }
        expect(controller.updateStage()).assertEqual('reserve-probing');

        controller.observeActive(nearNames[0], PoolTier.NEAR);
        clock = 5060;
        const delays: Map<string, number> = new Map<string, number>();
        delays.set(farName, 35);
        const log: ProbeLog = new ProbeLog();
        const switchLog: SwitchLog = new SwitchLog();
        const probe: StickyProbeFn = probeFromDelays(delays, log);
        let last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));
        clock = 5061;
        last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));
        clock = 5062;
        last = await controller.tickActiveHealth(probe, switchRecorder(switchLog));

        expect(last.switched).assertTrue();
        expect(last.switchedTier).assertEqual(PoolTier.FAR);
        expect(last.switchedTo).assertEqual(farName);
        expect(controller.getActiveTier()).assertEqual(PoolTier.FAR);
        expect(controller.getStage()).assertEqual('reserve-probing');
      });

      it('nearRecoveryRestoresStageAndPromotesFarBackToNear', 0, async () => {
        let clock: number = 6000;
        const controller: StickyHealthController =
          new StickyHealthController((): number => clock);
        const nearNames: Array<string> = ['NEAR-A', 'NEAR-B', 'NEAR-C'];
        const farName: string = '🇺🇸美国Trojan1';
        const nearMetas: Array<NodeTopologyMeta> = [];
        for (let i = 0; i < nearNames.length; i++) {
          nearMetas.push(topologyMeta(nearNames[i], '',
            'rec' + i.toString() + '.near.test', 'ExampleAirport'));
        }
        controller.setTopology(nearMetas, [farTopologyMeta(farName)]);

        for (let i = 0; i < nearNames.length; i++) {
          controller.recordProbe(nearNames[i], -1);
          controller.recordProbe(nearNames[i], -1);
        }
        expect(controller.updateStage()).assertEqual('reserve-probing');

        // NEAR comes back: enough successful, fresh samples to be viable and
        // promotion-proven (>= 85% success).
        for (let round = 0; round < 12; round++) {
          for (let i = 0; i < nearNames.length; i++) {
            controller.recordProbe(nearNames[i], 100);
          }
        }
        // Recovery must HOLD for restoreWaitSec (180 s) before flipping back.
        expect(controller.updateStage()).assertEqual('reserve-probing');
        clock = 6000 + 180;
        expect(controller.updateStage()).assertEqual('near-only');

        // The active route is still FAR; the next proactive pass promotes it.
        controller.observeActive(farName, PoolTier.FAR);
        clock = 6000 + 180 + 31;
        const delays: Map<string, number> = new Map<string, number>();
        for (let i = 0; i < nearNames.length; i++) {
          delays.set(nearNames[i], 100);
        }
        delays.set(farName, 50);
        const log: ProbeLog = new ProbeLog();
        const switchLog: SwitchLog = new SwitchLog();
        const decision = await controller.evaluateProactiveOrPromote(
          probeFromDelays(delays, log), switchRecorder(switchLog));

        expect(decision.action).assertEqual('promoted');
        expect(decision.switched).assertTrue();
        expect(decision.switchedTier).assertEqual(PoolTier.NEAR);
        expect(listContains(nearNames, decision.switchedTo)).assertTrue();
        expect(listContains(nearNames, controller.getActiveNode())).assertTrue();
        expect(controller.getStage()).assertEqual('near-only');
        expect(decision.isEmergencyFailover).assertFalse();
      });
    });

    // ======================================================================
    // 5. Multi-account isolation, fingerprint scripts and the fail-closed gate
    // ======================================================================
    describe('multiAccountIsolationAndGate', () => {
      it('createsFiveDistinctProfilesWithUniqueTimezonesAndHashes', 0, () => {
        const existing: Array<MobileUsFingerprint> = [];
        for (let i = 0; i < 5; i++) {
          existing.push(generateUniqueMobileFingerprint(existing));
        }
        const presets: Set<string> = new Set<string>();
        const timezones: Set<string> = new Set<string>();
        const hashes: Set<string> = new Set<string>();
        for (let i = 0; i < existing.length; i++) {
          expect(existing[i].isMobile).assertTrue();
          expect(existing[i].locale).assertEqual('en-US');
          presets.add(existing[i].presetId);
          timezones.add(existing[i].timezone);
          hashes.add(computeFingerprintHash(existing[i]));
        }
        expect(presets.size).assertEqual(5);
        expect(timezones.size).assertEqual(5);
        expect(hashes.size).assertEqual(5);
      });

      it('reusesTimezoneFreedByDeletionWithoutDuplicates', 0, () => {
        const existing: Array<MobileUsFingerprint> = [];
        for (let i = 0; i < 5; i++) {
          existing.push(generateUniqueMobileFingerprint(existing));
        }
        const removedZone: string = existing[2].timezone;
        const remaining: Array<MobileUsFingerprint> = [];
        const remainingZones: Set<string> = new Set<string>();
        for (let i = 0; i < existing.length; i++) {
          if (i !== 2) {
            remaining.push(existing[i]);
            remainingZones.add(existing[i].timezone);
          }
        }
        const created: MobileUsFingerprint =
          generateUniqueMobileFingerprint(remaining);
        // The freed zone is handed out again — never a duplicate.
        expect(created.timezone).assertEqual(removedZone);
        expect(remainingZones.has(created.timezone)).assertFalse();
      });

      it('fingerprintScriptBlocksRtcConstructorAndSetConfigurationCall', 0, () => {
        const fp: MobileUsFingerprint = generateUniqueMobileFingerprint([]);
        const script: string = buildFingerprintDocumentStartScript(fp);
        // RTCPeerConnection.prototype.constructor can never recover the native
        // constructor; setConfiguration.call is forced back to relay-only.
        expect(script.indexOf('RTCPeerConnection')).assertLarger(-1);
        expect(script.indexOf('protoP,"constructor",{value:PatchedPC')).assertLarger(-1);
        expect(script.indexOf('patchProtoMethod("setConfiguration"')).assertLarger(-1);
        expect(script.indexOf('orig.call(this,lockRtcConfig(config))')).assertLarger(-1);
        expect(script.indexOf('iceServers=[]')).assertLarger(-1);
        expect(script.indexOf('iceTransportPolicy="relay"')).assertLarger(-1);
      });

      it('fingerprintScriptVirtualizesIntlAndLocalDateConstruction', 0, () => {
        const fp: MobileUsFingerprint = generateUniqueMobileFingerprint([]);
        const script: string = buildFingerprintDocumentStartScript(fp);
        // Intl.DateTimeFormat.prototype.constructor must yield the patched
        // formatter, never the native one.
        expect(script.indexOf('PatchedDTF.prototype,"constructor",{value:PatchedDTF'))
          .assertLarger(-1);
        // Local-component construction (`new Date(2025,0,1)`) is re-interpreted
        // in the spoofed US zone instead of the device zone.
        expect(script.indexOf('function PatchedDate()')).assertLarger(-1);
        expect(script.indexOf('OrigDate.UTC(y,mo,dd,hh,mi,ss,mms)')).assertLarger(-1);
        // Every local-time getter is virtualized (no wall-clock leak).
        expect(script.indexOf('Date.prototype.getHours=function()')).assertLarger(-1);
        expect(script.indexOf('Date.prototype.getTimezoneOffset=function()'))
          .assertLarger(-1);
      });

      it('storageRestoreScriptCarriesOneShotGuard', 0, () => {
        const snapshot: StorageSnapshot = {
          origin: 'https://muse.ai',
          localStorage: [{ key: 'tok', value: 'v1' }],
          sessionStorage: [],
          capturedAt: 1234
        };
        const script: string = buildStorageRestoreScript(snapshot);
        const guardKey: string = buildStorageRestoreGuardKey(snapshot);
        expect(guardKey.indexOf('__muse_storage_restored_')).assertEqual(0);
        const guardCheck: number =
          script.indexOf('sessionStorage.getItem(GUARD)==="1"');
        const replay: number = script.indexOf('replay(window.localStorage,L)');
        const setGuard: number = script.indexOf('sessionStorage.setItem(GUARD,"1")');
        expect(guardCheck).assertLargerOrEqual(0);
        expect(replay).assertLargerOrEqual(0);
        expect(guardCheck < replay).assertTrue();
        expect(setGuard > replay).assertTrue();
        // A different snapshot (fresh mount) gets a different sentinel.
        const snapshotB: StorageSnapshot = {
          origin: 'https://muse.ai',
          localStorage: [{ key: 'tok', value: 'v2' }],
          sessionStorage: [],
          capturedAt: 1235
        };
        expect(buildStorageRestoreGuardKey(snapshotB) === guardKey).assertFalse();
      });

      it('lastUrlSanitizationStripsSecretsAndRejectsNonHttps', 0, () => {
        expect(sanitizePersistedLastUrl('https://auth.muse.ai/callback?code=abc#frag'))
          .assertEqual('https://auth.muse.ai/callback');
        expect(sanitizePersistedLastUrl('https://muse.ai/chats?x=1'))
          .assertEqual('https://muse.ai/chats');
        expect(sanitizePersistedLastUrl('resource://rawfile/web_error.html'))
          .assertEqual('https://muse.ai/');
        expect(sanitizePersistedLastUrl('about:blank')).assertEqual('https://muse.ai/');
        expect(sanitizePersistedLastUrl('http://muse.ai/x')).assertEqual('https://muse.ai/');
        expect(sanitizePersistedLastUrl('')).assertEqual('');
      });

      it('failClosedGateAcrossStartingErrorAndVerifiedRunning', 0, () => {
        const rule: WifiSsidRule = {
          id: 'r-out-world',
          pattern: 'out world',
          matchMode: SsidMatchMode.EXACT,
          action: NetworkAutoAction.DISABLE_PROXY,
          enabled: true,
          note: 'dorm router already clean'
        };
        const config: NetworkAutomationConfig = {
          enabled: true,
          respectManualOverrideUntilNetworkChanges: true,
          cellularAction: NetworkAutoAction.ENABLE_STANDARD,
          defaultWifiAction: NetworkAutoAction.KEEP,
          ethernetAction: NetworkAutoAction.KEEP,
          offlineAction: NetworkAutoAction.KEEP,
          ssidRules: [rule]
        };
        const wifiEnv: NetworkEnvironmentSnapshot = {
          transport: NetworkTransportType.WIFI,
          ssid: 'out world',
          networkKey: 'wifi:out world',
          online: true,
          detectedAt: 1
        };
        const wifiDecision: AutomationDecision = evaluateNetworkPolicy(config, wifiEnv, '');
        expect(wifiDecision.matched).assertTrue();
        expect(wifiDecision.action).assertEqual(NetworkAutoAction.DISABLE_PROXY);

        const cellularEnv: NetworkEnvironmentSnapshot = {
          transport: NetworkTransportType.CELLULAR,
          ssid: '',
          networkKey: 'cellular',
          online: true,
          detectedAt: 2
        };
        const cellularDecision: AutomationDecision =
          evaluateNetworkPolicy(config, cellularEnv, '');
        expect(cellularDecision.action).assertEqual(NetworkAutoAction.ENABLE_STANDARD);
        // With a chain configured, cellular standard is upgraded to chained.
        expect(upgradeAutomationActionForChain(cellularDecision.action, true))
          .assertEqual(NetworkAutoAction.ENABLE_CHAINED);
        expect(upgradeAutomationActionForChain(wifiDecision.action, true))
          .assertEqual(NetworkAutoAction.DISABLE_PROXY);

        // Gate stays CLOSED through STARTING / ERROR / RUNNING-unverified and
        // opens ONLY once the exit is verified.
        const starting: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.STARTING, ProxyMode.CHAINED, false, ''), ProxyMode.CHAINED);
        expect(starting.ready).assertFalse();
        expect(starting.statusText).assertEqual('正在建立链式代理并验证出口…');

        const failing: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.ERROR, ProxyMode.CHAINED, false, '出口不可用'),
          ProxyMode.CHAINED);
        expect(failing.ready).assertFalse();
        expect(failing.errorText).assertEqual('出口不可用');

        const unverified: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, false, ''),
          ProxyMode.CHAINED);
        expect(unverified.ready).assertFalse();

        const verified: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, true, ''),
          ProxyMode.CHAINED);
        expect(verified.ready).assertTrue();

        // `out world` -> DISABLE_PROXY is an intentional direct route: the
        // gate opens without an exit verification.
        const direct: ProxyGateView = computeProxyGateView(true, false,
          snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.DIRECT, false, ''), ProxyMode.DIRECT);
        expect(direct.ready).assertTrue();
      });
    });

    // ======================================================================
    // 6. Single-split parseYaml parity (P1-6)
    // ======================================================================
    describe('singleSplitParseYamlParity', () => {
      it('matchesSectionParsersOnLfYaml', 0, () => {
        const combined: ParsedSubscriptionData = expectParseYamlParity(PARITY_YAML_LF);
        // Non-vacuous: every section produced content on both paths.
        expect(combined.proxies.length).assertEqual(2);
        expect(combined.groups.length).assertEqual(2);
        expect(combined.ruleProviders.length).assertEqual(6);
        expect(combined.rules.length).assertEqual(3);
        // Spot-check that the combined result carries the same semantics the
        // individual parsers are expected to produce.
        expect(combined.proxies[0].name).assertEqual('🇭🇰 HK01');
        expect(combined.proxies[1].name).assertEqual('SG-SS');
        expect(combined.groups[0].members.indexOf('DIRECT')).assertEqual(-1);
        expect(combined.rules[1]).assertEqual('RULE-SET,reject,REJECT');
      });

      it('matchesSectionParsersOnCrlfYaml', 0, () => {
        // CRLF bodies are common from Windows-hosted airport backends: the
        // single-split path must stay bit-identical to the per-section path.
        const crlf: string = PARITY_YAML_LF.split('\n').join('\r\n');
        const combined: ParsedSubscriptionData = expectParseYamlParity(crlf);
        expect(combined.proxies.length).assertEqual(2);
        expect(combined.groups.length).assertEqual(2);
        expect(combined.ruleProviders.length).assertEqual(6);
        expect(combined.rules.length).assertEqual(3);
        expect(combined.proxies[0].server).assertEqual('hk1.exampleairport.test');
        expect(combined.proxies[0].port).assertEqual(443);
      });

      it('matchesSectionParsersOnEmptyAndCommentOnlySections', 0, () => {
        const yaml: string =
          '# comment-only subscription\n' +
          'mixed-port: 7890\n' +
          '\n' +
          'proxies:\n' +
          '\n' +
          'proxy-groups:\n' +
          '  # no groups today\n' +
          '\n' +
          'rule-providers:\n' +
          '\n' +
          'rules:\n';
        const combined: ParsedSubscriptionData = expectParseYamlParity(yaml);
        expect(combined.proxies.length).assertEqual(0);
        expect(combined.groups.length).assertEqual(0);
        expect(combined.ruleProviders.length).assertEqual(0);
        expect(combined.rules.length).assertEqual(0);
      });

      it('matchesSectionParsersOnMultiAirportZeroIndentYaml', 0, () => {
        const combined: ParsedSubscriptionData =
          expectParseYamlParity(PARITY_MULTI_AIRPORT_YAML);
        expect(combined.proxies.length).assertEqual(5);
        expect(combined.groups.length).assertEqual(3);
        expect(combined.rules.length).assertEqual(2);
        // Same display name from two airports survives parse on both paths;
        // merge-time disambiguation is a separate stage.
        expect(combined.proxies[0].name).assertEqual('🇭🇰香港01');
        expect(combined.proxies[2].name).assertEqual('🇭🇰香港01');
        expect(combined.proxies[2].server).assertEqual('hk2.example-airport.test');
        expect(combined.groups[0].members.length).assertEqual(2);
        expect(combined.groups[2].members.length).assertEqual(3);
      });

      it('parseYamlIsDeterministicAcrossRepeatedCalls', 0, () => {
        const first: ParsedSubscriptionData =
          SubscriptionLoader.parseYaml(PARITY_MULTI_AIRPORT_YAML);
        const second: ParsedSubscriptionData =
          SubscriptionLoader.parseYaml(PARITY_MULTI_AIRPORT_YAML);
        expect(JSON.stringify(first)).assertEqual(JSON.stringify(second));
      });
    });
  });
}
