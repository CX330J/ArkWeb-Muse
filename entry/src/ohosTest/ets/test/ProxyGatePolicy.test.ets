/**
 * ProxyGatePolicy.test.ets — Pass 2 fail-closed gate + seamless switching.
 *
 * Pins the pure decisions that guard real-world IP leaks and live-stream
 * disconnects:
 *  - computeProxyGateView: the ONLY authority ArkWeb/OAuth consult before any
 *    http(s) request; every runtime state x proxyRequired x verifiedExitReady
 *    combination is enumerated.
 *  - shouldCloseConnectionsOnSwitch: emergency failover is the ONLY path
 *    allowed to flush live connections.
 *  - computePoolSignature: deterministic, order-insensitive pool fingerprint
 *    so a timed silent refresh can skip the kernel reload when nothing
 *    changed.
 *  - ProxyManagerImpl.deadProxyConnectionIds: targeted dead-connection cleanup
 *    (parse + defensive handling of malformed controller payloads).
 *  - prioritizeAutoSelectNodes: the real 60-candidate pool spread across all
 *    airports (no single-airport hot spot).
 *  - resolveChainedSelectionTarget: a plain NodeExplorer tap resolves to its
 *    `Webshare | <airport> | <label>` chain (or is rejected outside the pool).
 *  - resolveFrontNodeForCandidate / mirrorDelaysToNodeNames: structured chain
 *    names recover the real front host/provider and mirror chain latencies
 *    onto the plain pool node names rendered by the node list.
 *  - shouldRetryColdBootVerification: exactly ONE bounded cold-boot re-probe
 *    after a transient failure (never offline, never twice) — 100%
 *    fail-closed, never direct traffic, never plain 1-hop chains.
 *  - extractPreseededFallbackChains: chained cold-boot group seeding is
 *    all-or-nothing — strict 2-hop landing chains only, never DIRECT/REJECT,
 *    plain 1-hop names, group references or junk.
 *  - canUsePipelinedRememberedBoot: the pipelined remembered-route fast gate
 *    opens the fail-closed ArkWeb gate BEFORE the boot probe when a persisted
 *    strict 2-hop chain is still a live pool member, then verifies in the
 *    background and fails closed if every candidate is dead. DIRECT mode,
 *    plain 1-hop names and builtin targets never qualify.
 *  - resolvePreferredBootChain: an IDLE node tap (P2-18) resolves to a minted
 *    strict 2-hop landing chain on the next boot and NEVER to a plain 1-hop
 *    name, so a stored preference cannot weaken the CHAINED invariant.
 *  - shouldRecordPingSample (P2-14) / shouldRecordStickyFailure (P2-15): a
 *    transient group-read failure never records a fake timeout, and a fresh
 *    heartbeat death is recorded as 0 so a stale positive cannot mask it.
 *
 * Pure logic only: no Kit API, no device, no network.
 *
 * Mirrored pair: entry/src/test/ProxyGatePolicy.test.ets and
 * entry/src/ohosTest/ets/test/ProxyGatePolicy.test.ets — keep both in sync;
 * only the import paths differ.
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  HopAttributionResult,
  HopAttributionStatus,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  RegionTier
} from '../../../main/ets/contracts/ProxyContracts';
import {
  computePoolSignature,
  computeProxyGateView,
  isEmergencyFailoverReason,
  ProxyGateView,
  shouldCloseConnectionsOnSwitch
} from '../../../main/ets/proxy/core/ProxyRecoveryPolicy';
import {
  buildNodeLookupIndexes,
  canUsePipelinedRememberedBoot,
  COLD_BOOT_VERIFY_MAX_RETRIES,
  COLD_BOOT_VERIFY_RETRY_BACKOFF_MS,
  COLD_BOOT_VERIFY_RETRY_BUDGET_MS,
  extractPreseededFallbackChains,
  FastBootRaceConfig,
  fastBootRaceConfig,
  filterLandingChainCandidates,
  frontLoadAutoSelectCandidate,
  isStrictLandingChainName,
  mirrorDelaysToNodeNames,
  NodeLookupIndexes,
  prioritizeAutoSelectNodes,
  ProxyManagerImpl,
  resolveChainedSelectionTarget,
  resolveEffectiveProxyMode,
  resolveFrontNodeForCandidate,
  resolvePreferredBootChain,
  shouldRecordPingSample,
  shouldRecordStickyFailure,
  shouldRetryColdBootVerification,
  STARTUP_TOTAL_BUDGET_MS,
  upgradeAutomationActionForChain
} from '../../../main/ets/proxy/core/ProxyManager';
import {
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_EXHAUSTED,
  STICKY_ACTION_KEEP,
  STICKY_PROBE_OFFLINE
} from '../../../main/ets/proxy/chain/StickyHealthController';
import { NetworkAutoAction } from '../../../main/ets/contracts/NetworkAutomationContracts';
import { isNodeMatchingActive } from '../../../main/ets/ui/proxy/NodeExplorerView';
import { formatLandingChainName, formatTransitName } from '../../../main/ets/proxy/chain/ChainModel';
import {
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder
} from '../../../main/ets/proxy/config/ConfigBuilder';
import { ParsedSubscriptionData } from '../../../main/ets/proxy/subscription/SubscriptionLoader';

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

function snapshotOf(state: ProxyRuntimeState, mode: ProxyMode,
  verified: boolean, lastError: string): ProxySnapshot {
  const snapshot: ProxySnapshot = {
    state: state,
    mode: mode,
    activeSubscriptionId: '',
    activeGroup: 'Muse · 出口',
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

function makeNode(name: string, server: string, port: number, airport: string): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'vless',
    server: server,
    port: port,
    lines: [],
    airport: airport,
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: 0,
    alive: false
  };
  return node;
}

/** Typed fixture row for the `GET /connections` payload tests. */
interface TestConnectionRow {
  id: string;
  chains: Array<string>;
}

function connectionsBody(rows: Array<TestConnectionRow>): string {
  return JSON.stringify({ downloadTotal: 0, uploadTotal: 0, connections: rows });
}

/** Minimal parsed subscription: enough to assert the generated YAML header. */
function buildHeaderOnlyMihomoYaml(): string {
  const parsed: ParsedSubscriptionData = {
    proxies: [],
    groups: [],
    ruleProviders: [],
    rules: []
  };
  const selections: Map<string, string> = new Map<string, string>();
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'test-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: parsed,
    groupSelections: selections,
    mode: ProxyMode.STANDARD
  };
  return ConfigBuilder.buildMihomoConfig(input);
}

