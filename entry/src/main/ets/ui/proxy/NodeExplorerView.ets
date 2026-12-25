/**
 * NodeExplorerView.ets — OpenWrt WinUI Card node explorer, ported cleanly to
 * mobile ArkUI for Tab 2.
 *
 * Port of `_refs/analysis-openwrt.md` §3.9.2 (WinUiNodeCard MainWindow):
 *   - CountryFilter ComboBox  → single-row horizontal region pill strip
 *   - CardSort ComboBox       → full-width segmented bar (推荐/延迟/纯净度/稳定性)
 *   - AvailableOnly CheckBox  → 仅看可用 switch in the compact title row
 *   - search box              → TextInput over name / region / protocol
 * The region strip scrolls sideways on one row — zero wrapping, zero orphans.
 *
 * Performance (Round 3A):
 *   - Filtering / sorting runs ONLY when a watched input actually changes
 *     (100ms debounced search included), never inside a scroll frame.
 *   - `filterAndSortNodes` pre-builds one O(1) purity Map instead of a linear
 *     scan inside every comparator (was O(N² log N)).
 *   - Bounded List viewports virtualize the primary and timeout windows with
 *     LazyForEach. Explicit nested-scroll policy hands edge gestures to Tab 2.
 *   - Observed row snapshots retain stable keys while latency/selection changes
 *     update mounted rows through ObjectLink, including equal-count filters.
 *   - Region pills are keyed by selection state so a tap repaints the two
 *     affected chips instantly; the sort SegmentedBar keeps its own
 *     optimistic highlight.
 *
 * Performance (Iteration 24B):
 *   - Region-pill counts come from ONE O(N) bucket tally with a bounded
 *     region-code memo, not ten full pool scans.
 *   - Row keys exclude the global 地区 / 仅看可用 filter, so surviving rows are
 *     reused (not torn down) on a filter tap.
 *   - `nodes` / `purityEntries` updates coalesce into one
 *     rebuild; large pools yield in bounded slices while preserving the full
 *     filtered result and bucket counts.
 *   - The active ` | ` label is split once per change and the region badge is
 *     computed once per row.
 *   - Tapping a row paints the green selection optimistically on the tap
 *     frame, then yields to the host echo (2s safety revert).
 */

import { DropdownIndicator } from './ProxyUiWidgets';
import { curves } from '@kit.ArkUI';
import {
  ProxyNode,
  RegionTier
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from './ProxyUiModels';
import {
  buildNodeRowKey,
  buildNodeRowVisualFor,
  compareNodeNames,
  effectiveRegionCode,
  filterNodesAndCountBuckets,
  resolveActiveNodeRow,
  NODE_BUCKET_KEYS,
  NODE_REGION_MEMO_CAP,
  NodeRowPartition,
  NodeRowVisual,
  nodeMatchesListFilterNormalized,
  partitionNodeRows,
  uniqueLazyForEachKeys
} from './NodeListModel';
import {
  DROPDOWN_ANIM_MS, dropdownCurve, dropdownExpandTransition,
  SPACE_MD,
  RADIUS_SM,
  CARD_BORDER,
  CARD_GAP,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  COMPACT_INSETS,
  REGION_CHIP_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import {
  animateAt120Hz,
  DisplaySync120HzBooster,
  FRAME_BOOST_SCROLL_COALESCE_MS,
  FRAME_BOOST_SCROLL_MS,
  shouldAllowScrollBoost
} from '../../core/performance/FrameRateHelper';
import { APP_FOREGROUND_KEY } from '../../core/notifications/NotificationModels';
/** Flat purity entry the host passes down (Map is not @Prop-friendly). */
export interface NodePurityEntry {
  nodeName: string;
  compositeScore: number;
}

/** Country filter buckets mirroring the WinUI CountryFilter ComboBox. */
class CountryBucket {
  readonly key: string;
  readonly label: string;
  readonly matchCode: string;
  readonly count: number;

  constructor(key: string, label: string, matchCode: string, count: number = 0) {
    this.key = key;
    this.label = label;
    this.matchCode = matchCode;
    this.count = count;
  }
}

/** Sort selector values, mirroring CardSort in MainWindow.xaml. */
export enum NodeSortMode {
  SCORE = 'score',
  DELAY = 'delay',
  IPURE = 'ipure',
  IPCECE = 'ipcece',
  CURRENT = 'current',
  NAME = 'name'
}

/** Maps a segment value back to the typed sort enum (kept for hosts/tests). */
export function toNodeSortMode(value: string): NodeSortMode {
  if (value === NodeSortMode.DELAY) {
    return NodeSortMode.DELAY;
  }
  if (value === NodeSortMode.IPURE) {
    return NodeSortMode.IPURE;
  }
  if (value === NodeSortMode.IPCECE) {
    return NodeSortMode.IPCECE;
  }
  return NodeSortMode.SCORE;
}

/**
 * Match the subscription parser's ceiling; virtualization bounds mounted rows.
 */
export const NODE_LIST_MAX_COUNT: number = 5000;

/** Maximum node and purity entries processed before yielding to the UI loop. */
const NODE_REBUILD_BATCH_SIZE: number = 250;
const NODE_REBUILD_DEDICATED_REGION_CODES: Set<string> = new Set<string>(
  NODE_BUCKET_KEYS.slice(1, NODE_BUCKET_KEYS.length - 1));

/**
 * Initially accessible row window; LazyForEach mounts only the viewport/cache.
 */
export const NODE_PAGE_INITIAL: number = 40;

/** Rows appended per "展开更多节点" tap. */
export const NODE_PAGE_STEP: number = 60;

/** Search debounce so filtering never competes with a 120Hz scroll frame. */
const SEARCH_DEBOUNCE_MS: number = 100;

/** Safety window before an un-echoed optimistic selection is retired (ms). */
const OPTIMISTIC_ACTIVE_TIMEOUT_MS: number = 2000;

/** 120 Hz interpolation window for chip selection. */
const CHIP_ANIM_MS: number = 140;

/**
 * Builds the O(1) purity lookup once per rebuild. Duplicate node names keep
 * the last entry; the host emits one entry per node.
 */
export function buildPurityScoreMap(entries: Array<NodePurityEntry>): Map<string, number> {
  const map: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < entries.length; i++) {
    const entry: NodePurityEntry = entries[i];
    map.set(entry.nodeName, entry.compositeScore);
  }
  return map;
}

/** Purity chip value for a node, or -1 when no snapshot exists. */
function purityScoreOf(purityByName: Map<string, number>, nodeName: string): number {
  const score: number | undefined = purityByName.get(nodeName);
  if (score === undefined) {
    return -1;
  }
  return score;
}

/** Composite score key: purity snapshot if present, else inverse delay. */
function sortScoreKey(node: ProxyNode, purityByName: Map<string, number>): number {
  const score: number | undefined = purityByName.get(node.name);
  if (score !== undefined) {
    return score;
  }
  if (node.delayMs > 0) {
    return Math.max(0, 100 - Math.floor(node.delayMs / 10));
  }
  return 0;
}

/** Delay sort key: unmeasured last, timeouts last-but-one. */
function sortDelayKey(node: ProxyNode): number {
  if (node.delayMs < 0) {
    return 999999;
  }
  if (node.delayMs === 0) {
    return 999998;
  }
  return node.delayMs;
}

/**
 * Active-row matcher — re-exported from `NodeListModel` so the view and the
 * unit suite share ONE implementation (the pure helper is directly testable
 * without the ArkUI component graph).
 *
 * P2-17: ChainBuilder allows a node LABEL to contain the ` | ` delimiter, so
 * the plain row name can itself be multi-segment (`🇯🇵AWS-JP10 | ISP-Recommended`).
 * The helper strips the first two `role | airport` fields and compares the
 * FULL remainder (plus exact / ` | `-suffix boundaries), so the live row is
 * highlighted and the `当前` sort hoists it without prefix false positives.
 */
export { isNodeMatchingActive, nodeBadgePrefix } from './NodeListModel';

/**
 * Sorts in place following MainWindow.xaml.cs semantics:
 *   ipure  → purity desc (missing = -1), then name
 *   ipcece → purity desc (missing = -1), then name
 *   current→ current node first, then delay desc
 *   name   → name asc
 *   score  → composite (purity snapshot if present, else inverse delay) desc
 */
function applyNodeSort(rows: Array<ProxyNode>, sortMode: NodeSortMode,
  purityByName: Map<string, number>, activeNodeName: string): void {
  if (sortMode === NodeSortMode.NAME) {
    rows.sort((a: ProxyNode, b: ProxyNode) => compareNodeNames(a.name, b.name));
    return;
  }
  if (sortMode === NodeSortMode.DELAY) {
    rows.sort((a: ProxyNode, b: ProxyNode) => sortDelayKey(a) - sortDelayKey(b));
    return;
  }
  if (sortMode === NodeSortMode.CURRENT) {
    const selected: ProxyNode | undefined = resolveActiveNodeRow(rows, activeNodeName);
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const aActive: number = a === selected ? 1 : 0;
      const bActive: number = b === selected ? 1 : 0;
      if (aActive !== bActive) {
        return bActive - aActive;
      }
      return b.delayMs - a.delayMs;
    });
    return;
  }
  if (sortMode === NodeSortMode.IPURE || sortMode === NodeSortMode.IPCECE) {
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const diff: number = purityScoreOf(purityByName, b.name)
        - purityScoreOf(purityByName, a.name);
      if (diff !== 0) {
        return diff;
      }
      return compareNodeNames(a.name, b.name);
    });
    return;
  }
  // SCORE: composite (purity snapshot if present, else inverse delay).
  rows.sort((a: ProxyNode, b: ProxyNode) => {
    const diff: number = sortScoreKey(b, purityByName) - sortScoreKey(a, purityByName);
    if (diff !== 0) {
      return diff;
    }
    return compareNodeNames(a.name, b.name);
  });
}

/**
 * Pure, unit-testable filter + sort used by the view and the data source.
 * Builds the purity Map ONCE before sorting (O(N + P + N log N)), applies the
 * WinUI filter predicate (country AND availability AND search containment),
 * then caps the result at `maxCount` (default 5000).
 *
 * Callers that already own a purity lookup (the view rebuilds one per
 * snapshot for its row chips) pass it as `prebuiltPurityByName` so the map is
 * NOT rebuilt a second time per filter/refresh. The result is identical
 * either way — the prebuilt map is only a reuse optimisation.
 */
