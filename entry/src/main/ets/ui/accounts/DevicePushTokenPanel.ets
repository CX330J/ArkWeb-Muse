import { common } from '@kit.AbilityKit';
import { CoreServices } from '../../core/CoreServices';
import { maskPushToken } from '../../core/notifications/PushTokenPolicy';
import { copyDevicePushToken, refreshDevicePushToken, readDevicePushToken,
  PUSH_TOKEN_MASK, PUSH_TOKEN_STATUS } from '../../core/notifications/PushTokenStore';
import { getPalette, CARD_BORDER, CARD_PADDING, CARD_RADIUS, CAPTION, TITLE_SECTION,
  WEIGHT_REGULAR, WEIGHT_MEDIUM, WEIGHT_SEMI, BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS, COMPACT_INSETS } from '../theme/DesignTokens';

@Component
export struct DevicePushTokenPanel {
  @Prop isDark: boolean = false;
  @StorageProp(PUSH_TOKEN_STATUS) private status: string = '尚未获取设备令牌';
  @StorageProp(PUSH_TOKEN_MASK) private maskedToken: string = '尚未获取';
  @State private busy: boolean = false;
  @State private feedback: string = '';
  private disposed: boolean = true;
  private epoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    const epoch: number = ++this.epoch;
    this.restoreMask(epoch);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.epoch++;
  }

  private async restoreMask(epoch: number): Promise<void> {
    try {
      const context: common.Context | undefined = this.getUIContext().getHostContext();
      if (context === undefined) { throw new Error('No host context'); }
      await CoreServices.init(context);
      const token: string = await readDevicePushToken();
      if (this.disposed || epoch !== this.epoch) { return; }
      AppStorage.setOrCreate(PUSH_TOKEN_MASK, maskPushToken(token));
    } catch (err) {
      if (!this.disposed && epoch === this.epoch) { this.feedback = '本机令牌暂不可读取'; }
    }
  }

  private async act(copy: boolean): Promise<void> {
    if (this.busy || this.disposed) { return; }
    const epoch: number = this.epoch;
    this.busy = true;
    this.feedback = '';
    let message: string = '';
    try {
      if (copy) {
        await copyDevicePushToken();
        message = 'Push Token 已复制，仅交给自己的通知服务器';
      } else if (canIUse('SystemCapability.Push.PushService')) {
        await refreshDevicePushToken();
      } else {
        message = '当前系统不支持华为 Push Kit';
      }
    } catch (err) {
      message = copy ? '复制失败，请先刷新令牌' : '刷新失败，请检查 AGC 配置和通知权限';
    }
    if (!this.disposed && epoch === this.epoch) {
      this.busy = false;
      this.feedback = message;
    }
  }

  build() {
    Column({ space: 9 }) {
      Text('云端通知')
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(getPalette(this.isDark).textPrimary)
      Text(this.status)
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary)
      Text('Push Token：' + this.maskedToken)
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary)
      Row({ space: 8 }) {
        Button('复制 Push Token', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(getPalette(this.isDark).bgElevated).fontColor(getPalette(this.isDark).accent)
          .enabled(!this.busy && this.maskedToken !== '尚未获取')
          .onClick(() => { this.act(true); })
        Button('刷新令牌', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(getPalette(this.isDark).bgElevated).fontColor(getPalette(this.isDark).accent)
          .enabled(!this.busy).onClick(() => { this.act(false); })
      }
      if (this.feedback.length > 0) {
        Text(this.feedback)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(getPalette(this.isDark).textSecondary)
      }
    }
    .width('100%').padding(CARD_PADDING).alignItems(HorizontalAlign.Start)
    .border({ width: CARD_BORDER, color: getPalette(this.isDark).border })
    .borderRadius(CARD_RADIUS).backgroundColor(getPalette(this.isDark).bgCard)
  }
}
