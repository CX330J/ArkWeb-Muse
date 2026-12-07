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
  ProxyUiColors,
  isProxyUiDark
} from './ProxyUiModels';
import {
  MIN_TOUCH_VP,
  ErrorBanner,
  PrimaryButton,
  FilterChip
} from './ProxyUiWidgets';

/** Source kind chosen for the add form. */
enum AddSourceKind {
  URL = 'url',
  PASTE = 'paste'
}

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
  @Prop subscriptions: Array<SubscriptionRecord> = [];
  @Prop activeSubscriptionId: string = '';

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

  /** Total merged redundant-pool size (sum of every saved subscription). */
  private totalPooledNodeCount(): number {
    let total: number = 0;
    for (let i = 0; i < this.subscriptions.length; i++) {
      total += this.subscriptions[i].nodeCount;
    }
    return total;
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
      if (err.length > 0) {
        this.errorText = sanitizeSubscriptionErrorText(err);
      } else {
        this.inputName = '';
        this.inputUrl = '';
        this.inputPaste = '';
      }
    } catch (e) {
      // Code/message only — never JSON.stringify (it can embed the URL).
      this.errorText = sanitizeSubscriptionErrorText(
        e instanceof Error ? e.message : '添加订阅失败');
    } finally {
      this.submitting = false;
    }
  }

  @Builder
  subscriptionCard(record: SubscriptionRecord) {
    Row({ space: 8 }) {
      // Left: bold name + concise node-count caption (hugs available width).
      Column({ space: 2 }) {
        Text(record.name)
          .fontSize(15)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
        Text(record.nodeCount.toString() + ' 个节点')
          .fontSize(12)
          .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      // Right: compact inline actions in a single tight row.
      Row({ space: 4 }) {
        Button('更新')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isProxyUiDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDark()))
          .borderRadius(8)
          .height(30)
          .padding({ left: 10, right: 10 })
          .enabled(!this.submitting)
          .onClick(() => this.onRefreshSubscription(record.id))

        Button('删除')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.danger(isProxyUiDark()))
          .backgroundColor(ProxyUiColors.dangerSoft(isProxyUiDark()))
          .borderRadius(8)
          .height(30)
          .padding({ left: 10, right: 10 })
          .onClick(() => this.onDeleteSubscription(record.id))
      }
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 14, right: 10, top: 8, bottom: 8 })
    .borderRadius(12)
    .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
    .border({
      width: record.id === this.activeSubscriptionId ? 1.5 : 1,
      color: record.id === this.activeSubscriptionId ? ProxyUiColors.success(isProxyUiDark())
        : ProxyUiColors.divider(isProxyUiDark())
    })
  }

  build() {
    Column() {
      // Header
      Row() {
        Text('管理订阅')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .layoutWeight(1)
        Button('完成')
          .fontSize(14)
          .fontColor(ProxyUiColors.primary(isProxyUiDark()))
          .backgroundColor(Color.Transparent)
          .onClick(() => this.onClose())
      }
      .width('100%')
      .padding({ left: 20, right: 16, top: 16, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          // Existing subscription cards (one-line merged-pool hint, no subtitle)
          Text(this.subscriptions.length > 0
            ? '已保存订阅 · 共 ' + this.totalPooledNodeCount().toString() + ' 节点自动冗余'
            : '已保存订阅')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isProxyUiDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (this.subscriptions.length === 0) {
            Text('暂无订阅')
              .fontSize(13)
              .fontColor(ProxyUiColors.textTertiary(isProxyUiDark()))
          } else {
            ForEach(this.subscriptions, (record: SubscriptionRecord) => {
              this.subscriptionCard(record)
            }, (record: SubscriptionRecord) => record.id)
          }

          Divider()
            .color(ProxyUiColors.divider(isProxyUiDark()))
            .margin({ top: 4, bottom: 4 })

          // Add form
          Text('添加订阅')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isProxyUiDark()))

          // Source chips: URL or paste
          Row({ space: 8 }) {
            FilterChip({
              label: '订阅链接',
              selected: this.addSource === AddSourceKind.URL,
              onChipClick: () => {
                this.addSource = AddSourceKind.URL;
                this.errorText = '';
              }
            })
            FilterChip({
              label: '粘贴配置',
              selected: this.addSource === AddSourceKind.PASTE,
              onChipClick: () => {
                this.addSource = AddSourceKind.PASTE;
                this.errorText = '';
              }
            })
          }
          .width('100%')

          TextInput({ placeholder: '订阅名称', text: this.inputName })
            .fontSize(14)
            .height(MIN_TOUCH_VP)
            .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
            .fontColor(ProxyUiColors.text(isProxyUiDark()))
            .borderRadius(10)
            .onChange((value: string) => {
              this.inputName = value;
            })

          if (this.addSource === AddSourceKind.URL) {
            TextInput({ placeholder: '订阅链接', text: this.inputUrl })
              .fontSize(14)
              .height(MIN_TOUCH_VP)
              .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
              .fontColor(ProxyUiColors.text(isProxyUiDark()))
              .borderRadius(10)
              .onChange((value: string) => {
                this.inputUrl = value;
              })
          } else {
            TextArea({ placeholder: '粘贴 YAML / 节点 URI', text: this.inputPaste })
              .fontSize(13)
              .height(120)
              .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
              .fontColor(ProxyUiColors.text(isProxyUiDark()))
              .borderRadius(10)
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
                .color(ProxyUiColors.primary(isProxyUiDark()))
              Text('正在添加…')
                .fontSize(13)
                .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
          }

          PrimaryButton({
            label: this.submitting ? '添加中…' : '添加',
            isEnabled: !this.submitting,
            onButtonClick: () => this.validateAndSubmit()
          })
        }
        .width('100%')
        .padding({ left: 20, right: 20, top: 4, bottom: 28 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(isProxyUiDark()))
  }
}
