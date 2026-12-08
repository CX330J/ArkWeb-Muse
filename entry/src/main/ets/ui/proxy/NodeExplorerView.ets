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
 *     (150ms debounced search included), never inside a scroll frame.
 *   - `filterAndSortNodes` pre-builds one O(1) purity Map instead of a linear
 *     scan inside every comparator (was O(N² log N)).
 *   - The rows are a paginated `ForEach` over a plain `Column` (initial window
 *     `NODE_PAGE_INITIAL`, growable by `NODE_PAGE_STEP`) — deliberately NOT a
 *     scrollable `List`. Tab 2 already owns exactly one vertical scroll
 *     container (ProxyTabView's `List`), and a second vertical `List` nested
 *     inside it fights the outer scroll in the gesture arena, adding 200–500ms
 *     of disambiguation delay to every row / chip / button tap.
 *   - Region pills are keyed by selection state so a tap repaints the two
 *     affected chips instantly; the sort SegmentedBar keeps its own
 *     optimistic highlight.
 */

import {
  ProxyNode,
  RegionTier
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatDelayText,
  isProxyUiDark,
  regionBadgeText,
  nodeSubTagText
} from './ProxyUiModels';
import { SegmentedBar, SegmentOption } from './ProxyUiWidgets';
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

  constructor(key: string, label: string, matchCode: string) {
    this.key = key;
    this.label = label;
    this.matchCode = matchCode;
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

/** Sort segments in display order (full-width segmented bar). */
const SORT_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption(NodeSortMode.SCORE, '推荐'),
  new SegmentOption(NodeSortMode.DELAY, '延迟'),
  new SegmentOption(NodeSortMode.IPURE, '纯净度'),
  new SegmentOption(NodeSortMode.IPCECE, '稳定性')
];

/** Maps a segment value back to the typed sort enum. */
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
 * Row cap for the filtered result set. 250 covers the 228-node / 3-airport
 * pool with no artificial truncation while still bounding pathological
 * subscriptions.
 */
export const NODE_LIST_MAX_COUNT: number = 250;

/**
 * Initially rendered row window. 40 lightweight rows build in <3ms inside the
 * parent scroll container; the user grows the window with "展开更多节点".
 */
export const NODE_PAGE_INITIAL: number = 40;

/** Rows appended per "展开更多节点" tap. */
export const NODE_PAGE_STEP: number = 60;

/** Search debounce so filtering never competes with a 120Hz scroll frame. */
const SEARCH_DEBOUNCE_MS: number = 150;

/** Regions highlighted by dedicated chips; everything else is "其他". */
const HIGHLIGHTED_REGIONS: Array<string> = ['US', 'JP', 'SG', 'TW', 'HK'];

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
    rows.sort((a: ProxyNode, b: ProxyNode) => a.name.localeCompare(b.name));
    return;
  }
  if (sortMode === NodeSortMode.DELAY) {
    rows.sort((a: ProxyNode, b: ProxyNode) => sortDelayKey(a) - sortDelayKey(b));
    return;
  }
  if (sortMode === NodeSortMode.CURRENT) {
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const aActive: number = a.name === activeNodeName ? 1 : 0;
      const bActive: number = b.name === activeNodeName ? 1 : 0;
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
      return a.name.localeCompare(b.name);
    });
    return;
  }
  // SCORE: composite (purity snapshot if present, else inverse delay).
  rows.sort((a: ProxyNode, b: ProxyNode) => {
    const diff: number = sortScoreKey(b, purityByName) - sortScoreKey(a, purityByName);
    if (diff !== 0) {
      return diff;
    }
    return a.name.localeCompare(b.name);
  });
}

/**
 * Pure, unit-testable filter + sort used by the view and the data source.
 * Builds the purity Map ONCE before sorting (O(N + P + N log N)), applies the
 * WinUI filter predicate (country AND availability AND search containment),
 * then caps the result at `maxCount` (default 250).
 */
