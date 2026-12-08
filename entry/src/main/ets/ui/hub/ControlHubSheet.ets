/**
 * ControlHubSheet.ets — responsive Control Hub container (Phase 2C).
 *
 * Renders inside a bindSheet on phone (screenWidthVp < 700) or a 380vp
 * right-side panel on tablet/2in1. Owns only the shell: header, live proxy
 * strip and the 3-tab segmented switcher. Tab bodies are injected through
 * @BuilderParam slots so this file has ZERO compile coupling to the proxy/
 * advanced tab implementations (Worker 8) — it never imports them.
 */
import { curves } from '@kit.ArkUI';
import { MobileUsFingerprint, MuseAccountProfile, SecChBrandVersion } from '../../contracts/ProfileContracts';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';
import {
  HopAttributionResult,
  HopAttributionStatus,
  ProxyMode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic
} from '../../contracts/ProxyContracts';
import { WebLoadState, WebNavCommand } from '../../contracts/WebContracts';
import { readableForegroundOn } from '../proxy/ProxyUiModels';
import {
  Palette,
  SPACE_XS,
  SPACE_SM,
  SPACE_LG,
  RADIUS_LG,
  FONT_BODY_SM,
  FONT_BODY,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI,
  WEIGHT_BOLD,
  getPalette,
  proxyStateColor
} from '../theme/DesignTokens';

/** Tabs of the Control Hub segmented switcher. */
export enum HubTab {
  ACCOUNTS = 0,
  PROXY = 1,
  ADVANCED = 2
}

/** Width threshold (vp) below which the hub renders as a bottom sheet. */
const PHONE_BREAKPOINT_VP: number = 700;

/** Segmented tab-switch animation window (120 Hz interpolated). */
const TAB_SWITCH_ANIM_MS: number = 180;

/** Muse home origin prefix (matches MUSE_HOME_URL / AppConfig). */
const MUSE_HOME_ORIGIN: string = 'https://muse.ai';

/**
 * True when the header should offer the ⌂ home shortcut: any loaded page
 * that is not the Muse home origin — e.g. the local
 * `resource://rawfile/fp_selftest.html` self-test page.
 */
export function shouldShowHomeShortcut(currentUrl: string): boolean {
  const url: string = currentUrl.trim();
  return url.length > 0 && !url.toLowerCase().startsWith(MUSE_HOME_ORIGIN);
}

/**
 * True ONLY while the WebView is showing the local fingerprint self-test
 * page. Index reuses this to render its native `‹ 返回主页` top bar; every
 * other page (muse.ai, external auth, web_error) stays fully immersive.
 * Both local schemes the engine may report for `$rawfile()` are accepted,
 * and matching is case-insensitive with an optional query/hash suffix.
 */
export function isFingerprintSelfTestUrl(url: string): boolean {
  const normalized: string = url.trim().toLowerCase();
  if (normalized.indexOf('fp_selftest.html') < 0) {
    return false;
  }
  return normalized.startsWith('resource://rawfile/') || normalized.startsWith('file://');
}

/** Small square icon button used in the hub header (30vp visual, 44vp target). */
@Component
struct HubIconButton {
  @Prop label: string = '';
  @Prop iconText: string = '';
  @Prop glyphSize: number = 16;
  @Prop isDark: boolean = false;
  onTapped: () => void = (): void => {
  };

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  build() {
    Text(this.iconText)
      .fontSize(this.glyphSize)
      .fontWeight(WEIGHT_SEMI)
      .fontColor(this.palette().textPrimary)
      .textAlign(TextAlign.Center)
      .width(30)
      .height(30)
      .borderRadius(10)
      .backgroundColor(this.palette().bgElevated)
      // Visual stays compact; the effective hit target is a comfortable 44vp.
      .responseRegion({ x: -7, y: -7, width: 44, height: 44 })
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        this.onTapped();
      })
      .accessibilityText(this.label)
  }
}