export function filterAndSortNodes(
  nodes: Array<ProxyNode>,
  purityEntries: Array<NodePurityEntry>,
  countryKey: string,
  searchText: string,
  availableOnly: boolean,
  sortMode: NodeSortMode = NodeSortMode.DELAY,
  activeNodeName: string = '',
  maxCount: number = NODE_LIST_MAX_COUNT,
  prebuiltPurityByName?: Map<string, number>,
  regionMemo?: Map<string, string>,
  bucketCountsOut?: Map<string, number>
): Array<ProxyNode> {
  const purityByName: Map<string, number> = prebuiltPurityByName === undefined
    ? buildPurityScoreMap(purityEntries) : prebuiltPurityByName;
  let result: Array<ProxyNode> = [];
  if (bucketCountsOut === undefined) {
    const normalizedSearch: string = searchText.trim().toLowerCase();
    for (let i = 0; i < nodes.length; i++) {
      const node: ProxyNode = nodes[i];
      // Shared predicate: effective region code (never ''), alias-aware search
      // (LAX / 东京 / 狮城), and 3-state availability (only delayMs > 0).
      if (nodeMatchesListFilterNormalized(node, countryKey, normalizedSearch,
        availableOnly, regionMemo)) {
        result.push(node);
      }
    }
  } else {
    result = filterNodesAndCountBuckets(nodes, countryKey, searchText, availableOnly,
      bucketCountsOut, regionMemo);
  }
  applyNodeSort(result, sortMode, purityByName, activeNodeName);
  if (maxCount >= 0 && result.length > maxCount) {
    return result.slice(0, maxCount);
  }
  return result;
}

/** Accumulates one bounded node slice without changing full-pool semantics. */
function filterNodeRebuildChunk(nodes: Array<ProxyNode>, start: number, end: number,
  countryKey: string, normalizedSearch: string, availableOnly: boolean,
  regionMemo: Map<string, string>, rows: Array<ProxyNode>, bucketCounts: Map<string, number>): void {
  for (let i = start; i < end; i++) {
    const node: ProxyNode = nodes[i];
    if (!nodeMatchesListFilterNormalized(node, 'all', normalizedSearch, availableOnly, regionMemo)) {
      continue;
    }
    const code: string = effectiveRegionCode(node, regionMemo);
    const currentAll: number | undefined = bucketCounts.get('all');
    bucketCounts.set('all', currentAll === undefined ? 1 : currentAll + 1);
    const isDedicatedRegion: boolean = NODE_REBUILD_DEDICATED_REGION_CODES.has(code);
    const bucketKey: string = isDedicatedRegion ? code : 'other';
    const currentBucket: number | undefined = bucketCounts.get(bucketKey);
    bucketCounts.set(bucketKey, currentBucket === undefined ? 1 : currentBucket + 1);
    if (countryKey === 'all' || (countryKey === 'other' && !isDedicatedRegion)
      || (countryKey !== 'other' && countryKey !== 'all' && code === countryKey)) {
      rows.push(node);
    }
  }
}

/**
 * Paginated row window used by the reactive `@State` row arrays.
 *
 * The component keeps the FULL filtered snapshot (`primaryRowsAll`) plus the
 * current window length (`visibleCount`); this pure helper produces the fresh
 * array it assigns to `@State visibleRows`. Extracted so the "filter changed
 * but the row count did not" regression is unit-testable without ArkUI.
 */
export function sliceVisibleWindow(all: Array<ProxyNode>, count: number): Array<ProxyNode> {
  if (count <= 0 || all.length === 0) {
    return [];
  }
  return all.slice(0, count);
}

/** Compare only row fields consumed by the visible row builders. */
function visibleNodeEqual(a: ProxyNode, b: ProxyNode): boolean {
  return a.delayMs === b.delayMs && a.alive === b.alive && nodeMetadataEqual(a, b);
}

function nodeMetadataEqual(left: ProxyNode, right: ProxyNode): boolean {
  return left.name === right.name
    && left.regionCode === right.regionCode && left.regionLabel === right.regionLabel
    && left.regionTier === right.regionTier && left.isNativeTag === right.isNativeTag
    && left.type === right.type && left.server === right.server && left.port === right.port
    && left.airport === right.airport && left.multiplier === right.multiplier && left.ispTag === right.ispTag;
}

function visibleWindowEqual(a: Array<ProxyNode>, b: Array<ProxyNode>): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (!visibleNodeEqual(a[i], b[i])) {
      return false;
    }
  }
  return true;
}

/** Detach render/filter inputs from host objects that may be mutated in place. */
function snapshotNode(node: ProxyNode): ProxyNode {
  const snapshot: ProxyNode = {
    name: node.name, type: node.type, server: node.server, port: node.port,
    lines: [], airport: node.airport, regionCode: node.regionCode,
    regionLabel: node.regionLabel, regionTier: node.regionTier,
    multiplier: node.multiplier, ispTag: node.ispTag,
    isNativeTag: node.isNativeTag, delayMs: node.delayMs, alive: node.alive
  };
  return snapshot;
}

type NodeKeyValue = string | number | boolean | null | undefined;

/** Encode typed values without delimiter ambiguity or JSON serialization. */
export function nodeExplorerKeyParts(values: Array<NodeKeyValue>): string {
  let key: string = '';
  for (const value of values) {
    let part: string;
    if (value === null) {
      part = 'null';
    } else if (value === undefined) {
      part = 'undefined';
    } else if (typeof value === 'string') {
      part = 's' + value;
    } else if (typeof value === 'number') {
      part = 'n' + value.toString();
    } else {
      part = 'b' + value.toString();
    }
    key += part.length.toString() + ':' + part;
  }
  return key;
}

/** Full fallback fingerprint preserves IDataSource mutation detection. */
function nodeExplorerSnapshotKey(node: ProxyNode): string {
  const values: Array<NodeKeyValue> = [
    node.name, node.type, node.server, node.port, node.airport, node.regionCode,
    node.regionLabel, node.regionTier, node.multiplier, node.ispTag,
    node.isNativeTag, node.delayMs, node.alive
  ];
  return nodeExplorerKeyParts(values);
}

/** Reuse detached rows whose visible data did not change. */
function snapshotNodeWindow(nodes: Array<ProxyNode>, previous: Array<ProxyNode> | null): Array<ProxyNode> {
  const snapshots: Array<ProxyNode> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    const prior: ProxyNode | undefined = previous === null ? undefined : previous[i];
    snapshots.push(prior !== undefined && visibleNodeEqual(prior, node) ? prior : snapshotNode(node));
  }
  return snapshots;
}

function purityEntriesEqual(a: Array<NodePurityEntry>, b: Array<NodePurityEntry>): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i].nodeName !== b[i].nodeName || a[i].compositeScore !== b[i].compositeScore) {
      return false;
    }
  }
  return true;
}

/** Typed placeholder returned by getData for an empty data source. */
function emptyProxyNode(): ProxyNode {
  const node: ProxyNode = {
    name: '',
    type: '',
    server: '',
    port: 0,
    lines: [],
    airport: '',
    regionCode: '',
    regionLabel: '',
    regionTier: RegionTier.UNKNOWN,
    isNativeTag: false,
    delayMs: -1,
    alive: false
  };
  return node;
}

/** Stable endpoint identity; mutable latency and selection state are excluded. */
export function nodeExplorerIdentity(node: ProxyNode): string {
  return nodeExplorerKeyParts([node.airport, node.name, node.type, node.server, node.port]);
}

class NodeExplorerRowDisplay {
  visual: NodeRowVisual;
  darkMode: boolean;
  pinging: boolean;
  batchTesting: boolean;

  constructor(node: ProxyNode, active: boolean = false, purity: number = -1,
    darkMode: boolean = false, pinging: boolean = false, batchTesting: boolean = false,
    regionMemo?: Map<string, string>) {
    this.visual = buildNodeRowVisualFor(node, active, purity, effectiveRegionCode(node, regionMemo));
    this.darkMode = darkMode;
    this.pinging = pinging;
    this.batchTesting = batchTesting;
  }
}

@Observed
export class NodeExplorerRowState {
  key: string;
  identity: string;
  node: ProxyNode;
  snapshot: string;
  display: NodeExplorerRowDisplay;

  constructor(key: string, identity: string, node: ProxyNode, snapshot: string,
    display: NodeExplorerRowDisplay = new NodeExplorerRowDisplay(node)) {
    this.key = key;
    this.identity = identity;
    this.node = node;
    this.snapshot = snapshot;
    this.display = display;
  }
}

export class NodeExplorerDataSource implements IDataSource {
  private data: Array<NodeExplorerRowState> = [];
  private listeners: Array<DataChangeListener> = [];
  private displayFor: (node: ProxyNode) => NodeExplorerRowDisplay;

  constructor(displayFor: (node: ProxyNode) => NodeExplorerRowDisplay =
    (node: ProxyNode): NodeExplorerRowDisplay => new NodeExplorerRowDisplay(node)) {
    this.displayFor = displayFor;
  }

  private updateRow(row: NodeExplorerRowState, node: ProxyNode, snapshot: string): boolean {
    if (row.snapshot === snapshot && visibleNodeEqual(row.node, node)) { return false; }
    row.snapshot = snapshot;
    row.node = snapshotNode(node);
    row.display = this.displayFor(row.node);
    return true;
  }

  totalCount(): number { return this.data.length; }

  getData(index: number): NodeExplorerRowState {
    if (this.data.length === 0) { return new NodeExplorerRowState('', '', emptyProxyNode(), ''); }
    const safe: number = Number.isFinite(index) ? Math.max(0, Math.min(Math.floor(index), this.data.length - 1)) : 0;
    return this.data[safe];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) { this.listeners.push(listener); }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) { this.listeners.splice(index, 1); }
  }

  replaceAll(next: Array<ProxyNode>, snapshots: Array<string> = []): void {
    const retained: Map<string, Array<NodeExplorerRowState>> = new Map<string, Array<NodeExplorerRowState>>();
    for (const row of this.data) {
      let matchingRows: Array<NodeExplorerRowState> | undefined = retained.get(row.identity);
      if (matchingRows === undefined) {
        matchingRows = [];
        retained.set(row.identity, matchingRows);
      }
      matchingRows.push(row);
    }
    // Base each LazyForEach key on the stable endpoint identity, then claim a
    // snapshot-unique key: the first occurrence keeps the exact identity key
    // (no churn for unchanged rows) and duplicates get `#2`, `#3`, ... so two
    // rows can never hand ArkUI the same repeat key.
    const baseKeys: Array<string> = [];
    for (let i = 0; i < next.length; i++) {
      baseKeys.push(nodeExplorerIdentity(next[i]));
    }
    const uniqueKeys: Array<string> = uniqueLazyForEachKeys(baseKeys);
    const retainedCursors: Map<string, number> = new Map<string, number>();
    const rows: Array<NodeExplorerRowState> = [];
    const changedIndices: Array<number> = [];
    let sameKeys: boolean = this.data.length === next.length;
    for (let i = 0; i < next.length; i++) {
      const node: ProxyNode = next[i];
      const identity: string = baseKeys[i];
      const key: string = uniqueKeys[i];
      const snapshot: string = snapshots[i] ?? nodeExplorerSnapshotKey(node);
      if (sameKeys && this.data[i].key !== key) { sameKeys = false; }
      const retainedRows: Array<NodeExplorerRowState> | undefined = retained.get(identity);
      const retainedOrdinal: number = retainedCursors.get(identity) ?? 0;
      retainedCursors.set(identity, retainedOrdinal + 1);
      let row: NodeExplorerRowState | undefined = retainedRows !== undefined
        ? retainedRows[retainedOrdinal] : undefined;
      if (row === undefined) {
        row = new NodeExplorerRowState(key, identity, snapshotNode(node), snapshot, this.displayFor(node));
      } else {
        if (row.key !== key) { row.key = key; }
        if (this.updateRow(row, node, snapshot)) {
          changedIndices.push(i);
        }
      }
      rows.push(row);
    }
    this.data = rows;
    if (sameKeys) {
      for (let i = 0; i < changedIndices.length; i++) {
        for (const listener of this.listeners) { listener.onDataChange(changedIndices[i]); }
      }
      return;
    }
    for (const listener of this.listeners) { listener.onDataReloaded(); }
  }

  refreshPresentation(snapshotFor: (node: ProxyNode) => string): void {
    for (let index: number = 0; index < this.data.length; index++) {
      const row: NodeExplorerRowState = this.data[index];
      const snapshot: string = snapshotFor(row.node);
      if (snapshot !== row.snapshot) { this.refreshRow(index, row.node, snapshot); }
    }
  }

  refreshRow(index: number, node: ProxyNode, snapshot: string): void {
    const row: NodeExplorerRowState = this.data[index];
    if (this.updateRow(row, node, snapshot)) {
      for (const listener of this.listeners) { listener.onDataChange(index); }
    }
  }

  slice(start: number, end: number): Array<ProxyNode> {
    return this.data.slice(start, end).map((row: NodeExplorerRowState): ProxyNode => row.node);
  }
}