export function filterAndSortNodes(
  nodes: Array<ProxyNode>,
  purityEntries: Array<NodePurityEntry>,
  countryKey: string,
  searchText: string,
  availableOnly: boolean,
  sortMode: NodeSortMode,
  activeNodeName: string,
  maxCount: number = NODE_LIST_MAX_COUNT
): Array<ProxyNode> {
  const purityByName: Map<string, number> = buildPurityScoreMap(purityEntries);
  const search: string = searchText.trim().toLowerCase();
  const result: Array<ProxyNode> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (availableOnly && !node.alive) {
      continue;
    }
    if (countryKey !== 'all') {
      if (countryKey === 'other') {
        // "其他" = everything outside the five highlighted regions.
        if (HIGHLIGHTED_REGIONS.indexOf(node.regionCode) >= 0) {
          continue;
        }
      } else if (node.regionCode !== countryKey) {
        continue;
      }
    }
    if (search.length > 0) {
      const haystack: string = (node.name + ' ' + node.regionLabel + ' ' + node.type
        + ' ' + node.server).toLowerCase();
      if (haystack.indexOf(search) < 0) {
        continue;
      }
    }
    result.push(node);
  }
  applyNodeSort(result, sortMode, purityByName, activeNodeName);
  if (maxCount >= 0 && result.length > maxCount) {
    return result.slice(0, maxCount);
  }
  return result;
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

/**
 * LazyForEach data source for the node list. `replaceAll` swaps the whole
 * snapshot and notifies every registered listener with `onDataReloaded()`;
 * registration is idempotent per listener instance.
 */
export class NodeExplorerDataSource implements IDataSource {
  private data: Array<ProxyNode> = [];
  private listeners: Array<DataChangeListener> = [];

  totalCount(): number {
    return this.data.length;
  }

  getData(index: number): ProxyNode {
    if (this.data.length === 0) {
      return emptyProxyNode();
    }
    // LazyForEach only asks for in-range indices; clamp defensively so a
    // stray negative / fractional / NaN index can never yield undefined.
    let safeIndex: number = Math.floor(index);
    if (!isFinite(safeIndex) || safeIndex < 0) {
      safeIndex = 0;
    }
    if (safeIndex >= this.data.length) {
      safeIndex = this.data.length - 1;
    }
    return this.data[safeIndex];
  }

  registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  unregisterDataChangeListener(listener: DataChangeListener): void {
    const index: number = this.listeners.indexOf(listener);
    if (index >= 0) {
      this.listeners.splice(index, 1);
    }
  }

