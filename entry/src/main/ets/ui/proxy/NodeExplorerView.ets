/**
 * NodeExplorerView.ets — OpenWrt WinUI Card node explorer, ported cleanly to
 * mobile ArkUI for Tab 2.
 *
 * Port of `_refs/analysis-openwrt.md` §3.9.2 (WinUiNodeCard MainWindow):
 *   - CountryFilter ComboBox  → single-row horizontal region pill strip
 *   - CardSort ComboBox       → friendly sort chips (推荐/延迟/纯净度/稳定性)
 *   - AvailableOnly CheckBox  → 仅看可用 switch
 *   - search box              → TextInput over name / region / protocol
 * The region strip scrolls sideways on one row — zero wrapping, zero orphans.
 */

import {
  ProxyNode
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatDelayText,
  regionBadgeText,
  nodeSubTagText
} from './ProxyUiModels';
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

@Component
export struct NodeExplorerView {
  // ---- data ---------------------------------------------------------------
  @Prop nodes: Array<ProxyNode> = [];
  @Prop activeNodeName: string = '';
  @Prop purityEntries: Array<NodePurityEntry> = [];

  // ---- callbacks ----------------------------------------------------------
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};

  // ---- filter state -------------------------------------------------------
  @State searchText: string = '';
  @State countryKey: string = 'all';
  @State availableOnly: boolean = false;
  @State sortMode: NodeSortMode = NodeSortMode.SCORE;

  private buckets: Array<CountryBucket> = [
    new CountryBucket('all', '全部', ''),
    new CountryBucket('US', '美国', 'US'),
    new CountryBucket('JP', '日本', 'JP'),
    new CountryBucket('SG', '新加坡', 'SG'),
    new CountryBucket('TW', '台湾', 'TW'),
    new CountryBucket('HK', '香港', 'HK'),
    new CountryBucket('other', '其他', '')
  ];

  /**
   * Applies the WinUI filter predicate:
   *   country match AND availability AND search containment,
   * then the WinUI sort order.
   */
  private filteredNodes(): Array<ProxyNode> {
    const search: string = this.searchText.trim().toLowerCase();
    const result: Array<ProxyNode> = [];
    for (let i = 0; i < this.nodes.length; i++) {
      const node: ProxyNode = this.nodes[i];
      if (this.availableOnly && !node.alive) {
        continue;
      }
      if (this.countryKey !== 'all') {
        if (this.countryKey === 'other') {
          // "其他" = everything outside the five highlighted regions.
          if (node.regionCode === 'US' || node.regionCode === 'JP'
            || node.regionCode === 'SG' || node.regionCode === 'TW'
            || node.regionCode === 'HK') {
            continue;
          }
        } else if (node.regionCode !== this.countryKey) {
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
    this.applySort(result);
    // Hard cap keeps the List pragmatic on very large subscriptions.
    if (result.length > 200) {
      return result.slice(0, 200);
    }
    return result;
  }

  /**
   * Sorts in place following MainWindow.xaml.cs semantics:
   *   ipure  → VisibleIppure desc, then id
   *   ipcece → Ping0 desc, then id
   *   current→ current node first, then score desc
   *   name   → name asc
   *   score  → composite score desc, then name
   */
  private applySort(rows: Array<ProxyNode>): void {
    if (this.sortMode === NodeSortMode.NAME) {
      rows.sort((a: ProxyNode, b: ProxyNode) => a.name.localeCompare(b.name));
      return;
    }
    if (this.sortMode === NodeSortMode.DELAY) {
      rows.sort((a: ProxyNode, b: ProxyNode) => sortDelayKey(a) - sortDelayKey(b));
      return;
    }
    if (this.sortMode === NodeSortMode.CURRENT) {
      rows.sort((a: ProxyNode, b: ProxyNode) => {
        const aActive: number = a.name === this.activeNodeName ? 1 : 0;
        const bActive: number = b.name === this.activeNodeName ? 1 : 0;
        if (aActive !== bActive) {
          return bActive - aActive;
        }
        return b.delayMs - a.delayMs;
      });
      return;
    }
    if (this.sortMode === NodeSortMode.IPURE || this.sortMode === NodeSortMode.IPCECE) {
      rows.sort((a: ProxyNode, b: ProxyNode) => {
        const diff: number = this.purityFor(b.name) - this.purityFor(a.name);
        if (diff !== 0) {
          return diff;
        }
        return a.name.localeCompare(b.name);
      });
      return;
    }
    // SCORE: composite (purity snapshot if present, else inverse delay).
    rows.sort((a: ProxyNode, b: ProxyNode) => {
      const diff: number = sortScoreKey(b, this.purityEntries)
        - sortScoreKey(a, this.purityEntries);
      if (diff !== 0) {
        return diff;
      }
      return a.name.localeCompare(b.name);
    });
  }

  /** Purity chip value for a node, or -1 when no snapshot exists. */
  private purityFor(nodeName: string): number {
    for (let i = 0; i < this.purityEntries.length; i++) {
      const entry: NodePurityEntry = this.purityEntries[i];
      if (entry.nodeName === nodeName) {
        return entry.compositeScore;
      }
    }
    return -1;
  }

  @Builder
  sortPill(label: string, mode: NodeSortMode) {
    Text(label)
      .fontSize(12)
      .fontWeight(this.sortMode === mode ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.sortMode === mode ? '#FFFFFF'
        : ProxyUiColors.chipRestText(isNodeDark()))
      .backgroundColor(this.sortMode === mode
        ? ProxyUiColors.chipSelected(isNodeDark()) : ProxyUiColors.chipRest(isNodeDark()))
      .borderRadius(8)
      .height(30)
      .padding({ left: 12, right: 12 })
      .maxLines(1)
      .textAlign(TextAlign.Center)
      .accessibilityText('排序 ' + label
        + (this.sortMode === mode ? '，已选中' : '，未选中'))
      .onClick(() => {
        this.sortMode = mode;
      })
  }

  @Builder
  regionPill(bucket: CountryBucket) {
    Text(bucket.label)
      .fontSize(12)
      .fontWeight(this.countryKey === bucket.key ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.countryKey === bucket.key ? '#FFFFFF'
        : ProxyUiColors.chipRestText(isNodeDark()))
      .backgroundColor(this.countryKey === bucket.key
        ? ProxyUiColors.chipSelected(isNodeDark()) : ProxyUiColors.chipRest(isNodeDark()))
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

  @Builder
  nodeRow(node: ProxyNode) {
    Row({ space: 10 }) {
      // Left: region badge + name + sub-tags
      Column({ space: 2 }) {
        Row({ space: 6 }) {
          if (regionBadgeText(node.name).length > 0) {
            Text(regionBadgeText(node.name))
              .fontSize(13)
          } else {
            Text(node.regionCode.length > 0 ? node.regionCode : '🌍')
              .fontSize(11)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.textSecondary(isNodeDark()))
              .backgroundColor(ProxyUiColors.chipRest(isNodeDark()))
              .borderRadius(5)
              .padding({ left: 5, right: 5, top: 1, bottom: 1 })
          }
          Text(node.name)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(isNodeDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
        .width('100%')

        Text(nodeSubTagText(node.type, node.multiplier === undefined ? 0 : node.multiplier,
          node.ispTag === undefined ? '' : node.ispTag, node.isNativeTag))
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isNodeDark()))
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
              ? ProxyUiColors.success(isNodeDark()) : ProxyUiColors.warn(isNodeDark()))
            .backgroundColor(ProxyUiColors.chipRest(isNodeDark()))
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
            .fontColor(node.delayMs > 0 ? ProxyUiColors.textSecondary(isNodeDark())
              : ProxyUiColors.textTertiary(isNodeDark()))
            .maxLines(1)
        }
        .padding({ left: 7, right: 7, top: 3, bottom: 3 })
        .borderRadius(8)
        .backgroundColor(ProxyUiColors.chipRest(isNodeDark()))
        .alignItems(VerticalAlign.Center)

        if (node.name === this.activeNodeName) {
          Text('✓')
            .fontSize(14)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.success(isNodeDark()))
            .width(20)
        } else {
          // Ping affordance: tap the 测 icon to trigger a single-node probe.
          Text('测')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(isNodeDark()))
            .backgroundColor(ProxyUiColors.primarySoft(isNodeDark()))
            .borderRadius(13)
            .width(26)
            .height(26)
            .textAlign(TextAlign.Center)
            .accessibilityText('测速节点 ' + node.name)
            .onClick(() => this.onPingNode(node.name))
        }
      }
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .constraintSize({ minHeight: 48 })
    .padding({ left: 10, right: 8, top: 6, bottom: 6 })
    .borderRadius(10)
    .backgroundColor(node.name === this.activeNodeName
      ? ProxyUiColors.primarySoft(isNodeDark()) : ProxyUiColors.field(isNodeDark()))
    .border({
      width: node.name === this.activeNodeName ? 1 : 0.5,
      color: node.name === this.activeNodeName
        ? ProxyUiColors.primary(isNodeDark()) : ProxyUiColors.divider(isNodeDark())
    })
    .accessibilityText('节点 ' + node.name + '，延迟 ' + nodeDelayText(node.delayMs)
      + (node.name === this.activeNodeName ? '，当前出口，点按查看' : '，点按选择，长按测速'))
    .gesture(LongPressGesture({ duration: 500 })
      .onAction(() => this.onPingNode(node.name)))
    .onClick(() => this.onSelectNode(node.name))
  }

  build() {
    Column({ space: 8 }) {
      // Search box (WinUI: name/id/slot containment)
      TextInput({ placeholder: '搜索节点名 / 地区 / 协议...', text: this.searchText })
        .fontSize(13)
        .height(38)
        .backgroundColor(ProxyUiColors.field(isNodeDark()))
        .fontColor(ProxyUiColors.text(isNodeDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.searchText = value;
        })

      // Country filter: ONE horizontal row — pills scroll sideways, never wrap.
      Scroll() {
        Row({ space: 6 }) {
          ForEach(this.buckets, (bucket: CountryBucket) => {
            this.regionPill(bucket)
          }, (bucket: CountryBucket) => bucket.key)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .height(32)
      .width('100%')

      // Filter row: availability + sort chips
      Row({ space: 8 }) {
        Text('仅看可用')
          .fontSize(12)
          .fontColor(ProxyUiColors.text(isNodeDark()))
        Toggle({ type: ToggleType.Switch, isOn: this.availableOnly })
          .accessibilityText('仅看可用开关' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => {
            this.availableOnly = on;
          })
      }
      .width('100%')

      // Friendly sort pills: one horizontal row, zero wrapping.
      Scroll() {
        Row({ space: 6 }) {
          this.sortPill('推荐', NodeSortMode.SCORE)
          this.sortPill('延迟', NodeSortMode.DELAY)
          this.sortPill('纯净度', NodeSortMode.IPURE)
          this.sortPill('稳定性', NodeSortMode.IPCECE)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
      .height(32)
      .width('100%')

      // Node list
      if (this.filteredNodes().length === 0) {
        Text('暂无节点')
          .fontSize(13)
          .fontColor(ProxyUiColors.textSecondary(isNodeDark()))
          .width('100%')
          .padding(20)
          .textAlign(TextAlign.Center)
      } else {
        List({ space: 6 }) {
          ForEach(this.filteredNodes(), (node: ProxyNode) => {
            ListItem() {
              this.nodeRow(node)
            }
          }, (node: ProxyNode) => node.name)
        }
        .width('100%')
        .scrollBar(BarState.Off)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** Local dark helper. */
export function isNodeDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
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
 * Subtle latency dot: `<150ms` green, `<350ms` amber, `>=350ms` orange,
 * timeout (0) red, never-measured (<0) neutral gray.
 */
function latencyDotColor(delayMs: number): string {
  if (delayMs < 0) {
    return ProxyUiColors.neutralDot(isNodeDark());
  }
  if (delayMs === 0) {
    return ProxyUiColors.danger(isNodeDark());
  }
  if (delayMs < 150) {
    return ProxyUiColors.success(isNodeDark());
  }
  if (delayMs < 350) {
    return ProxyUiColors.warn(isNodeDark());
  }
  return isNodeDark() ? '#FB923C' : '#EA580C';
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

/** Composite score key: purity snapshot if present, else inverse delay. */
function sortScoreKey(node: ProxyNode, purityEntries: Array<NodePurityEntry>): number {
  for (let i = 0; i < purityEntries.length; i++) {
    const entry: NodePurityEntry = purityEntries[i];
    if (entry.nodeName === node.name) {
      return entry.compositeScore;
    }
  }
  if (node.delayMs > 0) {
    return Math.max(0, 100 - Math.floor(node.delayMs / 10));
  }
  return 0;
}
