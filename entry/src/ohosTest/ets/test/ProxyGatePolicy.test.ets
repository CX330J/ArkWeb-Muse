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
  prioritizeAutoSelectNodes,
  ProxyManagerImpl
} from '../../../main/ets/proxy/core/ProxyManager';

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

export default function proxyGatePolicyTest() {
  describe('proxyGatePolicy', () => {
    describe('computeProxyGateView', () => {
      it('closedBeforeInitialization', 0, () => {
        const view: ProxyGateView = computeProxyGateView(false, true,
          snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.CHAINED, false, ''), ProxyMode.CHAINED);
        expect(view.ready).assertFalse();
        expect(view.statusText).assertEqual('正在初始化安全代理环境…');
        expect(view.errorText).assertEqual('');
      });

      it('intentionalDirectOpensEvenBeforeVerification', 0, () => {
        // Dorm router `out world` SSID rule -> DISABLE_PROXY: no proxy needed.
        const view: ProxyGateView = computeProxyGateView(true, false,
          snapshotOf(ProxyRuntimeState.IDLE, ProxyMode.DIRECT, false, ''), ProxyMode.DIRECT);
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
  });
}
