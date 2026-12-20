import { common } from '@kit.AbilityKit';
import { copyRegistration } from '../../core/notifications/PersonalPush';
import { MuseAccountProfile } from '../../contracts/ProfileContracts';
import { bindInvitation, boundProfile, changeTimer, forgetBinding, readTimer, TimerReport } from '../../core/notifications/MuseTimer';
import { getPalette, CARD_BORDER, CARD_PADDING, CARD_RADIUS, CAPTION, TITLE_SECTION,
  WEIGHT_REGULAR, WEIGHT_MEDIUM, BODY, CONTROL_RADIUS, FIELD_HEIGHT, FIELD_PLACEHOLDER, COMPACT_INSETS,
  WEIGHT_SEMI, BUTTON_COMPACT, BUTTON_COMPACT_HEIGHT, BUTTON_COMPACT_RADIUS } from '../theme/DesignTokens';

@Component
export struct PersonalPushPanel {
  @Prop isDark: boolean = false;
  @Prop @Watch('profileChanged') profile: string = '';
  @Prop profiles: Array<MuseAccountProfile> = [];
  onModeChanged: () => void = (): void => {};
  @State private ownerId: string = '';
  @State private askForget: boolean = false;
  @StorageProp('musePersonalPushStatus') phoneStatus: string = '';
  @State private busy: boolean = false;
  @State private known: boolean = false;
  @State private timerOn: boolean = false;
  @State private incomplete: boolean = false;
  @State private showBind: boolean = false;
  @State private code: string = '';
  @State private status: string = '正在核对云端状态';
  @State private feedback: string = '';
  private disposed: boolean = true;
  private lifecycleEpoch: number = 0;

  aboutToAppear(): void {
    this.disposed = false;
    this.profileChanged();
  }

  private profileChanged(): void {
    this.lifecycleEpoch++;
    this.ownerId = boundProfile();
    this.code = '';
    this.showBind = false;
    this.known = false;
    this.incomplete = false;
    this.askForget = false;
    this.feedback = '';
    if (!this.ownerId || this.ownerId === this.profile) { this.apply('read'); }
  }

  private accountLabel(id: string): string {
    for (let i = 0; i < this.profiles.length; i++) {
      if (this.profiles[i].id === id) {
        return '账号 ' + (i + 1).toString() + ' · ' + this.profiles[i].name;
      }
    }
    return '原绑定账号不可用';
  }

