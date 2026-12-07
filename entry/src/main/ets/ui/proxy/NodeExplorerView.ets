/**
 * NodeExplorerView.ets — OpenWrt WinUI Card node explorer, ported cleanly to
 * mobile ArkUI for Tab 2.
 *
 * Port of `_refs/analysis-openwrt.md` §3.9.2 (WinUiNodeCard MainWindow):
 *   - CountryFilter ComboBox  → country filter chip bar
 *   - CardSort ComboBox       → sort selector chips (综合分/延迟/IPure/IPCECE/
 *                               当前优先/名称)
 *   - AvailableOnly CheckBox  → 仅看可用 switch
 *   - search box              → TextInput over name / region / protocol
 * The WinUI "sorts change only this machine's display order, not the router
 * ranking policy" tooltip is preserved in the sort header caption.
 */

import {
  ProxyNode
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatDelayText,
  delayStatusColor,
  regionBadgeText,
  nodeSubTagText
} from './ProxyUiModels';
import { FilterChip } from './ProxyUiWidgets';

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
    new CountryBucket('US', '🇺🇸 美国', 'US'),
    new CountryBucket('JP', '🇯🇵 日本', 'JP'),
    new CountryBucket('SG', '🇸🇬 新加坡', 'SG'),
    new CountryBucket('TW', '🇹🇼 台湾', 'TW'),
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
          // "其他" = everything outside the four highlighted regions.
          if (node.regionCode === 'US' || node.regionCode === 'JP'
            || node.regionCode === 'SG' || node.regionCode === 'TW') {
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
  sortChip(label: string, mode: NodeSortMode) {
    FilterChip({
      label: label,
      selected: this.sortMode === mode,
      onChipClick: () => {
        this.sortMode = mode;
      }
    })
  }

  @Builder
  nodeRow(node: ProxyNode) {
    Row({ space: 12 }) {
      // Left: region badge + name + sub-tags
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          if (regionBadgeText(node.name).length > 0) {
            Text(regionBadgeText(node.name))
              .fontSize(14)
          } else {
            Text(node.regionCode.length > 0 ? node.regionCode : '🌍')
              .fontSize(11)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.textSecondary(isNodeDark()))
              .backgroundColor(ProxyUiColors.chipRest(isNodeDark()))
              .borderRadius(6)
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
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

      // Right: purity chip + delay pill + active checkmark
      Row({ space: 8 }) {
        if (this.purityFor(node.name) >= 0) {
          Text('纯净 ' + this.purityFor(node.name).toString())
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.purityFor(node.name) >= 70
              ? ProxyUiColors.success(isNodeDark()) : ProxyUiColors.warn(isNodeDark()))
            .backgroundColor(ProxyUiColors.chipRest(isNodeDark()))
            .borderRadius(10)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
        }

        Text(formatDelayText(node.delayMs))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(delayStatusColor(node.delayMs))
          .borderRadius(10)
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })

        if (node.name === this.activeNodeName) {
          Text('✓')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.success(isNodeDark()))
            .width(24)
        } else {
          // Ping affordance: tap the ∿ icon to trigger a single-node probe.
          Text('测')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(isNodeDark()))
            .backgroundColor(ProxyUiColors.primarySoft(isNodeDark()))
            .borderRadius(12)
            .width(28)
            .height(28)
            .textAlign(TextAlign.Center)
            .onClick(() => this.onPingNode(node.name))
        }
      }
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(12)
    .borderRadius(12)
    .backgroundColor(node.name === this.activeNodeName
      ? ProxyUiColors.primarySoft(isNodeDark()) : ProxyUiColors.field(isNodeDark()))
    .border({
      width: node.name === this.activeNodeName ? 1.5 : 0,
      color: ProxyUiColors.primary(isNodeDark())
    })
    .accessibilityText('节点 ' + node.name + '，延迟 ' + formatDelayText(node.delayMs)
      + (node.name === this.activeNodeName ? '，当前出口，点按查看' : '，点按选择，长按测速'))
    .gesture(LongPressGesture({ duration: 500 })
      .onAction(() => this.onPingNode(node.name)))
    .onClick(() => this.onSelectNode(node.name))
  }

  build() {
    Column({ space: 12 }) {
      // Search box (WinUI: name/id/slot containment)
      TextInput({ placeholder: '搜索节点名 / 地区 / 协议...', text: this.searchText })
        .fontSize(14)
        .height(44)
        .backgroundColor(ProxyUiColors.field(isNodeDark()))
        .fontColor(ProxyUiColors.text(isNodeDark()))
        .borderRadius(12)
        .onChange((value: string) => {
          this.searchText = value;
        })

      // Country filter chip bar
      Scroll() {
        Row({ space: 8 }) {
          ForEach(this.buckets, (bucket: CountryBucket) => {
            FilterChip({
              label: bucket.label,
              selected: this.countryKey === bucket.key,
              onChipClick: () => {
                this.countryKey = bucket.key;
              }
            })
          }, (bucket: CountryBucket) => bucket.key)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      // Filter row: availability + sort chips
      Row({ space: 8 }) {
        Text('仅看可用')
          .fontSize(13)
          .fontColor(ProxyUiColors.text(isNodeDark()))
        Toggle({ type: ToggleType.Switch, isOn: this.availableOnly })
          .accessibilityText('仅看可用开关' + (this.availableOnly ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => {
            this.availableOnly = on;
          })
      }
      .width('100%')

      Text('排序（只影响本机显示顺序，不改变代理策略）')
        .fontSize(11)
        .fontColor(ProxyUiColors.textTertiary(isNodeDark()))

      Scroll() {
        Row({ space: 8 }) {
          this.sortChip('综合分', NodeSortMode.SCORE)
          this.sortChip('延迟', NodeSortMode.DELAY)
          this.sortChip('IPure', NodeSortMode.IPURE)
          this.sortChip('IPCECE', NodeSortMode.IPCECE)
          this.sortChip('当前优先', NodeSortMode.CURRENT)
          this.sortChip('名称', NodeSortMode.NAME)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      // Node list
      if (this.filteredNodes().length === 0) {
        Column({ space: 6 }) {
          Text('没有符合条件的节点')
            .fontSize(14)
            .fontColor(ProxyUiColors.textSecondary(isNodeDark()))
          Text('尝试切换地区筛选、关闭"仅看可用"，或刷新订阅。')
            .fontSize(12)
            .fontColor(ProxyUiColors.textTertiary(isNodeDark()))
        }
        .width('100%')
        .padding(24)
        .alignItems(HorizontalAlign.Center)
      } else {
        List({ space: 8 }) {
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
