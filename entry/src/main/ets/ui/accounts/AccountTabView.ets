/**
 * AccountTabView.ets — 多开账号 tab body of the Control Hub (Phase 2C).
 *
 * Contains the isolation shield badge grid, the live switch-progress banner,
 * the account card list, an inline rename bar, and the bottom action bar.
 * This tab is injected into ControlHubSheet through its accountsTabBuilder
 * slot, so it never leaks into the hub's compile surface.
 */
import {
  IsolationAuditState,
  MuseAccountProfile,
  ProfileSwitchProgress,
  SwitchProgressStage
} from '../../contracts/ProfileContracts';
import {
  Palette,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  SPACE_LG,
  SPACE_XL,
  RADIUS_SM,
  RADIUS_MD,
  RADIUS_PILL,
  FONT_CAPTION,
  FONT_BODY_SM,
  FONT_BODY,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  TOUCH_TARGET,
  getPalette
} from '../theme/DesignTokens';
import { AccountCard } from './AccountCard';

/** One badge cell of the isolation shield grid. */
@Component
struct ShieldBadge {
  @Prop labelText: string = '';
  @Prop isOk: boolean = true;
  @Prop isDark: boolean = false;

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  build() {
    Row() {
      Text(this.isOk ? '✓' : '!')
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.isOk ? this.palette().success : this.palette().warning)

      Text(this.labelText)
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.isOk ? this.palette().success : this.palette().warning)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: SPACE_XS })
    }
    .height(28)
    .padding({ left: SPACE_SM, right: SPACE_SM })
    .borderRadius(RADIUS_PILL)
    .backgroundColor(this.palette().bgElevated)
    .alignItems(VerticalAlign.Center)
    .accessibilityText(this.labelText + (this.isOk ? '，正常' : '，异常'))
  }
}

@Component
export struct AccountTabView {
  /** All account profiles. */
  @Prop profiles: Array<MuseAccountProfile> = [];
  /** Currently active profile id. */
  @Prop activeProfileId: string = '';
  /** Live isolation audit snapshot. */
  @Prop auditState: IsolationAuditState = defaultAuditState();
  /** Live profile-switch progress (visible during switching stages). */
  @Prop switchProgress: ProfileSwitchProgress = defaultSwitchProgress();
  /** Current color mode. */
  @Prop isDark: boolean = false;

  // Callbacks wired by the host page.
  onSwitchProfile: (profileId: string) => void = (profileId: string): void => {
  };
  onCreateProfile: () => void = (): void => {
  };
  onOpenIncognito: () => void = (): void => {
  };
  onEditFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onRenameProfile: (profileId: string, newName: string) => void =
    (profileId: string, newName: string): void => {
    };
  onRegenerateFingerprint: (profileId: string) => void = (profileId: string): void => {
  };
  onClearSession: (profileId: string) => void = (profileId: string): void => {
  };
  onDeleteProfile: (profileId: string) => void = (profileId: string): void => {
  };
  onOpenSelfTest: () => void = (): void => {
  };

  @State private renamingProfileId: string = '';
  @State private renameDraftText: string = '';

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private isSwitchInProgress(): boolean {
    return this.switchProgress.stage === SwitchProgressStage.CAPTURING
      || this.switchProgress.stage === SwitchProgressStage.WIPING
      || this.switchProgress.stage === SwitchProgressStage.RESTORING
      || this.switchProgress.stage === SwitchProgressStage.REMOUNTING;
  }

  private listKeyFor(profile: MuseAccountProfile): string {
    return profile.id + '_' + profile.fingerprint.fingerprintHash + '_' + profile.cookieCount.toString();
  }

  private openQuickMenu(profile: MuseAccountProfile): void {
    this.getUIContext().showActionSheet({
      title: profile.name,
      message: '指纹与会话管理',
      sheets: [
        {
          title: '指纹详情与修改',
          action: (): void => {
            this.onEditFingerprint(profile.id);
          }
        },
        {
          title: '重命名',
          action: (): void => {
            this.renamingProfileId = profile.id;
            this.renameDraftText = profile.name;
          }
        },
        {
          title: '随机新指纹',
          action: (): void => {
            this.onRegenerateFingerprint(profile.id);
          }
        },
        {
          title: '清空会话',
          action: (): void => {
            this.onClearSession(profile.id);
          }
        },
        {
          title: '删除账号',
          action: (): void => {
            this.onDeleteProfile(profile.id);
          }
        }
      ],
      cancel: (): void => {
      }
    });
  }

  private commitRename(): void {
    const trimmedName: string = this.renameDraftText.trim();
    if (this.renamingProfileId !== '' && trimmedName !== '') {
      this.onRenameProfile(this.renamingProfileId, trimmedName);
    }
    this.renamingProfileId = '';
    this.renameDraftText = '';
  }

  private cancelRename(): void {
    this.renamingProfileId = '';
    this.renameDraftText = '';
  }