  replaceAll(next: Array<ProxyNode>): void {
    this.data = next.slice();
    for (let i = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  /** Snapshot of `[start, end)` rows for the paginated ForEach window. */
  slice(start: number, end: number): Array<ProxyNode> {
    return this.data.slice(start, end);
  }
}

@Component
export struct NodeExplorerView {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('rebuildDataSource') nodes: Array<ProxyNode> = [];
  @Prop @Watch('rebuildDataSource') activeNodeName: string = '';
  @Prop @Watch('rebuildDataSource') purityEntries: Array<NodePurityEntry> = [];
  /** Name of the node whose single-node probe is in flight ('' = none). */
  @Prop pingingNodeName: string = '';

  // ---- callbacks ----------------------------------------------------------
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};

  // ---- filter state -------------------------------------------------------
  @State searchText: string = '';
  @State @Watch('rebuildDataSource') debouncedSearch: string = '';
  @State @Watch('rebuildDataSource') countryKey: string = 'all';
  @State @Watch('rebuildDataSource') availableOnly: boolean = false;
  @State @Watch('rebuildDataSource') sortMode: NodeSortMode = NodeSortMode.SCORE;
  /** Row count after filtering, mirrored from the data source for the empty state. */
  @State resultCount: number = 0;
  /** Number of rows currently rendered (grows by NODE_PAGE_STEP on demand). */
  @State visibleCount: number = NODE_PAGE_INITIAL;

  private buckets: Array<CountryBucket> = [
    new CountryBucket('all', '全部', ''),
    new CountryBucket('US', '美国', 'US'),
    new CountryBucket('JP', '日本', 'JP'),
    new CountryBucket('SG', '新加坡', 'SG'),
    new CountryBucket('TW', '台湾', 'TW'),
    new CountryBucket('HK', '香港', 'HK'),
    new CountryBucket('other', '其他', '')
  ];

  private dataSource: NodeExplorerDataSource = new NodeExplorerDataSource();
  /** O(1) purity lookup for row chips, rebuilt alongside the row snapshot. */
  private purityByName: Map<string, number> = new Map<string, number>();
  private searchDebounceTimer: number = -1;

  aboutToAppear(): void {
    this.rebuildDataSource();
  }

  aboutToDisappear(): void {
    this.clearSearchDebounce();
  }

  private clearSearchDebounce(): void {
    if (this.searchDebounceTimer !== -1) {
      clearTimeout(this.searchDebounceTimer);
      this.searchDebounceTimer = -1;
    }
  }

  private scheduleSearchDebounce(value: string): void {
    this.clearSearchDebounce();
    this.searchDebounceTimer = setTimeout(() => {
      this.searchDebounceTimer = -1;
      this.debouncedSearch = value;
    }, SEARCH_DEBOUNCE_MS);
  }

  /**
   * Single rebuild path: filters + sorts OFF the scroll frame, swaps the
   * data source snapshot, refreshes the purity chip lookup and resets the
   * paginated window so a new filter/search always starts from the top.
   */
  private rebuildDataSource(): void {
    this.purityByName = buildPurityScoreMap(this.purityEntries);
    const rows: Array<ProxyNode> = filterAndSortNodes(this.nodes, this.purityEntries,
      this.countryKey, this.debouncedSearch, this.availableOnly, this.sortMode,
      this.activeNodeName, NODE_LIST_MAX_COUNT);
    this.dataSource.replaceAll(rows);
    this.resultCount = rows.length;
    this.visibleCount = NODE_PAGE_INITIAL;
  }

  /** Grows the rendered window by NODE_PAGE_STEP rows (capped at resultCount). */
  private expandVisibleRows(): void {
    const next: number = this.visibleCount + NODE_PAGE_STEP;
    this.visibleCount = next > this.resultCount ? this.resultCount : next;
  }

  /** Purity chip value for a node, or -1 when no snapshot exists. */
  private purityFor(nodeName: string): number {
    return purityScoreOf(this.purityByName, nodeName);
  }

  @Builder
  regionPill(bucket: CountryBucket) {
    Text(bucket.label)
      .fontSize(12)
      .fontWeight(this.countryKey === bucket.key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.countryKey === bucket.key ? '#FFFFFF'
        : ProxyUiColors.chipRestText(isProxyUiDark()))
      .backgroundColor(this.countryKey === bucket.key
        ? ProxyUiColors.chipSelected(isProxyUiDark()) : ProxyUiColors.chipRest(isProxyUiDark()))
      .borderRadius(8)
      .height(30)
      .padding({ left: 12, right: 12 })
      .maxLines(1)
      .textAlign(TextAlign.Center)
      .accessibilityText('地区筛选 ' + bucket.label
        + (this.countryKey === bucket.key ? '，已选中' : '，未选中'))
      .onClick(() => {
        this.countryKey = bucket.key;
      })
  }

  /**
   * Compact node card (~50vp). Height is driven by padding + minHeight only:
   * a `.height('100%')` anywhere inside would resolve against the unbounded
   * parent Scroll viewport and inflate every row to full-screen height.
   */
  @Builder
  nodeRow(node: ProxyNode) {
    Row({ space: 8 }) {
      // Left/centre: region badge + name + sub-tags + right-side chips.
      // This whole area is the "select node" target. It is a SEPARATE sibling
      // of the 测 button, so tapping 测 can never bubble into onSelectNode.
      Row({ space: 10 }) {
        Column({ space: 2 }) {
          Row({ space: 6 }) {
            // A node name that already carries its flag (e.g. `🇯🇵AWS日本09`)
            // must not get a second, separate flag badge in front of it.
            if (nodeBadgePrefix(node.name).length > 0) {
              Text(nodeBadgePrefix(node.name))
                .fontSize(13)
            } else if (regionBadgeText(node.name).length === 0) {
              Text(node.regionCode.length > 0 ? node.regionCode : '🌍')
                .fontSize(11)
                .fontWeight(FontWeight.Bold)
                .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))
                .backgroundColor(ProxyUiColors.chipRest(isProxyUiDark()))
                .borderRadius(5)
                .padding({ left: 5, right: 5, top: 1, bottom: 1 })
            }
            Text(node.name)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor(ProxyUiColors.text(isProxyUiDark()))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')

          Text(nodeSubTagText(node.type, node.multiplier === undefined ? 0 : node.multiplier,
            node.ispTag === undefined ? '' : node.ispTag, node.isNativeTag))
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isProxyUiDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        // Right: purity chip + subtle latency dot + active checkmark
        Row({ space: 6 }) {
          if (this.purityFor(node.name) >= 0) {
            Text('纯净 ' + this.purityFor(node.name).toString())
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(this.purityFor(node.name) >= 70
                ? ProxyUiColors.success(isProxyUiDark()) : ProxyUiColors.warn(isProxyUiDark()))
              .backgroundColor(ProxyUiColors.chipRest(isProxyUiDark()))
              .borderRadius(8)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          }

          Row({ space: 4 }) {
            Circle()
              .width(6)
              .height(6)
              .fill(latencyDotColor(node.delayMs))
            Text(nodeDelayText(node.delayMs))
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(node.delayMs > 0 ? ProxyUiColors.textSecondary(isProxyUiDark())
                : ProxyUiColors.textTertiary(isProxyUiDark()))
              .maxLines(1)
          }
          .padding({ left: 7, right: 7, top: 3, bottom: 3 })
          .borderRadius(8)
          .backgroundColor(ProxyUiColors.chipRest(isProxyUiDark()))
          .alignItems(VerticalAlign.Center)

          if (node.name === this.activeNodeName) {
            Text('✓')
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.success(isProxyUiDark()))
              .width(18)
          }
        }
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(VerticalAlign.Center)
      .onClick(() => this.onSelectNode(node.name))
      .accessibilityText('节点 ' + node.name + '，延迟 ' + nodeDelayText(node.delayMs)
        + (node.name === this.activeNodeName ? '，当前出口，点按查看' : '，点按选择'))

      // Right-most: dedicated speed-test button. Always visible — including on
      // the active node — so the user can re-probe the current exit.
      Button(this.pingingNodeName === node.name ? '…' : '测')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.primary(isProxyUiDark()))
        .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDark()))
        .borderRadius(8)
        .width(40)
        .height(30)
        .padding({ left: 0, right: 0 })
        .constraintSize({ minWidth: 38 })
        .enabled(this.pingingNodeName !== node.name)
        .stateEffect(true)
        .onClick(() => this.onPingNode(node.name))
        .accessibilityText('测速节点 ' + node.name
          + (this.pingingNodeName === node.name ? '，测速中' : ''))
    }
    .width('100%')
    .constraintSize({ minHeight: 50 })
    .padding({ left: 10, right: 8, top: 8, bottom: 8 })
    .alignItems(VerticalAlign.Center)
    .borderRadius(10)
    .backgroundColor(node.name === this.activeNodeName
      ? ProxyUiColors.primarySoft(isProxyUiDark()) : ProxyUiColors.field(isProxyUiDark()))
    .border({
      width: node.name === this.activeNodeName ? 1 : 0.5,
      color: node.name === this.activeNodeName
        ? ProxyUiColors.primary(isProxyUiDark()) : ProxyUiColors.divider(isProxyUiDark())
    })
  }

  build() {
    Column({ space: 8 }) {
      // Compact title row: section title + availability switch on ONE line.
      // ProxyTabView renders no separate title, so this is the only one.
      Row({ space: 8 }) {
        Text('节点浏览器')
          .fontSize(13)
          .fontWeight(600)
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .layoutWeight(1)
        Text('仅看可用')
          .fontSize(12)
          .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))
        Toggle({ type: ToggleType.Switch, isOn: this.availableOnly })
          .accessibilityText('仅看可用开关' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => {
            this.availableOnly = on;
          })
      }
      .width('100%')
      .height(30)
      .alignItems(VerticalAlign.Center)

      // Search box (WinUI: name/id/slot containment). The text echoes
      // immediately; filtering follows 150ms later via debouncedSearch.
      TextInput({ placeholder: '搜索节点名 / 地区 / 协议...', text: this.searchText })
        .fontSize(13)
        .height(34)
        .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
        .fontColor(ProxyUiColors.text(isProxyUiDark()))
        .borderRadius(9)
        .onChange((value: string) => {
          this.searchText = value;
          this.scheduleSearchDebounce(value);
        })

      // Country filter: ONE horizontal row — pills scroll sideways, never wrap.
      // Selection-aware keys repaint the affected chips on tap.
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.buckets, (bucket: CountryBucket) => {
            this.regionPill(bucket)
          }, (bucket: CountryBucket) =>
            bucket.key + (this.countryKey === bucket.key ? '_on' : '_off'))
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .align(Alignment.Start)
      .height(32)
      .width('100%')

      // Sort selector: a full-width segmented bar flush with the search box
      // and node cards — no floating, centered chip strip.
      SegmentedBar({
        options: SORT_SEGMENTS,
        selectedValue: this.sortMode,
        barHeight: 32,
        segmentFontSize: 11,
        onSelect: (value: string) => {
          this.sortMode = toNodeSortMode(value);
        }
      })

      // Node rows: a plain paginated Column — NOT a second scroll container.
      // ProxyTabView already provides the tab's single vertical scroll, so a
      // nested List here would only add gesture-arena latency.
      if (this.resultCount === 0) {
        Text('暂无节点')
          .fontSize(13)
          .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))
          .width('100%')
          .padding(20)
          .textAlign(TextAlign.Center)
      } else {
        Column({ space: 6 }) {
          ForEach(this.dataSource.slice(0, this.visibleCount), (node: ProxyNode) => {
            this.nodeRow(node)
          }, (node: ProxyNode) => node.name + '_' + node.delayMs.toString() + '_'
            + (node.alive ? '1' : '0') + '_'
            + (node.name === this.activeNodeName ? 'a' : 'i')
            + '_' + (this.pingingNodeName === node.name ? 'p' : 'i'))

          if (this.visibleCount < this.resultCount) {
            Button('展开更多节点 (' + this.visibleCount.toString() + ' / '
              + this.resultCount.toString() + ')')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor(ProxyUiColors.primary(isProxyUiDark()))
              .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDark()))
              .borderRadius(8)
              .height(36)
              .width('100%')
              .stateEffect(true)
              .onClick(() => this.expandVisibleRows())
              .accessibilityText('展开更多节点，已显示 ' + this.visibleCount.toString()
                + ' 个，共 ' + this.resultCount.toString() + ' 个')
          }
        }
        .width('100%')
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/**
 * Node row delay text. Loaded-but-unprobed nodes carry delayMs 0 and failed
 * probes carry -1; both are unmeasured, so they render a calm `未测速`
 * instead of a scary red `超时`.
 */
