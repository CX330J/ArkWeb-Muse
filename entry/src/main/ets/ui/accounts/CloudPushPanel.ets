import { DropdownIndicator } from '../proxy/ProxyUiWidgets';
import { AppCoordinator } from '../../app/AppCoordinator';
import { CloudPushView, emptyCloudPushView } from '../../core/notifications/CloudPushService';
import { copyPushPayload } from '../../core/notifications/PushTokenStore';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import { ProxyUiColors } from '../proxy/ProxyUiModels';
import {
  DROPDOWN_ANIM_MS, dropdownCurve, dropdownExpandTransition,
  BADGE, BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS,
  BUTTON_PRIMARY, BUTTON_PRIMARY_HEIGHT, BUTTON_PRIMARY_RADIUS, CAPTION,
  CARD_BORDER, CARD_GAP, CARD_PADDING, CARD_RADIUS, COMPACT_INSETS, CONTROL_RADIUS,
  Palette, PRIMARY_INSETS, SPACE_SM,
  TITLE_ROW, TITLE_SECTION, WEIGHT_MEDIUM, WEIGHT_REGULAR, WEIGHT_SEMI, getPalette
} from '../theme/DesignTokens';

// The settings page is unmounted on back. Keep only display snapshots across visits.
const profileCache: Map<string, CloudPushView> = new Map<string, CloudPushView>();
const CACHE_LIMIT: number = 64;
const LOAD_ERROR: string = '暂时无法读取后台推送状态';

@Component
export struct CloudPushPanel {
  @Prop @Watch('onProfileChanged') profileId: string = '';
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;

  @State private viewState: CloudPushView = emptyCloudPushView();
  @State private expanded: boolean = false;
  @State private statusLoaded: boolean = false;
  @State private loading: boolean = false;
  @State private notifyCode: string = '';
  @State private notifyPrompt: string = '';
  @State private notifyExpiresAt: number = 0;
  @State private notifyCountdownSeconds: number = 0;
  @State private status: string = '';
  @State private busy: boolean = false;
  private disposed: boolean = true;
  private reloadToken: number = 0;
  private lifecycleEpoch: number = 0;
  private notifyCountdownTimer: number = -1;

  aboutToAppear(): void {
    this.disposed = false;
    this.onProfileChanged();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearNotifyCountdownTimer();
    this.lifecycleEpoch++;
    this.reloadToken++;
    this.notifyCode = '';
    this.notifyPrompt = '';
    this.notifyExpiresAt = 0;
    this.notifyCountdownSeconds = 0;
  }

  private clearNotifyCountdownTimer(): void {
    if (this.notifyCountdownTimer >= 0) {
      clearInterval(this.notifyCountdownTimer);
      this.notifyCountdownTimer = -1;
    }
  }

  private startNotifyCountdown(expiresAt: number): void {
    this.clearNotifyCountdownTimer();
    const update: () => void = (): void => {
      this.notifyCountdownSeconds = Math.max(0, Math.ceil(expiresAt - Date.now() / 1000));
      if (this.notifyCountdownSeconds <= 0) {
        this.clearNotifyCountdownTimer();
      }
    };
    update();
    this.notifyCountdownTimer = setInterval(update, 1000);
  }
  private onProfileChanged(): void {
    this.lifecycleEpoch++;
    this.reloadToken++;
    this.busy = false;
    this.loading = false;
    this.status = '';
    this.notifyCode = '';
    this.notifyPrompt = '';
    this.notifyExpiresAt = 0;
    this.notifyCountdownSeconds = 0;
    this.clearNotifyCountdownTimer();
    const cached: CloudPushView | undefined = profileCache.get(this.profileId);
    this.viewState = cached === undefined ? emptyCloudPushView() : cached;
    this.statusLoaded = cached !== undefined;
    this.reload();
  }

  private isCurrentReload(profile: string, token: number): boolean {
    return !this.disposed && profile === this.profileId && token === this.reloadToken;
  }

  private isCurrentProfile(epoch: number): boolean {
    return !this.disposed && epoch === this.lifecycleEpoch;
  }

