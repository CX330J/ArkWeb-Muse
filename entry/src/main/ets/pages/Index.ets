import { StartupLoadingView } from '../ui/shell/StartupLoadingView';
import { NetworkHandoffToast } from '../ui/shell/NetworkHandoffToast';
import { ProxyMode, ScreeningPhase, ProxyRuntimeState as CapsuleProxyState } from '../contracts/ProxyContracts';
/**
 * Index — Phase 3 application shell: keyed web host, right-edge pill,
 * responsive Control Hub (phone sheet / tablet panel) and modal sheets.
 * All services/state live in AppCoordinator; this page projects the pushed
 * AppUiSnapshot and forwards user intents.
 */
import { CAPSULE_SETTINGS_OPEN_KEY } from '../ui/hub/CapsuleBackupPanel';
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { AppCoordinator, AppUiSnapshot, buildDefaultAppUiSnapshot } from '../app/AppCoordinator';
import { shouldShowInitRecovery } from '../app/CoordinatorHelpers';
import {
  ControlHubModalHost,
  FingerprintSheetHost,
  MuseWebHostPanel,
  OAuthSheetHost,
  SubscriptionSheetHost
} from '../app/ShellPanels';
import { MUSE_SDK_TOKENS_URL } from '../core/constants/AppConfig';
import {
  DEEP_LINK_URL, INSET_BOTTOM_VP, INSET_TOP_VP, IS_DARK_MODE,
  NOTIFICATION_OPEN_TICK, SCREEN_HEIGHT_VP, SCREEN_WIDTH_VP
} from '../core/constants/StorageKeys';
import { appLogger } from '../core/logging/SafeLogger';
import { shouldShowUpdateBadge } from '../core/update/GitHubUpdateChecker';
import { MuseAccountProfile } from '../contracts/ProfileContracts';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { fingerprintSheetTitle } from '../ui/accounts/FingerprintDetailSheet';
import { HubTab, isFingerprintSelfTestUrl } from '../ui/hub/ControlHubSheet';
import { setProxyUiDark } from '../ui/proxy/ProxyUiModels';
import { EdgeControlPill } from '../ui/shell/EdgeControlPill';
import {
  CARD_BORDER,
  FONT_BODY,
  Palette,
  SPACE_LG,
  SPACE_MD,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  getPalette
} from '../ui/theme/DesignTokens';
import { describeCatchError } from '../web/WebErrorText';

/** hilog tag for shell bootstrap failures. */
const TAG: string = 'Index';
/** Width threshold (vp) below which the hub renders as a bottom sheet. */
const PHONE_BREAKPOINT_VP: number = 700;
/** Dock width of the tablet/2in1 Control Hub panel (vp). */
const TABLET_HUB_WIDTH_VP: number = 380;

function emptyWebLoadState(): WebLoadState {
  const state: WebLoadState = {
    currentUrl: '', title: '', progress: 0, isLoading: false,
    canGoBack: false, canGoForward: false, hasError: false, errorDescription: ''
  };
  return state;
}

@Entry
@Component
struct Index {
  @StorageProp(IS_DARK_MODE) @Watch('onDarkModeChanged') private isDark: boolean = false;
  @StorageProp(INSET_TOP_VP) private topInsetVp: number = 0;
  @StorageProp(INSET_BOTTOM_VP) private bottomInsetVp: number = 0;
  @StorageProp(SCREEN_WIDTH_VP) private screenWidthVp: number = 400;
  @StorageProp(SCREEN_HEIGHT_VP) private screenHeightVp: number = 800;
  @StorageProp(DEEP_LINK_URL) @Watch('onDeepLinkChanged') private deepLinkUrl: string = '';

  @StorageProp(NOTIFICATION_OPEN_TICK) @Watch('onNotificationOpen') private notificationOpenTick: number = 0;

