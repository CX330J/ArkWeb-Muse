/**
 * SubscriptionSheet.ets — multi-subscription manager sheet for Tab 2.
 *
 * Lists SubscriptionRecord cards as one compact horizontal row (bold name +
 * node-count caption on the left, inline 更新 · 启用 · 删除 actions on the
 * right; the subtle green border already marks the active subscription) and
 * an add-subscription form that accepts BOTH a 订阅链接 URL and pasted YAML /
 * node-URI payload, with loading state and error banner. Crisp titles only —
 * no helper paragraphs.
 */

import {
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from './ProxyUiModels';
import {
  ErrorBanner,
  PrimaryButton,
  SegmentedBar,
  SegmentOption
} from './ProxyUiWidgets';
import { CARD_BORDER, CARD_RADIUS } from '../theme/DesignTokens';

/** Source kind chosen for the add form. */
enum AddSourceKind {
  URL = 'url',
  PASTE = 'paste'
}

/** Full-width source selector segments for the add form. */
const SUBSCRIPTION_SOURCE_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption(AddSourceKind.URL, '订阅链接 (Clash)'),
  new SegmentOption(AddSourceKind.PASTE, '粘贴配置 / 节点')
];

/** Safety window after which a refresh spinner clears (ms). */
const REFRESH_SPINNER_TIMEOUT_MS: number = 6000;

/**
 * Error-banner text sanitizer.
 *
 * Subscription failures often quote the subscription URL, whose query string
 * may carry an access token. Strip every http(s) URL down to scheme://host/path
 * (query + fragment removed) and cap the banner length so a hostile or verbose
 * error can never dump credentials into the UI.
 */
export function sanitizeSubscriptionErrorText(raw: string): string {
  let text: string = raw.trim();
  if (text.length === 0) {
    return '';
  }
  text = text.replace(/https?:\/\/[^\s"'<>]+/gi, (match: string): string => {
    const queryAt: number = match.indexOf('?');
    const fragmentAt: number = match.indexOf('#');
    let cut: number = match.length;
    if (queryAt >= 0 && queryAt < cut) {
      cut = queryAt;
    }
    if (fragmentAt >= 0 && fragmentAt < cut) {
      cut = fragmentAt;
    }
    return cut < match.length ? match.substring(0, cut) : match;
  });
  if (text.length > 160) {
    text = text.substring(0, 160) + '…';
  }
  return text;
}

@Component
export struct SubscriptionSheet {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('onSubscriptionsChanged') subscriptions: Array<SubscriptionRecord> = [];
  @Prop activeSubscriptionId: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- interaction callbacks (host wires these to the manager) ------------
  onRefreshSubscription: (id: string) => void = () => {};
  onActivateSubscription: (id: string) => void = () => {};
  onDeleteSubscription: (id: string) => void = () => {};
  onAddSubscription: (name: string, url: string, pastePayload: string) => Promise<string> =
    async (): Promise<string> => '';
  onClose: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State addSource: AddSourceKind = AddSourceKind.URL;
  @State inputName: string = '';
  @State inputUrl: string = '';
  @State inputPaste: string = '';
  @State submitting: boolean = false;
  @State errorText: string = '';
  /** Subscription id whose refresh spinner is live ('' = none). */
  @State private refreshingId: string = '';

