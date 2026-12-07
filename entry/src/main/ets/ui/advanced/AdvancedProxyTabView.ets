/**
 * AdvancedProxyTabView.ets — Tab 3 (高级代理) host.
 *
 * A clean 2-way sub-segment (链式代理 | 智能筛选) switching between the
 * ChainedProxyCard (dialer-proxy studio) and the SmartFilterPanel.
 * The host shell owns the config state; this view projects it with
 * callbacks upward.
 */

import {
  ChainAdvancedConfig,
  HopAttributionResult,
  NodeFilterConfig,
  ProxyMode,
  ProxyNode,
  ScreeningProgress
} from '../../contracts/ProxyContracts';
import { ProxyUiColors } from '../proxy/ProxyUiModels';
import { ChainedProxyCard, defaultChainConfig, defaultAttribution } from './ChainedProxyCard';
import { SmartFilterPanel, defaultFilterConfig, defaultProgress } from './SmartFilterPanel';

/** Sub-segment index. */
enum AdvancedSubTab {
  CHAINED = 0,
  SMART_FILTER = 1
}

@Component
export struct AdvancedProxyTabView {
  // ---- data ---------------------------------------------------------------
  @Prop chainEnabled: boolean = false;
  @Prop chainConfig: ChainAdvancedConfig = defaultChainConfigRef();
  @Prop attribution: HopAttributionResult = defaultAttributionRef();
  @Prop currentMode: ProxyMode = ProxyMode.DIRECT;
  @Prop transitCandidates: Array<ProxyNode> = [];
  @Prop filterConfig: NodeFilterConfig = defaultFilterConfigRef();
  @Prop screeningProgress: ScreeningProgress = defaultProgressRef();
  @Prop screeningActive: boolean = false;
  @Prop hasPendingResult: boolean = false;
  @Prop chainSaving: boolean = false;
  @Prop filterSaving: boolean = false;
  @Prop chainError: string = '';
  @Prop filterError: string = '';

  // ---- callbacks ----------------------------------------------------------
  onChainToggle: (enabled: boolean) => void = () => {};
  onRunAttributionProbe: () => void = () => {};
  onChainConfigChange: (config: ChainAdvancedConfig) => void = () => {};
  onChainSave: () => void = () => {};
  onStartScreening: () => void = () => {};
  onCancelScreening: () => void = () => {};
  onApplyResult: () => void = () => {};
  onFilterConfigChange: (config: NodeFilterConfig) => void = () => {};
  onFilterSave: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State subTab: AdvancedSubTab = AdvancedSubTab.CHAINED;

  @Builder
  subTabChip(label: string, tab: AdvancedSubTab) {
    Text(label)
      .fontSize(14)
      .fontWeight(this.subTab === tab ? FontWeight.Bold : FontWeight.Normal)
      .fontColor(this.subTab === tab ? '#FFFFFF' : ProxyUiColors.chipRestText(isAdvDark()))
      .backgroundColor(this.subTab === tab ? ProxyUiColors.chipSelected(isAdvDark())
        : Color.Transparent)
      .borderRadius(10)
      .textAlign(TextAlign.Center)
      .constraintSize({ minHeight: 36 })
      .padding({ left: 18, right: 18, top: 7, bottom: 7 })
      .layoutWeight(1)
      .onClick(() => {
        this.subTab = tab;
      })
  }

  build() {
    Column({ space: 12 }) {
      // Sub-segment bar — inset 16vp so it aligns flush with the cards below.
      Column() {
        Row({ space: 4 }) {
          this.subTabChip('链式代理', AdvancedSubTab.CHAINED)
          this.subTabChip('智能筛选', AdvancedSubTab.SMART_FILTER)
        }
        .width('100%')
        .padding(4)
        .borderRadius(12)
        .backgroundColor(ProxyUiColors.card(isAdvDark()))
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 4, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          if (this.subTab === AdvancedSubTab.CHAINED) {
            ChainedProxyCard({
              chainEnabled: this.chainEnabled,
              config: this.chainConfig,
              attribution: this.attribution,
              currentMode: this.currentMode,
              transitCandidates: this.transitCandidates,
              saving: this.chainSaving,
              lastError: this.chainError,
              onChainToggle: (enabled: boolean) => this.onChainToggle(enabled),
              onRunAttributionProbe: () => this.onRunAttributionProbe(),
              onConfigChange: (config: ChainAdvancedConfig) => this.onChainConfigChange(config),
              onSave: () => this.onChainSave()
            })
          } else {
            SmartFilterPanel({
              filterConfig: this.filterConfig,
              progress: this.screeningProgress,
              screeningActive: this.screeningActive,
              hasPendingResult: this.hasPendingResult,
              lastError: this.filterError,
              saving: this.filterSaving,
              onStartScreening: () => this.onStartScreening(),
              onCancelScreening: () => this.onCancelScreening(),
              onApplyResult: () => this.onApplyResult(),
              onConfigChange: (config: NodeFilterConfig) => this.onFilterConfigChange(config),
              onSave: () => this.onFilterSave()
            })
          }
          Blank().height(24)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 12 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      // Official sheet gesture handoff: swipe up expands the sheet to
      // full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(isAdvDark()))
  }
}

/** Forwarding factories re-exported from the sibling files. */
function defaultChainConfigRef(): ChainAdvancedConfig {
  return defaultChainConfig();
}

function defaultAttributionRef(): HopAttributionResult {
  return defaultAttribution();
}

function defaultFilterConfigRef(): NodeFilterConfig {
  return defaultFilterConfig();
}

function defaultProgressRef(): ScreeningProgress {
  return defaultProgress();
}

/** Local dark helper. */
export function isAdvDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