@Component
export struct ControlHubSheet {
  /** Active account shown in the header. */
  @Prop activeProfile: MuseAccountProfile = buildPlaceholderProfile();
  /** Live proxy snapshot for the strip. */
  @Prop proxySnapshot: ProxySnapshot = buildIdleProxySnapshot();
  /** Web view load state for nav-button enablement. */
  @Prop webLoadState: WebLoadState = buildEmptyWebLoadState();
  /** Current color mode. */
  @Prop isDark: boolean = false;
  /**
   * True when a chained exit is configured but the proxy is idle. Keeps the
   * status line honest (`未开启 · 链式出口`) instead of the misleading
   * `直连`. Optional so existing hosts compile unchanged; Stage 2 wires the
   * live value from the coordinator.
   */
  @Prop chainConfigured: boolean = false;
  /** Two-way bound active tab (shared with the host page). */
  @Link @Watch('onCurrentTabChanged') currentTab: HubTab;

  /** Width of the surface hosting this hub (used for responsiveness). */
  @Prop surfaceWidthVp: number = 400;

  /**
   * P2-7 lazy first-visit tab mount. A tab body is built only when it is
   * first shown, so opening the hub on Accounts never pays for the 40-row
   * proxy list / chained + smart-filter trees on frame 0. Once visited, the
   * tab stays mounted under `Visibility.None`, so scroll state and unsaved
   * drafts survive every later switch.
   */
  @State private visitedAccounts: boolean = true;
  @State private visitedProxy: boolean = false;
  @State private visitedAdvanced: boolean = false;

  // Quick browser actions.
  onNavCommand: (cmd: WebNavCommand) => void = (cmd: WebNavCommand): void => {
  };
  onToggleProxy: (enable: boolean) => void = (enable: boolean): void => {
  };
  /**
   * Retained for caller compatibility (the header 隐 button was removed —
   * incognito is reachable from the Accounts tab); intentionally unused.
   */
  onOpenIncognito: () => void = (): void => {
  };
  onClose: () => void = (): void => {
  };

  // Tab body slots (zero coupling to worker-owned tab implementations).
  @BuilderParam accountsTabBuilder: () => void = this.emptySlot;
  @BuilderParam proxyTabBuilder: () => void = this.emptySlot;
  @BuilderParam advancedTabBuilder: () => void = this.emptySlot;

  aboutToAppear(): void {
    // Cold open: only the initially selected tab is built now; the other two
    // mount lazily on their first visit (P2-7).
    this.markTabVisited(this.currentTab);
  }

  /** @Watch: the first visit to a tab mounts its body; it then stays mounted. */
  onCurrentTabChanged(): void {
    this.markTabVisited(this.currentTab);
  }