  /** Node count captured when the refresh started (detects completion). */
  private refreshStartCount: number = -1;
  private refreshTimer: number = -1;
  /** True after unmount — async continuations must not mutate state. */
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearRefreshTimer();
  }

  /** Total merged redundant-pool size (sum of every saved subscription). */
  private totalPooledNodeCount(): number {
    let total: number = 0;
    for (let i = 0; i < this.subscriptions.length; i++) {
      total += this.subscriptions[i].nodeCount;
    }
    return total;
  }

  private clearRefreshTimer(): void {
    if (this.refreshTimer !== -1) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  private finishRefresh(): void {
    this.clearRefreshTimer();
    this.refreshingId = '';
    this.refreshStartCount = -1;
  }

  /**
   * Host snapshot arrived: a node-count change (or a deleted record) means
   * the refresh completed, so the per-row spinner can stop.
   */
  private onSubscriptionsChanged(): void {
    if (this.refreshingId.length === 0) {
      return;
    }
    for (let i = 0; i < this.subscriptions.length; i++) {
      const record: SubscriptionRecord = this.subscriptions[i];
      if (record.id === this.refreshingId) {
        if (record.nodeCount !== this.refreshStartCount) {
          this.finishRefresh();
        }
        return;
      }
    }
    this.finishRefresh();
  }

  private beginRefresh(record: SubscriptionRecord): void {
    this.refreshingId = record.id;
    this.refreshStartCount = record.nodeCount;
    this.onRefreshSubscription(record.id);
    this.clearRefreshTimer();
    // The host gives no completion callback; nodeCount @Watch normally clears
    // the spinner, and this safety window covers a no-op refresh.
    this.refreshTimer = setTimeout(() => {
      this.refreshTimer = -1;
      this.refreshingId = '';
    }, REFRESH_SPINNER_TIMEOUT_MS);
  }

  /** Confirms before deleting a subscription (name shown in the dialog). */
  private confirmDelete(record: SubscriptionRecord): void {
    const params: AlertDialogParamWithButtons = {
      title: '删除订阅',
      message: '确定删除「' + record.name + '」？该订阅的节点将一并移除。',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: ProxyUiColors.danger(this.darkMode),
        action: (): void => {
          this.onDeleteSubscription(record.id);
        }
      }
    };
    this.getUIContext().showAlertDialog(params);
  }

  private async validateAndSubmit(): Promise<void> {
    const name: string = this.inputName.trim();
    this.errorText = '';
    if (name.length === 0) {
      this.errorText = '请先填写订阅名称';
      return;
    }
    let url: string = '';
    let payload: string = '';
    if (this.addSource === AddSourceKind.URL) {
      url = this.inputUrl.trim();
      if (url.length === 0) {
        this.errorText = '请粘贴订阅链接';
        return;
      }
      if (url.indexOf('http://') !== 0 && url.indexOf('https://') !== 0) {
        this.errorText = '订阅链接必须以 http:// 或 https:// 开头';
        return;
      }
    } else {
      payload = this.inputPaste.trim();
      if (payload.length === 0) {
        this.errorText = '请粘贴 YAML 配置或节点 URI';
        return;
      }
    }
    this.submitting = true;
    this.errorText = '';
    try {
      const err: string = await this.onAddSubscription(name, url, payload);
      if (this.disposed) {
        return;
      }
      if (err.length > 0) {
        this.errorText = sanitizeSubscriptionErrorText(err);
      } else {
        this.inputName = '';
        this.inputUrl = '';
        this.inputPaste = '';
      }
    } catch (e) {
      if (!this.disposed) {
        // Code/message only — never JSON.stringify (it can embed the URL).
        this.errorText = sanitizeSubscriptionErrorText(
          e instanceof Error ? e.message : '添加订阅失败');
      }
    } finally {
      if (!this.disposed) {
        this.submitting = false;
      }
    }
  }

  @Builder
  subscriptionCard(record: SubscriptionRecord) {
    Row({ space: 8 }) {
      // Left: bold name + `当前` text badge + concise node-count caption.
      Column({ space: 2 }) {
        Row({ space: 6 }) {
          Text(record.name)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(this.darkMode))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (record.id === this.activeSubscriptionId) {
            // Text badge, not color-only: the active subscription is explicit.
            Text('当前')
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor(ProxyUiColors.success(this.darkMode))
              .backgroundColor(ProxyUiColors.successSoft(this.darkMode))
              .borderRadius(6)
              .padding({ left: 6, right: 6, top: 1, bottom: 1 })
              .maxLines(1)
              .accessibilityText('当前订阅')
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Text(record.nodeCount.toString() + ' 个节点')
          .fontSize(12)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      // Right: compact inline actions in a single tight row.
      Row({ space: 4 }) {
        if (this.refreshingId === record.id) {
          Button() {
            Row({ space: 4 }) {
              LoadingProgress()
                .width(12)
                .height(12)
                .color(ProxyUiColors.primary(this.darkMode))
              Text('更新中')
                .fontSize(11)
                .fontColor(ProxyUiColors.primary(this.darkMode))
                .maxLines(1)
            }
            .alignItems(VerticalAlign.Center)
          }
          .height(30)
          .padding({ left: 8, right: 8 })
          .borderRadius(8)
          .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
          .enabled(false)
          .accessibilityText('正在更新订阅 ' + record.name)
        } else {
          Button('更新')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(this.darkMode))
            .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
            .borderRadius(8)
            .height(30)
            .padding({ left: 8, right: 8 })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .enabled(!this.submitting)
            .accessibilityText('更新订阅 ' + record.name)
            .onClick(() => this.beginRefresh(record))
        }

        if (record.id !== this.activeSubscriptionId) {
          Button('启用')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.success(this.darkMode))
            .backgroundColor(ProxyUiColors.successSoft(this.darkMode))
            .borderRadius(8)
            .height(30)
            .padding({ left: 8, right: 8 })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .enabled(!this.submitting)
            .accessibilityText('启用订阅 ' + record.name)
            .onClick(() => this.onActivateSubscription(record.id))
        }

        Button('删除')
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.danger(this.darkMode))
          .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
          .borderRadius(8)
          .height(30)
          .padding({ left: 8, right: 8 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .enabled(!this.submitting)
          .accessibilityText('删除订阅 ' + record.name)
          .onClick(() => this.confirmDelete(record))
      }
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 14, right: 10, top: 8, bottom: 8 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .border({
      width: record.id === this.activeSubscriptionId ? 1 : CARD_BORDER,
      color: record.id === this.activeSubscriptionId ? ProxyUiColors.success(this.darkMode)
        : ProxyUiColors.divider(this.darkMode)
    })
  }

  build() {
    Column() {
      // Header
      Row() {
        Text('管理订阅')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Button('完成')
          .fontSize(14)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(Color.Transparent)
          .padding({ left: 8, right: 8 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .accessibilityText('关闭订阅管理')
          .onClick(() => this.onClose())
      }
      .width('100%')
      .padding({ left: 20, right: 16, top: 16, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          // Saved subscriptions — one left-aligned elevated card.
          Column({ space: 10 }) {
            Text(this.subscriptions.length > 0
              ? '已保存订阅 · 共 ' + this.totalPooledNodeCount().toString() + ' 节点自动冗余'
              : '已保存订阅')
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')

            if (this.subscriptions.length === 0) {
              Text('暂无订阅')
                .fontSize(13)
                .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            } else {
              ForEach(this.subscriptions, (record: SubscriptionRecord) => {
                this.subscriptionCard(record)
              }, (record: SubscriptionRecord) => record.id + '_' + record.nodeCount.toString()
                + '_' + (record.id === this.activeSubscriptionId ? 'a' : 'i')
                + '_' + (record.id === this.refreshingId ? 'r' : 'i')
                + '_' + record.name)
            }
          }
          .width('100%')
          .padding(14)
          .borderRadius(CARD_RADIUS)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .alignItems(HorizontalAlign.Start)

          // Add form — matching left-aligned elevated card.
          Column({ space: 10 }) {
            Text('添加订阅')
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(1)

            Text('支持直接导入 Clash 订阅链接、YAML、Base64 或节点链接；多订阅自动合并入池')
              .fontSize(12)
              .lineHeight(17)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText('订阅导入说明：支持 Clash 链接、YAML、Base64 或节点链接，多订阅自动合并入池')

            // Full-width neutral segmented source selector (never a floating
            // pair of chips): solid brand blue stays reserved for the CTA.
            SegmentedBar({
              options: SUBSCRIPTION_SOURCE_SEGMENTS,
              selectedValue: this.addSource,
              barHeight: 36,
              segmentFontSize: 12,
              onSelect: (value: string) => {
                this.addSource = value === AddSourceKind.PASTE
                  ? AddSourceKind.PASTE : AddSourceKind.URL;
                this.errorText = '';
              }
            })

            TextInput({ placeholder: '订阅名称', text: this.inputName })
              .fontSize(14)
              .height(42)
              .backgroundColor(ProxyUiColors.field(this.darkMode))
              .fontColor(ProxyUiColors.text(this.darkMode))
              .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
              .borderRadius(10)
              .padding({ left: 12, right: 12 })
              .accessibilityText('订阅名称输入框')
              .onChange((value: string) => {
                this.inputName = value;
              })

            if (this.addSource === AddSourceKind.URL) {
              TextInput({ placeholder: 'Clash 订阅链接 (https://…)', text: this.inputUrl })
                .fontSize(14)
                .height(42)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(10)
                .padding({ left: 12, right: 12 })
                .accessibilityText('订阅链接输入框')
                .onChange((value: string) => {
                  this.inputUrl = value;
                })
            } else {
              TextArea({ placeholder: '粘贴 Clash YAML / Base64 / 节点 URI', text: this.inputPaste })
                .fontSize(13)
                .height(108)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(10)
                .padding({ left: 12, right: 12, top: 8 })
                .accessibilityText('订阅配置粘贴框')
                .onChange((value: string) => {
                  this.inputPaste = value;
                })
            }

            if (this.errorText.length > 0) {
              ErrorBanner({ message: this.errorText })
            }

            if (this.submitting) {
              Row({ space: 10 }) {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(ProxyUiColors.primary(this.darkMode))
                Text('正在添加…')
                  .fontSize(13)
                  .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
            }

            PrimaryButton({
              label: this.submitting ? '添加中…' : '添加订阅',
              isEnabled: !this.submitting,
              buttonHeight: 42,
              buttonRadius: 10,
              onButtonClick: () => this.validateAndSubmit()
            })
          }
          .width('100%')
          .padding(14)
          .borderRadius(CARD_RADIUS)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 4, bottom: 28 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
  }
}