  private async reload(): Promise<void> {
    if (this.disposed) { return; }
    const profile: string = this.profileId;
    const token: number = ++this.reloadToken;
    const coordinator: AppCoordinator | null = this.coordinator;
    this.loading = true;
    try {
      if (coordinator === null) { return; }
      const state: CloudPushView = await coordinator.refreshCloudPushStatus(profile);
      if (!this.isCurrentReload(profile, token)) { return; }
      if (profile.length > 0) {
        profileCache.delete(profile);
        if (profileCache.size >= CACHE_LIMIT) {
          profileCache.delete(Array.from(profileCache.keys())[0]);
        }
        profileCache.set(profile, state);
      }
      const apply: () => void = (): void => {
        if (!this.isCurrentReload(profile, token)) { return; }
        this.viewState = state;
        if (this.status === LOAD_ERROR) { this.status = ''; }
        this.statusLoaded = true;
      };
      if (this.expanded) {
        animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS, dropdownCurve(), apply);
      } else {
        apply();
      }
    } catch (err) {
      if (this.isCurrentReload(profile, token) && this.statusLoaded) {
        this.status = LOAD_ERROR;
      }
    } finally {
      if (this.isCurrentReload(profile, token)) {
        this.loading = false;
      }
    }
  }

  private togglePanel(): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS, dropdownCurve(), (): void => {
      if (!this.isCurrentProfile(epoch)) { return; }
      this.expanded = !this.expanded;
      if (this.expanded && !this.loading && !this.busy) {
        this.reload();
      }
    });
  }

  private palette(): Palette { return getPalette(this.isDark); }

  private stateLabel(): string {
    if (!this.statusLoaded) { return this.loading ? '读取中…' : '状态暂不可用'; }
    if (!this.viewState.supported) { return '真机上开通'; }
    if (!this.viewState.configured) { return '待开放'; }
    if (this.viewState.notifyPaired) { return '已绑定'; }
    if (this.viewState.notifyRegistered) { return '等待连接'; }
    return '未连接';
  }

  private async run(action: () => Promise<void>, message: string, error: string): Promise<void> {
    if (this.busy || this.disposed) {
      return;
    }
    const epoch: number = this.lifecycleEpoch;
    this.reloadToken++;
    this.loading = false;
    this.busy = true;
    let result: string = message;
    try {
      await action();
    } catch (err) {
      result = error;
    }
    if (!this.isCurrentProfile(epoch)) { return; }
    this.status = result;
    this.busy = false;
    this.reload();
  }

  private createNotifyPairing(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    const epoch: number = this.lifecycleEpoch;
    this.run(async (): Promise<void> => {
      const pairing = await coordinator.createCloudNotifyPairing(profile);
      if (!this.isCurrentProfile(epoch)) { return; }
      this.notifyCode = pairing.code;
      this.notifyPrompt = pairing.prompt;
      this.notifyExpiresAt = pairing.expiresAt;
      this.startNotifyCountdown(pairing.expiresAt);
      await copyPushPayload(
        (): Promise<string> => Promise.resolve(pairing.prompt),
        (): boolean => this.isCurrentProfile(epoch) && this.notifyExpiresAt === pairing.expiresAt &&
          Date.now() / 1000 < pairing.expiresAt
      );
    }, '连接提示词已复制，粘贴给 Muse 即可绑定', '生成失败，请检查通知权限和网关连接');
  }

  private copyNotifyPrompt(): void {
    if (!this.notifyPromptValid()) { return; }
    const prompt: string = this.notifyPrompt;
    const expiresAt: number = this.notifyExpiresAt;
    const epoch: number = this.lifecycleEpoch;
    this.run(async (): Promise<void> => {
      await copyPushPayload(
        (): Promise<string> => Promise.resolve(prompt),
        (): boolean => this.isCurrentProfile(epoch) && this.notifyExpiresAt === expiresAt &&
          Date.now() / 1000 < expiresAt
      );
    }, '连接提示词已复制', '复制失败，请重新生成连接码');
  }

  private notifyPromptValid(): boolean {
    return this.notifyPrompt.length > 0 && Date.now() / 1000 < this.notifyExpiresAt;
  }

  private notifyCountdownLabel(): string {
    const minutes: number = Math.floor(this.notifyCountdownSeconds / 60);
    const seconds: number = this.notifyCountdownSeconds % 60;
    return '连接码剩余 ' + minutes + ':' + (seconds < 10 ? '0' : '') + seconds;
  }

  private changeNotifyPreferences(enabled: boolean, showBody: boolean): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    const epoch: number = this.lifecycleEpoch;
    this.run(async (): Promise<void> => {
      await coordinator.setCloudNotifyPreferences(profile, enabled, showBody);
      if (this.isCurrentProfile(epoch)) {
        this.viewState.notifyEnabled = enabled;
        this.viewState.notifyShowBody = showBody;
      }
    }, '通知偏好已保存', '设置未同步，请联网后重试', false);
  }

  private revokeNotifyPairing(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    const profile: string = this.profileId;
    this.run(async (): Promise<void> => {
      await coordinator.revokeCloudNotifyDeviceKey(profile);
      this.notifyCode = '';
      this.notifyPrompt = '';
      this.notifyExpiresAt = 0;
      this.notifyCountdownSeconds = 0;
    }, '已解除 Muse 绑定', '解绑未确认，请联网后重试');
  }

  @Builder
  private notifyCard() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text('连接 Muse 通知')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Text(this.viewState.notifyPaired ? '已绑定' :
          (this.viewState.notifyRegistered ? '等待连接' : '未连接'))
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textSecondary)
      }
      .width('100%')
      if (this.viewState.notifyRegistered) {
        Button('刷新', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(this.palette().bgElevated)
          .fontColor(ProxyUiColors.primary(this.isDark))
          .enabled(!this.busy && !this.loading)
          .onClick(() => { this.reload(false); })
      }
      Text('让 Muse 把任务完成和重要提醒推送到这台手机。点下面按钮生成一次性连接码，并把自动复制的提示词粘贴给 Muse。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textSecondary)
      if (this.viewState.notifyPaired && this.viewState.lastNotificationAt > 0) {
        Text('最近通知：' + new Date(this.viewState.lastNotificationAt * 1000).toLocaleString())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
      }
      if (this.notifyCode.length > 0) {
        Row() {
          Text('连接码')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
          Text(this.notifyCode)
            .fontSize(TITLE_ROW)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.palette().textPrimary)
            .layoutWeight(1)
            .textAlign(TextAlign.End)
        }
        .width('100%')
        Text(this.notifyPromptValid() ? this.notifyCountdownLabel() + '，只能使用一次。' : '连接码已过期，请重新生成。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
      }
      if (this.viewState.supported && this.viewState.configured) {
        Button(this.viewState.notifyPaired ? '重新绑定' : '复制给 Muse', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .backgroundColor(this.palette().accentSolid)
          .fontColor('#FFFFFF')
          .width('100%')
          .enabled(!this.busy)
          .onClick(() => {
            if (!this.viewState.notifyPaired && this.notifyPromptValid()) {
              this.copyNotifyPrompt();
            } else {
              this.createNotifyPairing();
            }
          })
        if (this.notifyPromptValid() && !this.viewState.notifyPaired) {
          Button('刷新连接码', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_PRIMARY)
            .fontWeight(WEIGHT_MEDIUM)
            .height(BUTTON_PRIMARY_HEIGHT)
            .borderRadius(BUTTON_PRIMARY_RADIUS)
            .padding(PRIMARY_INSETS)
            .backgroundColor(this.palette().bgCard)
            .fontColor(ProxyUiColors.primary(this.isDark))
            .width('100%')
            .enabled(!this.busy)
            .onClick(() => { this.createNotifyPairing(); })
        }
        if (this.notifyPromptValid()) {
          Button('复制当前提示词', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_PRIMARY)
            .fontWeight(WEIGHT_MEDIUM)
            .height(BUTTON_PRIMARY_HEIGHT)
            .borderRadius(BUTTON_PRIMARY_RADIUS)
            .padding(PRIMARY_INSETS)
            .backgroundColor(this.palette().bgCard)
            .fontColor(ProxyUiColors.primary(this.isDark))
            .width('100%')
            .enabled(!this.busy)
            .onClick(() => { this.copyNotifyPrompt(); })
        }
        if (this.viewState.notifyRegistered) {
          Row() {
            Text('允许通知')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.viewState.notifyEnabled })
              .enabled(!this.busy)
              .onChange((enabled: boolean): void =>
                this.changeNotifyPreferences(enabled, this.viewState.notifyShowBody))
          }
          .width('100%')
          Row() {
            Text('通知显示正文')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.viewState.notifyShowBody })
              .enabled(!this.busy)
              .onChange((showBody: boolean): void =>
                this.changeNotifyPreferences(this.viewState.notifyEnabled, showBody))
          }
          .width('100%')
          if (this.viewState.notifyPaired) {
            Button('解绑', { type: ButtonType.Normal })
              .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
              .fontSize(BUTTON_PRIMARY)
              .fontWeight(WEIGHT_MEDIUM)
              .height(BUTTON_PRIMARY_HEIGHT)
              .borderRadius(BUTTON_PRIMARY_RADIUS)
              .padding(PRIMARY_INSETS)
              .width('100%')
              .backgroundColor(this.palette().bgElevated)
              .fontColor(this.palette().danger)
              .enabled(!this.busy)
              .onClick(() => { this.revokeNotifyPairing(); })
          }
        }
      } else {
        Text(this.viewState.supported ? '推送网关尚未配置。' : '请在支持华为 Push Kit 的手机上开通。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(CARD_PADDING)
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(this.palette().bgElevated)
  }

  @Builder
  private pushDetails() {
    Column({ space: CARD_GAP }) {
      Text('把 Muse 连接到这台手机后，重要提醒会通过华为 Push Kit 送达。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textSecondary)
      this.notifyCard()
      if (this.status.length > 0) {
        Text(this.status)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({ left: CARD_PADDING, right: CARD_PADDING, bottom: CARD_PADDING })
    .clip(true)
  }

  build() {
    Column({ space: SPACE_SM }) {
      Row() {
        Text('后台推送')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Text(this.stateLabel())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
        DropdownIndicator({ open: this.expanded, ink: this.palette().textTertiary })
          .margin({ left: SPACE_SM })
      }
      .width('100%')
      .height(52)
      .padding({ left: CARD_PADDING, right: CARD_PADDING })
      .accessibilityText('后台推送 ' + this.stateLabel())
      .onClick(() => { this.togglePanel(); })

      if (this.expanded) {
        Column() {
          if (this.statusLoaded) {
            this.pushDetails()
          } else {
            Row({ space: SPACE_SM }) {
              Text(this.loading ? '正在读取后台推送状态…' : LOAD_ERROR)
                .fontSize(CAPTION)
                .fontWeight(WEIGHT_REGULAR)
                .fontColor(this.palette().textSecondary)
                .layoutWeight(1)
              if (!this.loading) {
                Button('重试', { type: ButtonType.Normal })
                  .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                  .fontSize(BUTTON_COMPACT)
                  .fontWeight(WEIGHT_MEDIUM)
                  .height(BUTTON_COMPACT_HEIGHT)
                  .borderRadius(BUTTON_COMPACT_RADIUS)
                  .padding(COMPACT_INSETS)
                  .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
                  .backgroundColor(this.palette().bgElevated)
                  .fontColor(ProxyUiColors.primary(this.isDark))
                  .onClick(() => { this.reload(); })
              }
            }
            .width('100%')
            .height(64)
            .padding({ left: CARD_PADDING, right: CARD_PADDING, bottom: CARD_PADDING })
            .clip(true)
          }
        }
        .width('100%')
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.palette().bgCard)
    .clip(true)
  }
}
