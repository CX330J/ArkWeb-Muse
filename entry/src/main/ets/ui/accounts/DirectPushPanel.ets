import {
  directPushNeedsRecovery, directPushState
} from '../../core/notifications/DirectPushSettings';
import { DIRECT_PUSH_REVISION, DirectPushState } from '../../core/notifications/DirectPushPolicy';
import {
  BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS, CAPTION, CARD_BORDER, CARD_PADDING,
  CARD_RADIUS, COMPACT_INSETS, getPalette, TITLE_SECTION, WEIGHT_MEDIUM, WEIGHT_REGULAR, WEIGHT_SEMI
} from '../theme/DesignTokens';

@Component
export struct DirectPushPanel {
  @Prop isDark: boolean = false;
  @Prop @Watch('profileChanged') profileId: string = '';
  @StorageProp(DIRECT_PUSH_REVISION) @Watch('refresh') private revision: number = 0;
  onChange: (enabled: boolean) => Promise<void> = async (): Promise<void> => {};
  onCopy: () => Promise<void> = async (): Promise<void> => {};
  onRetry: () => Promise<void> = async (): Promise<void> => {};
  @State private pushEnabled: boolean = false;
  @State private otherAccount: boolean = false;
  @State private pending: boolean = false;
  @State private busy: boolean = false;
  @State private feedback: string = '';
  private visible: boolean = false;
  private epoch: number = 0;

  aboutToAppear(): void {
    this.visible = true;
    this.epoch++;
    this.refresh();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.epoch++;
  }

  private profileChanged(): void {
    this.epoch++;
    this.feedback = '';
    this.refresh();
  }

  private refresh(): void {
    if (!this.visible) { return; }
    const state: DirectPushState = directPushState();
    this.pushEnabled = state.profileId === this.profileId && this.profileId.length > 0;
    this.otherAccount = state.profileId.length > 0 && state.profileId !== this.profileId;
    this.pending = directPushNeedsRecovery();
  }

  private async act(action: string, next: boolean = false): Promise<void> {
    if (this.busy || !this.visible) { return; }
    const epoch: number = this.epoch;
    const profileId: string = this.profileId;
    this.busy = true;
    this.feedback = '';
    try {
      if (action === 'copy') {
        await this.onCopy();
        if (this.visible && epoch === this.epoch && profileId === this.profileId) {
          this.feedback = '设备配置已复制，包含本机令牌，仅交给自己的云端 Muse。';
        }
      } else if (action === 'retry') {
        await this.onRetry();
      } else {
        await this.onChange(next);
      }
    } catch (err) {
      if (this.visible && epoch === this.epoch && profileId === this.profileId) {
        this.feedback = err instanceof Error ? err.message : '操作未确认，请重试。';
      }
    } finally {
      this.busy = false;
      this.refresh();
    }
  }

  build() {
    Column({ space: 9 }) {
      Row({ space: 9 }) {
        Text('云端 Muse 直推')
          .fontSize(TITLE_SECTION).fontWeight(WEIGHT_SEMI)
          .fontColor(getPalette(this.isDark).textPrimary).layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.pushEnabled })
          .id('museDirectCloudPush')
          .accessibilityText('云端 Muse 直推开关')
          .selectedColor(getPalette(this.isDark).accent)
          .enabled(!this.busy && !this.otherAccount && !this.pending)
          .onChange((enabled: boolean): void => { this.act('change', enabled); })
      }
      .width('100%')
      Text(this.otherAccount ? '另一账号已开启，请切回该账号管理。' :
        (this.pending ? '华为绑定状态待确认，请联网重试。' :
          '云端 Muse 经华为 Push 直接通知本机。关闭后解绑当前通道；重新开启需更新云端设备配置。'))
        .fontSize(CAPTION).fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary).lineHeight(20)
      Row({ space: 8 }) {
        Button('复制云端设备配置', { type: ButtonType.Normal })
          .fontSize(BUTTON_COMPACT).fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT).borderRadius(BUTTON_COMPACT_RADIUS).padding(COMPACT_INSETS)
          .backgroundColor(getPalette(this.isDark).bgElevated).fontColor(getPalette(this.isDark).accent)
          .enabled(this.pushEnabled && !this.busy && !this.pending)
          .onClick((): void => { this.act('copy'); })
        if (this.pending) {
          Button('重试同步', { type: ButtonType.Normal })
            .fontSize(BUTTON_COMPACT).fontWeight(WEIGHT_MEDIUM)
            .height(BUTTON_COMPACT_HEIGHT).borderRadius(BUTTON_COMPACT_RADIUS).padding(COMPACT_INSETS)
            .backgroundColor(getPalette(this.isDark).bgElevated).fontColor(getPalette(this.isDark).accent)
            .enabled(!this.busy).onClick((): void => { this.act('retry'); })
        }
      }
      if (this.feedback.length > 0) {
        Text(this.feedback).fontSize(CAPTION).fontColor(getPalette(this.isDark).textSecondary)
      }
    }
    .width('100%').padding(CARD_PADDING).alignItems(HorizontalAlign.Start)
    .border({ width: CARD_BORDER, color: getPalette(this.isDark).border })
    .borderRadius(CARD_RADIUS).backgroundColor(getPalette(this.isDark).bgCard)
  }
}
