/**
 * NodeListModel.ets — pure node-list projection helpers (no ArkUI imports).
 *
 * Extracted from NodeExplorerView so the same logic can be unit-tested in
 * BOTH the local `entry/src/test` and the on-device `entry/src/ohosTest`
 * suites (the view file pulls the full @Component graph).
 *
 * Semantics (Iteration 9):
 *   - three delay states: `> 0` alive, `< 0` never tested, `=== 0` timed out;
 *   - region filter/search always uses a REAL effective region code (the
 *     raw `regionCode` is frequently empty on subscription nodes);
 *   - search accepts every CN / EN / IATA / city alias of the region;
 *   - timed-out rows are partitioned out of the primary list so the view can
 *     collapse them into a footer drawer.
 */

import { ProxyNode } from '../../contracts/ProxyContracts';
import {
  classifyNodeRegion,
  REGION_OTHER,
  regionLabelOf,
  regionSearchAliases
} from '../../proxy/filter/RegionDict';

/** Regions that always get a dedicated filter pill (core six). */
export const NODE_CORE_REGION_CODES: Array<string> = ['US', 'JP', 'SG', 'TW', 'HK', 'KR'];

/** Extra region pills rendered only when their live count is > 0. */
export const NODE_EXTRA_REGION_CODES: Array<string> = ['GB', 'DE'];

/**
 * Codes that are NOT part of the `其他` bucket. Every code with a dedicated
 * pill (core six + GB/DE) is excluded so `其他` never double-counts them.
 */
const OTHER_EXCLUDED_CODES: Array<string> = ['US', 'JP', 'SG', 'TW', 'HK', 'KR', 'GB', 'DE'];

/**
 * Effective ISO-2 region code for a node. Raw subscription nodes carry an
 * empty `regionCode`, so fall back to the shared classifier (name first,
 * server hostname second). Ambiguous / unknown names map to `OTHER` — never
 * an empty string, so the explorer can always bucket the row.
 */
export function effectiveRegionCode(node: ProxyNode): string {
  const raw: string = node.regionCode.trim().toUpperCase();
  if (raw.length === 2) {
    return raw;
  }
  const match = classifyNodeRegion(node.name, node.server);
  if (match.code !== REGION_OTHER && match.code.length === 2) {
    return match.code;
  }
  return REGION_OTHER;
}

/** Human label for the node's effective region (`其他` for unknown). */
export function effectiveRegionLabel(node: ProxyNode): string {
  const code: string = effectiveRegionCode(node);
  if (code === REGION_OTHER) {
    return node.regionLabel.length > 0 ? node.regionLabel : '其他';
  }
  return regionLabelOf(code);
}

/**
 * Lowercased search haystack: name / region label / protocol / server plus
 * every alias of the effective region (CN, Traditional CN, EN, IATA, city).
 */
export function nodeSearchHaystack(node: ProxyNode): string {
  const code: string = effectiveRegionCode(node);
  return (node.name + ' ' + node.regionLabel + ' ' + node.type + ' ' + node.server
    + ' ' + regionLabelOf(code) + ' ' + regionSearchAliases(code)).toLowerCase();
}

/** True when the node survives the region + availability + search filter. */
export function nodeMatchesListFilter(node: ProxyNode, countryKey: string,
  searchText: string, availableOnly: boolean): boolean {
  // 3-state semantics: only a real measured delay (> 0) is 可用. Never-tested
  // (< 0) and timed-out (=== 0) rows are both hidden by 仅看可用.
  if (availableOnly && node.delayMs <= 0) {
    return false;
  }
  if (countryKey !== 'all') {
    const code: string = effectiveRegionCode(node);
    if (countryKey === 'other') {
      if (OTHER_EXCLUDED_CODES.indexOf(code) >= 0) {
        return false;
      }
    } else if (code !== countryKey) {
      return false;
    }
  }
  const search: string = searchText.trim().toLowerCase();
  if (search.length > 0) {
    if (nodeSearchHaystack(node).indexOf(search) < 0) {
      return false;
    }
  }
  return true;
}

/** Live count for one region bucket under the current search/availability. */
export function countNodesForBucket(nodes: Array<ProxyNode>, bucketKey: string,
  searchText: string, availableOnly: boolean): number {
  let count: number = 0;
  for (let i = 0; i < nodes.length; i++) {
    if (nodeMatchesListFilter(nodes[i], bucketKey, searchText, availableOnly)) {
      count++;
    }
  }
  return count;
}

/** Primary rows vs the collapsed timed-out footer. */
export interface NodeRowPartition {
  /** Alive rows (ascending delay), then never-tested rows. */
  primaryRows: Array<ProxyNode>;
  /** Timed-out rows (`delayMs === 0`) rendered only when expanded. */
  timedOutRows: Array<ProxyNode>;
}

/**
 * Splits filtered rows into the visible primary list and the timed-out
 * drawer. Alive nodes always sort first by ascending delay (the active node
 * is highlighted by the row, never hoisted above faster alive nodes), then
 * never-tested rows when 仅看可用 is off. Timed-out rows are returned
 * separately so the default view stays calm and short.
 */
export function partitionNodeRows(rows: Array<ProxyNode>,
  availableOnly: boolean): NodeRowPartition {
  const alive: Array<ProxyNode> = [];
  const untested: Array<ProxyNode> = [];
  const timedOut: Array<ProxyNode> = [];
  for (let i = 0; i < rows.length; i++) {
    const node: ProxyNode = rows[i];
    if (node.delayMs > 0) {
      alive.push(node);
    } else if (node.delayMs === 0) {
      if (!availableOnly) {
        timedOut.push(node);
      }
    } else if (!availableOnly) {
      untested.push(node);
    }
  }
  alive.sort((a: ProxyNode, b: ProxyNode): number => {
    if (a.delayMs !== b.delayMs) {
      return a.delayMs - b.delayMs;
    }
    return a.name.localeCompare(b.name);
  });
  untested.sort((a: ProxyNode, b: ProxyNode): number => a.name.localeCompare(b.name));
  const primary: Array<ProxyNode> = [];
  for (let i = 0; i < alive.length; i++) {
    primary.push(alive[i]);
  }
  for (let i = 0; i < untested.length; i++) {
    primary.push(untested[i]);
  }
  const partition: NodeRowPartition = {
    primaryRows: primary,
    timedOutRows: timedOut
  };
  return partition;
}
