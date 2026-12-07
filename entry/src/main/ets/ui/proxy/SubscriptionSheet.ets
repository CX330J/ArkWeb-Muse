/**
 * SubscriptionSheet.ets — multi-subscription manager sheet for Tab 2.
 *
 * Lists SubscriptionRecord cards (name / node count / updated time / active
 * indicator / 更新 · 设为当前 · 删除) and an add-subscription form that
 * accepts BOTH a 订阅链接 URL and pasted YAML / node-URI payload, with
 * loading state and error banner.
 */

import {
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatUpdatedTime
} from './ProxyUiModels';
import {
  MIN_TOUCH_VP,
  ErrorBanner,
  PrimaryButton,
  GhostButton,
  DangerGhostButton,
  FilterChip
} from './ProxyUiWidgets';

/** Source kind chosen for the add form. */
enum AddSourceKind {
  URL = 'url',
  PASTE = 'paste'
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
  onAddSubscription: (name: string, url: string, pastePayload: string) => void = () => {};
  onClose: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State addSource: AddSourceKind = AddSourceKind.URL;
  @State inputName: string = '';
  @State inputUrl: string = '';
  @State inputPaste: string = '';
  @State submitting: boolean = false;
  @State errorText: string = '';
  private nowMs: number = 0;

  aboutToAppear(): void {
    this.nowMs = Date.now();
  }

  private validateAndSubmit(): void {
    const name: string = this.inputName.trim();
    this.errorText = '';
    if (name.length === 0) {
      this.errorText = '请先填写订阅名称';
      return;
    }
    if (this.addSource === AddSourceKind.URL) {
      const url: string = this.inputUrl.trim();
      if (url.length === 0) {
        this.errorText = '请粘贴订阅链接 URL';
        return;
      }
      if (url.indexOf('http://') !== 0 && url.indexOf('https://') !== 0) {
        this.errorText = '订阅链接必须以 http:// 或 https:// 开头';
        return;
      }
      this.submitting = true;
      this.onAddSubscription(name, url, '');
      return;
    }
    const payload: string = this.inputPaste.trim();
    if (payload.length === 0) {
      this.errorText = '请粘贴 YAML 配置或节点 URI（vless:// / trojan:// 等）';
      return;
    }
    this.submitting = true;
    this.onAddSubscription(name, '', payload);
  }

  @Builder
  subscriptionCard(record: SubscriptionRecord) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(record.name)
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(isSubDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          if (record.active && record.id === this.activeSubscriptionId) {
            Text('当前')
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
              .backgroundColor(ProxyUiColors.success(isSubDark()))
              .borderRadius(8)
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
          }
        }
        .width('100%')

        Text(record.nodeCount.toString() + ' 个节点 · ' + formatUpdatedTime(record.updatedAt, this.nowMs))
          .fontSize(12)
          .fontColor(ProxyUiColors.textSecondary(isSubDark()))
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Column({ space: 6 }) {
        Row({ space: 6 }) {
          GhostButton({
            label: '更新',
            isEnabled: !this.submitting,
            onButtonClick: () => this.onRefreshSubscription(record.id)
          })
          if (!record.active) {
            GhostButton({
              label: '设为当前',
              onButtonClick: () => this.onActivateSubscription(record.id)
            })
          }
          DangerGhostButton({
            label: '删除',
            onButtonClick: () => this.onDeleteSubscription(record.id)
          })
        }
      }
      .alignItems(HorizontalAlign.End)
    }
    .width('100%')
    .padding(14)
    .borderRadius(14)
    .backgroundColor(ProxyUiColors.field(isSubDark()))
    .border({
      width: record.active ? 1.5 : 1,
      color: record.active ? ProxyUiColors.success(isSubDark())
        : ProxyUiColors.divider(isSubDark())
    })
  }

  build() {
    Column() {
      // Header
      Row() {
        Text('管理订阅')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(isSubDark()))
          .layoutWeight(1)
        Button('完成')
          .fontSize(14)
          .fontColor(ProxyUiColors.primary(isSubDark()))
          .backgroundColor(Color.Transparent)
          .onClick(() => this.onClose())
      }
      .width('100%')
      .padding({ left: 20, right: 16, top: 16, bottom: 8 })

      Scroll() {
        Column({ space: 12 }) {
          // Existing subscription cards
          if (this.subscriptions.length === 0) {
            Text('暂无订阅。添加一个订阅链接，或直接粘贴节点配置。')
              .fontSize(13)
              .fontColor(ProxyUiColors.textTertiary(isSubDark()))
              .padding({ top: 12, bottom: 12 })
          } else {
            ForEach(this.subscriptions, (record: SubscriptionRecord) => {
              this.subscriptionCard(record)
            }, (record: SubscriptionRecord) => record.id)
          }

          Divider()
            .color(ProxyUiColors.divider(isSubDark()))
            .margin({ top: 4, bottom: 4 })

          // Add form
          Text('添加订阅')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isSubDark()))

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
              label: '粘贴 YAML / 节点 URI',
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
            .backgroundColor(ProxyUiColors.field(isSubDark()))
            .fontColor(ProxyUiColors.text(isSubDark()))
            .borderRadius(10)
            .onChange((value: string) => {
              this.inputName = value;
            })

          if (this.addSource === AddSourceKind.URL) {
            TextInput({ placeholder: 'https://example.com/sub?token=…', text: this.inputUrl })
              .fontSize(14)
              .height(MIN_TOUCH_VP)
              .backgroundColor(ProxyUiColors.field(isSubDark()))
              .fontColor(ProxyUiColors.text(isSubDark()))
              .borderRadius(10)
              .onChange((value: string) => {
                this.inputUrl = value;
              })
          } else {
            TextArea({ placeholder: '粘贴 YAML 配置或 vless://… / trojan://… 节点 URI 列表', text: this.inputPaste })
              .fontSize(13)
              .height(120)
              .backgroundColor(ProxyUiColors.field(isSubDark()))
              .fontColor(ProxyUiColors.text(isSubDark()))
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
                .color(ProxyUiColors.primary(isSubDark()))
              Text('正在拉取并解析订阅…')
                .fontSize(13)
                .fontColor(ProxyUiColors.textSecondary(isSubDark()))
            }
            .width('100%')
            .justifyContent(FlexAlign.Center)
          }

          PrimaryButton({
            label: this.submitting ? '添加中…' : '添加订阅',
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
    .backgroundColor(ProxyUiColors.bg(isSubDark()))
  }
}

/** Local dark helper (AppStorage-driven, no Worker 7 dependency). */
export function isSubDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