function nodeDelayText(delayMs: number): string {
  if (delayMs <= 0) {
    return '未测速';
  }
  return formatDelayText(delayMs);
}

/**
 * Leading flag badge for a node row. Returns '' when the node name already
 * contains the flag itself (e.g. `🇯🇵AWS日本09`), so the row never renders
 * the same flag twice.
 */
export function nodeBadgePrefix(nodeName: string): string {
  const badge: string = regionBadgeText(nodeName);
  if (badge.length === 0 || nodeName.indexOf(badge) >= 0) {
    return '';
  }
  return badge;
}

/**
 * Subtle latency dot: `<150ms` green, `<350ms` amber, `>=350ms` orange,
 * timeout (0) red, never-measured (<0) neutral gray.
 */
function latencyDotColor(delayMs: number): string {
  if (delayMs < 0) {
    return ProxyUiColors.neutralDot(isProxyUiDark());
  }
  if (delayMs === 0) {
    return ProxyUiColors.danger(isProxyUiDark());
  }
  if (delayMs < 150) {
    return ProxyUiColors.success(isProxyUiDark());
  }
  if (delayMs < 350) {
    return ProxyUiColors.warn(isProxyUiDark());
  }
  return isProxyUiDark() ? '#FB923C' : '#EA580C';
}
