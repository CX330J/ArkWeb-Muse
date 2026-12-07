/**
 * Index — Phase 3 application shell: keyed web host, right-edge pill,
 * responsive Control Hub (phone sheet / tablet panel) and modal sheets.
 * All services/state live in AppCoordinator; this page projects the pushed
 * AppUiSnapshot and forwards user intents.
 */
import { common } from '@kit.AbilityKit';
import { AppCoordinator, AppUiSnapshot, buildDefaultAppUiSnapshot } from '../app/AppCoordinator';
import {
  AccountTabHost,
  AdvancedTabHost,
  FingerprintSheetHost,
  MuseWebHostPanel,
  ProxyTabHost,
  SubscriptionSheetHost
} from '../app/ShellPanels';
import {
  DEEP_LINK_URL, INSET_BOTTOM_VP, INSET_TOP_VP, IS_DARK_MODE,
  SCREEN_HEIGHT_VP, SCREEN_WIDTH_VP
} from '../core/constants/StorageKeys';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { ControlHubSheet, HubTab } from '../ui/hub/ControlHubSheet';
import { setProxyUiDark } from '../ui/proxy/ProxyUiModels';
import { EdgeControlPill } from '../ui/shell/EdgeControlPill';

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

  @State private ui: AppUiSnapshot = buildDefaultAppUiSnapshot();
  @State private webLoadState: WebLoadState = emptyWebLoadState();
  @State private hubVisible: boolean = false;
  @State private hubTab: HubTab = HubTab.ACCOUNTS;
  @State private fpVisible: boolean = false;
  @State private fpProfileId: string = '';
  @State private subVisible: boolean = false;
  @State private overlayOpen: boolean = false;
  @State private closeOverlayTick: number = 0;
  @State private navTick: number = 0;
  @State private pendingNav: WebNavCommand = WebNavCommand.RELOAD;

  private readonly coordinator: AppCoordinator = new AppCoordinator();
  private unsubscribe: (() => void) | null = null;

  aboutToAppear(): void {
    setProxyUiDark(this.isDark);
    this.unsubscribe = this.coordinator.subscribe((snap: AppUiSnapshot): void => {
      this.ui = snap;
    });
    const uiContext: UIContext = this.getUIContext();
    const host = uiContext.getHostContext();
    if (host !== undefined) {
      this.coordinator.init(host as common.UIAbilityContext, uiContext).catch((err: Error): void => {
        console.error('AppCoordinator init failed: ' + err.message);
      });
    }
    if (this.deepLinkUrl.length > 0) {
      this.coordinator.loadUrl(this.deepLinkUrl);
      AppStorage.setOrCreate(DEEP_LINK_URL, '');
    }
  }

  aboutToDisappear(): void {
    if (this.unsubscribe !== null) {
      this.unsubscribe();
      this.unsubscribe = null;
    }
  }

  onPageShow(): void { this.coordinator.onPageShow(); }

  onPageHide(): void { this.coordinator.onPageHide(); }

  onBackPress(): boolean {
    if (this.fpVisible) { this.fpVisible = false; return true; }
    if (this.subVisible) { this.subVisible = false; return true; }
    if (this.overlayOpen) {
      this.closeOverlayTick = this.closeOverlayTick + 1;
      return true;
    }
    if (this.hubVisible) { this.hubVisible = false; return true; }
    if (this.webLoadState.canGoBack) {
      this.sendNav(WebNavCommand.BACK);
      return true;
    }
    return false;
  }

  private onDarkModeChanged(): void { setProxyUiDark(this.isDark); }

  private onDeepLinkChanged(): void {
    if (this.deepLinkUrl.length > 0) {
      this.coordinator.loadUrl(this.deepLinkUrl);
      AppStorage.setOrCreate(DEEP_LINK_URL, '');
    }
  }

  private sendNav(command: WebNavCommand): void {
    this.pendingNav = command;
    this.navTick = this.navTick + 1;
  }

  @Builder
  private webHostBuilder() {
    MuseWebHostPanel({
      ui: this.ui,
      isDark: this.isDark,
      topInsetVp: this.topInsetVp,
      bottomInsetVp: this.bottomInsetVp,
      navCommandTick: this.navTick,
      pendingNavCommand: this.pendingNav,
      closeOverlayTick: this.closeOverlayTick,
      coordinator: this.coordinator,
      onLoadStateChange: (state: WebLoadState): void => { this.webLoadState = state; },
      onOverlayChange: (open: boolean): void => { this.overlayOpen = open; }
    })
  }

  @Builder
  private accountTabBuilder() {
    AccountTabHost({
      ui: this.ui, isDark: this.isDark, coordinator: this.coordinator,
      onEditFingerprint: (profileId: string): void => {
        this.fpProfileId = profileId;
        this.fpVisible = true;
      },
      onOpenSelfTest: (): void => this.sendNav(WebNavCommand.OPEN_FP_TEST),
      onCloseHub: (): void => { this.hubVisible = false; }
    })
  }

  @Builder
  private proxyTabBuilder() {
    ProxyTabHost({
      ui: this.ui, isDark: this.isDark, coordinator: this.coordinator,
      onManageSubscriptions: (): void => { this.subVisible = true; }
    })
  }

  @Builder
  private advancedTabBuilder() {
    AdvancedTabHost({ ui: this.ui, isDark: this.isDark, coordinator: this.coordinator })
  }

  @Builder
  private hubContent() {
    ControlHubSheet({
      activeProfile: this.ui.activeProfile,
      proxySnapshot: this.ui.proxySnapshot,
      webLoadState: this.webLoadState,
      isDark: this.isDark,
      currentTab: $hubTab,
      surfaceWidthVp: this.screenWidthVp < 700 ? this.screenWidthVp : 380,
      onNavCommand: (command: WebNavCommand): void => { this.sendNav(command); },
      onToggleProxy: (enable: boolean): void => { this.coordinator.toggleProxy(enable); },
      onOpenIncognito: (): void => {
        this.hubVisible = false;
        this.coordinator.openIncognitoSession();
      },
      onClose: (): void => { this.hubVisible = false; },
      accountsTabBuilder: this.accountTabBuilder,
      proxyTabBuilder: this.proxyTabBuilder,
      advancedTabBuilder: this.advancedTabBuilder
    })
  }

  @Builder
  private hubSheetBuilder() { this.hubContent() }

  @Builder
  private fingerprintSheetBuilder() {
    FingerprintSheetHost({
      ui: this.ui,
      profileId: this.fpProfileId,
      isDark: this.isDark,
      coordinator: this.coordinator,
      onDone: (): void => { this.fpVisible = false; },
      onSelfTest: (): void => { this.sendNav(WebNavCommand.OPEN_FP_TEST); }
    })
  }

  @Builder
  private subscriptionSheetBuilder() {
    SubscriptionSheetHost({
      ui: this.ui, coordinator: this.coordinator,
      onClose: (): void => { this.subVisible = false; }
    })
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      if (this.ui.initialized) {
        this.webHostBuilder()
      } else {
        Column() {
          LoadingProgress().width(32).height(32).color(this.isDark ? '#3B82F6' : '#0A59F7')
        }
        .width('100%').height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor(this.isDark ? '#111317' : '#F4F5F7')
      }

      if (this.hubVisible && this.screenWidthVp >= 700) {
        Column() { this.hubContent() }
          .width(380)
          .height('100%')
          .backgroundColor(this.isDark ? '#111317' : '#F4F5F7')
          .shadow({ radius: 24, color: '#33000000', offsetX: -4, offsetY: 0 })
      }

      EdgeControlPill({
        activeProfileBadge: this.ui.activeProfile.badgeText,
        activeProfileName: this.ui.activeProfile.name,
        activeProfileAccent: this.ui.activeProfile.accentColor,
        proxyState: this.ui.proxySnapshot.state,
        proxyMode: this.ui.proxySnapshot.mode,
        activeDelayMs: this.ui.proxySnapshot.activeDelayMs,
        isDark: this.isDark,
        topInsetVp: this.topInsetVp,
        bottomInsetVp: this.bottomInsetVp,
        screenHeightVp: this.screenHeightVp,
        initialTopVp: this.ui.fabTopVp,
        onPositionCommitted: (topVp: number): void => {
          this.coordinator.persistFabTopVp(topVp);
        },
        onOpenHub: (): void => { this.hubVisible = true; }
      })

      if (this.screenWidthVp < 700) {
        Stack() {}
          .width(1).height(1).opacity(0)
          .bindSheet($$this.hubVisible, this.hubSheetBuilder, {
            height: SheetSize.LARGE, dragBar: true,
            detents: [SheetSize.MEDIUM, SheetSize.LARGE],
            onDisappear: (): void => { this.hubVisible = false; }
          })
      }

      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.fpVisible, this.fingerprintSheetBuilder, {
          height: SheetSize.LARGE, dragBar: true,
          title: { title: '美区移动指纹详情' },
          onDisappear: (): void => { this.fpVisible = false; }
        })

      Stack() {}
        .width(1).height(1).opacity(0)
        .bindSheet($$this.subVisible, this.subscriptionSheetBuilder, {
          height: SheetSize.LARGE, dragBar: true,
          title: { title: '管理订阅' },
          onDisappear: (): void => { this.subVisible = false; }
        })
    }
    .width('100%')
    .height('100%')
    .clip(false)
  }
}
