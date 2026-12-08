/**
 * AccountTabView.ets — 多开账号 tab body of the Control Hub (Phase 2C).
 *
 * Contains one ultra-slim isolation status strip, the live switch-progress
 * banner, the compact account card list, an inline rename bar, and the bottom
 * action bar. This tab is injected into ControlHubSheet through its
 * accountsTabBuilder slot, so it never leaks into the hub's compile surface.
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
  CARD_RADIUS,
  CARD_BORDER,
  FONT_CAPTION,
  FONT_BODY_SM,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette
} from '../theme/DesignTokens';
import { AccountCard } from './AccountCard';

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
  /** Brief lock so rapid 新建账号 taps cannot create duplicate accounts. */
  @State private createBusy: boolean = false;

  /** Scroller for the account List — used to reveal the rename bar. */
  private listScroller: Scroller = new Scroller();
  private createBusyTimer: number = -1;
  private renameFocusTimer: number = -1;
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearCreateBusyTimer();
    if (this.renameFocusTimer !== -1) {
      clearTimeout(this.renameFocusTimer);
      this.renameFocusTimer = -1;
    }
  }

  private clearCreateBusyTimer(): void {
    if (this.createBusyTimer !== -1) {
      clearTimeout(this.createBusyTimer);
      this.createBusyTimer = -1;
    }
  }

  /** Debounced create: one account per deliberate tap, never a burst. */
  private handleCreateProfile(): void {
    if (this.createBusy) {
      return;
    }
    this.createBusy = true;
    this.onCreateProfile();
    this.clearCreateBusyTimer();
    this.createBusyTimer = setTimeout(() => {
      this.createBusyTimer = -1;
      this.createBusy = false;
    }, 700);
  }

  /**
   * Scrolls the rename bar into view and focuses its input. The bar is a
   * ListItem above the cards, so a scrolled-down list used to hide it.
   */
  private revealRenameBar(): void {
    if (this.renameFocusTimer !== -1) {
      clearTimeout(this.renameFocusTimer);
    }
    this.renameFocusTimer = setTimeout(() => {
      this.renameFocusTimer = -1;
      if (this.disposed) {
        return;
      }
      try {
        this.listScroller.scrollToIndex(0);
      } catch (err) {
        // List not laid out yet — the bar still renders at the top.
      }
      try {
        this.getUIContext().getFocusController().requestFocus('accountRenameInput');
      } catch (err) {
        // Focus is best-effort; the input remains tappable.
      }
    }, 120);
  }

  /** Confirmation dialog shared by 清空会话 / 删除账号. */
  private showConfirm(title: string, message: string, confirmLabel: string,
    onConfirm: () => void): void {
    const params: AlertDialogParamWithButtons = {
      title: title,
      message: message,
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: confirmLabel,
        fontColor: this.palette().danger,
        action: onConfirm
      }
    };
    // The action sheet is still dismissing when its action callback fires;
    // present the alert on the next beat so the two surfaces never race.
    setTimeout(() => {
      if (this.disposed) {
        return;
      }
      this.getUIContext().showAlertDialog(params);
    }, 250);
  }

  private confirmClearSession(profile: MuseAccountProfile): void {
    this.showConfirm('清空会话', '确定清空「' + profile.name + '」的全部会话数据？该账号将退出登录。',
      '清空', (): void => {
        this.onClearSession(profile.id);
      });
  }

  private confirmDeleteProfile(profile: MuseAccountProfile): void {
    this.showConfirm('删除账号', '确定删除「' + profile.name + '」？该账号的隔离会话与指纹将一并移除。',
      '删除', (): void => {
        this.onDeleteProfile(profile.id);
      });
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private isSwitchInProgress(): boolean {
    return this.switchProgress.stage === SwitchProgressStage.CAPTURING
      || this.switchProgress.stage === SwitchProgressStage.WIPING
      || this.switchProgress.stage === SwitchProgressStage.RESTORING
      || this.switchProgress.stage === SwitchProgressStage.REMOUNTING;
  }

  /** True when every isolation guarantee currently holds. */
  private isolationHealthy(): boolean {
    return this.auditState.cookieIsolated
      && this.auditState.storageIsolated
      && this.auditState.usMobileFingerprintActive
      && this.auditState.webrtcUdpBlocked;
  }

  private listKeyFor(profile: MuseAccountProfile): string {
    // Every field a card paints participates in the key, including the
    // active flag and the theme, so a switch/rename/theme flip repaints the
    // exact rows that changed instead of reusing a stale card.
    return profile.id + '_' + profile.name + '_' + profile.fingerprint.fingerprintHash
      + '_' + profile.cookieCount.toString()
      + '_' + (profile.id === this.activeProfileId ? 'a' : 'i')
      + '_' + (this.isDark ? 'd' : 'l');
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
            this.revealRenameBar();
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
            this.confirmClearSession(profile);
          }
        },
        {
          title: '删除账号',
          action: (): void => {
            this.confirmDeleteProfile(profile);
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

  /**
   * Ultra-slim isolation status strip (34vp) — replaces the old multi-row
   * shield card that ate half of the half-screen sheet.
   */
  @Builder
  private statusStrip() {
    Row() {
      Text(this.isolationHealthy() ? '✓' : '!')
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_BOLD)
        .fontColor(this.isolationHealthy() ? this.palette().success : this.palette().warning)

      Text('独立会话 · 美区移动指纹 · 防泄漏')
        .fontSize(FONT_CAPTION)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.palette().textSecondary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .margin({ left: SPACE_XS })
    }
    .width('100%')
    .height(32)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .borderRadius(RADIUS_PILL)
    .backgroundColor(this.palette().bgElevated)
    .alignItems(VerticalAlign.Center)
    .accessibilityText('隔离防护状态，' + (this.isolationHealthy() ? '全部正常' : '存在异常'))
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
    .height(32)
    .padding({ left: SPACE_MD, right: SPACE_MD })
    .borderRadius(RADIUS_SM)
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
        .id('accountRenameInput')
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textPrimary)
        .placeholderColor(this.palette().textMuted)
        .backgroundColor(this.palette().bgElevated)
        .borderRadius(RADIUS_SM)
        .height(36)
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
          .height(40)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .onClick(() => {
            this.cancelRename();
          })
          .accessibilityText('取消重命名')

        Button('保存')
          .fontSize(FONT_BODY_SM)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accent)
          .height(40)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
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
    .borderRadius(CARD_RADIUS)
    .backgroundColor(this.palette().bgCard)
    .border({ width: CARD_BORDER, color: this.palette().accent })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column() {
      List({ space: 8, scroller: this.listScroller }) {
        // --- Ultra-slim isolation status strip ---
        ListItem() {
          this.statusStrip()
        }
        .width('100%')

        // --- Inline switch progress banner ---
        if (this.isSwitchInProgress()) {
          ListItem() {
            this.switchBanner()
          }
          .width('100%')
        }

        // --- Inline rename bar ---
        if (this.renamingProfileId !== '') {
          ListItem() {
            this.renameBar()
          }
          .width('100%')
        }

        // --- Compact account cards ---
        ForEach(this.profiles, (profile: MuseAccountProfile) => {
          ListItem() {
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
          ListItem() {
            Text('暂无账号')
              .fontSize(FONT_BODY_SM)
              .fontColor(this.palette().textMuted)
              .width('100%')
              .textAlign(TextAlign.Center)
              .margin({ top: SPACE_LG })
          }
          .width('100%')
        }
      }
      .scrollBar(BarState.Off)
      // Official sheet gesture handoff: a swipe-up in the half-screen sheet
      // expands the sheet to full-screen first, then scrolls the tab content.
      .nestedScroll({
        scrollForward: NestedScrollMode.PARENT_FIRST,
        scrollBackward: NestedScrollMode.SELF_FIRST
      })
      .width('100%')
      .layoutWeight(1)
      .padding({ left: SPACE_LG, right: SPACE_LG, top: 12, bottom: SPACE_XL })

      // --- Bottom action bar: 3 equal buttons, 无痕 always visible ---
      Row() {
        Button('＋ 新建账号')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_SEMI)
          .fontColor('#FFFFFF')
          .backgroundColor(this.palette().accent)
          .height(44)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .enabled(!this.createBusy)
          .onClick(() => {
            this.handleCreateProfile();
          })
          .accessibilityText('新建独立美区账号')

        Button('无痕')
          .fontSize(FONT_BODY_SM)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(44)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .margin({ left: SPACE_SM })
          .onClick(() => {
            this.onOpenIncognito();
          })
          .accessibilityText('打开无痕会话')

        Button('指纹自检')
          .fontSize(FONT_BODY_SM)
          .fontColor(this.palette().textPrimary)
          .backgroundColor(this.palette().bgElevated)
          .height(44)
          .borderRadius(RADIUS_MD)
          .layoutWeight(1)
          .padding({ left: 0, right: 0 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .margin({ left: SPACE_SM })
          .onClick(() => {
            this.onOpenSelfTest();
          })
          .accessibilityText('打开指纹自检页')
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: SPACE_SM, bottom: 12 })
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
