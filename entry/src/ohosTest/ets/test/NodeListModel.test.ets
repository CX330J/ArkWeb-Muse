/**
 * NodeListModel.test.ets — Hypium unit tests for the pure active-row matcher
 * (P2-17) and its integration with the `当前` sort.
 *
 * P2-17: ChainBuilder stamps chains as `role | airport | <label>` and a node
 * LABEL may itself contain the ` | ` delimiter
 * (`落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`). The old matcher compared
 * single split segments, so a multi-segment plain row
 * (`🇯🇵AWS-JP10 | ISP-Recommended`) never matched the live exit. The matcher
 * now strips the first two `role | airport` fields and compares the FULL
 * remainder (plus exact / ` | `-suffix boundaries), with no prefix false
 * positives.
 *
 * Mirrored 1:1 in `entry/src/ohosTest/ets/test/NodeListModel.test.ets`
 * (import prefix `../main/` → `../../../main/`).
 */

import { describe, it, expect } from '@ohos/hypium';
import { ProxyNode, RegionTier } from '../../../main/ets/contracts/ProxyContracts';
import {
  activeNodeMatchKeys,
  isNodeMatchingActive,
  nodeMatchesActiveKeys
} from '../../../main/ets/ui/proxy/NodeListModel';
import {
  filterAndSortNodes,
  NodePurityEntry,
  NodeSortMode
} from '../../../main/ets/ui/proxy/NodeExplorerView';

/** The canonical structured chain name used by the audit. */
const CHAIN_NAME: string = '落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended';
/** The plain row name (itself contains the ` | ` delimiter). */
const PLAIN_LABEL: string = '🇯🇵AWS-JP10 | ISP-Recommended';

/** Builds a contract-shaped node row for the sort assertions. */
function makeNode(name: string, delayMs: number): ProxyNode {
  const node: ProxyNode = {
    name: name,
    type: 'ss',
    server: '1.2.3.4',
    port: 443,
    lines: [],
    airport: 'ExampleAirport',
    regionCode: 'JP',
    regionLabel: '日本',
    regionTier: RegionTier.JAPAN,
    isNativeTag: false,
    delayMs: delayMs,
    alive: delayMs > 0
  };
  return node;
}

/** Builds the contract-shaped name list of a sorted row array. */
function namesOf(rows: Array<ProxyNode>): Array<string> {
  const out: Array<string> = [];
  for (let i = 0; i < rows.length; i++) {
    out.push(rows[i].name);
  }
  return out;
}

