/**
 * ProxyTabView.ets — Tab 2 (代理网络) container.
 *
 * Assembles:
 *   1. Master proxy hero card (status, mode, exit node, latency, traffic,
 *      enable/disable, 自动选优, 测速, error banner).
 *   2. Active subscription bar (name + node count + 订阅 + 刷新).
 *   3. NetworkAutomationCard (collapsible; live network summary always shown).
 *   4. NodeExplorerView (search / filter / sort / select / ping).
 *
 * The host (shell) owns the IProxyManager; this view is a pure projection
 * of ProxySnapshot + subscription list + automation state with callbacks.
 */

import {
  ProxyMode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic,
  ProxyNode,
  HopAttributionResult,
  HopAttributionStatus,
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatByteSize,
  formatDelayText,
  delayStatusColor,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiWifiSsidRule
} from './ProxyUiModels';
import { NodeExplorerView, NodePurityEntry } from './NodeExplorerView';
import { NetworkAutomationCard, defaultAutomationState, defaultNetworkEnv } from './NetworkAutomationCard';
import { SubscriptionSheet } from './SubscriptionSheet';
import {
  MIN_TOUCH_VP,
  ErrorBanner,
  GhostButton,
  StatusPill
} from './ProxyUiWidgets';

/** Human label for a proxy mode. */
function modeLabel(mode: ProxyMode): string {
  if (mode === ProxyMode.STANDARD) {
    return '普通';
  }
  if (mode === ProxyMode.CHAINED) {
    return '链式';
  }
  return '直连';
}

/** Mode color: direct gray, standard blue, chained amber. */
function modeColor(mode: ProxyMode, dark: boolean): string {
  if (mode === ProxyMode.STANDARD) {
    return ProxyUiColors.primary(dark);
  }
  if (mode === ProxyMode.CHAINED) {
    return ProxyUiColors.warn(dark);
  }
  return ProxyUiColors.textTertiary(dark);
}

/** Runtime state to status dot color. */
function stateColor(state: ProxyRuntimeState, dark: boolean): string {
  if (state === ProxyRuntimeState.RUNNING) {
    return ProxyUiColors.success(dark);
  }
  if (state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
    return ProxyUiColors.warn(dark);
  }
  if (state === ProxyRuntimeState.ERROR) {
    return ProxyUiColors.danger(dark);
  }
  return ProxyUiColors.textTertiary(dark);
}

/** Runtime state to status text. */
function stateText(state: ProxyRuntimeState): string {
  if (state === ProxyRuntimeState.RUNNING) {
    return '运行中';
  }
  if (state === ProxyRuntimeState.STARTING) {
    return '启动中';
  }
  if (state === ProxyRuntimeState.STOPPING) {
    return '停止中';
  }
  if (state === ProxyRuntimeState.ERROR) {
    return '异常';
  }
  return '已停止';
}

/**
 * Hero delay badge text. A stopped proxy — or a snapshot without a positive
 * measured delay — never renders the scary red `超时` pill; it shows a calm
 * neutral `未测速` instead.
 */
function heroDelayText(snapshot: ProxySnapshot): string {
  if (snapshot.state !== ProxyRuntimeState.RUNNING || snapshot.activeDelayMs <= 0) {
    return '未测速';
  }
  return formatDelayText(snapshot.activeDelayMs);
}

/** Hero delay badge background: neutral slate unless a real delay exists. */
function heroDelayBackground(snapshot: ProxySnapshot): string {
  if (snapshot.state !== ProxyRuntimeState.RUNNING || snapshot.activeDelayMs <= 0) {
    return ProxyUiColors.neutralSurfaceAlt(isProxyTabDark());
  }
  return delayStatusColor(snapshot.activeDelayMs);
}

/** Hero delay badge foreground: muted neutral unless a real delay exists. */
function heroDelayForeground(snapshot: ProxySnapshot): string {
  if (snapshot.state !== ProxyRuntimeState.RUNNING || snapshot.activeDelayMs <= 0) {
    return ProxyUiColors.neutralText(isProxyTabDark());
  }
  return '#FFFFFF';
}

/** Neutral contract-shaped defaults so @Prop initializers stay type-clean. */
function defaultTraffic(): ProxyTraffic {
  const traffic: ProxyTraffic = { uploadBytes: 0, downloadBytes: 0, activeConnections: 0 };
  return traffic;
}

function defaultAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}