  private async forget(): Promise<void> {
    if (this.busy || !this.known || this.timerOn || this.incomplete) { return; }
    if (!this.askForget) { this.askForget = true; return; }
    this.busy = true;
    try {
      await forgetBinding(this.context(), this.profile);
      this.known = false;
      this.ownerId = '';
      this.status = '已解除绑定，本机专用授权已移除';
      this.showBind = true;
      this.feedback = '';
    } catch (e) {
      this.feedback = '未能解除绑定，请核对云端关闭状态';
    } finally {
      this.askForget = false;
      this.busy = false;
      this.onModeChanged();
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
    this.code = '';
  }

  private context(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private confirm(r: TimerReport): void {
    this.incomplete = !r.enabled && !r.clean;
    this.timerOn = r.enabled;
    this.known = true;
    if (this.incomplete) {
      this.status = r.scheduled ? '云端配置未完成，请先关闭并清除' : '已停止检查，云端资料待清除';
    } else {
      this.status = r.enabled ? '已开启 · 云端定时检查' : '已关闭 · 云端资料已清除';
    }
  }

  private async apply(action: string): Promise<void> {
    if (this.busy) { return; }
    this.busy = true;
    this.feedback = '';
    this.askForget = false;
    this.status = action === 'off' ? '正在停用并清除云端资料' :
      (action === 'on' ? '正在登记授权和推送地址' : '正在核对云端状态');
    try {
      if (action === 'bind') {
        const input = this.code.trim();
        this.code = '';
        this.confirm(await bindInvitation(this.context(), input, this.profile));
        this.ownerId = boundProfile();
        this.showBind = false;
      } else if (action === 'read') {
        this.confirm(await readTimer(this.context(), this.profile));
      } else {
        this.confirm(await changeTimer(this.context(), action === 'on', this.profile));
      }
    } catch (e) {
      const message = (e as Error).message;
      this.known = false;
      if (message === 'unbound') {
        this.status = '尚未绑定云端推送';
        this.showBind = true;
      } else {
        this.status = '未能确认云端状态，请刷新';
        if (message === 'direct-push-active') {
          this.feedback = '请先关闭此账号的云端 Muse 直推，再启用定时检查。';
        }
        if (action === 'bind') {
          this.feedback = message === 'previous' ? '请先关闭原账号的云端推送' : '绑定失败，请核对本机专用授权码';
        } else if ((action === 'off' || action === 'on') && message !== 'direct-push-active') {
          this.feedback = message === 'profile' ? '请切换到已绑定的账号' :
            (message === 'permission' ? '请先允许系统通知' : '操作未确认，请检查网络后重试');
        }
        if (action !== 'read') {
          try { this.confirm(await readTimer(this.context(), this.profile)); } catch (ignored) {}
        }
      }
    } finally {
      this.busy = false;
      this.onModeChanged();
    }
  }

  private async copyDevice(): Promise<void> {
    if (this.busy || this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const profile: string = this.profile;
    const isCurrent: () => boolean = (): boolean =>
      !this.disposed && epoch === this.lifecycleEpoch && profile === this.profile;
    this.busy = true;
    try {
      await copyRegistration(this.context(), isCurrent);
      if (isCurrent()) { this.feedback = '已复制加密的设备信息，仅交给邀请人'; }
    } catch (e) {
      if (isCurrent()) { this.feedback = '请允许系统通知后重试'; }
    } finally {
      this.busy = false;
      if (!this.disposed && epoch !== this.lifecycleEpoch &&
        (!this.ownerId || this.ownerId === this.profile)) {
        await this.apply('read');
      }
    }
  }

  @Builder
  private compact(label: string, run: () => void) {
    Button(label, { type: ButtonType.Normal })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .fontSize(BUTTON_COMPACT)
      .fontWeight(WEIGHT_MEDIUM)
      .height(BUTTON_COMPACT_HEIGHT)
      .borderRadius(BUTTON_COMPACT_RADIUS)
      .padding(COMPACT_INSETS)
      .responseRegion({ x: 0, y: -2, width: '100%', height: 36 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
      .backgroundColor(getPalette(this.isDark).bgElevated).fontColor(getPalette(this.isDark).accent)
      .enabled(!this.busy).onClick(() => { run(); })
  }

  build() {
    Column({ space: 9 }) {
      Row({ space: 12 }) {
        Text('云端定时检查')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(getPalette(this.isDark).textPrimary).layoutWeight(1)
        if (this.ownerId && this.ownerId !== this.profile) {
          Text('其他账号已绑定')
            .fontSize(CAPTION)
            .fontWeight(WEIGHT_REGULAR)
            .fontColor(getPalette(this.isDark).textSecondary)
        } else if (this.busy) {
          LoadingProgress().width(24).height(24).color(getPalette(this.isDark).accent)
        } else if (this.known && !this.incomplete) {
          Toggle({ type: ToggleType.Switch, isOn: this.timerOn })
            .id('museCloudTimer').accessibilityText('云端推送开关')
            .selectedColor(getPalette(this.isDark).accent)
            .onChange((on: boolean) => { if (on !== this.timerOn) { this.apply(on ? 'on' : 'off'); } })
        } else if (this.incomplete) {
          this.compact('关闭并清除', () => { this.apply('off'); })
        }
      }.width('100%')
      Text((this.ownerId ? '绑定账号 · ' : '当前账号 · ') + this.accountLabel(this.ownerId || this.profile))
        .id('museBoundAccount')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textPrimary)
        .lineHeight(20)
      if (this.ownerId && this.ownerId !== this.profile) {
        Text('请切回绑定账号管理云端推送。')
          .id('museOtherProfile')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .lineHeight(20)
          .fontColor(getPalette(this.isDark).textSecondary)
      } else {
      Text(this.status)
        .id('museTimerStatus')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(this.timerOn && this.known ? getPalette(this.isDark).accent : getPalette(this.isDark).textPrimary)
      Text('北京时间每天 08:00–23:00，每 5 分钟检查一次。点击通知可查看对应的主聊或侧聊。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary)
        .lineHeight(20)
      Text('开启后由云端推送，专用授权和推送地址加密上传至华为云香港区。关闭后删除云端资料，恢复本地通知设置。本机保留授权。')
        .fontSize(CAPTION)
        .fontWeight(WEIGHT_REGULAR)
        .fontColor(getPalette(this.isDark).textSecondary)
        .lineHeight(20)
      if (this.phoneStatus === '请允许系统通知' || this.phoneStatus === '当前系统不支持华为推送') {
        Text(this.phoneStatus)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(getPalette(this.isDark).textPrimary)
      }
      Row({ space: 8 }) {
        this.compact('刷新状态', () => { this.apply('read'); })
        if (!this.ownerId || (this.known && !this.timerOn && !this.incomplete)) {
        this.compact(this.showBind ? '收起' : '绑定授权', () => {
          this.showBind = !this.showBind;
          this.feedback = '';
          this.code = '';
        })
        }
        if (this.ownerId && this.known && !this.timerOn && !this.incomplete) {
          this.compact(this.askForget ? '确认解除' : '解除绑定', () => { this.forget(); })
        }
      }
      if (this.askForget) {
        Text('解除后会移除本机专用授权，换绑账号需要新的授权码。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(getPalette(this.isDark).textSecondary)
      }
      if (this.showBind && !this.timerOn) {
        Text('使用本人授权。设备信息只包含加密推送地址，授权码仅供本机使用。')
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(getPalette(this.isDark).textSecondary)
          .lineHeight(20)
        TextInput({ text: this.code, placeholder: '粘贴本机专用授权码' })
          .fontSize(BODY)
          .fontWeight(WEIGHT_REGULAR)
          .height(FIELD_HEIGHT)
          .placeholderFont(FIELD_PLACEHOLDER)
          .borderRadius(CONTROL_RADIUS)
          .type(InputType.Password).enableAutoFill(false).maxLength(5804).width('100%')
          .backgroundColor(getPalette(this.isDark).bgElevated)
          .fontColor(getPalette(this.isDark).textPrimary).enabled(!this.busy)
          .onChange((s: string) => { this.code = s; })
        Row({ space: 8 }) {
          this.compact('复制设备信息', () => { this.copyDevice(); })
          if (this.code.length > 0) {
            this.compact('确认绑定', () => { this.apply('bind'); })
          }
        }
      }
      if (this.feedback.length > 0) {
        Text(this.feedback)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(getPalette(this.isDark).textPrimary)
      }
      }
    }
    .width('100%').padding(CARD_PADDING).alignItems(HorizontalAlign.Start)
    .border({ width: CARD_BORDER, color: getPalette(this.isDark).border })
    .borderRadius(CARD_RADIUS).backgroundColor(getPalette(this.isDark).bgCard)
  }
}