  private markTabVisited(tab: HubTab): void {
    if (tab === HubTab.ACCOUNTS) {
      this.visitedAccounts = true;
    } else if (tab === HubTab.PROXY) {
      this.visitedProxy = true;
    } else {
      this.visitedAdvanced = true;
    }
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private isPhoneLayout(): boolean {
    return this.surfaceWidthVp < PHONE_BREAKPOINT_VP;
  }

  /** Recessed segmented track: a touch darker than the page surface. */
  private segmentTrackColor(): string {
    return this.isDark ? '#15181D' : '#E9EDF2';
  }

  /** Elevated active segment pill. */
  private segmentActiveColor(): string {
    return this.isDark ? '#272D38' : '#FFFFFF';
  }

  /** Subtle elevated-thumb shadow for the active tab in light mode only. */
  private segmentShadow(active: boolean): ShadowOptions {
    if (!active || this.isDark) {
      return { radius: 0, color: '#00000000' };
    }
    return { radius: 6, color: '#14000000', offsetX: 0, offsetY: 2 };
  }

  /**
   * Single crisp status line for the inset proxy bar. Idle with a configured
   * chain reads "未开启 · 链式出口" (never the misleading `直连`); idle with
   * no chain reads "直连"; running shows the routing mode + live delay (or
   * `已连接` when no delay has been measured yet, never a meaningless `0ms`);
   * transitional and error states stay explicit. The old double label (mode
   * pill + state text) is intentionally gone.
   */
  private proxyStatusText(): string {
    if (this.proxySnapshot.state === ProxyRuntimeState.STARTING) {
      return '启动中...';
    }
    if (this.proxySnapshot.state === ProxyRuntimeState.STOPPING) {
      return '停止中...';
    }
    if (this.proxySnapshot.state === ProxyRuntimeState.ERROR) {
      return '异常';
    }
    const chainedConfigured: boolean = this.proxySnapshot.mode === ProxyMode.CHAINED
      || this.chainConfigured;
    if (this.proxySnapshot.state !== ProxyRuntimeState.RUNNING) {
      return chainedConfigured ? '未开启 · 链式出口' : '直连';
    }
    if (this.proxySnapshot.mode === ProxyMode.DIRECT) {
      return '直连';
    }
    // An unmeasured delay must never render a meaningless `0ms`.
    if (this.proxySnapshot.activeDelayMs <= 0) {
      return this.proxySnapshot.mode === ProxyMode.CHAINED ? '链式 · 已连接' : '普通 · 已连接';
    }
    const delayText: string = Math.round(this.proxySnapshot.activeDelayMs).toString() + 'ms';
    if (this.proxySnapshot.mode === ProxyMode.CHAINED) {
      return '链式 · ' + delayText;
    }
    return '普通 · ' + delayText;
  }

  @Builder
  private emptySlot() {
    Column() {
      Text('内容加载中...')
        .fontSize(FONT_BODY_SM)
        .fontColor(this.palette().textTertiary)
    }
    .width('100%')
    .padding(SPACE_LG)
  }

  @Builder
  private navButton(labelText: string, iconText: string, enabled: boolean, cmd: WebNavCommand) {
    Text(iconText)
      .fontSize(15)
      .fontWeight(WEIGHT_MEDIUM)
      .fontColor(enabled ? this.palette().textPrimary : this.palette().textMuted)
      .textAlign(TextAlign.Center)
      .width(30)
      .height(30)
      .borderRadius(10)
      .backgroundColor(this.palette().bgElevated)
      .opacity(enabled ? 1 : 0.45)
      .responseRegion({ x: -7, y: -7, width: 44, height: 44 })
      // Touch-down feedback lands on the tap frame, before any nav work.
      .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
      .onClick(() => {
        if (enabled) {
          this.onNavCommand(cmd);
          // D7: 回主页 must also dismiss the Control Hub so the user lands
          // directly on muse.ai instead of staring at the still-open sheet.
          if (cmd === WebNavCommand.HOME) {
            this.onClose();
          }
        }
      })
      .accessibilityText(labelText)
  }

  @Builder
  private segmentCell(labelText: string, tab: HubTab) {
    Row() {
      Text(labelText)
        .fontSize(FONT_BODY_SM)
        .fontWeight(tab === this.currentTab ? WEIGHT_SEMI : WEIGHT_MEDIUM)
        .fontColor(tab === this.currentTab ? this.palette().textPrimary : this.palette().textSecondary)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .textAlign(TextAlign.Center)
    }
    .layoutWeight(1)
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .borderRadius(8)
    .backgroundColor(tab === this.currentTab ? this.segmentActiveColor() : Color.Transparent)
    .shadow(this.segmentShadow(tab === this.currentTab))
    // 26vp visual cell, 36vp vertical touch band (extends into the bar's
    // 3vp padding, never into a neighbouring segment).
    .responseRegion({ x: 0, y: -5, width: '100%', height: 36 })
    // Crisp pressed feedback: the whole cell is the hit target (not just the
    // label text) and the light click effect lands on touch-down.
    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
    .onClick(() => {
      if (tab === this.currentTab) {
        return;
      }
      // The @Link flips synchronously inside animateTo, so the new tab body
      // and the active segment repaint on the tap frame; the 120 Hz range
      // only smooths the segment pill/shadow interpolation.
      animateAt120Hz(this.getUIContext(), TAB_SWITCH_ANIM_MS,
        curves.responsiveSpringMotion(0.3, 0.9), (): void => {
          this.currentTab = tab;
        });
    })
    .accessibilityText('切换到' + labelText)
  }

  @Builder
  private segmentedBar() {
    Row({ space: 2 }) {
      this.segmentCell('多开账号', HubTab.ACCOUNTS)
      this.segmentCell('代理网络', HubTab.PROXY)
      this.segmentCell('高级代理', HubTab.ADVANCED)
    }
    .width('100%')
    .height(32)
    .padding(3)
    .borderRadius(10)
    .backgroundColor(this.segmentTrackColor())
    .accessibilityText('控制中枢分区切换')
  }

  /**
   * Tab bodies mount on FIRST visit only (P2-7) and then stay mounted; the
   * inactive ones are hidden with `Visibility.None` (the proven
   * AdvancedProxyTabView pattern) so they leave the layout during continuous
   * sheet-detent drags while their state and unsaved drafts stay intact.
   * Hidden tabs are also removed from hit-testing so they can never intercept
   * a tap meant for the visible tab.
   */
  @Builder
  private activeTabBody() {
    Stack({ alignContent: Alignment.TopStart }) {
      if (this.visitedAccounts) {
        Column() {
          this.accountsTabBuilder()
        }
        .width('100%')
        .height('100%')
        .visibility(this.currentTab === HubTab.ACCOUNTS ? Visibility.Visible : Visibility.None)
        .hitTestBehavior(this.currentTab === HubTab.ACCOUNTS
          ? HitTestMode.Default : HitTestMode.None)
      }

      if (this.visitedProxy) {
        Column() {
          this.proxyTabBuilder()
        }
        .width('100%')
        .height('100%')
        .visibility(this.currentTab === HubTab.PROXY ? Visibility.Visible : Visibility.None)
        .hitTestBehavior(this.currentTab === HubTab.PROXY
          ? HitTestMode.Default : HitTestMode.None)
      }

      if (this.visitedAdvanced) {
        Column() {
          this.advancedTabBuilder()
        }
        .width('100%')
        .height('100%')
        .visibility(this.currentTab === HubTab.ADVANCED ? Visibility.Visible : Visibility.None)
        .hitTestBehavior(this.currentTab === HubTab.ADVANCED
          ? HitTestMode.Default : HitTestMode.None)
      }
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.TopStart)
  }

  build() {
    Column() {
      // ===== 1. Compact header (one 30vp identity line) =====
      // Avatar badge + account name only, vertically centered on the single
      // 30vp line. The old `🇺🇸 <deviceModel>` fingerprint subline added a
      // second row of clutter (and doubled the header height) for a fact the
      // Accounts tab already shows, so it is gone.
      Row() {
        // Active account avatar + name.
        Row() {
          Text(this.activeProfile.badgeText)
            .fontSize(12)
            .fontWeight(WEIGHT_BOLD)
            // Ink follows the badge fill so ANY accent stays AA.
            .fontColor(readableForegroundOn(this.activeProfile.accentColor))
            .textAlign(TextAlign.Center)
            .width(30)
            .height(30)
            .borderRadius(15)
            .backgroundColor(this.activeProfile.accentColor)
            .accessibilityText('当前账号 ' + this.activeProfile.name)

          Text(this.activeProfile.name)
            .fontSize(FONT_BODY)
            .fontWeight(WEIGHT_BOLD)
            .lineHeight(19)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ left: SPACE_SM, right: SPACE_SM })
            .layoutWeight(1)
        }
        .alignItems(VerticalAlign.Center)
        .layoutWeight(1)

        // Genuinely useful actions only: system edge-swipe already handles
        // back, so the old greyed-out ‹ / › pair is gone. A ⌂ shortcut
        // appears while a non-home page (e.g. fp_selftest.html) is loaded.
        Row({ space: 6 }) {
          if (shouldShowHomeShortcut(this.webLoadState.currentUrl)) {
            this.navButton('回主页', '⌂', true, WebNavCommand.HOME)
          }
          this.navButton('刷新当前网页', '↻', !this.webLoadState.isLoading, WebNavCommand.RELOAD)
          HubIconButton({
            label: '关闭控制中枢',
            iconText: '✕',
            glyphSize: 15,
            isDark: this.isDark,
            onTapped: (): void => {
              this.onClose();
            }
          })
        }
        .alignItems(VerticalAlign.Center)
        .margin({ left: SPACE_XS })
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: 6, bottom: 4 })
      .alignItems(VerticalAlign.Center)