  @State @Watch('onUiChanged') private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @State private webLoadState: WebLoadState = emptyWebLoadState();
  /**
   * Latest host state as a plain field. While the hub is closed only the
   * self-test URL drives an Index rebuild, so progress/title/history churn
   * stays out of the page's @State graph (Back still reads the latest here).
   */
  private latestWebLoadState: WebLoadState = emptyWebLoadState();
  /** Pushed to the coordinator so hub-closed traffic ticks skip publishes. */
  // Only the mounted native hub reports its keyboard. Web typing never subscribes the root.
  @State private hubKeyboardHeight: number = 0;
  private restingHubSize: SheetSize = SheetSize.MEDIUM;
  /** Keeps the last detent stable while native sheet dismissal animates. */
  private hubDismissPending: boolean = false;
  @State @Watch('onHubVisibleChanged') private hubVisible: boolean = false;
  @State private hubTab: HubTab = HubTab.ACCOUNTS;
  @State private fpVisible: boolean = false;
  @State private fpProfileId: string = '';
  @State private subVisible: boolean = false;
  @State private sdkTokensVisible: boolean = false;
  @State private overlayOpen: boolean = false;
  @State private closeOverlayTick: number = 0;
  @State private navTick: number = 0;
  @State private pendingNav: WebNavCommand = WebNavCommand.RELOAD;

  /**
   * Iter 42B: acquire the process-shared coordinator that
   * `EntryAbility.onCreate()` already started booting. Constructing a
   * page-scoped instance here was what delayed CoreServices/profile/core
   * work until this page appeared (~1.7 s of stageToInit).
   */
  private readonly coordinator: AppCoordinator = AppCoordinator.acquireShared();
  private unsubscribe: (() => void) | null = null;
  private sdkTokenController: webview.WebviewController = new webview.WebviewController();
  /**
   * Last web mount key seen in the pushed snapshot. When it changes the keyed
   * <Web> is remounted for a different account/fingerprint, so every overlay
   * belonging to the OUTGOING account (OAuth popup sheet, long-press context
   * menu) must be torn down before it can leak across profiles.
   */
  private lastWebMountKey: string = '';
  private handoffToast: NetworkHandoffToast = new NetworkHandoffToast();
  private pageVisible: boolean = false;
  /** Plain field: web sheet changes need no ArkUI layout/state publication. */
  private webSheetOpen: boolean = false;

  aboutToAppear(): void {
    setProxyUiDark(this.isDark);
    const uiContext: UIContext = this.getUIContext();
    // Iter 42B: a preload that finished before the page existed must be able
    // to toast / run permission UX the moment the UI binds; subscribe() then
    // immediately replays the LATEST snapshot (which may already carry
    // `initialized === true`), so no state is ever missed.
    this.coordinator.bindUiContext(uiContext);
    this.unsubscribe = this.coordinator.subscribe((snap: AppUiSnapshot): void => {
      this.handoffToast.update(uiContext, snap.proxyGateReady,
        snap.proxySnapshot.networkTransitionPending === true,
        snap.proxyGateError.length > 0 || this.hubVisible || !this.pageVisible);
      this.ui = snap;
    });
    const host = uiContext.getHostContext();
    if (host !== undefined) {
      // Joins the EntryAbility preload's in-flight (or completed) promise —
      // never a second bootstrap.
      this.coordinator.init(host as common.UIAbilityContext, uiContext).catch((err: Error): void => {
        // SafeLogger redacts the line; describeCatchError keeps only the
        // BusinessError code / Error name — never the raw message.
        appLogger.warn(TAG, 'AppCoordinator init failed: ' + describeCatchError(err));
      });
    }
    if (this.deepLinkUrl.length > 0) {
      this.coordinator.loadUrl(this.deepLinkUrl);
      AppStorage.setOrCreate(DEEP_LINK_URL, '');
    }
  }

  aboutToDisappear(): void {
    this.handoffToast.dispose();
    this.coordinator.setHubVisible(false);
    if (this.unsubscribe !== null) {
      this.unsubscribe();
      this.unsubscribe = null;
    }
    // Iter 42B: ONLY detach this page's UI listener. The coordinator is
    // process-shared and still owns the live proxy/web session; a mere page
    // rebuild must not tear it down. EntryAbility.onDestroy() disposes it on
    // the real ability exit.
  }

  onPageShow(): void {
    this.pageVisible = true;
    this.handoffToast.setVisible(true);
    // Deferred permission UX: the system dialog is only legal after the UI
    // has loaded, so the first page show is the earliest safe point.
    this.coordinator.ensureNotificationPermissionOnFirstShow();
  }

  onPageHide(): void {
    this.pageVisible = false;
    this.handoffToast.setVisible(false);
  }