  @Builder
  private shieldCard() {
    Column() {
      Row() {
        Text('隔离防护盾')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(this.palette().textPrimary)
      }
      .width('100%')

      Row() {
        ShieldBadge({
          labelText: 'Cookie 隔离',
          isOk: this.auditState.cookieIsolated,
          isDark: this.isDark
        })
        ShieldBadge({
          labelText: 'Storage 隔离',
          isOk: this.auditState.storageIsolated,
          isDark: this.isDark
        })
      }
      .width('100%')
      .margin({ top: SPACE_SM })

      Row() {
        ShieldBadge({
          labelText: '美区移动指纹',
          isOk: this.auditState.usMobileFingerprintActive,
          isDark: this.isDark
        })
        ShieldBadge({
          labelText: 'WebRTC 防泄漏',
          isOk: this.auditState.webrtcUdpBlocked,
          isDark: this.isDark
        })
      }
      .width('100%')
      .margin({ top: SPACE_SM })
    }
    .width('100%')
    .padding(SPACE_MD)
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
    .border({ width: 0.5, color: this.palette().border })
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private switchBanner() {
    Row() {
      Text('⏳')
        .fontSize(FONT_BODY_SM)
      Text(this.switchProgress.message)
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().accent)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ left: SPACE_SM })
        .layoutWeight(1)
    }
    .width('100%')
    .height(36)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgElevated)
    .alignItems(VerticalAlign.Center)
    .accessibilityText('切换进度 ' + this.switchProgress.message)
  }

  @Builder
  private renameBar() {
    Column() {
      Text('重命名账号')
        .fontSize(FONT_BODY_SM)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(this.palette().textPrimary)

      TextInput({ text: this.renameDraftText, placeholder: '输入新名称' })
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textPrimary)
        .placeholderColor(this.palette().textMuted)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(RADIUS_SM)
        .height(40)
        .maxLength(24)
        .margin({ top: SPACE_SM })
        .onChange((value: string) => {
          this.renameDraftText = value;
        })
        .onSubmit(() => {
          this.commitRename();
        })
        .accessibilityText('重命名输入框')

      Row() {
        Button('取消')
          .fontSize(FONT_BODY_SM)
          .fontColor(this.palette().textSecondary)
          .backgroundColor(this.palette().bgElevated)
          .height(36)
          .layoutWeight(1)
          .onClick(() => {
            this.cancelRename();
          })
          .accessibilityText('取消重命名')

        Button('保存')
          .fontSize(FONT_BODY_SM)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accent)
          .height(36)
          .layoutWeight(1)
          .margin({ left: SPACE_SM })
          .onClick(() => {
            this.commitRename();
          })
          .accessibilityText('保存重命名')
      }
      .margin({ top: SPACE_SM })
    }
    .width('100%')
    .padding(SPACE_MD)
    .borderRadius(RADIUS_MD)
    .backgroundColor(this.palette().bgCard)
    .border({ width: 0.5, color: this.palette().accent })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      Scroll() {
        Column() {
          // --- Isolation shield card ---
          this.shieldCard()

          // --- Inline switch progress banner ---
          if (this.isSwitchInProgress()) {
            Column() {
              this.switchBanner()
            }
            .width('100%')
            .margin({ top: SPACE_MD })
          }

          // --- Inline rename bar ---
          if (this.renamingProfileId !== '') {
            Column() {
              this.renameBar()
            }
            .width('100%')
            .margin({ top: SPACE_MD })
          }

          // --- Account card list ---
          Column() {
            ForEach(this.profiles, (profile: MuseAccountProfile) => {
              Column() {
                AccountCard({
                  profile: profile,
                  isActive: profile.id === this.activeProfileId,
                  isDark: this.isDark,
                  onCardTapped: (): void => {
                    this.onSwitchProfile(profile.id);
                  },
                  onActionTapped: (): void => {
                    this.openQuickMenu(profile);
                  }
                })
              }
              .width('100%')
            }, (profile: MuseAccountProfile) => {
              return this.listKeyFor(profile);
            })

            if (this.profiles.length === 0) {
              Text('暂无账号，点击下方按钮新建独立美区账号')
                .fontSize(FONT_BODY_SM)
                .fontColor(this.palette().textMuted)
                .margin({ top: SPACE_LG })
            }
          }
          .width('100%')
          .margin({ top: SPACE_MD })

          Blank()
            .height(SPACE_XL)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding(SPACE_LG)
      }
      .scrollable(ScrollDirection.Vertical)
      .scrollBar(BarState.Off)
      // Official sheet gesture handoff: a swipe-up in the half-screen sheet
      // expands the sheet to full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .width('100%')
      .layoutWeight(1)
      .align(Alignment.TopStart)

      // --- Bottom action bar ---
      Row() {
        Button('＋ 新建独立美区账号')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_SEMI)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accent)
          .height(TOUCH_TARGET)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .onClick(() => {
            this.onCreateProfile();
          })
          .accessibilityText('新建独立美区账号')

        Button('指纹自检页')
          .fontSize(FONT_BODY_SM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(TOUCH_TARGET)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .margin({ left: SPACE_SM })
          .onClick(() => {
            this.onOpenSelfTest();
          })
          .accessibilityText('打开指纹自检页')
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: SPACE_LG })
    }
    .width('100%')
    .height('100%')
  }
}

/** Fallback audit state used only before the host supplies one. */
function defaultAuditState(): IsolationAuditState {
  const state: IsolationAuditState = {
    cookieIsolated: false,
    storageIsolated: false,
    usMobileFingerprintActive: false,
    webrtcUdpBlocked: false,
    serviceWorkerDisabled: false,
    activeProfileId: '',
    activeFingerprintHash: ''
  };
  return state;
}

/** Fallback switch progress used only before the host supplies one. */
function defaultSwitchProgress(): ProfileSwitchProgress {
  const progress: ProfileSwitchProgress = {
    stage: SwitchProgressStage.IDLE,
    message: '',
    targetProfileId: ''
  };
  return progress;
}
