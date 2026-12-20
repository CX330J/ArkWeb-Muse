import {
  ChatNotificationMode,
  chatNotificationMode,
  LOCAL_CHAT_NOTIFICATIONS_KEY,
  localChatNotificationsEnabled,
  saveLocalChatNotifications
} from '../../core/notifications/NotificationPreferences';
import { DIRECT_PUSH_REVISION } from '../../core/notifications/DirectPushPolicy';
import {
  CAPTION, CARD_BORDER, CARD_PADDING, CARD_RADIUS, getPalette, SPACE_SM, TITLE_SECTION,
  WEIGHT_REGULAR, WEIGHT_SEMI
} from '../theme/DesignTokens';

@Component
export struct LocalNotificationPanel {
  @Prop isDark: boolean = false;
  @Prop @Watch('refreshMode') profileId: string = '';
  @Prop @Watch('refreshMode') cloudModeRevision: number = 0;
  @StorageProp(LOCAL_CHAT_NOTIFICATIONS_KEY) @Watch('savedChoiceChanged') private savedChoice: boolean = true;
  @StorageProp(DIRECT_PUSH_REVISION) @Watch('refreshMode') private directModeRevision: number = 0;
  onChanged: () => void = (): void => {};
  @State private choice: boolean = true;
  @State private mode: ChatNotificationMode = 'local';
  @State private saving: boolean = false;
  @State private failed: boolean = false;
  private visible: boolean = false;

  aboutToAppear(): void {
    this.visible = true;
    this.refreshMode();
  }

  aboutToDisappear(): void {
    this.visible = false;
  }

  private refreshMode(): void {
    if (!this.visible || this.saving) { return; }
    this.choice = localChatNotificationsEnabled();
    this.mode = chatNotificationMode(this.profileId);
  }

  private savedChoiceChanged(): void {
    if (!this.visible || this.saving) { return; }
    this.choice = this.savedChoice;
    this.mode = chatNotificationMode(this.profileId);
  }

  private async change(on: boolean): Promise<void> {
    if (!this.visible || this.saving || this.choice === on) { return; }
    this.saving = true;
    this.failed = false;
    this.choice = on;
    try {
      await saveLocalChatNotifications(on);
      this.onChanged();
    } catch (err) {
      if (this.visible) { this.failed = true; }
    } finally {
      this.saving = false;
      this.refreshMode();
    }
  }

  private description(): string {
    if (this.mode === 'cloud') {
      return '当前账号由云端推送。关闭云端后，将恢复这里的本地通知选择。';
    }
    return this.mode === 'local' ? '网页保持运行时，可接收本地聊天通知。' : '当前账号的本地聊天通知已关闭。';
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row({ space: SPACE_SM }) {
        Text('本地聊天通知')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(getPalette(this.isDark).textPrimary)
          .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.choice })
          .id('museLocalChatNotifications')
          .accessibilityText('本地聊天通知开关')
          .selectedColor(getPalette(this.isDark).accent)
          .enabled(!this.saving)
          .onChange((on: boolean): void => { this.change(on); })
      }
      .width('100%')
      Text(this.description())
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary)
        .lineHeight(20)
      if (this.failed) {
        Text('本地通知设置未保存，请重试。')
          .fontSize(CAPTION)
          .fontColor(getPalette(this.isDark).textPrimary)
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .alignItems(HorizontalAlign.Start)
    .border({ width: CARD_BORDER, color: getPalette(this.isDark).border })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(getPalette(this.isDark).bgCard)
  }
}
