import { AppCoordinator } from '../../app/AppCoordinator';
import { CloudPushView, emptyCloudPushView } from '../../core/notifications/CloudPushService';
import { FONT_BODY_SM, FONT_CAPTION, FONT_CONTROL, Palette, RADIUS_MD, SPACE_MD, SPACE_SM, WEIGHT_MEDIUM, getPalette } from '../theme/DesignTokens';

// Primary action is push setup. The SDK token link is secondary and uses the existing card, spacing and text tokens.
@Component
export struct CloudPushPanel {
  @Prop @Watch('onProfileChanged') profileId: string = '';
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;
  onOpenSdkTokenPage: () => void = (): void => {};

  @State private viewState: CloudPushView = emptyCloudPushView();
  @State private expanded: boolean = false;
  @State private preview: boolean = false;
  @State private code: string = '';
  @State private sdkTokenDraft: string = '';
  @State private status: string = '';
  @State private busy: boolean = false;
  private visible: boolean = false;

  aboutToAppear(): void {
    this.visible = true;
    this.reload();
  }

  aboutToDisappear(): void {
    this.visible = false;
    this.code = '';
    this.sdkTokenDraft = '';
  }

  private onProfileChanged(): void {
    this.status = '';
    this.code = '';
    this.sdkTokenDraft = '';
    this.preview = false;
    this.viewState = emptyCloudPushView();
    this.reload();
  }

  private reload(syncPreview: boolean = true): void {
    const profile: string = this.profileId;
    this.coordinator?.refreshCloudPushStatus(profile).then((state: CloudPushView): void => {
      if (this.visible && profile === this.profileId) {
        this.viewState = state;
        if (syncPreview) {
          this.preview = state.preview;
        }
      }
    }).catch((): void => {
      if (this.visible && profile === this.profileId) {
        this.status = '暂时无法读取后台推送状态';
      }
    });
  }

  private palette(): Palette { return getPalette(this.isDark); }

  private stateLabel(): string {
    if (!this.viewState.supported) { return '真机上开通'; }
    if (!this.viewState.configured) { return this.viewState.consoleTrial ? '设备联调' : '待开放'; }
    if (this.viewState.state === 'testing') { return '等待测试通知'; }
    if (this.viewState.state === 'active') {
      if (this.viewState.scope === 'test') { return '设备测试已通过'; }
      if (this.viewState.sdkConfigured) {
        return this.viewState.sdkReady ? '云端已连接' : '云端连接中';
      }
      return this.viewState.replyEnabled ? '已开通' : '等待云端配对';
    }
    return '未开通';
  }

  private async run(action: () => Promise<void>, message: string, error: string,
    syncPreview: boolean = true): Promise<void> {
    if (this.busy) {
      return;
    }
    this.busy = true;
    const profile: string = this.profileId;
    try {
      await action();
      if (this.visible && profile === this.profileId) {
        this.status = message;
      }
    } catch (err) {
      if (this.visible && profile === this.profileId) {
        this.status = error;
      }
    } finally {
      this.busy = false;
      this.reload(syncPreview);
    }
  }

  private activate(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    const code: string = this.code.trim();
    const preview: boolean = this.preview;
    const message: string = this.viewState.state === 'active' ? '预览设置已保存' : '返回桌面，点击华为测试通知完成验证';
    this.run(async (): Promise<void> => {
      await coordinator.enableCloudPush(profile, code, preview);
      if (this.profileId === profile) {
        this.code = '';
      }
    }, message, '开通未完成，请检查绑定码、通知权限和网络后重试');
  }

  private deactivate(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    this.run((): Promise<void> => coordinator.disableCloudPush(profile),
      '后台推送已关闭', '云端解绑未确认，请联网后重试关闭');
  }

  private saveSdkToken(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    const token: string = this.sdkTokenDraft;
    this.run(async (): Promise<void> => {
      await coordinator.saveCloudPushMuseSdkToken(profile, token);
      if (this.profileId === profile) {
        this.sdkTokenDraft = '';
      }
    }, 'Muse SDK 令牌已加密保存', '保存失败，请核对完整的 Muse SDK 令牌后重试', false);
  }

  private clearSdkToken(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    this.run((): Promise<void> => coordinator.clearCloudPushMuseSdkToken(profile),
      '已移除本机保存的令牌', '暂时无法移除令牌，请重试', false);
  }