export default function nodeListModelTest() {
  describe('nodeListModelActiveMatch', () => {
    // ------------------------------------------------------------------
    // activeNodeMatchKeys — exact-match key derivation
    // ------------------------------------------------------------------
    it('activeKeysIncludeFullRemainderAndSuffixes', 0, () => {
      const keys: Array<string> = activeNodeMatchKeys(CHAIN_NAME);
      // Full label, the ` | `-boundary suffixes, the full `role | airport`
      // remainder, and each individual field are all present.
      expect(keys.indexOf(CHAIN_NAME) >= 0).assertTrue();
      expect(keys.indexOf(PLAIN_LABEL) >= 0).assertTrue();
      expect(keys.indexOf('🇯🇵AWS-JP10') >= 0).assertTrue();
      expect(keys.indexOf('ISP-Recommended') >= 0).assertTrue();
      expect(keys.indexOf('ExampleAirport') >= 0).assertTrue();
      expect(keys.indexOf('落地出口') >= 0).assertTrue();
      // A bare prefix of a longer label is never a key.
      expect(keys.indexOf('🇯🇵AWS日本1') >= 0).assertFalse();
      expect(keys.indexOf('AWS-JP10') >= 0).assertFalse();
    });

    it('activeKeysEmptyForBlankName', 0, () => {
      expect(activeNodeMatchKeys('').length).assertEqual(0);
      expect(activeNodeMatchKeys('   ').length).assertEqual(0);
    });

    it('activeKeysPlainNameIsJustItself', 0, () => {
      const keys: Array<string> = activeNodeMatchKeys('Node-A');
      expect(keys.length).assertEqual(1);
      expect(keys[0]).assertEqual('Node-A');
    });

    // ------------------------------------------------------------------
    // isNodeMatchingActive — the P2-17 regression
    // ------------------------------------------------------------------
    it('matchesMultiSegmentPlainLabel', 0, () => {
      // The core bug: the plain row label is TWO ` | ` segments.
      expect(isNodeMatchingActive(PLAIN_LABEL, CHAIN_NAME)).assertTrue();
      // A single-segment row still matches.
      expect(isNodeMatchingActive('🇯🇵AWS-JP10', CHAIN_NAME)).assertTrue();
      expect(isNodeMatchingActive('ISP-Recommended', CHAIN_NAME)).assertTrue();
      expect(isNodeMatchingActive('落地出口', CHAIN_NAME)).assertTrue();
      expect(isNodeMatchingActive('ExampleAirport', CHAIN_NAME)).assertTrue();
    });

    it('matchesExactCompositeName', 0, () => {
      expect(isNodeMatchingActive(CHAIN_NAME, CHAIN_NAME)).assertTrue();
    });

    it('neverMatchesPrefixSubstring', 0, () => {
      // Prefix trap: a shorter name must never match a longer label.
      expect(isNodeMatchingActive('🇯🇵AWS日本1', CHAIN_NAME)).assertFalse();
      expect(isNodeMatchingActive('🇯🇵AWS日本1 | ISP-Recommended', CHAIN_NAME)).assertFalse();
      expect(isNodeMatchingActive('AWS-JP10', CHAIN_NAME)).assertFalse();
      expect(isNodeMatchingActive('电信移动联通', CHAIN_NAME)).assertFalse();
    });

    it('plainNamesBehaveAsBefore', 0, () => {
      expect(isNodeMatchingActive('Node-A', 'Node-A')).assertTrue();
      expect(isNodeMatchingActive('Node-A', 'Node-B')).assertFalse();
      // A plain (non-composite) active name never matches another row.
      expect(isNodeMatchingActive('Node-B', 'Node-A')).assertFalse();
    });

    it('blankInputsNeverMatch', 0, () => {
      expect(isNodeMatchingActive('', CHAIN_NAME)).assertFalse();
      expect(isNodeMatchingActive('   ', CHAIN_NAME)).assertFalse();
      expect(isNodeMatchingActive('Node-A', '')).assertFalse();
      expect(isNodeMatchingActive('Node-A', '   ')).assertFalse();
    });

    it('ipRoleChainMatches', 0, () => {
      const ipChain: string = '203.0.113.7 | ExampleAirport | 🇯🇵AWS-JP10';
      expect(isNodeMatchingActive('🇯🇵AWS-JP10', ipChain)).assertTrue();
      expect(isNodeMatchingActive('203.0.113.7', ipChain)).assertTrue();
      expect(isNodeMatchingActive('ExampleAirport | 🇯🇵AWS-JP10', ipChain)).assertTrue();
      expect(isNodeMatchingActive('🇯🇵AWS日本11', ipChain)).assertFalse();
    });

    // ------------------------------------------------------------------
    // nodeMatchesActiveKeys — cached-key fast path equals the live matcher
    // ------------------------------------------------------------------
    it('cachedKeysAgreeWithLiveMatcher', 0, () => {
      const keys: Array<string> = activeNodeMatchKeys(CHAIN_NAME);
      const probes: Array<string> = [
        PLAIN_LABEL, '🇯🇵AWS-JP10', 'ISP-Recommended', 'ExampleAirport', '落地出口',
        '🇯🇵AWS日本1', 'AWS-JP10', CHAIN_NAME, ''
      ];
      for (let i = 0; i < probes.length; i++) {
        expect(nodeMatchesActiveKeys(probes[i], keys))
          .assertEqual(isNodeMatchingActive(probes[i], CHAIN_NAME));
      }
    });

    // ------------------------------------------------------------------
    // `当前` sort — the live row is hoisted first
    // ------------------------------------------------------------------
    it('currentSortHoistsMultiSegmentActiveRow', 0, () => {
      // The active plain row is SLOWER than a faster peer, so only the active
      // flag (not delay) can put it first.
      const nodes: Array<ProxyNode> = [
        makeNode('🇭🇰HK-faster', 40),
        makeNode(PLAIN_LABEL, 180),
        makeNode('🇸🇬SG-other', 90)
      ];
      const purity: Array<NodePurityEntry> = [];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, purity, 'all', '', false,
        NodeSortMode.CURRENT, CHAIN_NAME);
      expect(sorted[0].name).assertEqual(PLAIN_LABEL);
      // Everything else stays present and intact.
      expect(sorted.length).assertEqual(3);
    });

    it('currentSortDoesNotHoistNearMiss', 0, () => {
      // A row that is only a PREFIX of the live label must not be hoisted.
      // The near-miss has the LOWEST delay: if it were (wrongly) treated as
      // active it would sort first, but the non-active tiebreaker is
      // delay-DESCENDING, so the faster HK row must win.
      const nodes: Array<ProxyNode> = [
        makeNode('🇭🇰HK-faster', 40),
        makeNode('🇯🇵AWS日本1 | ISP-Recommended', 10)
      ];
      const purity: Array<NodePurityEntry> = [];
      const sorted: Array<ProxyNode> = filterAndSortNodes(nodes, purity, 'all', '', false,
        NodeSortMode.CURRENT, CHAIN_NAME);
      expect(sorted[0].name).assertEqual('🇭🇰HK-faster');
      expect(namesOf(sorted).indexOf('🇯🇵AWS日本1 | ISP-Recommended') >= 0).assertTrue();
    });
  });
}