export function defaultSnapshot(): ProxySnapshot {
  const snapshot: ProxySnapshot = {
    state: ProxyRuntimeState.IDLE,
    mode: ProxyMode.DIRECT,
    activeSubscriptionId: '',
    activeGroup: '',
    activeNode: '',
    activeDelayMs: -1,
    mixedPort: 7890,
    controllerPort: 9090,
    traffic: defaultTraffic(),
    attribution: defaultAttribution(),
    lastError: ''
  };
  return snapshot;
}

@Component
export struct ProxyTabView {
  // ---- data ---------------------------------------------------------------
  @Prop snapshot: ProxySnapshot = defaultSnapshot();
  @Prop subscriptions: Array<SubscriptionRecord> = [];
  @Prop activeSubscriptionName: string = '';
  @Prop activeSubscriptionNodeCount: number = 0;
  @Prop batchTesting: boolean = false;
  @Prop nodes: Array<ProxyNode> = [];
  @Prop purityEntries: Array<NodePurityEntry> = [];
  @Prop automationState: UiNetworkAutomationState = defaultAutomationState();
  @Prop networkEnv: UiNetworkEnv = defaultNetworkEnv();

  // ---- callbacks ----------------------------------------------------------
  onToggleProxy: () => void = () => {};
  onSmartSelect: () => void = () => {};
  onBatchTest: () => void = () => {};
  onRefreshSubscription: () => void = () => {};
  onSelectNode: (nodeName: string) => void = () => {};
  onPingNode: (nodeName: string) => void = () => {};
  // Network automation passthrough
  onAutomationMasterToggle: (enabled: boolean) => void = () => {};
  onAutomationBaseChange: (transport: string, action: string) => void = () => {};
  onAutomationSaveRule: (rule: UiWifiSsidRule) => void = () => {};
  onAutomationDeleteRule: (ruleId: string) => void = () => {};
  onAutomationToggleRule: (ruleId: string, enabled: boolean) => void = () => {};
  onAutomationOverrideToggle: (enabled: boolean) => void = () => {};
  onAutomationRunOnce: () => void = () => {};
  /** Host-owned subscription manager sheet (Phase 3 wiring). */
  onManageSubscriptions: () => void = () => {};

  // ---- sheet --------------------------------------------------------------
  @State sheetOpen: boolean = false;

  private activeSubscription(): SubscriptionRecord | null {
    for (let i = 0; i < this.subscriptions.length; i++) {
      const record: SubscriptionRecord = this.subscriptions[i];
      if (record.id === this.snapshot.activeSubscriptionId) {
        return record;
      }
    }
    return null;
  }

  @Builder
  sheetBuilder() {
    SubscriptionSheet({
      subscriptions: this.subscriptions,
      activeSubscriptionId: this.snapshot.activeSubscriptionId,
      onClose: () => {
        this.sheetOpen = false;
      }
    })
  }

  @Builder
  heroCard() {
    Column({ space: 14 }) {
      // Status line: status pill + mode pill
      Row({ space: 10 }) {
        StatusPill({
          text: stateText(this.snapshot.state),
          dotColor: stateColor(this.snapshot.state, isProxyTabDark()),
          solid: this.snapshot.state === ProxyRuntimeState.RUNNING
        })
        Blank()
        Text(modeLabel(this.snapshot.mode))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(modeColor(this.snapshot.mode, isProxyTabDark()))
          .backgroundColor(this.snapshot.mode === ProxyMode.DIRECT
            ? ProxyUiColors.chipRest(isProxyTabDark())
            : ProxyUiColors.primarySoft(isProxyTabDark()))
          .borderRadius(10)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      }
      .width('100%')

      // Active exit node
      Text(this.snapshot.activeNode.length > 0 ? this.snapshot.activeNode : '未选择节点')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isProxyTabDark()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      // Latency + traffic counters
      Row({ space: 8 }) {
        Text(heroDelayText(this.snapshot))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(heroDelayForeground(this.snapshot))
          .backgroundColor(heroDelayBackground(this.snapshot))
          .borderRadius(10)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .maxLines(1)

        Blank()

        Text('↑ ' + formatByteSize(this.snapshot.traffic.uploadBytes)
          + '  ↓ ' + formatByteSize(this.snapshot.traffic.downloadBytes))
          .fontSize(11)
          .fontColor(ProxyUiColors.textSecondary(isProxyTabDark()))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.snapshot.traffic.activeConnections.toString() + ' 连接')
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isProxyTabDark()))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Error banner
      if (this.snapshot.lastError.length > 0) {
        ErrorBanner({ message: this.snapshot.lastError })
      }

