import { AppCoordinator } from '../../app/AppCoordinator';
import { CLOUD_PUSH_NOTIFY_PROFILE_ID } from '../../core/constants/StorageKeys';
import { CloudPushView, emptyCloudPushView } from '../../core/notifications/CloudPushService';
import { copyPushPayload } from '../../core/notifications/PushTokenStore';
import {
  BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS, CAPTION,
  CARD_BORDER, CARD_PADDING, CARD_RADIUS, COMPACT_INSETS,
  Palette, TITLE_ROW, WEIGHT_MEDIUM, WEIGHT_REGULAR, getPalette
} from '../theme/DesignTokens';

interface CachedNotifyPairing {
  prompt: string;
  expiresAt: number;
}

const profileCache: Map<string, CloudPushView> = new Map<string, CloudPushView>();
const pairingCache: Map<string, CachedNotifyPairing> = new Map<string, CachedNotifyPairing>();
const CACHE_LIMIT: number = 64;

@Component
export struct CloudPushPanel {
  @Prop @Watch('onProfileChanged') profileId: string = '';
  @Prop isDark: boolean = false;
  coordinator: AppCoordinator | null = null;

  @State private viewState: CloudPushView = emptyCloudPushView();
  @State private statusLoaded: boolean = false;
  @State private loading: boolean = false;
  @State private status: string = '';
  @State private busy: boolean = false;
  @State private notifyPrompt: string = '';
  @State private notifyExpiresAt: number = 0;
  @StorageLink(CLOUD_PUSH_NOTIFY_PROFILE_ID) private notifyPairedProfileIdForAccounts: string = '';
  private disposed: boolean = true;
  private reloadToken: number = 0;
  private lifecycleEpoch: number = 0;
  private pairingFlight: Promise<CachedNotifyPairing> | null = null;
  private pairingFlightProfile: string = '';

  aboutToAppear(): void {
    this.disposed = false;
    this.onProfileChanged();
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.reloadToken++;
    this.notifyPrompt = '';
    this.notifyExpiresAt = 0;
    this.pairingFlight = null;
    this.pairingFlightProfile = '';
  }

  private onProfileChanged(): void {
    this.lifecycleEpoch++;
    this.reloadToken++;
    this.busy = false;
    this.loading = false;
    this.status = '';
    const cached: CloudPushView | undefined = profileCache.get(this.profileId);
    this.viewState = cached === undefined ? emptyCloudPushView() : cached;
    this.statusLoaded = cached !== undefined;
    const pairing: CachedNotifyPairing | undefined = pairingCache.get(this.profileId);
    if (cached !== undefined && cached.notifyPaired) {
      this.clearPairingPrompt(this.profileId);
    } else if (pairing !== undefined && Date.now() / 1000 < pairing.expiresAt) {
      this.notifyPrompt = pairing.prompt;
      this.notifyExpiresAt = pairing.expiresAt;
    } else {
      this.clearPairingPrompt(this.profileId);
    }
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

  private clearPairingPrompt(profile: string): void {
    pairingCache.delete(profile);
    this.notifyPrompt = '';
    this.notifyExpiresAt = 0;
  }

  private clearPairingFlight(flight: Promise<CachedNotifyPairing>): void {
    if (this.pairingFlight === flight) {
      this.pairingFlight = null;
      this.pairingFlightProfile = '';
    }
  }

  private requestPairing(profile: string, epoch: number): Promise<CachedNotifyPairing> {
    if (this.pairingFlight !== null && this.pairingFlightProfile === profile) {
      return this.pairingFlight;
    }
    const coordinator: AppCoordinator | null = this.coordinator;
    if (coordinator === null) {
      return Promise.reject(new Error('后台推送暂不可用'));
    }
    const flight: Promise<CachedNotifyPairing> = coordinator.createCloudNotifyPairing(profile)
      .then((pairing): CachedNotifyPairing => {
        const cached: CachedNotifyPairing = { prompt: pairing.prompt, expiresAt: pairing.expiresAt };
        if (this.isCurrentProfile(epoch)) {
          pairingCache.set(profile, cached);
          this.notifyPrompt = cached.prompt;
          this.notifyExpiresAt = cached.expiresAt;
        }
        return cached;
      });
    this.pairingFlight = flight;
    this.pairingFlightProfile = profile;
    flight.then((): void => this.clearPairingFlight(flight),
      (): void => this.clearPairingFlight(flight));
    return flight;
  }

  private prefetchPairing(profile: string, epoch: number): void {
    if (!this.isCurrentProfile(epoch) || !this.viewState.notifyPaired) { return; }
    this.requestPairing(profile, epoch).catch((): void => {});
  }

  private async reload(preserveActionStatus: boolean = false): Promise<void> {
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
      this.viewState = state;
      this.notifyPairedProfileIdForAccounts = state.notifyPairedProfileId;
      this.statusLoaded = true;
      if (!preserveActionStatus) { this.status = ''; }
      if (state.notifyPaired) {
        this.clearPairingPrompt(profile);
        this.prefetchPairing(profile, this.lifecycleEpoch);
      }
    } catch (err) {
      if (!this.isCurrentReload(profile, token)) { return; }
      this.status = '暂时无法读取后台推送状态';
    } finally {
      if (this.isCurrentReload(profile, token)) {
        this.loading = false;
      }
    }
  }

