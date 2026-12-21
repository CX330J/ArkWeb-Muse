import { DropdownIndicator } from '../proxy/ProxyUiWidgets';
import { AppCoordinator } from '../../app/AppCoordinator';
import { CloudPushView, emptyCloudPushView } from '../../core/notifications/CloudPushService';
import { clearNotificationHistory, loadNotificationHistory, NotificationHistoryItem } from '../../core/notifications/NotificationHistoryStore';
import { copyPushPayload } from '../../core/notifications/PushTokenStore';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  DROPDOWN_ANIM_MS, dropdownCurve, dropdownExpandTransition,
  BADGE, BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS,
  BUTTON_PRIMARY, BUTTON_PRIMARY_HEIGHT, BUTTON_PRIMARY_RADIUS, CAPTION,
  CARD_BORDER, CARD_GAP, CARD_PADDING, CARD_RADIUS, COMPACT_INSETS,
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
  @State private historyVisible: boolean = false;
  @State private historyItems: Array<NotificationHistoryItem> = [];
  private disposed: boolean = true;
  private reloadToken: number = 0;
  private lifecycleEpoch: number = 0;
  private notifyCountdownTimer: number = -1;

  aboutToAppear(): void {
    this.disposed = false;
    this.historyItems = loadNotificationHistory();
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
    this.historyVisible = false;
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
    this.historyVisible = false;
    this.historyItems = loadNotificationHistory();
    this.clearNotifyCountdownTimer();
    const cached: CloudPushView | undefined = profileCache.get(this.profileId);
    this.viewState = cached === undefined ? emptyCloudPushView() : cached;
    this.statusLoaded = cached !== undefined;
    this.warmDeviceRegistration();
    this.reload();
  }

  private warmDeviceRegistration(): void {
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) { return; }
    coordinator.warmCloudNotifyDevice(this.profileId).catch((): void => {});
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
    if (this.viewState.notifyPaired) { return '已绑定'; }
    return '未连接';
  }

  private async run(action: () => Promise<void>, message: string, error: string,
    refresh: boolean = true): Promise<void> {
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
    if (refresh) { this.reload(); }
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
      this.reload();
    }, '连接提示词已复制，粘贴给 Muse 即可绑定', '生成失败，请检查通知权限和网关连接', false);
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
    }, '通知偏好已保存', '设置未同步，请联网后重试');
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

  private openNotificationHistory(): void {
    this.historyItems = loadNotificationHistory();
    this.historyVisible = true;
  }

  private closeNotificationHistory(): void {
    this.historyVisible = false;
  }

  private clearNotificationHistoryItems(): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    clearNotificationHistory().then((): void => {
      if (!this.disposed) {
        this.historyItems = [];
        this.status = '通知历史已清空';
      }
    }).catch((): void => {
      if (!this.disposed) {
        this.status = '清空失败，请重试';
      }
    }).finally((): void => {
      if (!this.disposed) {
        this.busy = false;
      }
    });
  }

  private historyTime(timestamp: number): string {
    const date: Date = new Date(timestamp);
    const month: number = date.getMonth() + 1;
    const day: number = date.getDate();
    const hour: number = date.getHours();
    const minute: number = date.getMinutes();
    return month.toString() + '/' + day.toString() + ' ' +
      (hour < 10 ? '0' : '') + hour.toString() + ':' +
      (minute < 10 ? '0' : '') + minute.toString();
  }

  @Builder
  private notificationHistoryDetails() {
    Column({ space: CARD_GAP }) {
      Row({ space: SPACE_SM }) {
        Button('返回', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(this.palette().bgElevated)
          .fontColor(this.palette().accent)
          .onClick(() => { this.closeNotificationHistory(); })
        Text('通知历史')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
          .layoutWeight(1)
        Button('清空', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(this.palette().bgElevated)
          .fontColor(this.palette().danger)
          .enabled(!this.busy && this.historyItems.length > 0)
          .onClick(() => { this.clearNotificationHistoryItems(); })
      }
      .width('100%')

      if (this.historyItems.length === 0) {
        Text('暂无通知历史')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
          .width('100%')
      } else {
        Scroll() {
          Column({ space: CARD_GAP }) {
            ForEach(this.historyItems, (item: NotificationHistoryItem) => {
              Row({ space: SPACE_SM }) {
                Column({ space: 2 }) {
                  Text(item.title)
                    .fontSize(TITLE_ROW)
                    .fontWeight(WEIGHT_MEDIUM)
                    .fontColor(this.palette().textPrimary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                  Text(item.body.length > 0 ? item.body : '已打开后台推送通知')
                    .fontSize(CAPTION)
                    .fontWeight(WEIGHT_REGULAR)
                    .fontColor(this.palette().textSecondary)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                Text(this.historyTime(item.timestamp))
                  .fontSize(CAPTION)
                  .fontWeight(WEIGHT_REGULAR)
                  .fontColor(this.palette().textTertiary)
                if (item.threadId.length > 0) {
                  Text('›')
                    .fontSize(TITLE_ROW)
                    .fontColor(this.palette().accent)
                }
              }
              .width('100%')
              .padding({ top: SPACE_SM, bottom: SPACE_SM })
              .onClick(() => {
                if (item.threadId.length > 0) {
                  this.coordinator?.openNotificationHistoryThread(item.threadId);
                  this.closeNotificationHistory();
                }
              })
            }, (item: NotificationHistoryItem): string => item.id)
          }
          .width('100%')
        }
        .width('100%')
        .height(260)
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
  }

  @Builder
  private pushDetails() {
    if (this.historyVisible) {
      this.notificationHistoryDetails();
    } else {
      this.pushSettingsDetails();
    }
  }

  @Builder
  private pushSettingsDetails() {
    Column({ space: CARD_GAP }) {
      Text('任务完成和重要提醒会推送到这台手机。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.palette().textSecondary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })

      if (this.notifyCode.length > 0 && !this.viewState.notifyPaired) {
        Row({ space: SPACE_SM }) {
          Text(this.notifyCode)
            .fontSize(TITLE_ROW)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.palette().textPrimary)
            .layoutWeight(1)
          Text(this.notifyPromptValid() ? this.notifyCountdownLabel() : '已过期')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textSecondary)
          Button('重新复制', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .backgroundColor(this.palette().bgElevated)
            .fontColor(this.palette().accent)
            .enabled(!this.busy && this.notifyPromptValid())
            .onClick(() => { this.copyNotifyPrompt(); })
        }
        .width('100%')
      }

      if (this.viewState.supported && this.viewState.configured) {
        Button(this.busy ? '生成中…' : (this.viewState.notifyPaired ? '重新绑定' : '复制给 Muse'),
          { type: ButtonType.Normal })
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

        Row({ space: SPACE_SM }) {
          Text('通知历史')
            .fontSize(TITLE_ROW)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.palette().textPrimary)
            .layoutWeight(1)
          Text(this.historyItems.length.toString())
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(this.palette().textTertiary)
          Text('›')
            .fontSize(TITLE_ROW)
            .fontColor(this.palette().accent)
        }
        .width('100%')
        .padding({ top: SPACE_SM, bottom: SPACE_SM })
        .onClick(() => { this.openNotificationHistory(); })

        if (this.viewState.notifyPaired) {
          Row({ space: SPACE_SM }) {
            Text('接收后台推送')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.viewState.notifyEnabled })
              .selectedColor(this.palette().accent)
              .enabled(!this.busy)
              .onChange((enabled: boolean): void =>
                this.changeNotifyPreferences(enabled, this.viewState.notifyShowBody))
          }
          .width('100%')

          Row({ space: SPACE_SM }) {
            Text('通知显示摘要')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(this.palette().textPrimary)
              .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.viewState.notifyShowBody })
              .selectedColor(this.palette().accent)
              .enabled(!this.busy)
              .onChange((showBody: boolean): void =>
                this.changeNotifyPreferences(this.viewState.notifyEnabled, showBody))
          }
          .width('100%')

          Button('解除绑定', { type: ButtonType.Normal })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .fontSize(BUTTON_COMPACT)
            .fontWeight(WEIGHT_MEDIUM)
            .height(BUTTON_COMPACT_HEIGHT)
            .borderRadius(BUTTON_COMPACT_RADIUS)
            .padding(COMPACT_INSETS)
            .backgroundColor(this.palette().bgElevated)
            .fontColor(this.palette().danger)
            .enabled(!this.busy)
            .onClick(() => { this.revokeNotifyPairing(); })
        }
      } else {
        Text(this.viewState.supported ? '推送网关尚未配置。' : '请在支持华为 Push Kit 的手机上开通。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
      }

      if (this.status.length > 0) {
        Text(this.status)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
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
          .fontSize(BADGE)
          .fontWeight(WEIGHT_MEDIUM)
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
              Text(this.loading ? '读取中…' : LOAD_ERROR)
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
                  .backgroundColor(this.palette().bgElevated)
                  .fontColor(this.palette().accent)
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