  private dismissCapsuleSettings(): boolean {
    if (!this.hubVisible || this.hubTab !== HubTab.ACCOUNTS ||
      AppStorage.get<boolean>(CAPSULE_SETTINGS_OPEN_KEY) !== true) {
      return false;
    }
    AppStorage.setOrCreate(CAPSULE_SETTINGS_OPEN_KEY, false);
    return true;
  }

  onBackPress(): boolean {
    if (this.sdkTokensVisible) { this.sdkTokensVisible = false; return true; }
    if (this.fpVisible) { this.fpVisible = false; return true; }
    if (this.subVisible) { this.subVisible = false; return true; }
    // P2-UI-12: close the TOPMOST modal first. The hub sheet/panel sits above
    // the web host's overlay, so it must win over an overlay tick.
    if (this.dismissCapsuleSettings()) { return true; }
    if (this.hubVisible) { this.beginHubDismiss(); return true; }
    if (this.overlayOpen) {
      this.closeOverlayTick = this.closeOverlayTick + 1;
      return true;
    }
    if (this.webSheetOpen) {
      this.sendNav(WebNavCommand.BACK_WEB_SHEET);
      return true;
    }
    if (this.selfTestBarVisible() && this.latestWebLoadState.isLoading) {
      return true;
    }
    if (this.latestWebLoadState.canGoBack) {
      this.sendNav(WebNavCommand.BACK);
      return true;
    }
    return false;
  }

  private onDarkModeChanged(): void { setProxyUiDark(this.isDark); }

  private hubSheetSize(): SheetSize {
    if (!this.hubVisible && !this.hubDismissPending) { return SheetSize.MEDIUM; }
    return this.hubKeyboardHeight > 0 && !this.fpVisible && !this.subVisible && !this.sdkTokensVisible ? SheetSize.LARGE : this.restingHubSize;
  }

  private rememberHubSize(heightPx: number): void {
    if (!this.hubVisible || this.hubKeyboardHeight > 0 || !Number.isFinite(heightPx) || heightPx <= 0) { return; }
    // The detent callback is in physical pixels. Screen height is already in vp.
    try {
      const heightVp: number = this.getUIContext().px2vp(heightPx);
      this.restingHubSize = heightVp >= this.screenHeightVp * 0.8 ? SheetSize.LARGE : SheetSize.MEDIUM;
    } catch (_) { /* Keep the last user-selected size during teardown. */ }
  }

  private hubKeyboardInset(): number {
    if ((!this.hubVisible && !this.hubDismissPending) || this.fpVisible || this.subVisible || this.sdkTokensVisible || !Number.isFinite(this.hubKeyboardHeight)) { return 0; }
    return Math.max(0, Math.min(this.hubKeyboardHeight, this.screenHeightVp - 240));
  }

  private beginHubDismiss(): void {
    if (!this.hubVisible) { return; }
    this.hubDismissPending = true;
    this.hubVisible = false;
  }

  /** Hub opened → coordinator refreshes + publishes the latest projection. */
  private onHubVisibleChanged(): void {
    this.handoffToast.setVisible(this.pageVisible && !this.hubVisible);
    if (this.hubVisible) {
      this.hubDismissPending = false;
    } else if (!this.hubDismissPending) {
      this.restingHubSize = SheetSize.MEDIUM;
      if (this.hubKeyboardHeight !== 0) { this.hubKeyboardHeight = 0; }
    }
    this.coordinator.setHubVisible(this.hubVisible);
    if (this.hubVisible && !this.sameWebLoadState(this.webLoadState, this.latestWebLoadState)) {
      this.webLoadState = this.latestWebLoadState;
    }
  }

  private sameWebLoadState(a: WebLoadState, b: WebLoadState): boolean {
    return a.currentUrl === b.currentUrl && a.title === b.title &&
      a.progress === b.progress && a.isLoading === b.isLoading &&
      a.canGoBack === b.canGoBack && a.canGoForward === b.canGoForward &&
      a.hasError === b.hasError && a.errorDescription === b.errorDescription;
  }

