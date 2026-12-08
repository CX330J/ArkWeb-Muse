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
import { ProxyUiColors, isProxyUiDark } from '../proxy/ProxyUiModels';
import { SegmentedBar, SegmentOption } from '../proxy/ProxyUiWidgets';
import { defaultFilterConfig } from '../../proxy/filter/FilterEngine';
import { ChainedProxyCard, defaultChainConfig, defaultAttribution } from './ChainedProxyCard';
import { SmartFilterPanel, defaultProgress } from './SmartFilterPanel';

/** Sub-segment index. */
enum AdvancedSubTab {
  CHAINED = 0,
  SMART_FILTER = 1
}

/** Sub-tab segments in display order. */
const SUB_TAB_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('chained', '链式代理'),
  new SegmentOption('filter', '智能筛选')
];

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

  build() {
    Column({ space: 10 }) {
      // Sub-segment bar — inset 16vp so it aligns flush with the cards below.
      Column() {
        SegmentedBar({
          options: SUB_TAB_SEGMENTS,
          selectedValue: this.subTab === AdvancedSubTab.CHAINED ? 'chained' : 'filter',
          barHeight: 36,
          segmentFontSize: 13,
          // Same neutral elevated pill as the hub's top tab switcher, so
          // navigation-level bars never clash with blue action buttons.
          neutralActive: true,
          onSelect: (value: string) => {
            this.subTab = value === 'chained' ? AdvancedSubTab.CHAINED : AdvancedSubTab.SMART_FILTER;
          }
        })
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 2, bottom: 6 })

      Scroll() {
        Column({ space: 10 }) {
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
              onRunAttributionProbe: (): void => this.onRunAttributionProbe(),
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
    .backgroundColor(ProxyUiColors.bg(isProxyUiDark()))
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