@Reusable
@Component
struct NodeExplorerLazyRow {
  @ObjectLink model: NodeExplorerRowState;
  select: (node: ProxyNode) => void = () => {};
  ping: (node: ProxyNode) => void = () => {};

  build() {
    Row({ space: 8 }) {
      // Left/centre: region badge + name + sub-tags + right-side chips.
      // This whole area is the "select node" target. It is a SEPARATE sibling
      // of the 测 button, so tapping 测 can never bubble into onSelectNode.
      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Row({ space: 6 }) {
            // A node name that already carries its flag (e.g. `🇯🇵AWS日本09`)
            // must not get a second, separate flag badge in front of it.
            if (this.model.display.visual.flagPrefix.length > 0) {
              Text(this.model.display.visual.flagPrefix)
                .fontSize(TITLE_ROW)
                .fontWeight(WEIGHT_MEDIUM)
            } else if (this.model.display.visual.badge.text.length > 0) {
              // Known region: flag emoji. TW always renders as a compact pill
              // because the CN ROM font paints the raw 🇹🇼 pair as a blank.
              if (this.model.display.visual.badge.pill) {
                Text(this.model.display.visual.badge.text)
                  .fontSize(BADGE)
                  .fontWeight(WEIGHT_MEDIUM)
                  .fontColor(ProxyUiColors.textSecondary(this.model.display.darkMode))
                  .backgroundColor(ProxyUiColors.chipRest(this.model.display.darkMode))
                  .borderRadius(RADIUS_SM)
                  .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                  .maxLines(1)
              } else {
                Text(this.model.display.visual.badge.text)
                  .fontSize(TITLE_ROW)
                  .fontWeight(WEIGHT_MEDIUM)
                  .maxLines(1)
              }
            }
            Text(this.model.display.visual.displayName)
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.text(this.model.display.darkMode))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')

          Row({ space: 6 }) {
            if (this.model.display.visual.active) {
              Text('当前')
                .fontSize(BADGE)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(ProxyUiColors.success(this.model.display.darkMode))
                // The active row itself is successSoft; the badge uses the
                // card surface so it still reads as a distinct chip.
                .backgroundColor(ProxyUiColors.card(this.model.display.darkMode))
                .borderRadius(RADIUS_SM)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
                .maxLines(1)
                .accessibilityText('当前出口节点')
            }
            Text(this.model.display.visual.subTag)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textTertiary(this.model.display.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .alignItems(VerticalAlign.Center)
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // Right: score and latency. The active row is
        // marked by the green frame AND the `当前` badge (no checkmark glyph).
        Column({ space: 3 }) {
          if (this.model.display.visual.purity >= 0) {
            // Honest label: this is the composite score, not a purity figure.
            Text('评分 ' + this.model.display.visual.purity.toString())
              .fontSize(BADGE)
              .fontWeight(WEIGHT_MEDIUM)
              .maxLines(1)
              .fontColor(this.model.display.visual.purity >= 70
                ? ProxyUiColors.success(this.model.display.darkMode) : ProxyUiColors.warn(this.model.display.darkMode))
              .backgroundColor(ProxyUiColors.chipRest(this.model.display.darkMode))
              .borderRadius(8)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          }

          // Semantic latency pill: green <250ms, amber 250–600ms, red >600ms,
          // neutral untested / timeout (never a flat gray "unknown" chip for a
          // measured fast node).
          Row({ space: 4 }) {
            Circle()
              .width(6)
              .height(6)
              .fill(latencyDotColor(this.model.node.delayMs, this.model.display.darkMode))
            Text(this.model.display.visual.delayText)
              .fontSize(BADGE)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(latencyInkColor(this.model.node.delayMs, this.model.display.darkMode))
              .maxLines(1)
          }
          .padding({ left: 7, right: 8, top: 3, bottom: 3 })
          .borderRadius(8)
          .backgroundColor(latencyPillBackground(this.model.node.delayMs, this.model.display.darkMode))
          .alignItems(VerticalAlign.Center)
          .accessibilityText('延迟 ' + this.model.display.visual.delayText)
        }
        .alignItems(HorizontalAlign.End)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      // Press feedback lands on touch-down; the green frame follows on the
      // same tap frame via the observed display.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .onClick(() => this.select(this.model.node))
      .accessibilityText('节点 ' + this.model.node.name + '，延迟 ' + this.model.display.visual.delayText
        + (this.model.display.visual.active ? '，当前出口，点按查看' : '，点按选择'))

      // Right-most: dedicated speed-test button. Always visible — including on
      // the active node — so the user can re-probe the current exit.
      Button(this.model.display.pinging ? '…' : '测', { type: ButtonType.Normal })
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .fontSize(BUTTON_COMPACT)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.primary(this.model.display.darkMode))
        .backgroundColor(ProxyUiColors.primarySoft(this.model.display.darkMode))
        .width(40)
        .constraintSize({ minWidth: 40 })
        // Keep the row compact while the tap target reaches 44vp.
        .height(BUTTON_COMPACT_HEIGHT)
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .padding(COMPACT_INSETS)
        .responseRegion({ x: -2, y: -6, width: 44, height: 44 })
        .enabled(!this.model.display.batchTesting && !this.model.display.pinging)
        .stateEffect(true)
        .onClick(() => this.ping(this.model.node))
        .accessibilityText('测速节点 ' + this.model.node.name
          + (this.model.display.pinging ? '，测速中' : ''))
    }
    .width('100%')
    .constraintSize({ minHeight: 54 })
    .padding({ left: 12, right: 8, top: 9, bottom: 9 })
    .alignItems(VerticalAlign.Center)
    // Active selection is a crisp green frame + soft green tint ONLY — the
    // old checkmark glyph was redundant and stole horizontal space.
    .backgroundColor(this.model.display.visual.active
      ? ProxyUiColors.successSoft(this.model.display.darkMode) : ProxyUiColors.field(this.model.display.darkMode))
    .border({
      width: this.model.display.visual.active ? 1 : CARD_BORDER,
      color: this.model.display.visual.active
        ? ProxyUiColors.success(this.model.display.darkMode) : ProxyUiColors.divider(this.model.display.darkMode)
    })
    .borderRadius(CONTROL_RADIUS)
  }
}

export function nodePoolSummary(nodes: Array<ProxyNode>, names: Array<string>, chained: boolean): string {
  const members: Set<string> = new Set<string>();
  if (chained) {
    for (const name of names) { members.add(name); }
  }
  let available: number = 0;
  for (const node of nodes) {
    if (Number.isFinite(node.delayMs) && node.delayMs > 0 && (members.size === 0 || members.has(node.name))) {
      available++;
    }
  }
  if (members.size > 0) { return '可用 ' + available + ' · 全部 ' + members.size; }
  return available > 0 ? '已测可用 ' + available : '暂无可用测速结果';
}

@Component
export struct NodeExplorerView {
  // ---- data ---------------------------------------------------------------
  // Data updates preserve the current paginated window; only filter changes
  // reset it (a live delay refresh must never yank the user back to row 40).
  @Prop @Watch('scheduleDataRebuild') nodes: Array<ProxyNode> = [];
  @Prop @Watch('onActiveNodeChanged') activeNodeName: string = '';
  @Prop @Watch('scheduleDataRebuild') purityEntries: Array<NodePurityEntry> = [];
  /** Name of the node whose single-node probe is in flight ('' = none). */
  @Prop @Watch('scheduleRowRefresh') pingingNodeName: string = '';
  /** Per-node probes in flight; batch-safe replacement for one shared name. */
  @Prop @Watch('scheduleRowRefresh') pingingNodeNames: Array<string> = [];
  /**
   * Live chained-pool membership (exact node names). When non-empty and
   * `isChainedMode` is true, the header summary reports available/total
   * pool counts. Optional — existing hosts compile unchanged.
   */
  @Prop @Watch('onChainedEligibleChanged') chainedEligibleNames: Array<string> = [];
  @Prop isChainedMode: boolean = false;
  /**
   * Resolved landing exit name (chained mode only). Shown beside the mode
   * badge so `落地出口` is always visible; ignored in standard mode.
   */
  @Prop landingDisplayName: string = '';
  /** True while a batch speed test runs (gates the recovery CTA label). */
  @Prop @Watch('scheduleRowRefresh') batchTesting: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) @Watch('scheduleRowRefresh') darkMode: boolean = isProxyUiDark();
  @StorageProp(APP_FOREGROUND_KEY) @Watch('onAppForegroundChanged')
  private appForeground: boolean = true;