  /** Skips no-op web-state publications so Index/ControlHub avoid redraws. */
  private applyWebLoadState(next: WebLoadState): void {
    if (this.sameWebLoadState(this.latestWebLoadState, next)) {
      return;
    }
    const wasSelfTest: boolean = isFingerprintSelfTestUrl(this.latestWebLoadState.currentUrl);
    this.latestWebLoadState = next;
    // Hub closed: only a self-test bar visibility flip needs an Index rebuild;
    // progress/title/history updates stay in the plain snapshot until opened.
    if (!this.hubVisible && isFingerprintSelfTestUrl(next.currentUrl) === wasSelfTest) {
      return;
    }
    if (this.sameWebLoadState(this.webLoadState, next)) {
      return;
    }
    this.webLoadState = next;
  }

  private onNotificationOpen(): void {
    if (this.sdkTokensVisible) {
      this.sdkTokensVisible = false;
    }
    if (this.hubVisible) { this.beginHubDismiss(); }
    if (this.fpVisible) {
      this.fpVisible = false;
    }
    if (this.subVisible) {
      this.subVisible = false;
    }
    if (this.overlayOpen) {
      this.closeOverlayTick++;
    }
    try {
      this.getUIContext().getFocusController().clearFocus();
    } catch (err) {
      appLogger.warn(TAG, 'notification focus already released');
    }
  }

  private onDeepLinkChanged(): void {
    if (this.deepLinkUrl.length > 0) {
      this.onNotificationOpen();
      this.coordinator.loadUrl(this.deepLinkUrl);
      AppStorage.setOrCreate(DEEP_LINK_URL, '');
    }
  }

  /**
   * Every pushed snapshot also runs here: a changed `webMountKey` means the
   * keyed web host is being remounted for a different account/fingerprint, so
   * bump the close-overlay tick and clear the local overlay flag to tear down
   * any live OAuth sheet or context menu from the outgoing account
   * (audit-2 P1-6).
   */
  private onUiChanged(): void {
    if (this.ui.webMountKey !== this.lastWebMountKey) {
      this.lastWebMountKey = this.ui.webMountKey;
      if (this.sdkTokensVisible) {
        this.sdkTokensVisible = false;
      }
      if (this.overlayOpen) {
        this.closeOverlayTick = this.closeOverlayTick + 1;
        this.overlayOpen = false;
      }
      this.webSheetOpen = false;
    }
  }