  @Builder
  private sdkTokenCard() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text('Muse SDK 令牌')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        if (this.viewState.sdkTokenSaved) {
          Text('已保存')
            .fontSize(FONT_CAPTION)
            .fontColor(this.palette().textSecondary)
        }
      }
      .width('100%')
      Text('官网令牌用于 Muse Gadget 配对。本机加密保存；云端接收需要已配对的设备凭据。')
        .fontSize(FONT_CAPTION)
        .fontColor(this.palette().textSecondary)
      Button('打开 Muse 官方令牌页')
        .width('100%')
        .backgroundColor(this.palette().bgCard)
        .fontColor(this.palette().textPrimary)
        .enabled(!this.busy)
        .onClick(() => { this.onOpenSdkTokenPage(); })
      TextInput({ text: this.sdkTokenDraft, placeholder: '粘贴 Muse SDK 令牌' })
        .type(InputType.Password)
        .enableAutoFill(false)
        .maxLength(128)
        .width('100%')
        .onChange((value: string): void => { this.sdkTokenDraft = value; })
      Row({ space: SPACE_SM }) {
        Button('保存令牌')
          .layoutWeight(1)
          .enabled(!this.busy && this.sdkTokenDraft.trim().length > 0)
          .onClick(() => { this.saveSdkToken(); })
        if (this.viewState.sdkTokenSaved) {
          Button('移除令牌')
            .layoutWeight(1)
            .enabled(!this.busy)
            .backgroundColor(this.palette().bgCard)
            .fontColor(this.palette().textSecondary)
            .onClick(() => { this.clearSdkToken(); })
        }
      }
      .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(SPACE_MD)
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgElevated)
  }

  @Builder
  private authorizationCard() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text('Muse 账号授权')
          .fontSize(FONT_BODY_SM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Text(this.viewState.scope === 'account' ? '已授权' :
          (this.viewState.scope === 'test' ? '设备联调' : '待授权'))
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
      }
      .width('100%')
      if (!this.viewState.registered) {
        if (this.viewState.authorizationUrl.length > 0 && this.viewState.supported) {
          Button('授权当前 Muse 账号')
            .width('100%')
            .enabled(!this.busy)
            .onClick(() => {
              const coordinator: AppCoordinator | null = this.coordinator;
              const profile: string = this.profileId;
              if (coordinator !== null) {
                this.run((): Promise<void> => coordinator.openCloudPushAuthorization(profile), '',
                  '暂时无法打开授权页');
              }
            })
        }
        Text('使用云端生成的绑定码登记本机。允许系统通知后，点开测试通知完成绑定。')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
        if (this.viewState.supported && this.viewState.configured) {
          TextInput({ text: this.code, placeholder: '粘贴授权后的一次性绑定码' })
            .type(InputType.Password)
            .enableAutoFill(false)
            .maxLength(32)
            .width('100%')
            .onChange((value: string) => { this.code = value; })
        }
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(SPACE_MD)
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgElevated)
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text('后台推送')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Text(this.stateLabel())
          .fontSize(FONT_CONTROL)
          .fontColor(this.palette().textSecondary)
        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(FONT_CAPTION)
          .fontColor([this.palette().textTertiary])
          .rotate({ angle: this.expanded ? 90 : 0 })
          .margin({ left: SPACE_SM })
      }
      .width('100%')
      .height(52)
      .padding({ left: SPACE_MD, right: SPACE_MD })
      .accessibilityText('后台推送 ' + this.stateLabel())
      .onClick(() => {
        this.expanded = !this.expanded;
        if (this.expanded) { this.reload(); }
        else { this.sdkTokenDraft = ''; }
      })

      if (this.expanded) {
        Column({ space: SPACE_SM }) {
        Text('后台运行时由本机通知；应用退出后由云端接收回复并推送，点击可回到对应聊天。')
          .fontSize(FONT_CAPTION)
          .fontColor(this.palette().textSecondary)
        if (this.viewState.registered) {
          Row() {
            Text(this.viewState.sdkReady ? 'Muse 云端接收已连接' :
              (this.viewState.sdkConfigured ? 'Muse 云端接收正在连接' : 'Muse 云端接收等待配对'))
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textSecondary)
              .layoutWeight(1)
            Button('刷新状态')
              .fontSize(FONT_CAPTION)
              .backgroundColor(this.palette().bgCard)
              .fontColor(this.palette().textPrimary)
              .enabled(!this.busy)
              .onClick(() => { this.reload(false); })
          }
          .width('100%')
        }
        this.authorizationCard()
        if (this.viewState.supported && this.viewState.configured) {
          Row() {
            Text('显示回复预览')
              .fontSize(FONT_BODY_SM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.preview })
              .enabled(!this.busy)
              .onChange((enabled: boolean) => { this.preview = enabled; })
          }
          .width('100%')
          Button(this.viewState.state === 'active' ? '保存设置' :
            (this.viewState.state === 'testing' ? '重发测试通知' : '开通并测试'))
            .width('100%')
            .enabled(!this.busy && (this.viewState.registered || this.code.trim().length === 32))
            .onClick(() => { this.activate(); })
          if (this.viewState.registered) {
            Button('关闭后台推送')
              .width('100%')
              .backgroundColor(this.palette().bgCard)
              .fontColor(this.palette().textPrimary)
              .enabled(!this.busy)
              .onClick(() => { this.deactivate(); })
          }
        } else {
          Text(this.viewState.supported ? '后台推送暂未开放。' : '请在支持华为 Push Kit 的手机上开通。')
            .fontSize(FONT_CAPTION)
            .fontColor(this.palette().textSecondary)
        }
        this.sdkTokenCard()
        if (this.status.length > 0) {
          Text(this.status).fontSize(FONT_CAPTION).fontColor(this.palette().textSecondary)
        }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: SPACE_MD, right: SPACE_MD, bottom: SPACE_MD })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
  }
}