  // ---- callbacks ----------------------------------------------------------
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};
  /**
   * Empty-state recovery: one tap asks the host to re-run the screening /
   * batch speed test. Optional no-op default keeps hosts compiling unchanged.
   */
  onRequestAutoScreen: () => void = () => {};
  /**
   * Speed-test only the node names currently matching the explorer filter
   * (search / region). Optional no-op default keeps hosts compiling unchanged.
   */
  onRequestSpeedTest: (nodeNames: Array<string>) => void = () => {};

  // ---- filter state -------------------------------------------------------
  @State searchText: string = '';
  @State @Watch('onFilterChanged') debouncedSearch: string = '';
  @State @Watch('onFilterChanged') countryKey: string = 'all';
  @State private expanded: boolean = false;
  @State @Watch('onFilterChanged') availableOnly: boolean = false;
  /** Row count after filtering, mirrored from the data source for the empty state. */
  private summaryNodes: Array<ProxyNode> | null = null;
  private summaryMembers: Array<string> | null = null;
  private summaryChained: boolean = false;
  private summaryValue: string = '';
  @State resultCount: number = 0;
  @State private dataSourceReady: boolean = false;
  /** Number of primary rows currently rendered (grows by NODE_PAGE_STEP). */
  @State visibleCount: number = NODE_PAGE_INITIAL;
  /** Window mirror drives viewport sizing; IDataSource owns stable observed rows. */
  @State visibleRows: Array<ProxyNode> = [];
  private primarySource: NodeExplorerDataSource = new NodeExplorerDataSource(
    (node: ProxyNode): NodeExplorerRowDisplay => this.rowDisplay(node));
  private timeoutSource: NodeExplorerDataSource = new NodeExplorerDataSource(
    (node: ProxyNode): NodeExplorerRowDisplay => this.rowDisplay(node));
  private primaryScroller: Scroller = new Scroller();
  private timeoutScroller: Scroller = new Scroller();
  private locatePending: boolean = false;
  /** Full filtered primary row snapshot (paginated into `visibleRows`). */
  private primaryRowsAll: Array<ProxyNode> = [];
  /** Timed-out rows (`delayMs === 0`) kept out of the primary list. */
  @State timedOutRows: Array<ProxyNode> = [];
  /** REACTIVE timed-out window (same rationale as `visibleRows`). */
  @State visibleTimedOutRows: Array<ProxyNode> = [];
  /** Timed-out drawer expanded? Collapsed by default = calm, short list. */
  @State showTimedOut: boolean = false;
  /** Rendered timed-out window while expanded (bounded for 50+ timeouts). */
  @State timedOutVisibleCount: number = NODE_PAGE_INITIAL;
  /** Region pills with LIVE counts, rebuilt with every filter change. */
  @State bucketRows: Array<CountryBucket> = [];

  /**
   * Optimistic node selection. Tapping a row paints its green frame + bold ink
   * on the VERY NEXT FRAME (0ms perceived latency) instead of waiting for the
   * host echo; a 2s safety timer retires it if the host rejects/ignores.
   */
  @State @Watch('scheduleRowRefresh') private pendingActiveId: string = '';
  /** Safety timeout that retires the optimistic selection (ms handle). */
  private pendingActiveTimer: number = -1;

  /** O(1) purity lookup for row chips, rebuilt alongside the row snapshot. */
  private purityByName: Map<string, number> = new Map<string, number>();
  /** Reused per-rebuild output for the combined row filter / pill tally scan. */
  private bucketCounts: Map<string, number> = new Map<string, number>();
  private searchDebounceTimer: number = -1;
  /** True while a coalesced rebuild is already queued for this microtask. */
  private rebuildScheduled: boolean = false;
  private rebuildResetWindow: boolean = false;
  private initialRebuildPending: boolean = false;
  private rebuildWorkTimer: number = -1;
  private rebuildGeneration: number = 0;
  /** Live speed-test publishes must not reorder rows under the user's finger. */
  private listScrolling: boolean = false;
  private pendingStructuralRebuild: boolean = false;
  /** True after unmount — queued microtasks / timers must not mutate state. */
  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;
  private scrollBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  private scrollVisibleRatio: number = 1;
  /** Detached input snapshots detect in-place delay / purity updates too. */
  private lastNodesSource: Array<ProxyNode> | null = null;
  private rowRefreshScheduled: boolean = false;
  private pingingNames: Set<string> = new Set<string>();
  private lastPuritySource: Array<NodePurityEntry> | null = null;
  private lastCountryKey: string = '';
  private lastSearch: string = '';
  private lastAvailableOnly: boolean = false;
  private hasRebuildSnapshot: boolean = false;
  /**
   * Bounded effective-region memo for the bucket tally. Keys are
   * `name + NUL + server` (deterministic), so entries are only dropped for
   * memory hygiene when the pool changes shape or the cap is reached.
   */
  private regionMemo: Map<string, string> = new Map<string, string>();
  private regionMemoPoolSize: number = -1;
  private regionMemoLeadKey: string = '';
  @State private activeRowId: string = '';

  aboutToAppear(): void {
    this.disposed = false;
    this.lifecycleEpoch += 1;
    this.scrollVisibleRatio = 1;
    this.initialRebuildPending = true;
    this.rebuildResetWindow = true;
    this.dataSourceReady = false;
    const epoch: number = this.lifecycleEpoch;
    this.getUIContext().postFrameCallback({
      onFrame: (): void => {},
      onIdle: (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
        this.initialRebuildPending = false;
        this.scheduleDataRebuild();
      }
    });
  }

  aboutToDisappear(): void {
    this.scrollBooster.stop();
    this.listScrolling = false;
    this.pendingStructuralRebuild = false;
    this.disposed = true;
    this.lifecycleEpoch += 1;
    this.initialRebuildPending = false;
    this.rebuildScheduled = false;
    this.rowRefreshScheduled = false;
    this.pingingNames.clear();
    this.rebuildResetWindow = false;
    this.cancelPendingNodeRebuild();
    this.clearSearchDebounce();
    this.clearPendingActiveTimer();
    this.purityByName.clear();
    this.bucketCounts.clear();
    this.regionMemo.clear();
    this.primaryRowsAll = [];
    this.primarySource.replaceAll([]);
    this.timeoutSource.replaceAll([]);
    this.activeRowId = '';
    this.pendingActiveId = '';
    this.locatePending = false;
    this.lastNodesSource = null;
    this.lastPuritySource = null;
    this.hasRebuildSnapshot = false;
    this.dataSourceReady = false;
  }

  private onAppForegroundChanged(): void {
    if (!shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
      this.scrollBooster.stop();
    }
  }

  private onScrollSurfaceVisibilityChanged(currentRatio: number): void {
    if (this.scrollVisibleRatio === currentRatio) { return; }
    this.scrollVisibleRatio = currentRatio;
    if (!shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
      this.scrollBooster.stop();
    }
  }

  private boostForInnerScroll(): void {
    if (shouldAllowScrollBoost(this.appForeground, this.scrollVisibleRatio)) {
      this.scrollBooster.coalescedBoostFor(FRAME_BOOST_SCROLL_MS,
        FRAME_BOOST_SCROLL_COALESCE_MS);
    }
  }

  private onNodeListDidScroll(): void {
    this.listScrolling = true;
    this.boostForInnerScroll();
  }

  private onNodeListScrollStop(): void {
    this.listScrolling = false;
    this.scrollBooster.stop();
    if (this.pendingStructuralRebuild) {
      this.pendingStructuralRebuild = false;
      this.scheduleDataRebuild();
    }
  }

  private animateDropdown(update: () => void): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS, dropdownCurve(), (): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      update();
    });
  }

  private clearSearchDebounce(): void {
    if (this.searchDebounceTimer !== -1) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
  }

  private scheduleSearchDebounce(value: string): void {
    this.clearSearchDebounce();
    const epoch: number = this.lifecycleEpoch;
    this.searchDebounceTimer = setTimeout(() => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      this.searchDebounceTimer = -1;
      if (this.debouncedSearch === value) {
        return;
      }
      this.debouncedSearch = value;
    }, SEARCH_DEBOUNCE_MS);
  }

  private onActiveNodeChanged(): void {
    if (this.disposed || !this.dataSourceReady) { return; }
    this.refreshActiveRow();
    this.scheduleRowRefresh();
  }

  private scheduleRowRefresh(): void {
    if (this.disposed || !this.dataSourceReady || this.rowRefreshScheduled) { return; }
    this.rowRefreshScheduled = true;
    const epoch: number = this.lifecycleEpoch;
    Promise.resolve().then((): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
      this.rowRefreshScheduled = false;
      this.refreshPingingNames();
      const snapshotFor = (node: ProxyNode): string => this.rowSnapshot(node);
      this.primarySource.refreshPresentation(snapshotFor);
      this.timeoutSource.refreshPresentation(snapshotFor);
    });
  }

  private onFilterChanged(): void {
    this.rebuildResetWindow = true;
    this.scheduleDataRebuild();
  }

  /**
   * Node data / purity snapshot changed → rebuild but KEEP the
   * user's expanded window (clamped only when the result set shrank below
   * it), so live delay refreshes never collapse the list under the finger.
   *
   * Coalesced through ONE microtask: a single host publish typically flips
   * `nodes` and `purityEntries` together.
   */
  private scheduleDataRebuild(): void {
    if (this.disposed || this.initialRebuildPending || this.rebuildScheduled) {
      return;
    }
    this.rebuildScheduled = true;
    const epoch: number = this.lifecycleEpoch;
    Promise.resolve().then((): void => {
      if (this.disposed || epoch !== this.lifecycleEpoch) {
        return;
      }
      this.rebuildScheduled = false;
      const resetWindow: boolean = this.rebuildResetWindow;
      this.rebuildResetWindow = false;
      this.rebuildDataSource(resetWindow);
    });
  }

  private cancelPendingNodeRebuild(): void {
    this.rebuildGeneration += 1;
    if (this.rebuildWorkTimer !== -1) {
      clearTimeout(this.rebuildWorkTimer);
      this.rebuildWorkTimer = -1;
    }
  }

  private rebuildDataSourceInBatches(resetWindow: boolean, sameNodes: boolean, samePurity: boolean): void {
    const generation: number = ++this.rebuildGeneration;
    const sourceNodes: Array<ProxyNode> = this.nodes;
    const sourcePurity: Array<NodePurityEntry> = this.purityEntries;
    const sourceCountryKey: string = this.countryKey;
    const sourceSearch: string = this.debouncedSearch;
    const sourceAvailableOnly: boolean = this.availableOnly;
    const lifecycleEpoch: number = this.lifecycleEpoch;
    let nodesToFilter: Array<ProxyNode> = sourceNodes;
    if (sameNodes && this.lastNodesSource !== null) {
      nodesToFilter = this.lastNodesSource;
    }
    const nextNodes: Array<ProxyNode> = sameNodes ? nodesToFilter : [];
    const nextPurity: Array<NodePurityEntry> = samePurity && this.lastPuritySource !== null
      ? this.lastPuritySource : [];
    const nextPurityByName: Map<string, number> = samePurity
      ? this.purityByName : new Map<string, number>();
    const bucketCounts: Map<string, number> = new Map<string, number>();
    for (let i = 0; i < NODE_BUCKET_KEYS.length; i++) {
      bucketCounts.set(NODE_BUCKET_KEYS[i], 0);
    }
    const rows: Array<ProxyNode> = [];
    this.refreshRegionMemoForPool();
    const normalizedSearch: string = sourceSearch.trim().toLowerCase();
    let nodeIndex: number = 0;
    let purityIndex: number = samePurity ? sourcePurity.length : 0;
    let runBatch: () => void = (): void => {
      this.rebuildWorkTimer = -1;
      if (this.disposed || lifecycleEpoch !== this.lifecycleEpoch || generation !== this.rebuildGeneration) {
        return;
      }
      if (this.nodes !== sourceNodes || this.purityEntries !== sourcePurity
        || this.countryKey !== sourceCountryKey
        || this.debouncedSearch !== sourceSearch || this.availableOnly !== sourceAvailableOnly) {
        this.rebuildResetWindow = this.rebuildResetWindow || resetWindow;
        this.scheduleDataRebuild();
        return;
      }
      const batchStart: number = nodeIndex;
      const batchEnd: number = Math.min(batchStart + NODE_REBUILD_BATCH_SIZE,
        Math.max(nodesToFilter.length, samePurity ? 0 : sourcePurity.length));
      const nodeEnd: number = Math.min(batchEnd, nodesToFilter.length);
      const batchNodes: Array<ProxyNode> = [];
      for (let i = batchStart; i < nodeEnd; i++) {
        let node: ProxyNode = nodesToFilter[i];
        if (!sameNodes) {
          const previous: ProxyNode | undefined = this.lastNodesSource === null
            ? undefined : this.lastNodesSource[i];
          if (previous !== undefined && visibleNodeEqual(previous, node)) {
            node = previous;
          } else {
            node = snapshotNode(node);
          }
          nextNodes.push(node);
        }
        batchNodes.push(node);
      }
      filterNodeRebuildChunk(batchNodes, 0, batchNodes.length, sourceCountryKey,
        normalizedSearch, sourceAvailableOnly, this.regionMemo, rows, bucketCounts);
      if (!samePurity) {
        const purityEnd: number = Math.min(batchStart + NODE_REBUILD_BATCH_SIZE, sourcePurity.length);
        for (let i = purityIndex; i < purityEnd; i++) {
          const entry: NodePurityEntry = sourcePurity[i];
          const snapshot: NodePurityEntry = { nodeName: entry.nodeName, compositeScore: entry.compositeScore };
          nextPurity.push(snapshot);
          nextPurityByName.set(snapshot.nodeName, snapshot.compositeScore);
        }
        purityIndex = purityEnd;
      }
      nodeIndex = batchEnd;
      if (nodeIndex < nodesToFilter.length || purityIndex < sourcePurity.length) {
        this.rebuildWorkTimer = setTimeout(runBatch, 0);
        return;
      }
      if (!visibleWindowEqual(nextNodes, this.nodes) || !purityEntriesEqual(nextPurity, this.purityEntries)) {
        this.rebuildResetWindow = this.rebuildResetWindow || resetWindow;
        this.scheduleDataRebuild();
        return;
      }

      this.lastNodesSource = nextNodes;
      this.lastPuritySource = nextPurity;
      this.lastCountryKey = sourceCountryKey;
      this.lastSearch = sourceSearch;
      this.lastAvailableOnly = sourceAvailableOnly;
      this.hasRebuildSnapshot = true;
      this.purityByName = nextPurityByName;
      this.bucketCounts = bucketCounts;
      this.refreshActiveRow();
      applyNodeSort(rows, NodeSortMode.DELAY, nextPurityByName, this.activeNodeName);
      const cappedRows: Array<ProxyNode> = rows.length > NODE_LIST_MAX_COUNT
        ? rows.slice(0, NODE_LIST_MAX_COUNT) : rows;
      const partition: NodeRowPartition = partitionNodeRows(cappedRows, sourceAvailableOnly);
      this.applyRebuiltPartition(partition, resetWindow);
    };
    runBatch();
  }

  private patchStableMeasurements(): boolean {
    const previous: Array<ProxyNode> | null = this.lastNodesSource;
    if (previous === null || previous.length !== this.nodes.length || previous.length > NODE_LIST_MAX_COUNT) {
      return false;
    }
    const replacements: Map<ProxyNode, ProxyNode> = new Map<ProxyNode, ProxyNode>();
    const changed: Array<number> = [];
    for (let index = 0; index < previous.length; index++) {
      const prior: ProxyNode = previous[index];
      const next: ProxyNode = this.nodes[index];
      if (visibleNodeEqual(prior, next)) { continue; }
      if (!nodeMetadataEqual(prior, next) || !(prior.delayMs > 0 && next.delayMs > 0) ||
        !Number.isFinite(next.delayMs)) { return false; }
      replacements.set(prior, snapshotNode(next));
      changed.push(index);
    }
    const primary: Array<ProxyNode> = this.primaryRowsAll;
    const affected: Array<number> = [];
    let priorRow: ProxyNode | undefined = undefined;
    for (let index = 0; index < primary.length; index++) {
      const replacement: ProxyNode | undefined = replacements.get(primary[index]);
      const current: ProxyNode = replacement ?? primary[index];
      if (replacement !== undefined) { affected.push(index); }
      if (priorRow !== undefined && current.delayMs > 0 &&
        (priorRow.delayMs > current.delayMs || (priorRow.delayMs === current.delayMs &&
        compareNodeNames(priorRow.name, current.name) >= 0))) { return false; }
      priorRow = current;
    }
    for (const index of changed) {
      previous[index] = replacements.get(previous[index]) ?? previous[index];
    }
    this.refreshPingingNames();
    for (const index of affected) {
      const next: ProxyNode = replacements.get(primary[index]) ?? primary[index];
      primary[index] = next;
      if (index < this.visibleRows.length) {
        this.visibleRows[index] = next;
        this.primarySource.refreshRow(index, next, this.rowSnapshot(next));
      }
    }
    return true;
  }

  /**
   * Single rebuild path: filters + sorts OFF the scroll frame, swaps the
   * data source snapshot, refreshes the purity chip lookup and either resets
   * or preserves the paginated window.
   */
  private rebuildDataSource(resetWindow: boolean): void {
    this.cancelPendingNodeRebuild();
    const sameNodes: boolean = this.lastNodesSource !== null
      && visibleWindowEqual(this.lastNodesSource, this.nodes);
    const samePurity: boolean = this.lastPuritySource !== null
      && purityEntriesEqual(this.lastPuritySource, this.purityEntries);
    const sameProjection: boolean = this.hasRebuildSnapshot
      && samePurity
      && this.lastCountryKey === this.countryKey
      && this.lastSearch === this.debouncedSearch
      && this.lastAvailableOnly === this.availableOnly;
    const sameInputs: boolean = sameProjection && sameNodes;
    if (!sameNodes) { this.summaryNodes = null; }
    if (!resetWindow && sameProjection && (sameNodes || this.patchStableMeasurements())) {
      return;
    }
    if (this.listScrolling && !resetWindow && !sameInputs) {
      this.patchVisibleNodeDataInPlace();
      this.hasRebuildSnapshot = false;
      this.pendingStructuralRebuild = true;
      return;
    }
    if (this.nodes.length > NODE_REBUILD_BATCH_SIZE || this.purityEntries.length > NODE_REBUILD_BATCH_SIZE) {
      this.rebuildDataSourceInBatches(resetWindow, sameNodes, samePurity);
      return;
    }
    if (!sameNodes) {
      this.lastNodesSource = snapshotNodeWindow(this.nodes, this.lastNodesSource);
    }
    if (!samePurity) {
      this.lastPuritySource = this.purityEntries.map((entry: NodePurityEntry): NodePurityEntry => {
        const snapshot: NodePurityEntry = { nodeName: entry.nodeName, compositeScore: entry.compositeScore };
        return snapshot;
      });
      this.purityByName = buildPurityScoreMap(this.purityEntries);
    }
    this.lastCountryKey = this.countryKey;
    this.lastSearch = this.debouncedSearch;
    this.lastAvailableOnly = this.availableOnly;
    this.hasRebuildSnapshot = true;
    // Host echo lands first: retire an optimistic selection it has confirmed.
    this.refreshActiveRow();
    this.refreshRegionMemoForPool();
    const rows: Array<ProxyNode> = filterAndSortNodes(this.lastNodesSource === null ? [] : this.lastNodesSource, this.purityEntries,
      this.countryKey, this.debouncedSearch, this.availableOnly, NodeSortMode.DELAY,
      this.activeNodeName, NODE_LIST_MAX_COUNT, this.purityByName, this.regionMemo,
      this.bucketCounts);
    const partition: NodeRowPartition = partitionNodeRows(rows, this.availableOnly);
    this.applyRebuiltPartition(partition, resetWindow);
  }

  private applyRebuiltPartition(partition: NodeRowPartition, resetWindow: boolean): void {
    this.primaryRowsAll = partition.primaryRows;
    if (!visibleWindowEqual(this.timedOutRows, partition.timedOutRows)) {
      this.timedOutRows = partition.timedOutRows;
    }
    if (this.resultCount !== partition.primaryRows.length) {
      this.resultCount = partition.primaryRows.length;
    }
    this.rebuildBuckets(this.bucketCounts);
    this.dataSourceReady = true;
    if (resetWindow) {
      if (this.visibleCount !== NODE_PAGE_INITIAL) {
        this.visibleCount = NODE_PAGE_INITIAL;
      }
      if (this.timedOutVisibleCount !== NODE_PAGE_INITIAL) {
        this.timedOutVisibleCount = NODE_PAGE_INITIAL;
      }
    } else {
      if (this.visibleCount > partition.primaryRows.length) {
        // Keep at least one page so a later data arrival still renders rows.
        this.visibleCount = Math.max(NODE_PAGE_INITIAL, partition.primaryRows.length);
      }
      if (this.timedOutVisibleCount > partition.timedOutRows.length) {
        this.timedOutVisibleCount = Math.max(NODE_PAGE_INITIAL, partition.timedOutRows.length);
      }
    }
    // Publish only changed windows, including equal-length filter replacements.
    this.publishVisibleWindows();
    if (this.locatePending) {
      this.revealActiveRow();
    } else if (resetWindow) {
      this.resetScrollPositions();
    }
  }

  private resetScrollPositions(): void {
    const epoch: number = this.lifecycleEpoch;
    this.getUIContext().postFrameCallback({
      onFrame: (): void => {},
      onIdle: (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch || !this.expanded) { return; }
        if (this.primarySource.totalCount() > 0) { this.primaryScroller.scrollToIndex(0, false); }
        if (this.showTimedOut && this.timeoutSource.totalCount() > 0) {
          this.timeoutScroller.scrollToIndex(0, false);
        }
      }
    });
  }

  private patchVisibleNodeDataInPlace(): void {
    this.refreshPingingNames();
    const latestByIdentity: Map<string, ProxyNode | null> = new Map<string, ProxyNode | null>();
    for (const node of this.nodes) {
      const identity: string = nodeExplorerIdentity(node);
      latestByIdentity.set(identity, latestByIdentity.has(identity) ? null : node);
    }
    const seen: Set<string> = new Set<string>();
    for (const source of [this.primarySource, this.timeoutSource]) {
      for (let index = 0; index < source.totalCount(); index++) {
        const identity: string = source.getData(index).identity;
        if (seen.has(identity)) { latestByIdentity.delete(identity); }
        seen.add(identity);
      }
    }
    this.patchRowsByIdentity(this.visibleRows, this.primarySource, latestByIdentity);
    this.patchRowsByIdentity(this.visibleTimedOutRows, this.timeoutSource, latestByIdentity);
  }

  private patchRowsByIdentity(rows: Array<ProxyNode>, source: NodeExplorerDataSource,
    latestByIdentity: Map<string, ProxyNode | null>): void {
    for (let index = 0; index < rows.length; index++) {
      const latest: ProxyNode | null | undefined = latestByIdentity.get(source.getData(index).identity);
      if (latest === undefined || latest === null || visibleNodeEqual(rows[index], latest)) { continue; }
      rows[index] = snapshotNode(latest);
      source.refreshRow(index, latest, this.rowSnapshot(latest));
    }
  }

  /** Retain window state and notify LazyForEach even for equal-count replacements. */
  private publishVisibleWindows(): void {
    this.refreshPingingNames();
    const nextRows: Array<ProxyNode> = sliceVisibleWindow(this.primaryRowsAll, this.visibleCount);
    const nextTimedOut: Array<ProxyNode> = sliceVisibleWindow(this.timedOutRows, this.timedOutVisibleCount);
    if (!visibleWindowEqual(this.visibleRows, nextRows)) { this.visibleRows = nextRows; }
    if (!visibleWindowEqual(this.visibleTimedOutRows, nextTimedOut)) { this.visibleTimedOutRows = nextTimedOut; }
    this.primarySource.replaceAll(nextRows, this.rowSnapshots(nextRows));
    this.timeoutSource.replaceAll(nextTimedOut, this.rowSnapshots(nextTimedOut));
  }

  private rowSnapshot(node: ProxyNode): string {
    return buildNodeRowKey(node.name, node.delayMs, node.alive, this.isRowActive(node),
      this.isNodePinging(node.name), this.purityFor(node.name)) + (this.darkMode ? ':dark' : ':light')
      + (this.batchTesting ? ':busy' : ':idle');
  }

  private rowSnapshots(rows: Array<ProxyNode>): Array<string> {
    return rows.map((node: ProxyNode): string => this.rowSnapshot(node));
  }

  private refreshPingingNames(): void {
    this.pingingNames.clear();
    if (this.pingingNodeName.length > 0) { this.pingingNames.add(this.pingingNodeName); }
    for (const name of this.pingingNodeNames) { this.pingingNames.add(name); }
  }

  private isNodePinging(nodeName: string): boolean {
    return this.pingingNames.has(nodeName);
  }

  private locateActive(): void {
    this.locatePending = true;
    this.countryKey = 'all';
    this.availableOnly = false;
    this.searchText = '';
    this.debouncedSearch = '';
    this.clearSearchDebounce();
    this.onFilterChanged();
  }

  private revealActiveRow(): void {
    this.locatePending = false;
    const active: string = this.activeNodeName;
    const target: string = this.activeRowId;
    if (target.length === 0) { return; }
    let index: number = this.primaryRowsAll.findIndex((node: ProxyNode): boolean => nodeExplorerIdentity(node) === target);
    const timedOut: boolean = index < 0;
    if (timedOut) {
      index = this.timedOutRows.findIndex((node: ProxyNode): boolean => nodeExplorerIdentity(node) === target);
      if (index < 0) { return; }
      this.showTimedOut = true;
      this.timedOutVisibleCount = Math.max(this.timedOutVisibleCount, index + 1);
    } else {
      this.visibleCount = Math.max(this.visibleCount, index + 1);
    }
    this.publishVisibleWindows();
    const epoch: number = this.lifecycleEpoch;
    this.getUIContext().postFrameCallback({
      onFrame: (): void => {},
      onIdle: (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch || !this.expanded || active !== this.activeNodeName) { return; }
        const source: NodeExplorerDataSource = timedOut ? this.timeoutSource : this.primarySource;
        if (index >= source.totalCount() || this.activeRowId !== target || source.getData(index).identity !== target) { return; }
        if (timedOut && !this.showTimedOut) { return; }
        const scroller: Scroller = timedOut ? this.timeoutScroller : this.primaryScroller;
        scroller.scrollToIndex(index, true, ScrollAlign.CENTER);
      }
    });
  }

  /** Safe lookup for a tally that is always seeded but typed optional. */
  private bucketCount(counts: Map<string, number>, key: string): number {
    const value: number | undefined = counts.get(key);
    return value === undefined ? 0 : value;
  }

  /**
   * Rebuilds the region pills with LIVE counts from ONE O(N) scan. Counts
   * honour the current search + 仅看可用 state but ignore the selected country
   * (so every pill shows what tapping it would yield). 英国 / 德国 appear only
   * when > 0.
   */
  private rebuildBuckets(counts: Map<string, number>): void {
    const buckets: Array<CountryBucket> = [];
    buckets.push(new CountryBucket('all', '全部', '', this.bucketCount(counts, 'all')));
    buckets.push(new CountryBucket('HK', '香港', 'HK', this.bucketCount(counts, 'HK')));
    buckets.push(new CountryBucket('TW', '台湾', 'TW', this.bucketCount(counts, 'TW')));
    buckets.push(new CountryBucket('JP', '日本', 'JP', this.bucketCount(counts, 'JP')));
    buckets.push(new CountryBucket('SG', '新加坡', 'SG', this.bucketCount(counts, 'SG')));
    buckets.push(new CountryBucket('KR', '韩国', 'KR', this.bucketCount(counts, 'KR')));
    buckets.push(new CountryBucket('US', '美国', 'US', this.bucketCount(counts, 'US')));
    const gbCount: number = this.bucketCount(counts, 'GB');
    if (gbCount > 0 || this.countryKey === 'GB') {
      buckets.push(new CountryBucket('GB', '英国', 'GB', gbCount));
    }
    const deCount: number = this.bucketCount(counts, 'DE');
    if (deCount > 0 || this.countryKey === 'DE') {
      buckets.push(new CountryBucket('DE', '德国', 'DE', deCount));
    }
    buckets.push(new CountryBucket('other', '其他', '', this.bucketCount(counts, 'other')));
    // Skip the @State write when every pill key/count is unchanged: a live
    // delay refresh that does not move any bucket must not repaint the strip.
    if (!this.bucketsEqual(this.bucketRows, buckets)) {
      this.bucketRows = buckets;
    }
  }

  /** True when two bucket arrays would render identical pills. */
  private bucketsEqual(a: Array<CountryBucket>, b: Array<CountryBucket>): boolean {
    if (a.length !== b.length) {
      return false;
    }
    for (let i = 0; i < a.length; i++) {
      if (a[i].key !== b[i].key || a[i].label !== b[i].label
        || a[i].count !== b[i].count) {
        return false;
      }
    }
    return true;
  }

  /** Grows the rendered window by NODE_PAGE_STEP rows (capped at resultCount). */
  private expandVisibleRows(): void {
    const next: number = this.visibleCount + NODE_PAGE_STEP;
    const nextCount: number = next > this.resultCount ? this.resultCount : next;
    if (this.visibleCount !== nextCount) {
      this.visibleCount = nextCount;
    }
    const nextRows: Array<ProxyNode> = sliceVisibleWindow(this.primaryRowsAll, this.visibleCount);
    if (!visibleWindowEqual(this.visibleRows, nextRows)) {
      this.visibleRows = nextRows;
    }
    this.publishVisibleWindows();
  }

  /** Grows the expanded timed-out drawer window (bounded like the main list). */
  private expandTimedOutRows(): void {
    const next: number = this.timedOutVisibleCount + NODE_PAGE_STEP;
    const nextCount: number = next > this.timedOutRows.length
      ? this.timedOutRows.length : next;
    if (this.timedOutVisibleCount !== nextCount) {
      this.timedOutVisibleCount = nextCount;
    }
    const nextRows: Array<ProxyNode> = sliceVisibleWindow(this.timedOutRows, this.timedOutVisibleCount);
    if (!visibleWindowEqual(this.visibleTimedOutRows, nextRows)) {
      this.visibleTimedOutRows = nextRows;
    }
    this.publishVisibleWindows();
  }

  /** Purity chip value for a node, or -1 when no snapshot exists. */
  private purityFor(nodeName: string): number {
    return purityScoreOf(this.purityByName, nodeName);
  }

  private clearPendingActiveTimer(): void {
    if (this.pendingActiveTimer !== -1) {
      clearTimeout(this.pendingActiveTimer);
      this.pendingActiveTimer = -1;
    }
  }

  private refreshActiveRow(): void {
    const active: ProxyNode | undefined = resolveActiveNodeRow(this.nodes, this.activeNodeName);
    const identity: string = active !== undefined ? nodeExplorerIdentity(active) : '';
    if (this.activeRowId !== identity) { this.activeRowId = identity; }
    if (this.pendingActiveId.length > 0) {
      const pending: ProxyNode | undefined = this.nodes.find((node: ProxyNode): boolean =>
        nodeExplorerIdentity(node) === this.pendingActiveId);
      if (this.pendingActiveId === identity || pending === undefined || !this.isCurrentEndpoint(pending)) {
        this.clearPendingActiveTimer();
        this.pendingActiveId = '';
      }
    }
  }

  /**
   * Drop the region memo when the pool snapshot changes shape (or the cap is
   * hit). Keys are deterministic, so this is bounded-memory hygiene only — a
   * stale entry can never change a count.
   */
  private refreshRegionMemoForPool(): void {
    const size: number = this.nodes.length;
    const lead: string = size === 0
      ? '' : this.nodes[0].name + ':' + this.nodes[size - 1].name;
    if (size !== this.regionMemoPoolSize || lead !== this.regionMemoLeadKey
      || this.regionMemo.size >= NODE_REGION_MEMO_CAP) {
      this.regionMemo.clear();
      this.regionMemoPoolSize = size;
      this.regionMemoLeadKey = lead;
    }
  }

  private isCurrentEndpoint(node: ProxyNode): boolean {
    const current: ProxyNode | undefined = resolveActiveNodeRow(this.nodes, node.name);
    return current !== undefined && current.name === node.name && nodeExplorerIdentity(current) === nodeExplorerIdentity(node);
  }

  private pingRow(node: ProxyNode): void {
    if (!this.disposed && !this.batchTesting && !this.isNodePinging(node.name) && this.isCurrentEndpoint(node)) {
      this.onPingNode(node.name);
    }
  }

  /**
   * Row tap: paint the optimistic selection FIRST (tap frame), arm the safety
   * revert, then ask the host to switch.
   */
  private selectNode(selected: ProxyNode): void {
    if (this.disposed || !this.isCurrentEndpoint(selected)) { return; }
    const target: string = nodeExplorerIdentity(selected);
    if (target !== this.activeRowId) {
      if (this.pendingActiveId !== target) { this.pendingActiveId = target; }
      this.clearPendingActiveTimer();
      const epoch: number = this.lifecycleEpoch;
      this.pendingActiveTimer = setTimeout((): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        this.pendingActiveTimer = -1;
        if (this.pendingActiveId === target) { this.pendingActiveId = ''; }
      }, OPTIMISTIC_ACTIVE_TIMEOUT_MS);
    } else {
      this.clearPendingActiveTimer();
      this.pendingActiveId = '';
    }
    this.onSelectNode(selected.name);
  }

  private isRowActive(node: ProxyNode): boolean {
    const target: string = this.pendingActiveId.length > 0 ? this.pendingActiveId : this.activeRowId;
    return target.length > 0 && nodeExplorerIdentity(node) === target;
  }

  // The standby kernel drops its live membership on idle teardown. Keep
  // displaying valid measurements without granting cached nodes live status.
  private poolSummary(): string {
    const nodes: Array<ProxyNode> = this.nodes;
    const members: Array<string> = this.chainedEligibleNames;
    const chained: boolean = this.isChainedMode;
    if (this.summaryNodes !== nodes || this.summaryMembers !== members || this.summaryChained !== chained) {
      this.summaryNodes = nodes;
      this.summaryMembers = members;
      this.summaryChained = chained;
      this.summaryValue = nodePoolSummary(nodes, members, chained);
    }
    return this.summaryValue;
  }

  /** Recomputes the cached header summary when the live pool membership changes. */
  private onChainedEligibleChanged(): void {
    this.summaryMembers = null;
  }

  private rowDisplay(node: ProxyNode): NodeExplorerRowDisplay {
    return new NodeExplorerRowDisplay(node, this.isRowActive(node), this.purityFor(node.name),
      this.darkMode, this.isNodePinging(node.name), this.batchTesting, this.regionMemo);
  }

  @Builder
  regionPill(bucket: CountryBucket) {
    Text(bucket.label + ' ' + bucket.count.toString())
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(this.countryKey === bucket.key ? '#FFFFFF'
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.countryKey === bucket.key
        ? ProxyUiColors.chipSelected(this.darkMode) : ProxyUiColors.chipRest(this.darkMode))
      .maxLines(1)
      .textAlign(TextAlign.Center)
      // 32vp visual, 38vp vertical touch band (the strip below is 38vp).
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(REGION_CHIP_INSETS)
      .flexShrink(0)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .responseRegion({ x: 0, y: -3, width: '100%', height: 38 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .accessibilityText('地区筛选 ' + bucket.label
        + (this.countryKey === bucket.key ? '，已选中' : '，未选中'))
      .onClick(() => {
        if (bucket.key === this.countryKey) {
          return;
        }
        if (this.disposed) { return; }
        const epoch: number = this.lifecycleEpoch;
        animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
          curves.responsiveSpringMotion(0.3, 0.9), (): void => {
            if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
            this.countryKey = bucket.key;
          });
      })
  }

  /** True when search, region or availability is narrowing the list. */
  private hasActiveExplorerFilter(): boolean {
    return this.countryKey !== 'all' || this.debouncedSearch.trim().length > 0 || this.availableOnly;
  }

  private isFilterEmptyState(): boolean {
    return this.nodes.length > 0 && this.hasActiveExplorerFilter() &&
      this.resultCount === 0 && this.timedOutRows.length === 0;
  }

  /**
   * Node names currently matching the explorer's search + region filter.
   * Ignores 仅看可用 so a timed-out subset can be re-probed and revived.
   */
  private recoveryFilterNames(): Array<string> {
    const names: Array<string> = [];
    const search: string = this.debouncedSearch.trim().toLowerCase();
    for (let i = 0; i < this.nodes.length; i++) {
      const node: ProxyNode = this.nodes[i];
      if (nodeMatchesListFilterNormalized(node, this.countryKey, search, false, this.regionMemo)) {
        names.push(node.name);
      }
    }
    return names;
  }

  /** CTA copy: make it obvious when only the filtered subset will be tested. */
  private recoveryActionLabel(): string {
    if (!this.hasActiveExplorerFilter()) {
      return '立即筛查测速';
    }
    const count: number = this.recoveryFilterNames().length;
    return count > 0 ? '测速筛选结果 (' + count.toString() + ')' : '立即筛查测速';
  }

  /** Recovery tap: subscriptions when empty, filtered subset when filtered. */
  private runRecoveryAction(): void {
    if (this.isFilterEmptyState()) {
      this.showAllNodes();
      return;
    }
    if (this.nodes.length === 0) {
      this.onRequestAutoScreen();
      return;
    }
    if (this.hasActiveExplorerFilter()) {
      const names: Array<string> = this.recoveryFilterNames();
      if (names.length > 0) {
        this.onRequestSpeedTest(names);
        return;
      }
    }
    this.onRequestAutoScreen();
  }

  /** Empty-state title: "all timed out" reads differently from "no rows". */
  private emptyStateTitle(): string {
    if (this.nodes.length === 0) { return '暂无节点'; }
    if (this.isFilterEmptyState()) {
      return '无匹配节点';
    }
    if (this.availableOnly || this.timedOutRows.length > 0) {
      return '暂无可用节点';
    }
    return '暂无节点';
  }

  /** One calm line explaining WHY the list is empty. */
  private emptyStateHint(): string {
    if (this.nodes.length === 0) { return '请添加或启用可用订阅'; }
    if (this.isFilterEmptyState()) {
      return '当前筛选没有匹配节点，清空筛选后可查看全部节点';
    }
    if (this.availableOnly) {
      return '当前仅显示已测速可用节点，可能尚未测速';
    }
    if (this.timedOutRows.length > 0) {
      return '当前筛选结果均为超时节点，可重新筛查测速';
    }
    return '请添加或启用可用订阅';
  }

  /**
   * Recovery action: drop every list filter so the full pool is visible
   * again. `availableOnly` is always cleared (the literal contract) and the
   * search / region pills are reset too, so the button is never a no-op in
   * the all-timed-out or no-search-match empty states.
   */
  private showAllNodes(): void {
    this.locatePending = false;
    this.clearSearchDebounce();
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
      curves.responsiveSpringMotion(0.3, 0.9), (): void => {
        if (this.disposed || epoch !== this.lifecycleEpoch) {
          return;
        }
        if (this.searchText.length > 0) {
          this.searchText = '';
        }
        if (this.debouncedSearch.length > 0) {
          this.debouncedSearch = '';
        }
        if (this.countryKey !== 'all') {
          this.countryKey = 'all';
        }
        if (this.availableOnly) {
          this.availableOnly = false;
        }
      });
  }

  /**
   * Actionable empty state — replaces the dead-end `暂无节点` /
   * `暂无可用节点` captions. `显示全部节点` flips 仅看可用 off; the other CTA
   * asks the host to run the screening / batch speed test.
   */
  @Builder
  emptyRecovery() {
    Column({ space: 8 }) {
      Text(this.emptyStateTitle())
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
        .width('100%')
        .textAlign(TextAlign.Center)
      Text(this.emptyStateHint())
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(ProxyUiColors.textTertiary(this.darkMode))
        .maxLines(2)
        .width('100%')
        .textAlign(TextAlign.Center)
      Row({ space: 8 }) {
        if (this.nodes.length > 0 && this.hasActiveExplorerFilter()) {
          Button('清空筛选', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .layoutWeight(1)
            .stateEffect(true)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .onClick(() => this.showAllNodes())
            .accessibilityText('清空筛选，显示全部节点')
        }
        if (!this.isFilterEmptyState()) {
          Button(this.nodes.length === 0 ? '管理订阅' : (this.batchTesting ? '测速中…' : this.recoveryActionLabel()), { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .layoutWeight(1)
            .enabled(this.nodes.length === 0 || !this.batchTesting)
            .stateEffect(true)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .onClick(() => this.runRecoveryAction())
            .accessibilityText(this.nodes.length === 0 ? '打开订阅管理' :
              (this.batchTesting ? '正在筛查测速' : this.recoveryActionLabel()))
        }
      }
      .width('100%')
    }
    .width('100%')
    .padding({ left: 8, right: 8, top: 18, bottom: 14 })
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Column({ space: 0 }) {
      Row({ space: 8 }) {
        Text('节点列表')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)
        Text(this.nodes.length.toString())
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
          .borderRadius(8)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
          .maxLines(1)
        Text(this.poolSummary())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .maxLines(1)
          .textAlign(TextAlign.End)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        DropdownIndicator({
          open: this.expanded, label: this.expanded ? '收起' : '展开',
          ink: ProxyUiColors.primary(this.darkMode)
        })
      }
      .width('100%')
      .constraintSize({ minHeight: 36 })
      .alignItems(VerticalAlign.Center)
      // Press feedback lands on touch-down; the drawer flips on the same tap
      // frame inside the 120 Hz animator (same recipe as 自动优选巡检).
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
      .accessibilityText((this.expanded ? '收起' : '展开') + '节点列表，共' + this.nodes.length.toString() + '个节点')
      .onClick(() => {
        this.animateDropdown((): void => {
          this.expanded = !this.expanded;
        });
      })
      if (this.expanded) {
        this.explorerContent()
      }
    }
    .width('100%')
    .clip(true)
  }

  @Builder
  explorerContent() {
    Column({ space: CARD_GAP }) {
      // Hairline separating the 节点列表 header from the expanded toolbar.
      Divider()
        .color(ProxyUiColors.divider(this.darkMode))
        .strokeWidth(CARD_BORDER)
        .width('100%')

      Row({ space: 8 }) {
        Text('筛选后 ' + (this.resultCount + this.timedOutRows.length).toString())
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .layoutWeight(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        // Compact availability pill: label + switch read as ONE control so the
        // toolbar keeps a clean, breathable right edge.
        Row({ space: 2 }) {
          Text('仅看可用')
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.availableOnly ? ProxyUiColors.primary(this.darkMode)
              : ProxyUiColors.textSecondary(this.darkMode))
            // Generous tap target: the whole label toggles, not just the switch.
            // Label-only control: guarantee the 36vp minimum touch band.
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .textAlign(TextAlign.Center)
            .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
            .onClick(() => {
              if (this.disposed) { return; }
              const epoch: number = this.lifecycleEpoch;
              animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
                curves.responsiveSpringMotion(0.3, 0.9), (): void => {
                  if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
                  this.availableOnly = !this.availableOnly;
                });
            })
            .accessibilityText('仅看可用' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
          Toggle({ type: ToggleType.Switch, isOn: this.availableOnly })
            // Native Switch is 36x20vp; extend to the 36vp touch band.
            .responseRegion({ x: 0, y: -8, width: 36, height: 36 })
            .accessibilityText('仅看可用开关' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
            .onChange((on: boolean) => {
              // Echo guard: a snapshot re-render may deliver the same value back.
              if (on !== this.availableOnly) {
                if (this.disposed) { return; }
                const epoch: number = this.lifecycleEpoch;
                animateAt120Hz(this.getUIContext(), CHIP_ANIM_MS,
                  curves.responsiveSpringMotion(0.3, 0.9), (): void => {
                    if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
                    this.availableOnly = on;
                  });
              }
            })
        }
        .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
        .padding({ left: 4, right: 3 })
        .borderRadius(BUTTON_COMPACT_RADIUS)
        .backgroundColor(this.availableOnly ? ProxyUiColors.primarySoft(this.darkMode)
          : ProxyUiColors.chipRest(this.darkMode))
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: 38 })
      .alignItems(VerticalAlign.Center)

      // Search box (WinUI: name/id/slot containment). The text echoes
      // immediately; filtering follows the debounce via debouncedSearch.
      Row({ space: 6 }) {
        TextInput({ placeholder: '搜索节点名 / 地区 / 协议...', text: this.searchText })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .layoutWeight(1)
          .backgroundColor(ProxyUiColors.field(this.darkMode))
          .fontColor(ProxyUiColors.text(this.darkMode))
          .placeholderFont(FIELD_PLACEHOLDER)
          .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
          .borderRadius(CONTROL_RADIUS)
          .height(FIELD_HEIGHT)
          .padding({ left: SPACE_MD, right: SPACE_MD })
          .accessibilityText('搜索节点')
          .onChange((value: string) => {
            if (this.searchText !== value) {
              this.searchText = value;
            }
            this.scheduleSearchDebounce(value);
          })
        if (this.activeRowId.length > 0 && this.searchText.length === 0) {
          Button('定位当前节点', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .onClick(() => this.locateActive())
        }
        if (this.searchText.length > 0) {
          Button('✕', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
            .width(BUTTON_COMPACT_HEIGHT)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .responseRegion({ x: -6, y: -6, width: 44, height: 44 })
            .stateEffect(true)
            .onClick(() => {
              // Clear instantly — no debounce delay for an explicit reset.
              this.clearSearchDebounce();
              if (this.searchText.length > 0) {
                this.searchText = '';
              }
              if (this.debouncedSearch.length > 0) {
                this.debouncedSearch = '';
              }
            })
            .accessibilityText('清空搜索')
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Country filter: ONE horizontal row — pills scroll sideways, never wrap.
      // Selection-aware keys repaint the affected chips on tap.
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.bucketRows, (bucket: CountryBucket) => {
            this.regionPill(bucket)
          }, (bucket: CountryBucket) =>
            bucket.key + '_' + bucket.count.toString()
              + (this.countryKey === bucket.key ? '_on' : '_off'))
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .onDidScroll(() => this.boostForInnerScroll())
      .onScrollStop(() => this.scrollBooster.stop())
      // Pin the pre-API-12 crisp 0.6 fling profile for this one-row chip
      // strip (API 26 defaults to 0.75).
      .friction(0.6)
      .align(Alignment.Start)
      // 38vp strip = the pills' minimum touch band, zero layout shift.
      .height(38)
      .width('100%')

      // Alive rows are latency-first; timed-out rows live in the drawer below.
      // Bounded nested viewports keep layout work proportional to the screen.
      if (!this.dataSourceReady) {
        Text('正在准备节点列表…')
          .fontSize(BODY)
          .fontColor(ProxyUiColors.textTertiary(this.darkMode))
          .width('100%')
          .padding({ top: SPACE_MD, bottom: SPACE_MD, left: SPACE_MD, right: SPACE_MD })
      } else if (this.resultCount === 0 && this.timedOutRows.length === 0) {
        // Dead-end captions are gone: the user always gets a way out.
        this.emptyRecovery()
      } else {
        Column({ space: 6 }) {
          if (this.resultCount === 0) {
            // Every filtered row timed out — keep the drawer below, but offer
            // `立即筛查测速` instead of a dead-end caption.
            this.emptyRecovery()
          }

          if (this.resultCount > 0) {
            List({ scroller: this.primaryScroller, space: 6 }) {
              LazyForEach(this.primarySource, (row: NodeExplorerRowState) => {
                ListItem() {
                  NodeExplorerLazyRow({
                    model: row,
                    select: (node: ProxyNode): void => this.selectNode(node),
                    ping: (node: ProxyNode): void => this.pingRow(node)
                  })
                }
              }, (row: NodeExplorerRowState) => row.key)
            }
            .width('100%')
            .height(Math.min(420, this.visibleRows.length * 66))
            .cachedCount(8)
            .edgeEffect(EdgeEffect.None)
            .scrollBar(BarState.Off)
            .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
            .onDidScroll(() => this.onNodeListDidScroll())
            .onScrollStop(() => this.onNodeListScrollStop())
          }

          if (this.visibleCount < this.resultCount) {
            Button('展开更多节点 (' + this.visibleCount.toString() + ' / '
              + this.resultCount.toString() + ')', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_COMPACT)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.primary(this.darkMode))
              .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
              .width('100%')
              .stateEffect(true)
              .height(BUTTON_COMPACT_HEIGHT)
              .borderRadius(BUTTON_COMPACT_RADIUS)
              .padding(COMPACT_INSETS)
              .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
              .onClick(() => this.animateDropdown((): void => this.expandVisibleRows()))
              .accessibilityText('展开更多节点，已显示 ' + this.visibleCount.toString()
                + ' 个，共 ' + this.resultCount.toString() + ' 个')
          }

          // Timed-out drawer: collapsed by default so 50 dead nodes never
          // push the usable list off the first screen.
          if (!this.availableOnly && this.timedOutRows.length > 0) {
            Row({ space: 6 }) {
              Text(this.showTimedOut
                ? '收起超时节点'
                : '已收起 ' + this.timedOutRows.length.toString() + ' 个超时节点')
                .fontSize(TITLE_ROW)
                .fontWeight(WEIGHT_MEDIUM)
                .fontColor(ProxyUiColors.textSecondary(this.darkMode))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .layoutWeight(1)
              DropdownIndicator({ open: this.showTimedOut, ink: ProxyUiColors.textSecondary(this.darkMode) })
            }
            .width('100%')
            .height(36)
            .padding({ left: SPACE_MD, right: SPACE_MD })
            .borderRadius(CONTROL_RADIUS)
            .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
            .alignItems(VerticalAlign.Center)
            .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
            .onClick(() => {
              this.animateDropdown((): void => {
                this.showTimedOut = !this.showTimedOut;
              });
            })
            .accessibilityText(this.showTimedOut
              ? '收起超时节点' : '展开 ' + this.timedOutRows.length.toString() + ' 个超时节点')

            if (this.showTimedOut) {
              Column({ space: 6 }) {
                List({ scroller: this.timeoutScroller, space: 6 }) {
                  LazyForEach(this.timeoutSource, (row: NodeExplorerRowState) => {
                    ListItem() {
                      NodeExplorerLazyRow({
                        model: row,
                        select: (node: ProxyNode): void => this.selectNode(node),
                        ping: (node: ProxyNode): void => this.pingRow(node)
                      })
                    }
                  }, (row: NodeExplorerRowState) => row.key)
                }
                .width('100%')
                .height(Math.min(360, this.visibleTimedOutRows.length * 66))
                .cachedCount(8)
                .edgeEffect(EdgeEffect.None)
                .scrollBar(BarState.Off)
                .nestedScroll({ scrollForward: NestedScrollMode.SELF_FIRST, scrollBackward: NestedScrollMode.SELF_FIRST })
                .onDidScroll(() => this.onNodeListDidScroll())
                .onScrollStop(() => this.onNodeListScrollStop())

                if (this.timedOutVisibleCount < this.timedOutRows.length) {
                  Button('展开更多超时节点 (' + this.timedOutVisibleCount.toString() + ' / '
                    + this.timedOutRows.length.toString() + ')', { type: ButtonType.Normal })
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .fontSize(BUTTON_COMPACT)
                    .fontWeight(WEIGHT_MEDIUM)
                    .fontColor(ProxyUiColors.textSecondary(this.darkMode))
                    .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
                    .width('100%')
                    .stateEffect(true)
                    .height(BUTTON_COMPACT_HEIGHT)
                    .borderRadius(BUTTON_COMPACT_RADIUS)
                    .padding(COMPACT_INSETS)
                    .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
                    .onClick(() => this.animateDropdown((): void => this.expandTimedOutRows()))
                    .accessibilityText('展开更多超时节点，已显示 '
                      + this.timedOutVisibleCount.toString() + ' 个，共 '
                      + this.timedOutRows.length.toString() + ' 个')
                }
              }
              .width('100%')
              .clip(true)
              .transition(dropdownExpandTransition())
            }
          }
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ top: 2 })
    .alignItems(HorizontalAlign.Start)
    // Identical 120 Hz opacity transition to NetworkAutomationCard / 自动优选巡检.
    .clip(true)
    .transition(dropdownExpandTransition())
    .onVisibleAreaChange([0.0, 0.5, 1.0], (_isExpanding: boolean, currentRatio: number): void => {
      this.onScrollSurfaceVisibilityChanged(currentRatio);
    })
  }
}

/**
 * Semantic latency thresholds shared by the dot, ink and pill surface:
 * `<250ms` green, `250-600ms` amber, `>600ms` red, untested/timeout neutral.
 * Every ink uses the AA-safe token pair documented in ProxyUiColors.
 */
function latencyInkColor(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.textTertiary(dark);
  }
  if (delayMs < 250) {
    return ProxyUiColors.success(dark);
  }
  if (delayMs <= 600) {
    return ProxyUiColors.warn(dark);
  }
  return ProxyUiColors.danger(dark);
}

/** Soft semantic pill surface that pairs with `latencyInkColor`. */
function latencyPillBackground(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.chipRest(dark);
  }
  if (delayMs < 250) {
    return ProxyUiColors.successSoft(dark);
  }
  if (delayMs <= 600) {
    return ProxyUiColors.warnSoft(dark);
  }
  return ProxyUiColors.dangerSoft(dark);
}

/** Matching latency dot color (same semantic tiers as the pill ink). */
function latencyDotColor(delayMs: number, dark: boolean): string {
  if (delayMs <= 0) {
    return ProxyUiColors.neutralDot(dark);
  }
  if (delayMs < 250) {
    return ProxyUiColors.success(dark);
  }
  if (delayMs <= 600) {
    return ProxyUiColors.warn(dark);
  }
  return ProxyUiColors.danger(dark);
}