  private sendNav(command: WebNavCommand): void {
    this.pendingNav = command;
    this.navTick = this.navTick + 1;
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  /** True only while the local fingerprint self-test page is on screen. */
  private selfTestBarVisible(): boolean {
    return isFingerprintSelfTestUrl(this.webLoadState.currentUrl);
  }

  /**
   * Native `‹ 返回主页` bar for the local fingerprint self-test page. It sits
   * above the web host (never overlays it), owns the status-bar safe area and
   * disappears completely on muse.ai so normal browsing stays full-screen.
   */
  @Builder
  private selfTestTopBar() {
    Row() {
      Text('‹ 返回主页')
        .fontSize(FONT_BODY)
        .fontWeight(WEIGHT_MEDIUM)
        // Dark-mode accent `#3B82F6` on the dark bar is ~3.9:1; the lighter
        // blue step keeps the link >= 4.5:1 (WCAG AA) in both themes.
        .fontColor(this.isDark ? '#93C5FD' : this.palette().accent)
        .height(44)
        .padding({ left: SPACE_LG, right: SPACE_MD })
        .textAlign(TextAlign.Center)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .onClick(() => {
          // Reuse the hub's nav pipeline: bumping the tick makes the mounted
          // web host execute WebNavCommand.HOME in one tap, no hub required.
          this.sendNav(WebNavCommand.HOME);
        })
        .accessibilityText('返回主页')

      Text('指纹与 WebRTC 自检')
        .fontSize(FONT_BODY)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(this.palette().textPrimary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.End)
        .layoutWeight(1)
        .padding({ right: SPACE_LG })
    }
    .width('100%')
    .height(44)
    .backgroundColor(this.isDark ? this.palette().bgPage : this.palette().bgCard)
    // Hairline divider: crisp native separation without a shadow.
    .border({ width: { bottom: CARD_BORDER }, color: this.palette().border })
  }

  @Builder
  private webHostBuilder() {
    Column() {
      // Shown ONLY over `resource://rawfile/fp_selftest.html`. The bar
      // consumes the status-bar inset itself, so the host below receives
      // topInsetVp 0 and never draws a second spacer.
      if (this.selfTestBarVisible()) {
        if (this.topInsetVp > 0) {
          Row()
            .width('100%')
            .height(this.topInsetVp)
            .backgroundColor(this.isDark ? this.palette().bgPage : this.palette().bgCard)
        }
        this.selfTestTopBar()
      }

      Column() {
        MuseWebHostPanel({
          ui: this.ui,
          isDark: this.isDark,
          topInsetVp: this.selfTestBarVisible() ? 0 : this.topInsetVp,
          bottomInsetVp: this.bottomInsetVp,
          navCommandTick: this.navTick,
          pendingNavCommand: this.pendingNav,
          closeOverlayTick: this.closeOverlayTick,
          coordinator: this.coordinator,
          onLoadStateChange: (state: WebLoadState): void => { this.applyWebLoadState(state); },
          onWebSheetChange: (open: boolean): void => { this.webSheetOpen = open; },
          onOverlayChange: (open: boolean): void => { this.overlayOpen = open; },
          // Gate overlay "代理设置" jumps straight to the Control Hub PROXY tab.
          onOpenProxySettings: (): void => {
            this.hubTab = HubTab.PROXY;
            this.hubVisible = true;
          }
        })
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.isDark ? this.palette().bgPage : this.palette().bgCard)
  }

  /**
   * Control Hub modal host. The host owns the live AppUiSnapshot and wires
   * the tab slots with arrow wrappers, so `this` inside every tab stays the
   * host (never ControlHubSheet) — this is what keeps all 3 tabs alive.
   */
  @Builder
  private hubModalBuilder() {
    ControlHubModalHost({
      onHubKeyboard: (height: number): void => {
        if (this.hubVisible && this.hubKeyboardHeight !== height) { this.hubKeyboardHeight = height; }
      },
      coordinator: this.coordinator,
      isDark: this.isDark,
      surfaceWidthVp: this.screenWidthVp < PHONE_BREAKPOINT_VP
        ? this.screenWidthVp : TABLET_HUB_WIDTH_VP,
      webLoadState: this.webLoadState,
      currentTab: $hubTab,
      onNavCommand: (command: WebNavCommand): void => { this.sendNav(command); },
      onClose: (): void => { this.beginHubDismiss(); },
      onOpenSdkTokenPage: (): void => {
        if (!this.sdkTokensVisible && !this.ui.activeProfile.isIncognito) {
          this.sdkTokenController = new webview.WebviewController();
          this.sdkTokensVisible = true;
        }
      },
      onEditFingerprint: (profileId: string): void => {
        this.fpProfileId = profileId;
        this.fpVisible = true;
      },
      onManageSubscriptions: (): void => { this.subVisible = true; }
    })
    .height('100%')
    .padding({ bottom: this.hubKeyboardInset() })
  }

  /** Profile targeted by the fingerprint sheet (mirrors FingerprintSheetHost). */
  private editedFingerprintProfile(): MuseAccountProfile {
    for (let i = 0; i < this.ui.profiles.length; i++) {
      if (this.ui.profiles[i].id === this.fpProfileId) {
        return this.ui.profiles[i];
      }
    }
    return this.ui.activeProfile;
  }

  /** Dynamic sheet title: Chinese persona → '移动指纹详情', else US label. */
  private fingerprintSheetTitleText(): string {
    const profile: MuseAccountProfile = this.editedFingerprintProfile();
    return fingerprintSheetTitle(profile.fingerprint.locale, profile.fingerprint.timezone);
  }

  @Builder
  private fingerprintSheetBuilder() {
    FingerprintSheetHost({
      profileId: this.fpProfileId,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onDone: (): void => { this.fpVisible = false; },
      // P2-5: dismiss the Control Hub BEFORE navigating to the self-test page,
      // otherwise the hub sheet stays on top and hides the WebView page.
      onSelfTest: (): void => {
        this.beginHubDismiss();
        this.sendNav(WebNavCommand.OPEN_FP_TEST);
      }
    })
  }

  @Builder
  private subscriptionSheetBuilder() {
    SubscriptionSheetHost({
      coordinator: this.coordinator,
      onClose: (): void => { this.subVisible = false; }
    })
  }

  @Builder
  private sdkTokenSheetBuilder() {
    OAuthSheetHost({
      fingerprint: this.ui.activeProfile.fingerprint,
      isDark: this.isDark,
      popupUrl: MUSE_SDK_TOKENS_URL,
      stayInApp: true,
      loadUrlOnAttach: true,
      popupController: this.sdkTokenController,
      acceptLanguage: this.ui.activeProfile.fingerprint.acceptLanguage,
      documentStartScripts: this.ui.documentStartScripts,
      proxyGateReady: this.ui.proxyGateReady,
      onClose: (): void => { this.sdkTokensVisible = false; }
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.ui.initialized) {
        this.webHostBuilder()
      } else if (shouldShowInitRecovery(this.ui.initialized, this.ui.proxyGateError)) {
        // P1-APP-14: a failed bootstrap (HUKS / storage / kernel) must never
        // leave an endless spinner. Show the concrete redacted error and a
        // retry that re-runs AppCoordinator.init() from scratch.
        Column({ space: 12 }) {
          Text('⚠')
            .fontSize(30)
            .fontColor(this.isDark ? '#FBBF24' : '#B45309')
          Text('初始化失败')
            .fontSize(17)
            .fontWeight(600)
            .fontColor(this.isDark ? '#F3F4F6' : '#111827')
          Text(this.ui.proxyGateError)
            .fontSize(13)
            .fontColor(this.isDark ? '#B0B8C5' : '#4B5563')
            .textAlign(TextAlign.Center)
            .maxLines(5)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text('安全代理环境尚未就绪，重试后将重新初始化')
            .fontSize(11)
            .fontColor(this.isDark ? '#9CA3AF' : '#5B6472')
            .textAlign(TextAlign.Center)
            .maxLines(2)
          Button('重试初始化')
            .height(40)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
            .backgroundColor(this.isDark ? '#3B82F6' : '#0A59F7')
            .borderRadius(20)
            .padding({ left: 24, right: 24 })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .accessibilityText('重试初始化安全代理环境')
            .onClick(() => {
              this.coordinator.retryProxyGate();
            })
        }
        .width('100%').height('100%')
        .padding({ left: 28, right: 28 })
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor(this.palette().bgPage)
      } else {
        StartupLoadingView({ dark: this.isDark, connecting: true })
      }

      if (this.hubVisible && this.screenWidthVp >= PHONE_BREAKPOINT_VP) {
        Column() { this.hubModalBuilder() }
          .onAppear((): void => { this.coordinator.onHubSurfaceAppeared(); })
          .width(TABLET_HUB_WIDTH_VP)
          .height('100%')
          .backgroundColor(this.palette().bgPage)
          .shadow({ radius: 24, color: '#33000000', offsetX: -4, offsetY: 0 })
      }

      // Never float the pill over the dimmed sheet backdrop, and never flash
      // its placeholder before init resolves (P2-UI-12).
      if (this.ui.initialized && !this.hubVisible && !this.selfTestBarVisible()) {
        EdgeControlPill({
          activeProfileBadge: this.ui.activeProfile.badgeText,
          activeProfileName: this.ui.activeProfile.name,
          activeProfileAccent: this.ui.activeProfile.accentColor,
          isIncognito: this.ui.activeProfile.isIncognito,
          proxyState: this.ui.proxySnapshot.state,
          proxyMode: this.ui.proxySnapshot.mode,
          verifiedExitReady: this.ui.proxySnapshot.verifiedExitReady === true &&
            this.ui.proxySnapshot.activeNode.trim().length > 0,
          networkTransitionPending: this.ui.proxySnapshot.networkTransitionPending === true,
          operationText: this.ui.proxySnapshot.networkTransitionPending ? '切网验证' :
            this.ui.autoSelecting ? '正在选优' :
            this.ui.batchTesting ? '正在测速' :
            (this.ui.screeningProgress.phase === ScreeningPhase.NETWORK ||
              this.ui.screeningProgress.phase === ScreeningPhase.SCREEN ||
              this.ui.screeningProgress.phase === ScreeningPhase.PLANNING ||
              this.ui.screeningProgress.phase === ScreeningPhase.VERIFY) ? '正在筛查' :
            this.ui.proxySnapshot.state === CapsuleProxyState.STARTING ? '正在连接' :
            (this.ui.proxySnapshot.state === CapsuleProxyState.RUNNING &&
              this.ui.proxySnapshot.mode !== ProxyMode.DIRECT &&
              (!this.ui.proxySnapshot.verifiedExitReady ||
                this.ui.proxySnapshot.activeNode.trim().length === 0)) ? '验证出口' : '',
          // Crisp 8vp accent dot whenever a non-dismissed release is waiting.
          hasAppUpdate: shouldShowUpdateBadge(this.ui.updateState),
          isDark: this.isDark,
          topInsetVp: this.topInsetVp,
          bottomInsetVp: this.bottomInsetVp,
          screenHeightVp: this.screenHeightVp,
          screenWidthVp: this.screenWidthVp,
          initialSide: this.ui.edgePillSide,
          initialYRatio: this.ui.edgePillYRatio,
          onPositionCommitted: (side: string, yRatio: number): void => {
            this.coordinator.persistEdgePillPosition(side, yRatio);
          },
          onOpenHub: (): void => { this.hubVisible = true; }
        })
      }

      if (this.screenWidthVp < PHONE_BREAKPOINT_VP) {
        Stack() {}
          .width(1).height(1).opacity(0)
          .bindSheet($$this.hubVisible, this.hubModalBuilder, {
              onWillDismiss: (action: DismissSheetAction): void => {
                if (action.reason !== DismissReason.PRESS_BACK || !this.dismissCapsuleSettings()) {
                  this.hubDismissPending = true;
                  action.dismiss();
                  this.hubVisible = false;
                }
              },
            onAppear: (): void => { this.coordinator.onHubSurfaceAppeared(); },
            // Half-screen first, swipe up to full-screen. FOLLOW_DETENT
            // updates content size after the detent settles, so a downward
            // drag does not fight a per-frame layout resize.
            detents: [SheetSize.MEDIUM, SheetSize.LARGE],
            detentSelection: this.hubSheetSize(),
            onDetentsDidChange: (heightPx: number): void => { this.rememberHubSize(heightPx); },
            preferType: SheetType.BOTTOM,
            scrollSizeMode: ScrollSizeMode.FOLLOW_DETENT,
            dragBar: true,
            // ControlHubSheet renders its own header ✕ — no double close.
            showClose: false,
            enableOutsideInteractive: false,
            backgroundColor: this.palette().bgPage,
            // P2-UI-12: crossing the 700vp breakpoint destroys this phone
            // sheet and fires onDisappear — that must NOT dismiss the hub
            // (the tablet docked panel takes over). Only a real disappearance
            // inside the phone layout closes it.
            onDisappear: (): void => {
              if (this.screenWidthVp < PHONE_BREAKPOINT_VP) {
                this.hubDismissPending = false;
                this.hubVisible = false;
                this.restingHubSize = SheetSize.MEDIUM;
                if (this.hubKeyboardHeight !== 0) { this.hubKeyboardHeight = 0; }
              }
            }
          })
      }

      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.fpVisible, this.fingerprintSheetBuilder, {
          height: SheetSize.LARGE,
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          dragBar: true,
          // Native HarmonyOS top-right ✕ stays available alongside the
          // swipe-down dismiss; the sheet body draws no duplicate close.
          showClose: true,
          // Dynamic: a Chinese persona is never mislabelled '美区'.
          title: { title: this.fingerprintSheetTitleText() },
          backgroundColor: this.palette().bgPage,
          onDisappear: (): void => { this.fpVisible = false; }
        })

      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.subVisible, this.subscriptionSheetBuilder, {
          height: SheetSize.LARGE,
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          dragBar: true,
          // SubscriptionSheet has its own header + 完成 button.
          showClose: false,
          backgroundColor: this.palette().bgPage,
          onDisappear: (): void => { this.subVisible = false; }
        })

      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.sdkTokensVisible, this.sdkTokenSheetBuilder, {
          detents: [SheetSize.LARGE, SheetSize.MEDIUM],
          preferType: SheetType.BOTTOM,
          scrollSizeMode: ScrollSizeMode.CONTINUOUS,
          dragBar: true,
          showClose: false,
          backgroundColor: this.palette().bgPage,
          onDisappear: (): void => { this.sdkTokensVisible = false; }
        })
    }
    .width('100%')
    .height('100%')
    .clip(false)
  }
}