      // Actions: three equal-width buttons, zero clipping on narrow phones
      Row({ space: 8 }) {
        Button(this.snapshot.state === ProxyRuntimeState.RUNNING ? '关闭代理' : '开启代理')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(this.snapshot.state === ProxyRuntimeState.RUNNING
            ? ProxyUiColors.danger(isProxyTabDark())
            : ProxyUiColors.chipSelected(isProxyTabDark()))
          .borderRadius(12)
          .height(MIN_TOUCH_VP + 2)
          .layoutWeight(1)
          .enabled(this.snapshot.state !== ProxyRuntimeState.STARTING
            && this.snapshot.state !== ProxyRuntimeState.STOPPING)
          .onClick(() => this.onToggleProxy())

        Button('自动选优')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isProxyTabDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isProxyTabDark()))
          .borderRadius(12)
          .height(MIN_TOUCH_VP + 2)
          .layoutWeight(1)
          .onClick(() => this.onSmartSelect())

        Button(this.batchTesting ? '测速中' : '测速')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isProxyTabDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isProxyTabDark()))
          .borderRadius(12)
          .height(MIN_TOUCH_VP + 2)
          .layoutWeight(1)
          .enabled(!this.batchTesting)
          .onClick(() => this.onBatchTest())
      }
      .width('100%')

      if (this.batchTesting) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(ProxyUiColors.primary(isProxyTabDark()))
          Text('正在测速…')
            .fontSize(12)
            .fontColor(ProxyUiColors.textSecondary(isProxyTabDark()))
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor(ProxyUiColors.card(isProxyTabDark()))
    .accessibilityText('代理主控卡片，状态' + stateText(this.snapshot.state)
      + '，模式' + modeLabel(this.snapshot.mode))
  }

  @Builder
  subscriptionBar() {
    Row({ space: 10 }) {
      Column({ space: 3 }) {
        Text('当前订阅')
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isProxyTabDark()))
        Row({ space: 6 }) {
          Text(this.activeSubscriptionName.length > 0 ? this.activeSubscriptionName : '未设置订阅')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(isProxyTabDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(this.activeSubscriptionNodeCount.toString() + ' 个节点')
            .fontSize(11)
            .fontColor(ProxyUiColors.textSecondary(isProxyTabDark()))
            .maxLines(1)
        }
        .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Row({ space: 6 }) {
        GhostButton({
          label: '订阅',
          onButtonClick: () => {
            this.onManageSubscriptions();
          }
        })
        GhostButton({
          label: '刷新',
          onButtonClick: () => this.onRefreshSubscription()
        })
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(14)
    .backgroundColor(ProxyUiColors.card(isProxyTabDark()))
    .accessibilityText('订阅栏，' + this.activeSubscriptionName + '，'
      + this.activeSubscriptionNodeCount.toString() + '个节点')
  }

  build() {
    Column() {
      Scroll() {
        Column({ space: 12 }) {
          this.heroCard()
          this.subscriptionBar()

          NetworkAutomationCard({
            state: this.automationState,
            currentEnv: this.networkEnv,
            onMasterToggle: (enabled: boolean) => this.onAutomationMasterToggle(enabled),
            onBaseActionChange: (transport: string, action: string) =>
              this.onAutomationBaseChange(transport, action),
            onSaveSsidRule: (rule: UiWifiSsidRule) => this.onAutomationSaveRule(rule),
            onDeleteSsidRule: (ruleId: string) => this.onAutomationDeleteRule(ruleId),
            onToggleSsidRule: (ruleId: string, enabled: boolean) =>
              this.onAutomationToggleRule(ruleId, enabled),
            onManualOverrideToggle: (enabled: boolean) =>
              this.onAutomationOverrideToggle(enabled),
            onRunOnceNow: () => this.onAutomationRunOnce()
          })

          Column({ space: 12 }) {
            Text('节点浏览器')
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.text(isProxyTabDark()))
            NodeExplorerView({
              nodes: this.nodes,
              activeNodeName: this.snapshot.activeNode,
              purityEntries: this.purityEntries,
              onSelectNode: (nodeName: string) => this.onSelectNode(nodeName),
              onPingNode: (nodeName: string) => this.onPingNode(nodeName)
            })
          }
          .width('100%')
          .padding(16)
          .borderRadius(16)
          .backgroundColor(ProxyUiColors.card(isProxyTabDark()))
          .alignItems(HorizontalAlign.Start)

          Blank().height(24)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
      }
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
      // Official sheet gesture handoff: swipe up expands the sheet to
      // full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(isProxyTabDark()))
    .bindSheet($$this.sheetOpen, this.sheetBuilder, {
      height: SheetSize.LARGE,
      dragBar: true,
      title: { title: '管理订阅' },
      onDisappear: () => {
        this.sheetOpen = false;
      }
    })
  }
}

/** Local dark helper. */
export function isProxyTabDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