/** One pre-rendered chain group block (`- name:` + inline `proxies:` list). */
function groupYaml(name: string, members: Array<string>): string {
  const quoted: Array<string> = [];
  for (let i = 0; i < members.length; i++) {
    quoted.push('"' + members[i] + '"');
  }
  return '- name: "' + name + '"\n  type: select\n  proxies: [' + quoted.join(', ') + ']';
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

/**
 * Minimal CHAINED fixture (a hand-rendered 2-hop injection) so the generated
 * group blocks — including the `Muse · 自动选择` url-test group — are emitted.
 */
function buildChainedMihomoYaml(groups: Array<ProxyGroup>): string {
  const proxies: Array<ProxyNode> = [
    makeNode('US 01', 'us1.example.com', 443, '机场A'),
    makeNode('JP 01', 'jp1.example.com', 443, '机场B')
  ];
  const parsed: ParsedSubscriptionData = {
    proxies: proxies,
    groups: groups,
    ruleProviders: [],
    rules: []
  };
  const injection: ChainConfigInjection = {
    enabled: true,
    extraProxiesYaml: [
      '- name: "chain-a"\n  type: vless\n  server: landing.example.com\n  port: 443'
    ],
    extraGroupsYaml: [
      '- name: "自动容灾优选"\n  type: select\n  proxies: ["chain-a"]',
      '- name: "Muse · 链式出口"\n  type: select\n  proxies: ["自动容灾优选"]'
    ],
    primaryExitGroupName: 'Muse · 链式出口',
    airportBypassDomains: [],
    rejectOverseasQuic: true
  };
  const selections: Map<string, string> = new Map<string, string>();
  const input: BuildConfigInput = {
    mixedPort: 17890,
    controllerPort: 19090,
    controllerSecret: 'test-secret',
    filesDir: '/data/storage/el2/base/files',
    parsed: parsed,
    groupSelections: selections,
    mode: ProxyMode.CHAINED,
    chainInjection: injection
  };
  return ConfigBuilder.buildMihomoConfig(input);
}

export default function proxyGatePolicyTest() {
  describe('proxyGatePolicy', () => {
    describe('computeProxyGateView', () => {
      it('pendingHandoffBlocksIntentionalDirect', 0, () => {
        const snapshot: ProxySnapshot = snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.DIRECT, false, '');
        snapshot.networkTransitionPending = true;
        expect(computeProxyGateView(true, false, snapshot, ProxyMode.DIRECT).ready).assertFalse();
      });
      it('pendingHandoffRejectsPreviouslyVerifiedRoute', 0, () => {
        const snapshot: ProxySnapshot = snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, true, '');
        snapshot.networkTransitionPending = true;
        expect(computeProxyGateView(true, true, snapshot, ProxyMode.CHAINED).ready).assertFalse();
      });
      it('failedHandoffKeepsErrorVisibleAndTransportClosed', 0, () => {
        const snapshot: ProxySnapshot = snapshotOf(ProxyRuntimeState.ERROR, ProxyMode.CHAINED, false, '验证失败');
        snapshot.networkTransitionPending = true;
        const view: ProxyGateView = computeProxyGateView(true, true, snapshot, ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.errorText).assertEqual('验证失败');
      });
      it('settledHandoffRestoresVerifiedGate', 0, () => {
        const snapshot: ProxySnapshot = snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.CHAINED, true, '');
        snapshot.networkTransitionPending = false;
        expect(computeProxyGateView(true, true, snapshot, ProxyMode.CHAINED).ready).assertTrue();
      });
      it('closedBeforeInitialization', 0, () => {
        const view: ProxyGateView = computeProxyGateView(false, true,
          snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.CHAINED, false, ''), ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.statusText).assertEqual('正在初始化安全代理环境…');
        expect(view.errorText).assertEqual('');
      });

      it('intentionalDirectWaitsForNetworkAuthorization', 0, () => {
        const snapshot: ProxySnapshot = snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.DIRECT, false, '');
        expect(computeProxyGateView(true, false, snapshot, ProxyMode.DIRECT).ready).assertFalse();
        snapshot.approvedDirectNetworkId = 0;
        expect(computeProxyGateView(true, false, snapshot, ProxyMode.DIRECT).ready).assertFalse();
        snapshot.approvedDirectNetworkId = 7;
        const view: ProxyGateView = computeProxyGateView(true, false, snapshot, ProxyMode.DIRECT);
        expect(view.ready).assertTrue();
        expect(view.statusText).assertEqual('');
        expect(view.errorText).assertEqual('');
      });

      it('runningAndVerifiedOpens', 0, () => {
        const view: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD, true, ''), ProxyMode.STANDARD);
        expect(view.ready).assertTrue();
        expect(view.statusText).assertEqual('');
      });

      it('runningButUnverifiedStaysClosed', 0, () => {
        const view: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.RUNNING, ProxyMode.STANDARD, false, ''), ProxyMode.STANDARD);
        expect(view.ready).assertFalse();
        expect(view.statusText).assertEqual('正在建立安全代理并验证节点…');
        expect(view.errorText).assertEqual('');
      });

      it('startingChainedShowsChainProgress', 0, () => {
        const view: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.STARTING, ProxyMode.CHAINED, false, ''), ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.statusText).assertEqual('正在建立链式代理并验证出口…');
      });

      it('idleAndStoppingStayClosed', 0, () => {
        const idle: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.STANDARD, false, ''), ProxyMode.STANDARD);
        expect(idle.ready).assertFalse();
        const stopping: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.STOPPING, ProxyMode.STANDARD, false, ''), ProxyMode.STANDARD);
        expect(stopping.ready).assertFalse();
      });

      it('errorSurfacesLastError', 0, () => {
        const view: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.ERROR, ProxyMode.CHAINED, false, '出口不可用'), ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.statusText).assertEqual('安全代理连接失败');
        expect(view.errorText).assertEqual('出口不可用');
      });

      it('errorWithoutMessageFallsBackToLeakWarning', 0, () => {
        const view: ProxyGateView = computeProxyGateView(true, true,
          snapshotOf(ProxyRuntimeState.ERROR, ProxyMode.CHAINED, false, ''), ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.errorText).assertEqual('代理启动或出口验证失败，已拦截直连防止 IP 泄露');
      });
    });

    describe('shouldCloseConnectionsOnSwitch', () => {
      it('emergencyFailoverCloses', 0, () => {
        expect(shouldCloseConnectionsOnSwitch('active failed 3 consecutive rounds', true)).assertTrue();
        expect(shouldCloseConnectionsOnSwitch('anything', true)).assertTrue();
      });

      it('proactivePromotionAndManualKeepConnections', 0, () => {
        expect(shouldCloseConnectionsOnSwitch('significantly faster proven candidate', false)).assertFalse();
        expect(shouldCloseConnectionsOnSwitch('stable nearby connection recovered', false)).assertFalse();
        expect(shouldCloseConnectionsOnSwitch('sustained composite score advantage', false)).assertFalse();
        expect(shouldCloseConnectionsOnSwitch('', false)).assertFalse();
      });

      it('failoverReasonPrefixClosesEvenWithoutFlag', 0, () => {
        expect(shouldCloseConnectionsOnSwitch('failover-switched', false)).assertTrue();
      });
    });

    describe('isEmergencyFailoverReason', () => {
      it('recognizesControllerFailoverReasons', 0, () => {
        expect(isEmergencyFailoverReason(
          'active failed 3 consecutive rounds; verified nearby replacement')).assertTrue();
        expect(isEmergencyFailoverReason(
          'nearby checks failed; verified remote replacement')).assertTrue();
        expect(isEmergencyFailoverReason('failover-exhausted')).assertTrue();
      });

      it('neverTreatsProactiveOrPromotionAsFailover', 0, () => {
        expect(isEmergencyFailoverReason('sustained composite score advantage')).assertFalse();
        expect(isEmergencyFailoverReason('stable nearby connection recovered')).assertFalse();
        expect(isEmergencyFailoverReason('significantly faster proven candidate')).assertFalse();
        expect(isEmergencyFailoverReason('')).assertFalse();
      });
    });

    describe('computePoolSignature', () => {
      it('isDeterministicAndOrderInsensitive', 0, () => {
        const a: Array<ProxyNode> = [
          makeNode('a', 'a.example.com', 443, 'A'),
          makeNode('b', 'b.example.com', 8443, 'B')
        ];
        const b: Array<ProxyNode> = [
          makeNode('b', 'b.example.com', 8443, 'B'),
          makeNode('a', 'a.example.com', 443, 'A')
        ];
        expect(computePoolSignature(a)).assertEqual(computePoolSignature(b));
      });

      it('detectsNameServerPortAndTypeChanges', 0, () => {
        const base: Array<ProxyNode> = [makeNode('a', 'a.example.com', 443, 'A')];
        const baseSig: string = computePoolSignature(base);
        const renamed: Array<ProxyNode> = [makeNode('a2', 'a.example.com', 443, 'A')];
        const moved: Array<ProxyNode> = [makeNode('a', 'b.example.com', 443, 'A')];
        const report: Array<ProxyNode> = [makeNode('a', 'a.example.com', 8443, 'A')];
        const typed: Array<ProxyNode> = [makeNode('a', 'a.example.com', 443, 'A')];
        typed[0].type = 'trojan';
        expect(computePoolSignature(renamed) === baseSig).assertFalse();
        expect(computePoolSignature(moved) === baseSig).assertFalse();
        expect(computePoolSignature(report) === baseSig).assertFalse();
        expect(computePoolSignature(typed) === baseSig).assertFalse();
      });

      it('emptyPoolIsStable', 0, () => {
        expect(computePoolSignature([])).assertEqual('');
        expect(computePoolSignature([])).assertEqual(computePoolSignature([]));
      });
    });

    describe('deadProxyConnectionIds', () => {
      it('selectsOnlyConnectionsThroughTheDeadProxy', 0, () => {
        const rows: Array<TestConnectionRow> = [
          { id: 'c1', chains: ['Muse · 出口', 'node-dead'] },
          { id: 'c2', chains: ['Muse · 出口', 'node-alive'] },
          { id: 'c3', chains: ['node-dead'] }
        ];
        const ids: Array<string> =
          ProxyManagerImpl.deadProxyConnectionIds(connectionsBody(rows), 'node-dead');
        expect(ids.length).assertEqual(2);
        expect(ids[0]).assertEqual('c1');
        expect(ids[1]).assertEqual('c3');
      });

      it('ignoresMalformedEntries', 0, () => {
        // `id` / `chains` are missing or wrongly typed: those rows are skipped.
        const body: string = '{"downloadTotal":0,"uploadTotal":0,"connections":[' +
          '{"chains":["node-dead"]},' +
          '{"id":"c1"},' +
          '{"id":"c2","chains":"not-an-array"},' +
          '{"id":"c3","chains":["node-dead"]}]}';
        const ids: Array<string> = ProxyManagerImpl.deadProxyConnectionIds(body, 'node-dead');
        expect(ids.length).assertEqual(1);
        expect(ids[0]).assertEqual('c3');
      });

      it('returnsEmptyForNonJsonOrNoMatch', 0, () => {
        expect(ProxyManagerImpl.deadProxyConnectionIds('not json', 'node-dead').length).assertEqual(0);
        const rows: Array<TestConnectionRow> = [{ id: 'c1', chains: ['other'] }];
        expect(ProxyManagerImpl.deadProxyConnectionIds(connectionsBody(rows), 'node-dead').length)
          .assertEqual(0);
      });
    });

    describe('prioritizeAutoSelectNodes', () => {
      it('capsAtTheRequestedPoolSize', 0, () => {
        const nodes: Array<ProxyNode> = [];
        for (let i = 0; i < 200; i++) {
          nodes.push(makeNode('n' + i.toString(), 'h' + i.toString() + '.example.com', 443, 'AirportA'));
        }
        const names: Array<string> = prioritizeAutoSelectNodes(nodes, 60);
        expect(names.length).assertEqual(60);
      });

      it('spreadsAcrossAirportsRoundRobin', 0, () => {
        const nodes: Array<ProxyNode> = [];
        for (let i = 0; i < 40; i++) {
          nodes.push(makeNode('a' + i.toString(), 'a' + i.toString() + '.example.com', 443, 'AirportA'));
          nodes.push(makeNode('b' + i.toString(), 'b' + i.toString() + '.example.com', 443, 'AirportB'));
        }
        const names: Array<string> = prioritizeAutoSelectNodes(nodes, 10);
        expect(names.length).assertEqual(10);
        let fromA: number = 0;
        let fromB: number = 0;
        for (let i = 0; i < names.length; i++) {
          if (names[i].startsWith('a')) {
            fromA++;
          } else {
            fromB++;
          }
        }
        expect(fromA).assertEqual(5);
        expect(fromB).assertEqual(5);
      });

      it('skipsJunkNodes', 0, () => {
        const nodes: Array<ProxyNode> = [
          makeNode('剩余流量：100GB', 'a.example.com', 443, 'A'),
          makeNode('real-node', 'b.example.com', 443, 'A')
        ];
        const names: Array<string> = prioritizeAutoSelectNodes(nodes, 60);
        expect(names.length).assertEqual(1);
        expect(names[0]).assertEqual('real-node');
      });
    });

    describe('resolveChainedSelectionTarget', () => {
      const poolNodes: Array<ProxyNode> = [
        makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('[机场B] 🇯🇵 JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('DE 01', 'de1.alpha.test', 443, '机场A')
      ];

      it('keepsAnExistingFallbackMemberAsIs', 0, () => {
        const members: Array<string> = ['Webshare | 机场A | 🇺🇸 US 01'];
        expect(resolveChainedSelectionTarget('Webshare | 机场A | 🇺🇸 US 01', members, poolNodes))
          .assertEqual('Webshare | 机场A | 🇺🇸 US 01');
      });

      it('mapsAPlainPoolNodeToItsLandingChain', 0, () => {
        const members: Array<string> = [
          'Webshare | 机场A | 🇺🇸 US 01',
          'Webshare | 机场B | [机场B] 🇯🇵 JP 01'
        ];
        expect(resolveChainedSelectionTarget('🇺🇸 US 01', members, poolNodes))
          .assertEqual('Webshare | 机场A | 🇺🇸 US 01');
        expect(resolveChainedSelectionTarget('[机场B] 🇯🇵 JP 01', members, poolNodes))
          .assertEqual('Webshare | 机场B | [机场B] 🇯🇵 JP 01');
      });

      it('usesTheAirportPlaceholderForUntaggedNodes', 0, () => {
        const nodes: Array<ProxyNode> = [makeNode('US 09', 'us9.alpha.test', 443, '')];
        const members: Array<string> = ['Webshare | airport | US 09'];
        expect(resolveChainedSelectionTarget('US 09', members, nodes))
          .assertEqual('Webshare | airport | US 09');
      });

      it('fallsBackToTheChainLabelWhenTheAirportTagDrifted', 0, () => {
        const members: Array<string> = ['Webshare | 机场Renamed | 🇺🇸 US 01'];
        expect(resolveChainedSelectionTarget('🇺🇸 US 01', members, poolNodes))
          .assertEqual('Webshare | 机场Renamed | 🇺🇸 US 01');
      });

      it('resolvesStructuredTransitNames', 0, () => {
        const nodes: Array<ProxyNode> = [
          makeNode('前置 | 机场A | 🇺🇸 US 01', 'us1.alpha.test', 443, '机场A')
        ];
        const members: Array<string> = ['Webshare | 机场A | 🇺🇸 US 01'];
        expect(resolveChainedSelectionTarget('前置 | 机场A | 🇺🇸 US 01', members, nodes))
          .assertEqual('Webshare | 机场A | 🇺🇸 US 01');
      });

      it('prefersTheExactAirportAndLabelMatch', 0, () => {
        // Members carry the landing SERVER IP role (an unnamed landing), so
        // the exact airport+label match wins over the first label-only hit.
        const members: Array<string> = [
          '203.0.113.7 | 机场B | US 01',
          '203.0.113.7 | 机场A | US 01'
        ];
        const nodes: Array<ProxyNode> = [makeNode('US 01', 'us1.alpha.test', 443, '机场A')];
        expect(resolveChainedSelectionTarget('US 01', members, nodes))
          .assertEqual('203.0.113.7 | 机场A | US 01');
        // The match is role-agnostic: a pool minted under ANY role resolves.
        expect(resolveChainedSelectionTarget('US 01', [
          'Webshare | 机场B | US 01',
          'Webshare | 机场A | US 01'
        ], nodes)).assertEqual('Webshare | 机场A | US 01');
      });

      it('handlesLabelsThatContainTheDelimiter', 0, () => {
        const nodes: Array<ProxyNode> = [makeNode('US | 01', 'us1.alpha.test', 443, '机场A')];
        // Exact airport+label match with a delimiter inside the label.
        expect(resolveChainedSelectionTarget('US | 01',
          ['Webshare | 机场A | US | 01'], nodes))
          .assertEqual('Webshare | 机场A | US | 01');
        // Airport drift: the tolerant label fallback still matches.
        expect(resolveChainedSelectionTarget('US | 01',
          ['Webshare | Renamed | US | 01'], nodes))
          .assertEqual('Webshare | Renamed | US | 01');
      });

      it('rejectsNodesOutsideTheLiveChainPool', 0, () => {
        const members: Array<string> = ['Webshare | 机场A | 🇺🇸 US 01'];
        // Loaded but not part of the live 60-slot pool.
        expect(resolveChainedSelectionTarget('DE 01', members, poolNodes)).assertEqual('');
        // Unknown node and empty inputs.
        expect(resolveChainedSelectionTarget('ghost-node', members, poolNodes)).assertEqual('');
        expect(resolveChainedSelectionTarget('', members, poolNodes)).assertEqual('');
        expect(resolveChainedSelectionTarget('🇺🇸 US 01', [], poolNodes)).assertEqual('');
      });
    });

    describe('resolvePreferredBootChain', () => {
      const poolNodes: Array<ProxyNode> = [
        makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('DE 01', 'de1.alpha.test', 443, '机场A')
      ];

      it('mapsAPendingPlainTapToItsStrictTwoHopChain', 0, () => {
        // P2-18: an idle tap persisted the PLAIN node; the next boot resolves
        // it to the exact strict 2-hop chain minted into the fresh pool.
        const candidates: Array<string> = [
          'Webshare | 机场A | 🇺🇸 US 01',
          'Webshare | 机场A | DE 01'
        ];
        expect(resolvePreferredBootChain('🇺🇸 US 01', candidates, poolNodes, 'Webshare'))
          .assertEqual('Webshare | 机场A | 🇺🇸 US 01');
        expect(resolvePreferredBootChain('DE 01', candidates, poolNodes, 'Webshare'))
          .assertEqual('Webshare | 机场A | DE 01');
      });

      it('acceptsACustomLandingRoleWhenThePoolWasMintedWithIt', 0, () => {
        const candidates: Array<string> = ['exit | 机场A | DE 01'];
        expect(resolvePreferredBootChain('DE 01', candidates, poolNodes, 'exit'))
          .assertEqual('exit | 机场A | DE 01');
        // Airport drift (re-imported subscription) still resolves by label.
        expect(resolvePreferredBootChain('DE 01', ['exit | Renamed | DE 01'], poolNodes, 'exit'))
          .assertEqual('exit | Renamed | DE 01');
      });

      it('neverReturnsAPlainOneHopNameEvenWhenItIsACandidate', 0, () => {
        // Fail-closed CHAINED invariant: even a corrupted/stale pool that
        // literally lists the plain node must never turn the stored
        // preference into a 1-hop route.
        const candidates: Array<string> = ['🇺🇸 US 01', 'Webshare | 机场A | DE 01'];
        expect(resolvePreferredBootChain('🇺🇸 US 01', candidates, poolNodes, 'Webshare'))
          .assertEqual('');
      });

      it('returnsEmptyWithoutAPreferenceOrAPool', 0, () => {
        expect(resolvePreferredBootChain('', ['Webshare | 机场A | 🇺🇸 US 01'],
          poolNodes, 'Webshare')).assertEqual('');
        expect(resolvePreferredBootChain('🇺🇸 US 01', [], poolNodes, 'Webshare')).assertEqual('');
        // The node vanished from the rebuilt pool: no hard failure, the
        // normal verified race decides the boot.
        expect(resolvePreferredBootChain('ghost', ['Webshare | 机场A | DE 01'],
          poolNodes, 'Webshare')).assertEqual('');
      });
    });

    describe('probeVerdictRecording', () => {
      it('pingNeverRecordsATimeoutWhenTheGroupReadFailed', 0, () => {
        // P2-14: a transient controller read failure means the node was never
        // probed — no sample may be recorded (a stored 0 = 超时 would mark a
        // live node dead for pool scoring / replenishment).
        expect(shouldRecordPingSample(false, false)).assertFalse();
        // A successful read keeps the legacy verdict: a genuinely absent
        // member still displays 超时, and a probed row is always recorded.
        expect(shouldRecordPingSample(false, true)).assertTrue();
        expect(shouldRecordPingSample(true, true)).assertTrue();
      });

      it('freshStickyFailureIsRecordedAsZero', 0, () => {
        // P2-15: a heartbeat-confirmed death (0 / -1) must reach
        // `measuredDelays` so a stale positive sample can never mask it in
        // `inspectChainedPoolHealth` / the ChainBuilder champion pin.
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, 0)).assertTrue();
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, -1)).assertTrue();
        // Controller-offline is not a node verdict, a positive sample is not
        // a death, and non-active decisions never touch the delay cache.
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING,
          STICKY_PROBE_OFFLINE)).assertFalse();
        expect(shouldRecordStickyFailure(STICKY_ACTION_ACTIVE_FAILING, 240)).assertFalse();
        expect(shouldRecordStickyFailure(STICKY_ACTION_KEEP, 0)).assertFalse();
        expect(shouldRecordStickyFailure(STICKY_ACTION_FAILOVER_EXHAUSTED, 0)).assertFalse();
      });
    });

    describe('resolveFrontNodeForCandidate', () => {
      const poolNodes: Array<ProxyNode> = [
        makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('[机场B] 🇯🇵 JP 01', 'jp1.beta.test', 443, '机场B'),
        makeNode('DE 01', 'de1.alpha.test', 443, '机场A')
      ];
      const indexes: NodeLookupIndexes = buildNodeLookupIndexes(poolNodes);

      it('resolvesALandingChainToItsFrontNode', 0, () => {
        const node: ProxyNode | undefined = resolveFrontNodeForCandidate(
          'Webshare | 机场A | 🇺🇸 US 01', indexes.byName, indexes.byAirportLabel,
          indexes.byLabel);
        expect(node !== undefined).assertTrue();
        expect(node!.server).assertEqual('us1.alpha.test');
        expect(node!.airport).assertEqual('机场A');
        // The transit form resolves identically (hop attribution).
        const transit: ProxyNode | undefined = resolveFrontNodeForCandidate(
          '前置 | 机场A | 🇺🇸 US 01', indexes.byName, indexes.byAirportLabel, indexes.byLabel);
        expect(transit !== undefined).assertTrue();
        expect(transit!.server).assertEqual('us1.alpha.test');
      });

      it('returnsTheNodeItselfForPlainCandidates', 0, () => {
        const node: ProxyNode | undefined = resolveFrontNodeForCandidate(
          'DE 01', indexes.byName, indexes.byAirportLabel, indexes.byLabel);
        expect(node !== undefined).assertTrue();
        expect(node!.server).assertEqual('de1.alpha.test');
      });

      it('fallsBackToTheLabelWhenTheAirportTagDrifted', 0, () => {
        const node: ProxyNode | undefined = resolveFrontNodeForCandidate(
          'Webshare | 机场Renamed | 🇺🇸 US 01', indexes.byName, indexes.byAirportLabel,
          indexes.byLabel);
        expect(node !== undefined).assertTrue();
        expect(node!.server).assertEqual('us1.alpha.test');
      });

      it('resolvesLabelsThatContainTheDelimiter', 0, () => {
        const nodes: Array<ProxyNode> = [makeNode('US | 01', 'us1.alpha.test', 443, '机场A')];
        const localIndexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
        const node: ProxyNode | undefined = resolveFrontNodeForCandidate(
          'Webshare | 机场A | US | 01', localIndexes.byName, localIndexes.byAirportLabel,
          localIndexes.byLabel);
        expect(node !== undefined).assertTrue();
        expect(node!.server).assertEqual('us1.alpha.test');
      });

      it('returnsUndefinedForUnknownCandidates', 0, () => {
        expect(resolveFrontNodeForCandidate('Webshare | 机场A | ghost',
          indexes.byName, indexes.byAirportLabel, indexes.byLabel) === undefined).assertTrue();
        expect(resolveFrontNodeForCandidate('',
          indexes.byName, indexes.byAirportLabel, indexes.byLabel) === undefined).assertTrue();
      });

      it('resolvesAirportTagsThatContainTheDelimiter', 0, () => {
        // P2-16: a provider tag `A | B` is emitted sanitized (`A ｜ B`) so the
        // 3-segment name round-trips. The reverse lookup must then recover the
        // source node from the emitted chain — before the fix the emitted name
        // parsed to airport `A` / label `B | label` and matched nothing.
        const nodes: Array<ProxyNode> = [
          makeNode('US 01', 'us1.alpha.test', 443, 'A | B')
        ];
        const localIndexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
        const chain: string = formatLandingChainName('A | B', 'US 01', 'Webshare');
        const node: ProxyNode | undefined = resolveFrontNodeForCandidate(chain,
          localIndexes.byName, localIndexes.byAirportLabel, localIndexes.byLabel);
        expect(node !== undefined).assertTrue();
        expect(node!.server).assertEqual('us1.alpha.test');
        expect(node!.airport).assertEqual('A | B');
        // The transit form resolves identically.
        const transit: ProxyNode | undefined = resolveFrontNodeForCandidate(
          formatTransitName('A | B', 'US 01'),
          localIndexes.byName, localIndexes.byAirportLabel, localIndexes.byLabel);
        expect(transit !== undefined).assertTrue();
        expect(transit!.server).assertEqual('us1.alpha.test');
      });
    });

    describe('mirrorDelaysToNodeNames', () => {
      const poolNodes: Array<ProxyNode> = [
        makeNode('🇺🇸 US 01', 'us1.alpha.test', 443, '机场A'),
        makeNode('DE 01', 'de1.alpha.test', 443, '机场A')
      ];
      const indexes: NodeLookupIndexes = buildNodeLookupIndexes(poolNodes);

      it('mirrorsChainDelaysOntoPlainNodeNames', 0, () => {
        const delays: Map<string, number> = new Map<string, number>();
        delays.set('Webshare | 机场A | 🇺🇸 US 01', 180);
        delays.set('DE 01', 55);
        const merged: Map<string, number> = mirrorDelaysToNodeNames(delays, indexes);
        // Chain sample mirrored to the plain row AND the transit name.
        expect(merged.get('🇺🇸 US 01')).assertEqual(180);
        expect(merged.get('前置 | 机场A | 🇺🇸 US 01')).assertEqual(180);
        // Standard-mode plain samples are untouched.
        expect(merged.get('DE 01')).assertEqual(55);
      });

      it('keepsExplicitPlainMeasurementsOverMirroredChainEstimates', 0, () => {
        const delays: Map<string, number> = new Map<string, number>();
        delays.set('Webshare | 机场A | 🇺🇸 US 01', 180);
        delays.set('🇺🇸 US 01', 90);
        const merged: Map<string, number> = mirrorDelaysToNodeNames(delays, indexes);
        expect(merged.get('🇺🇸 US 01')).assertEqual(90);
        expect(merged.get('Webshare | 机场A | 🇺🇸 US 01')).assertEqual(180);
      });
    });

    describe('fastBootRaceConfig', () => {
      it('bootRaceMatchesEmpiricalTwoHopWallClock', 0, () => {
        const cfg: FastBootRaceConfig = fastBootRaceConfig(true);
        // Iteration 32A empirical profiling (Pura 80 API26, 5 cold-start
        // runs): mihomo's `unified-delay` reports ~270-370 ms for a 2-hop
        // landing chain, but the REAL dial + TLS wall-clock is 1.45-2.20 s.
        // The handoff-tuned boot races a 6-way wave with a 3.5 s per-probe
        // budget: still ~1.3 s above the measured wall-clock, but ~2 s faster
        // than the old 5.5 s budget on a failed wave.
        expect(cfg.concurrency).assertEqual(6);
        expect(cfg.targetSuccesses).assertEqual(1);
        expect(cfg.graceAfterFirstMs).assertEqual(50);
        // Wave 1 = the 6 highest-priority diverse/remembered chains; a failed
        // wave immediately expands to the next 6.
        expect(cfg.firstWaveSize).assertEqual(6);
        // 3500 ms sits well above the measured 1.45-2.20 s 2-hop dial so a
        // healthy chain never 504s right before it answers (the old 1800 ms
        // budget produced 0/48 Wave-1 successes on Pura 80).
        expect(cfg.probeTimeoutMs).assertEqual(3500);
        expect(cfg.probeTimeoutMs > 2200).assertTrue();
      });

      it('hardTotalBootBudgetCapsTheWorstCaseAtTenSeconds', 0, () => {
        // The whole race (every wave, the secondary-URL pass and the FAR
        // fallback) shares one hard wall-clock deadline. 10 s allows 1-2 full
        // 6-way waves (each 2-hop probe may legitimately take ~2 s) while a
        // total outage still fails closed in <= 10-11 s instead of stacking
        // aborted waves into a >1 minute boot.
        expect(STARTUP_TOTAL_BUDGET_MS).assertEqual(10000);
        expect(STARTUP_TOTAL_BUDGET_MS <= 10000).assertTrue();
      });

      it('frontLoadsTheLastKnownGoodCandidateAndKeepsOrderStable', 0, () => {
        const candidates: Array<string> = ['a1', 'b1', 'c1', 'd1'];
        const reordered: Array<string> = frontLoadAutoSelectCandidate(candidates, 'c1');
        expect(reordered[0]).assertEqual('c1');
        expect(reordered.length).assertEqual(4);
        expect(reordered[1]).assertEqual('a1');
        expect(reordered[2]).assertEqual('b1');
        expect(reordered[3]).assertEqual('d1');
        // Already first / not in the plan / empty preference: untouched.
        expect(frontLoadAutoSelectCandidate(candidates, 'a1')).assertEqual(candidates);
        expect(frontLoadAutoSelectCandidate(candidates, 'ghost')).assertEqual(candidates);
        expect(frontLoadAutoSelectCandidate(candidates, '')).assertEqual(candidates);
        expect(frontLoadAutoSelectCandidate([], 'a1').length).assertEqual(0);
      });

      it('manualAutoSelectUsesAWiderWaveAndCrisperGrace', 0, () => {
        const cfg: FastBootRaceConfig = fastBootRaceConfig(false);
        expect(cfg.concurrency).assertEqual(10);
        expect(cfg.targetSuccesses).assertEqual(6);
        expect(cfg.graceAfterFirstMs).assertEqual(1200);
        // Manual 自动选优 also stops getting false 504s on live 2-hop chains:
        // 4.5 s covers the measured 1.45-2.20 s dial + TLS wall-clock.
        expect(cfg.probeTimeoutMs).assertEqual(4500);
        // Top-24 diverse wave across every airport, not the whole 60-pool.
        expect(cfg.firstWaveSize).assertEqual(24);
        // The manual pass is WIDER than the tight boot wave (10 vs 6 parallel
        // probes, 24 vs 6 candidates) with a higher success target and a
        // longer settle window so its verdict is stable.
        expect(cfg.concurrency > fastBootRaceConfig(true).concurrency).assertTrue();
        expect(cfg.firstWaveSize > fastBootRaceConfig(true).firstWaveSize).assertTrue();
        expect(cfg.targetSuccesses > fastBootRaceConfig(true).targetSuccesses).assertTrue();
        expect(cfg.graceAfterFirstMs > fastBootRaceConfig(true).graceAfterFirstMs).assertTrue();
      });

      it('probeBudgetsCoverRealTwoHopDialWallClock', 0, () => {
        const boot: FastBootRaceConfig = fastBootRaceConfig(true);
        const manual: FastBootRaceConfig = fastBootRaceConfig(false);
        // Empirical (Pura 80 API26, 5 runs): a real 2-hop dial + TLS costs
        // 1.45-2.20 s even though `unified-delay` reports ~300 ms. The old
        // 1800 ms budget produced 0/48 Wave-1 successes, so BOTH paths must
        // keep budgets above the measured wall-clock.
        expect(boot.probeTimeoutMs >= 3500).assertTrue();
        expect(manual.probeTimeoutMs >= 4500).assertTrue();
        // Each per-probe budget must still fit inside the whole-race cap.
        expect(boot.probeTimeoutMs < STARTUP_TOTAL_BUDGET_MS).assertTrue();
        expect(manual.probeTimeoutMs < STARTUP_TOTAL_BUDGET_MS).assertTrue();
      });
    });

    // ------------------------------------------- pipelined remembered-route fast gate (Iteration 35A)

    describe('pipelinedRememberedBootFastGate', () => {
      const LANDING_CHAIN: string = 'Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended';
      const UNNAMED_LANDING_CHAIN: string = '203.0.113.7 | 机场B | 🇭🇰 V-HK 01';
      const LIVE_POOL: Array<string> = [
        LANDING_CHAIN,
        UNNAMED_LANDING_CHAIN,
        'Webshare | example-airport | 🇭🇰香港01'
      ];

      it('opensTheGateForARememberedStrictLandingChain', 0, () => {
        // Every fail-closed precondition met: ArkWeb is locked to the local
        // mixed port, the kernel answered /version, and the route a REAL probe
        // verified last session is still a live 2-hop landing chain.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, LANDING_CHAIN, LIVE_POOL,
          true, true)).assertTrue();
        // An unnamed landing (the route mints the server IP as its role) is a
        // strict landing chain too.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, UNNAMED_LANDING_CHAIN,
          LIVE_POOL, true, true)).assertTrue();
        // STANDARD mode accepts a plain remembered node as long as it is a
        // real live pool member (never DIRECT/REJECT).
        expect(canUsePipelinedRememberedBoot(ProxyMode.STANDARD, '🇺🇸美国Trojan1',
          ['🇺🇸美国Trojan1'], true, true)).assertTrue();
      });

      it('requiresTheWebProxyOverrideAndAReadyKernel', 0, () => {
        // Without the ArkWeb override the gate must never open: it could leak.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, LANDING_CHAIN, LIVE_POOL,
          false, true)).assertFalse();
        // A kernel that never answered /version cannot route anything.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, LANDING_CHAIN, LIVE_POOL,
          true, false)).assertFalse();
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, LANDING_CHAIN, LIVE_POOL,
          false, false)).assertFalse();
      });

      it('chainedModeRejectsPlainOneHopAndBuiltinNames', 0, () => {
        // Strict 2-hop invariant: a plain 1-hop airport name, a transit-only
        // name, DIRECT or any builtin target must NEVER open the fast gate.
        const mixedPool: Array<string> = [
          '🇺🇸美国Trojan1',
          '前置 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended',
          'DIRECT'
        ];
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, '🇺🇸美国Trojan1',
          mixedPool, true, true)).assertFalse();
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED,
          '前置 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended', mixedPool, true, true)).assertFalse();
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, 'DIRECT', mixedPool,
          true, true)).assertFalse();
        // Builtin names fail even when someone puts them in the pool.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, 'REJECT', ['REJECT'],
          true, true)).assertFalse();
      });

      it('rejectsAnEmptyOrStaleRememberedRoute', 0, () => {
        // Fresh install: no route has ever been proven.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, '', LIVE_POOL, true, true))
          .assertFalse();
        // The remembered route is no longer part of the live pool.
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED,
          'Webshare | gone | 🇯🇵 removed', LIVE_POOL, true, true)).assertFalse();
        expect(canUsePipelinedRememberedBoot(ProxyMode.CHAINED, LANDING_CHAIN, [],
          true, true)).assertFalse();
      });

      it('directModeAlwaysFailsClosed', 0, () => {
        // An intentional DIRECT runtime has no proxy leg to pipeline.
        expect(canUsePipelinedRememberedBoot(ProxyMode.DIRECT, LANDING_CHAIN, LIVE_POOL,
          true, true)).assertFalse();
      });
    });

    // ------------------------------------------- chained cold-boot seed (Iteration 32A)

    describe('preseededFallbackChains', () => {
      const EXIT_GROUP: string = 'Muse · 链式出口';
      const FALLBACK_GROUP: string = '自动容灾优选';

      it('extractsEveryStrictLandingChainFromTheMintedFallbackGroup', 0, () => {
        // The exact shape ChainBuilder emits: exit group delegates to the
        // fallback pool, whose members are all 2-hop landing chains.
        const yaml: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP, '邻近优选池', '远端备用池']),
          groupYaml(FALLBACK_GROUP, [
            'Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended',
            '203.0.113.7 | example-airport | 🇭🇰 V-HK 01'
          ])
        ];
        const chains: Array<string> = extractPreseededFallbackChains(yaml, EXIT_GROUP);
        expect(chains.length).assertEqual(2);
        expect(chains[0]).assertEqual('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
        expect(chains[1]).assertEqual('203.0.113.7 | example-airport | 🇭🇰 V-HK 01');
      });

      it('acceptsTheFlatLineShapeChainBuilderReallyEmits', 0, () => {
        const flat: Array<string> = [
          '- name: "' + EXIT_GROUP + '"',
          '  type: select',
          '  proxies: ["' + FALLBACK_GROUP + '", "邻近优选池", "远端备用池"]',
          '- name: "' + FALLBACK_GROUP + '"',
          '  type: select',
          '  disable-udp: true',
          '  proxies: ["Webshare | example-airport | 🇭🇰香港01"]'
        ];
        const chains: Array<string> = extractPreseededFallbackChains(flat, EXIT_GROUP);
        expect(chains.length).assertEqual(1);
        expect(chains[0]).assertEqual('Webshare | example-airport | 🇭🇰香港01');
      });

      it('rejectsAnyPlainOneHopMemberAllOrNothing', 0, () => {
        // ONE plain 1-hop airport name invalidates the WHOLE seed: a partial
        // seed could probe/select a non-chain member.
        const yaml: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          groupYaml(FALLBACK_GROUP, [
            'Webshare | example-airport | 🇭🇰香港01',
            '🇺🇸美国Trojan1'
          ])
        ];
        expect(extractPreseededFallbackChains(yaml, EXIT_GROUP).length).assertEqual(0);
      });

      it('rejectsDirectRejectAndGroupReferences', 0, () => {
        const rejectOnly: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          groupYaml(FALLBACK_GROUP, ['REJECT'])
        ];
        expect(extractPreseededFallbackChains(rejectOnly, EXIT_GROUP).length).assertEqual(0);
        const withDirect: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          groupYaml(FALLBACK_GROUP, ['Webshare | example-airport | 🇭🇰香港01', 'DIRECT'])
        ];
        expect(extractPreseededFallbackChains(withDirect, EXIT_GROUP).length).assertEqual(0);
        const withGroupRef: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          groupYaml(FALLBACK_GROUP, ['Webshare | example-airport | 🇭🇰香港01', '邻近优选池'])
        ];
        expect(extractPreseededFallbackChains(withGroupRef, EXIT_GROUP).length).assertEqual(0);
      });

      it('requiresTheExitGroupToDelegateToTheFallbackPool', 0, () => {
        // No fallback block at all.
        const missing: Array<string> = [groupYaml(EXIT_GROUP, [FALLBACK_GROUP])];
        expect(extractPreseededFallbackChains(missing, EXIT_GROUP).length).assertEqual(0);
        // Fallback block present but unreachable from the exit group.
        const orphan: Array<string> = [
          groupYaml(EXIT_GROUP, ['邻近优选池', '远端备用池']),
          groupYaml(FALLBACK_GROUP, ['Webshare | example-airport | 🇭🇰香港01'])
        ];
        expect(extractPreseededFallbackChains(orphan, EXIT_GROUP).length).assertEqual(0);
        // Wrong exit-group name / empty inputs fail closed too.
        const valid: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          groupYaml(FALLBACK_GROUP, ['Webshare | example-airport | 🇭🇰香港01'])
        ];
        expect(extractPreseededFallbackChains(valid, 'Muse · 出口').length).assertEqual(0);
        expect(extractPreseededFallbackChains([], EXIT_GROUP).length).assertEqual(0);
        expect(extractPreseededFallbackChains(valid, '').length).assertEqual(0);
      });

      it('keepsQuoteAwareCommasInsideChainNames', 0, () => {
        // Airport labels routinely contain commas: a naive split would cut
        // this chain in half and seed a bogus member.
        const yaml: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          '- name: "' + FALLBACK_GROUP + '"\n  type: select\n  proxies: [' +
            '"Webshare | 机场A | US, Los Angeles", "Webshare | example-airport | 🇭🇰香港01"]'
        ];
        const chains: Array<string> = extractPreseededFallbackChains(yaml, EXIT_GROUP);
        expect(chains.length).assertEqual(2);
        expect(chains[0]).assertEqual('Webshare | 机场A | US, Los Angeles');
        expect(chains[1]).assertEqual('Webshare | example-airport | 🇭🇰香港01');
      });

      it('fallsBackToTheLiveWalkOnBlockStyleOrMalformedLists', 0, () => {
        // Block-style member lists are not parsed here: the caller keeps the
        // live controller walk instead of guessing.
        const blockStyle: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          '- name: "' + FALLBACK_GROUP + '"\n  type: select\n' +
            '  proxies:\n    - "Webshare | example-airport | 🇭🇰香港01"'
        ];
        expect(extractPreseededFallbackChains(blockStyle, EXIT_GROUP).length).assertEqual(0);
        const noList: Array<string> = [
          groupYaml(EXIT_GROUP, [FALLBACK_GROUP]),
          '- name: "' + FALLBACK_GROUP + '"\n  type: select'
        ];
        expect(extractPreseededFallbackChains(noList, EXIT_GROUP).length).assertEqual(0);
      });
    });

    // ------------------------------------------- cold-boot verification retry (Iteration 24E)

    describe('coldBootVerificationRetry', () => {
      it('retriesOnceAfterATransientFirstFailure', 0, () => {
        // One transient 504 / first-attempt timeout earns exactly one retry.
        expect(COLD_BOOT_VERIFY_MAX_RETRIES).assertEqual(1);
        expect(shouldRetryColdBootVerification(0, COLD_BOOT_VERIFY_MAX_RETRIES, true, false))
          .assertTrue();
      });

      it('secondFailureFailsClosedWithoutAnotherRetry', 0, () => {
        // The retry already happened: never a third attempt — the gate stays
        // shut and the runtime publishes ERROR.
        expect(shouldRetryColdBootVerification(1, COLD_BOOT_VERIFY_MAX_RETRIES, true, false))
          .assertFalse();
        expect(shouldRetryColdBootVerification(2, COLD_BOOT_VERIFY_MAX_RETRIES, true, false))
          .assertFalse();
      });

      it('offlineNeverRetries', 0, () => {
        // A truly offline device must not stall the boot with a pointless
        // re-probe: fail closed immediately.
        expect(shouldRetryColdBootVerification(0, COLD_BOOT_VERIFY_MAX_RETRIES, true, true))
          .assertFalse();
      });

      it('nonTransientFailureNeverRetries', 0, () => {
        expect(shouldRetryColdBootVerification(0, COLD_BOOT_VERIFY_MAX_RETRIES, false, false))
          .assertFalse();
      });

      it('invalidInputsFailClosed', 0, () => {
        expect(shouldRetryColdBootVerification(-1, 1, true, false)).assertFalse();
        expect(shouldRetryColdBootVerification(NaN, 1, true, false)).assertFalse();
        expect(shouldRetryColdBootVerification(0, NaN, true, false)).assertFalse();
        expect(shouldRetryColdBootVerification(0, 0, true, false)).assertFalse();
      });

      it('retryLatencyStaysTightlyBounded', 0, () => {
        // The retry must fit a FULL 2-hop probe (measured 1.45-2.20 s dial +
        // TLS wall-clock), so backoff + retry may add at most 5.75 s over the
        // fast-boot budget (healthy boots still succeed on attempt #1 with
        // 0 ms overhead).
        expect(COLD_BOOT_VERIFY_RETRY_BUDGET_MS).assertEqual(5500);
        expect(COLD_BOOT_VERIFY_RETRY_BACKOFF_MS + COLD_BOOT_VERIFY_RETRY_BUDGET_MS <= 6000)
          .assertTrue();
        expect(COLD_BOOT_VERIFY_RETRY_BUDGET_MS < STARTUP_TOTAL_BUDGET_MS).assertTrue();
      });
    });

    // ------------------------------------------- strict Webshare chain

    describe('proxyStrictWebshareChain', () => {
      it('enabledChainForcesChainedModeAndHealsLegacyDirect', 0, () => {
        // A legacy persisted DIRECT (the old disableInternal bug) must boot
        // chained, never as plain 1-hop airport nodes.
        expect(resolveEffectiveProxyMode(ProxyMode.DIRECT, true, true, ProxyMode.DIRECT))
          .assertEqual(ProxyMode.CHAINED);
        expect(resolveEffectiveProxyMode(ProxyMode.STANDARD, true, false, ProxyMode.STANDARD))
          .assertEqual(ProxyMode.CHAINED);
        // Without the chain, a DIRECT mode normalizes to STANDARD for a live
        // proxy.
        expect(resolveEffectiveProxyMode(ProxyMode.DIRECT, false, true, ProxyMode.DIRECT))
          .assertEqual(ProxyMode.STANDARD);
        // P1-3: a persisted CHAINED with the chain DISABLED (a partial write /
        // kill between saveChainConfig and setMode) must ALSO heal to STANDARD,
        // never brick every enable with `链式出口未就绪`.
        expect(resolveEffectiveProxyMode(ProxyMode.CHAINED, false, true, ProxyMode.STANDARD))
          .assertEqual(ProxyMode.STANDARD);
        expect(resolveEffectiveProxyMode(ProxyMode.CHAINED, false, true, ProxyMode.DIRECT))
          .assertEqual(ProxyMode.STANDARD);
        // A plain STANDARD stays STANDARD either way.
        expect(resolveEffectiveProxyMode(ProxyMode.STANDARD, false, true, ProxyMode.STANDARD))
          .assertEqual(ProxyMode.STANDARD);
      });

      it('automationNeverStartsPlainNodesWhileTheChainIsEnabled', 0, () => {
        expect(upgradeAutomationActionForChain(NetworkAutoAction.ENABLE_STANDARD, true))
          .assertEqual(NetworkAutoAction.ENABLE_CHAINED);
        expect(upgradeAutomationActionForChain(NetworkAutoAction.ENABLE_STANDARD, false))
          .assertEqual(NetworkAutoAction.ENABLE_STANDARD);
        // DISABLE_PROXY (router `out world` SSID) must keep working.
        expect(upgradeAutomationActionForChain(NetworkAutoAction.DISABLE_PROXY, true))
          .assertEqual(NetworkAutoAction.DISABLE_PROXY);
        expect(upgradeAutomationActionForChain(NetworkAutoAction.ENABLE_CHAINED, true))
          .assertEqual(NetworkAutoAction.ENABLE_CHAINED);
      });

      it('chainedAutoSelectPlanOnlyAcceptsLandingChains', 0, () => {
        const members: Array<string> = [
          'Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended',
          'Webshare | example-airport | 🇭🇰香港01',
          '203.0.113.7 | example-airport | 🇭🇰 V-HK 01',
          '🇺🇸美国Trojan1',
          'DIRECT',
          '自动容灾优选',
          '前置 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended',
          '剩余流量：98GB'
        ];
        const chains: Array<string> = filterLandingChainCandidates(members);
        expect(chains.length).assertEqual(3);
        expect(chains[0]).assertEqual('Webshare | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended');
        expect(chains[1]).assertEqual('Webshare | example-airport | 🇭🇰香港01');
        // An unnamed landing uses the bare server IP as its role — still a
        // landing chain, never a plain 1-hop node.
        expect(chains[2]).assertEqual('203.0.113.7 | example-airport | 🇭🇰 V-HK 01');
        expect(isStrictLandingChainName('203.0.113.7 | example-airport | 🇭🇰 V-HK 01')).assertTrue();
        // No plain 1-hop node can ever enter a chained auto-select plan.
        expect(chains.indexOf('🇺🇸美国Trojan1')).assertEqual(-1);
        expect(chains.indexOf('前置 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended')).assertEqual(-1);
      });
    });

    // ------------------------------------------- node explorer active match (P2-17)

    describe('nodeExplorerActiveMatch', () => {
      it('matchesStructuredChainAgainstMultiSegmentPlainLabel', 0, () => {
        // P2-17: the plain row label itself contains ` | `, so segment
        // equality missed the live row. The first two `role | airport` fields
        // are stripped and the FULL remainder is compared.
        const active: string = '203.0.113.7 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended';
        expect(isNodeMatchingActive('🇯🇵AWS-JP10 | ISP-Recommended', active)).assertTrue();
        // The single-segment fallback still works for a one-field label.
        expect(isNodeMatchingActive('🇯🇵AWS-JP10', active)).assertTrue();
        // Exact composite equality still matches.
        expect(isNodeMatchingActive(active, active)).assertTrue();
        // Prefix trap: a shorter name must never match a longer label.
        expect(isNodeMatchingActive('🇯🇵AWS日本1', '203.0.113.7 | ExampleAirport | 🇯🇵AWS-JP10')).assertFalse();
        expect(isNodeMatchingActive('🇯🇵AWS日本1 | ISP-Recommended', active)).assertFalse();
        // Plain (non-composite) active names behave as before.
        expect(isNodeMatchingActive('Node-A', 'Node-A')).assertTrue();
        expect(isNodeMatchingActive('Node-A', 'Node-B')).assertFalse();
      });
    });

    // ------------------------------------------- mihomo transport tuning (Iteration 12C)

    describe('mihomoTransportTuning', () => {
      it('enablesConcurrentTcpAndKeepAliveInHeader', 0, () => {
        const yaml: string = buildHeaderOnlyMihomoYaml();
        expect(yaml.indexOf('tcp-concurrent: true')).assertLarger(0);
        expect(yaml.indexOf('keep-alive-idle: 60')).assertLarger(0);
        expect(yaml.indexOf('keep-alive-interval: 15')).assertLarger(0);
        // Both keep-alive keys must stay top-level general keys: emitted
        // after tcp-concurrent and before the controller block.
        const concurrentIdx: number = yaml.indexOf('tcp-concurrent: true');
        const idleIdx: number = yaml.indexOf('keep-alive-idle: 60');
        const controllerIdx: number = yaml.indexOf('external-controller:');
        expect(idleIdx > concurrentIdx).assertTrue();
        expect(idleIdx < controllerIdx).assertTrue();
      });

      it('quicRejectUsesInstantRejectNeverDrop', 0, () => {
        const yaml: string = buildHeaderOnlyMihomoYaml();
        // UDP/443 is killed with the instant REJECT action; REJECT-DROP
        // would black-hole the packet and stall the TCP fallback.
        expect(yaml.indexOf('DST-PORT,443)),REJECT"')).assertLarger(0);
        expect(yaml.indexOf('REJECT-DROP')).assertEqual(-1);
      });

      it('disablesProcessLookupInTheHeader', 0, () => {
        // Iteration 16B: ArkWeb reaches mihomo over 127.0.0.1 and no rule
        // uses PROCESS-NAME, so /proc lookups are pure per-flow overhead.
        const yaml: string = buildHeaderOnlyMihomoYaml();
        expect(yaml.indexOf('find-process-mode: off')).assertLarger(0);
        const headerIdx: number = yaml.indexOf('find-process-mode: off');
        expect(headerIdx < yaml.indexOf('proxies:')).assertTrue();
      });
    });

    describe('coldBootProbeStormSuppression', () => {
      it('marksTheChainedAutoSelectGroupLazy', 0, () => {
        const yaml: string = buildChainedMihomoYaml([]);
        // `Muse · 自动选择` races ALL plain airport nodes. Without `lazy`,
        // mihomo probes every one of them the moment the kernel starts,
        // starving the real exit-verification race on cold boot.
        expect(yaml.indexOf('- name: "Muse · 自动选择"\n    type: url-test\n    lazy: true'))
          .assertLarger(0);
      });

      it('marksSubscriptionProbeGroupsLazyButNeverSelectGroups', 0, () => {
        const groups: Array<ProxyGroup> = [
          makeGroup('Airport Auto', 'url-test', ['US 01', 'JP 01']),
          makeGroup('Airport Failover', 'fallback', ['US 01', 'JP 01']),
          makeGroup('Airport Balance', 'load-balance', ['US 01', 'JP 01']),
          makeGroup('Airport Manual', 'select', ['US 01', 'JP 01'])
        ];
        const yaml: string = buildChainedMihomoYaml(groups);
        expect(yaml.indexOf('- name: "Airport Auto"\n    type: url-test\n    lazy: true'))
          .assertLarger(0);
        expect(yaml.indexOf('- name: "Airport Failover"\n    type: fallback\n    lazy: true'))
          .assertLarger(0);
        expect(yaml.indexOf('- name: "Airport Balance"\n    type: load-balance\n    lazy: true'))
          .assertLarger(0);
        // A select group has no probe loop: it stays byte-identical.
        expect(yaml.indexOf('- name: "Airport Manual"\n    type: select\n    lazy: true'))
          .assertEqual(-1);
        // Member lists still follow the (optional) lazy line on the grid.
        expect(yaml.indexOf('    proxies:\n      - "US 01"\n      - "JP 01"')).assertLarger(0);
      });
    });
  });
}