      // ===== 2. Inset live proxy bar (soft card, no harsh full-width band) =====
      Column() {
        Row() {
          Circle()
            .width(7)
            .height(7)
            .fill(proxyStateColor(this.proxySnapshot.state, this.isDark))
            .accessibilityText('代理状态 ' + this.proxyStatusText())

          Text(this.proxyStatusText())
            .fontSize(12)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.palette().textPrimary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
            .margin({ left: SPACE_SM })

          Toggle({ type: ToggleType.Switch, isOn: this.proxySnapshot.state === ProxyRuntimeState.RUNNING })
            .selectedColor(this.palette().accent)
            // Native Switch is 36x20vp; extend to the 36vp touch band.
            .responseRegion({ x: 0, y: -8, width: 36, height: 36 })
            // Programmatic state flips (STARTING/STOPPING) must not be
            // re-fired as user toggles — that used to double-restart the
            // kernel (fail-open) while a transition was already in flight.
            .enabled(this.proxySnapshot.state !== ProxyRuntimeState.STARTING
              && this.proxySnapshot.state !== ProxyRuntimeState.STOPPING)
            .onChange((isOn: boolean) => {
              const current: boolean =
                this.proxySnapshot.state === ProxyRuntimeState.RUNNING;
              if (isOn === current) {
                return;
              }
              this.onToggleProxy(isOn);
            })
            .accessibilityText('代理开关，' + this.proxyStatusText()
              + (this.proxySnapshot.state === ProxyRuntimeState.RUNNING
                ? '，当前开启' : '，当前关闭'))
        }
        .width('100%')
        .height(32)
        .padding({ left: 12, right: 10 })
        .borderRadius(10)
        .backgroundColor(this.palette().bgCard)
        .border({ width: 0.5, color: this.palette().border })
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: 0, bottom: 4 })

      // ===== 3. Segmented tab switcher =====
      Column() {
        this.segmentedBar()
      }
      .width('100%')
      .padding({ left: SPACE_LG, right: SPACE_LG, top: 2, bottom: 2 })

      // ===== 4. Tab body =====
      // NO outer Scroll here on purpose: every tab body owns exactly ONE
      // scroll container (AccountTabView → List, ProxyTabView → List,
      // AdvancedProxyTabView → Scroll). Wrapping them in a second Scroll used
      // to create a 2–4 level nested gesture arena that ate taps and added
      // 200–500ms of disambiguation delay to every control in the sheet.
      Column() {
        this.activeTabBody()
      }
      .width('100%')
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.palette().bgPage)
    .borderRadius(this.isPhoneLayout() ? RADIUS_LG : 0)
  }
}