  private stateLabel(): string {
    if (!this.statusLoaded) { return this.loading ? '读取中…' : '未绑定'; }
    return this.viewState.notifyPaired ? '已绑定' : '未绑定';
  }

  private async run(action: () => Promise<void>, message: string, error: string,
    refresh: boolean = true, preserveStatusOnRefresh: boolean = false): Promise<void> {
    if (this.busy || this.disposed) { return; }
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
    if (refresh) { this.reload(preserveStatusOnRefresh); }
  }

  private notifyPromptValid(): boolean {
    return this.notifyPrompt.length > 0 && Date.now() / 1000 < this.notifyExpiresAt;
  }

  private async copyPrompt(prompt: string, expiresAt: number, epoch: number): Promise<void> {
    await copyPushPayload(
      (): Promise<string> => Promise.resolve(prompt),
      (): boolean => this.isCurrentProfile(epoch) && this.notifyExpiresAt === expiresAt &&
        Date.now() / 1000 < expiresAt
    );
  }

  private connectMuse(): void {
    const profile: string = this.profileId;
    const epoch: number = this.lifecycleEpoch;
    if (this.notifyPromptValid()) {
      const prompt: string = this.notifyPrompt;
      const expiresAt: number = this.notifyExpiresAt;
      this.run((): Promise<void> => this.copyPrompt(prompt, expiresAt, epoch),
        '已复制，粘贴给 Muse 即可', '复制失败，请重新生成连接码');
      return;
    }
    this.status = '正在准备连接码…';
    this.run(async (): Promise<void> => {
      const pairing: CachedNotifyPairing = await this.requestPairing(profile, epoch);
      await this.copyPrompt(pairing.prompt, pairing.expiresAt, epoch);
    }, '已复制，粘贴给 Muse 即可', '生成失败，请检查通知权限和网关连接', false);
  }

  private unbindNotifyDevice(): void {
    const profile: string = this.profileId;
    const coordinator: AppCoordinator | null = this.coordinator;
    this.lifecycleEpoch++;
    this.pairingFlight = null;
    this.pairingFlightProfile = '';
    this.run(async (): Promise<void> => {
      if (coordinator === null) { throw new Error('后台推送暂不可用'); }
      await coordinator.revokeCloudNotifyDeviceKey(profile);
      this.clearPairingPrompt(profile);
      this.notifyPairedProfileIdForAccounts = '';
    }, '已解除绑定', '解绑未确认，请联网后重试', true, true);
  }

  private palette(): Palette { return getPalette(this.isDark); }

  build() {
    Row({ space: 12 }) {
      Column({ space: 2 }) {
        Text('后台推送')
          .fontSize(TITLE_ROW)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
        Text(this.status.length > 0 ? this.status : this.stateLabel())
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(this.palette().textSecondary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Row({ space: 6 }) {
        if (this.viewState.notifyPaired) {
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
            .onClick(() => { this.unbindNotifyDevice(); })
        }
        Button(this.busy ? '生成中…' : (this.viewState.notifyPaired ? '重新绑定' : '复制给 Muse'),
          { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_COMPACT)
          .fontWeight(WEIGHT_MEDIUM)
          .height(BUTTON_COMPACT_HEIGHT)
          .borderRadius(BUTTON_COMPACT_RADIUS)
          .padding(COMPACT_INSETS)
          .backgroundColor(this.palette().bgElevated)
          .fontColor(this.palette().accent)
          .enabled(!this.busy && this.viewState.supported && this.viewState.configured)
          .onClick(() => { this.connectMuse(); })
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().border })
    .borderRadius(CARD_RADIUS)
    .accessibilityText('后台推送 ' + this.stateLabel())
  }
}