/** Placeholder fingerprint used only before the host supplies a profile. */
function buildPlaceholderFingerprint(): MobileUsFingerprint {
  const brand: SecChBrandVersion = {
    brand: 'Google Chrome',
    majorVersion: '131',
    fullVersion: '131.0.6778.81'
  };
  const brands: Array<SecChBrandVersion> = [brand];
  const fp: MobileUsFingerprint = {
    presetId: 'placeholder',
    deviceLabel: 'Muse Device (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) ' +
      'Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands,
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 1080,
    screenHeight: 2400,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: 300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: '00000000',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  return fp;
}

function buildPlaceholderProfile(): MuseAccountProfile {
  const profile: MuseAccountProfile = {
    id: 'placeholder',
    name: 'Muse 账号',
    badgeText: 'M1',
    accentColor: '#0A59F7',
    createdAt: 0,
    lastUsedAt: 0,
    cookieCount: 0,
    lastUrl: '',
    fingerprint: buildPlaceholderFingerprint(),
    isIncognito: false
  };
  return profile;
}

function buildIdleProxySnapshot(): ProxySnapshot {
  const traffic: ProxyTraffic = {
    uploadBytes: 0,
    downloadBytes: 0,
    activeConnections: 0
  };
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: 0,
    frontDelayMs: 0,
    overheadMs: 0,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  const snapshot: ProxySnapshot = {
    state: ProxyRuntimeState.IDLE,
    mode: ProxyMode.DIRECT,
    activeSubscriptionId: '',
    activeGroup: '',
    activeNode: '',
    activeDelayMs: 0,
    mixedPort: 0,
    controllerPort: 0,
    traffic: traffic,
    attribution: attribution,
    lastError: ''
  };
  return snapshot;
}

function buildEmptyWebLoadState(): WebLoadState {
  const state: WebLoadState = {
    currentUrl: '',
    title: '',
    progress: 0,
    isLoading: false,
    canGoBack: false,
    canGoForward: false,
    hasError: false,
    errorDescription: ''
  };
  return state;
}
