/**
 * EntryAbility — Stage-model UI ability.
 *
 * Responsibilities (Phase 1A):
 * - Kick off CoreServices.init as early as possible.
 * - Publish safe-area insets / window size (vp) and dark-mode state into
 *   AppStorage BEFORE first frame, and keep them updated via listeners.
 * - Pragmatic window chrome: OFFSET keyboard avoidance, hidden window
 *   decor, immersive status bar colors that follow dark mode.
 * - Validate muse.ai deep links (cold start + onNewWant) into AppStorage.
 * - Force the en-US app preferred language (mobile-US persona) when the
 *   stored preference allows it.
 *
 * loadContent('pages/Index') stays intact — Phase 2 wires the full host.
 */
import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { KeyboardAvoidMode, window } from '@kit.ArkUI';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { CoreServices } from '../core/CoreServices';
import { appLogger } from '../core/logging/SafeLogger';
import { isAllowedMuseHost } from '../core/constants/AppConfig';
import {
  INSET_TOP_VP,
  INSET_BOTTOM_VP,
  SCREEN_WIDTH_VP,
  SCREEN_HEIGHT_VP,
  IS_DARK_MODE,
  DEEP_LINK_URL,
  US_LOCALE_FORCE_ENABLED
} from '../core/constants/StorageKeys';

const TAG: string = 'ArkWebMuseAbility';

/** Default for US_LOCALE_FORCE_ENABLED before preferences exist. */
const US_LOCALE_DEFAULT: boolean = true;

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  // Named callback members: window.off() only unregisters when handed the
  // same function reference, so re-entry does not accumulate listeners.
  private onAvoidAreaChangeCallback: ((data: window.AvoidAreaOptions) => void) | null = null;
  private onWindowSizeChangeCallback: ((size: window.Size) => void) | null = null;
  // Last values published to AppStorage — skip writes when unchanged.
  private publishedTopVp: number = -1;
  private publishedBottomVp: number = -1;
  private publishedWidthVp: number = -1;
  private publishedHeightVp: number = -1;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // Core services (prefs + HUKS vault): start async, never block launch.
    try {
      CoreServices.init(this.context).catch((err: BusinessError) => {
        appLogger.errorObject(TAG, 'CoreServices.init failed: ' + err.message, err);
      });
    } catch (err) {
      appLogger.errorObject(TAG, 'CoreServices.init exception', err as Object);
    }

    // Follow the system dark/light mode; publish before first frame so the
    // page can pick the right background without a white flash.
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      appLogger.errorObject(TAG, 'setColorMode exception', err as Object);
    }
    this.publishDarkMode();

    // Cold-start deep link: validate want.uri before anything else.
    const coldStartUrl: string = this.extractAllowedDeepLink(want);
    AppStorage.setOrCreate(DEEP_LINK_URL, coldStartUrl);
    if (coldStartUrl.length > 0) {
      appLogger.info(TAG, 'cold start deep link accepted');
    }

    // Align the app language with the mobile-US persona (default on).
    this.applyUsLocale();
    appLogger.info(TAG, 'ability onCreate');
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // Warm-start deep link: republish only when the URL changed.
    const deepLinkUrl: string = this.extractAllowedDeepLink(want);
    if (deepLinkUrl.length > 0) {
      const previous: string | undefined = AppStorage.get<string>(DEEP_LINK_URL);
      if (previous !== deepLinkUrl) {
        AppStorage.setOrCreate(DEEP_LINK_URL, deepLinkUrl);
        appLogger.info(TAG, 'warm start deep link accepted');
      }
    }
    appLogger.info(TAG, 'ability onNewWant');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Critical order: publish all first-frame state BEFORE loadContent so
    // the page never renders with zero insets or the wrong theme.
    let windowClass: window.Window | null = null;
    try {
      windowClass = windowStage.getMainWindowSync();
    } catch (err) {
      appLogger.errorObject(TAG, 'getMainWindowSync exception', err as Object);
    }

    if (windowClass !== null) {
      this.mainWindow = windowClass;
      this.publishWindowMetrics(windowClass);
      this.publishAvoidAreaInsets(windowClass);
      this.subscribeWindowListeners(windowClass);
      this.applyWindowChrome(windowClass);
    }

    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err && err.code !== 0) {
        appLogger.errorObject(TAG, 'loadContent failed', err);
        return;
      }
      appLogger.info(TAG, 'loadContent ok');
      if (windowClass === null) {
        return;
      }
      // Keyboard avoidance is a UIContext call; after content load is the
      // safe point and does not block first frame.
      this.applyKeyboardAvoidMode(windowClass);
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    // Only COLOR_MODE_DARK counts as dark (Configuration defaults to light).
    const isDark: boolean = newConfig.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    const previous: boolean | undefined = AppStorage.get<boolean>(IS_DARK_MODE);
    if (previous !== isDark) {
      AppStorage.setOrCreate(IS_DARK_MODE, isDark);
      // Keep the window surface + system bar icons in sync with the new mode
      // (status bar content must flip to white in dark mode immediately).
      this.applyDarkModeChrome(isDark);
      appLogger.info(TAG, 'dark mode updated: ' + (isDark ? 'dark' : 'light'));
    }
    // Some configuration changes (rotation / desktop mode) can restore the
    // system bars — re-assert the full-immersive chrome every time.
    this.reapplyWindowChrome();
  }

  onWindowStageRestore(windowStage: window.WindowStage): void {
    // Restored from a saved state: re-acquire the window and re-assert
    // edge-to-edge + hidden system bars before content renders again.
    let windowClass: window.Window | null = null;
    try {
      windowClass = windowStage.getMainWindowSync();
    } catch (err) {
      appLogger.errorObject(TAG, 'restore getMainWindowSync exception', err as Object);
    }
    if (windowClass !== null) {
      this.mainWindow = windowClass;
      this.publishWindowMetrics(windowClass);
      this.publishAvoidAreaInsets(windowClass);
      this.subscribeWindowListeners(windowClass);
      this.applyWindowChrome(windowClass);
    }
    appLogger.info(TAG, 'ability onWindowStageRestore');
  }

  onForeground(): void {
    // Coming back from background: the system may have re-shown the status
    // bar / navigation indicator, so re-apply the immersive chrome.
    this.reapplyWindowChrome();
  }

  onWindowStageDestroy(): void {
    this.detachWindowListeners();
    this.mainWindow = null;
    appLogger.info(TAG, 'ability onWindowStageDestroy');
  }

  onDestroy(): void {
    appLogger.info(TAG, 'ability onDestroy');
  }

  // ==================== Deep links ====================

  /**
   * Returns want.uri when it is an https URL on an allowed muse.ai host,
   * otherwise '' (never throws, never logs the raw URL).
   */
  private extractAllowedDeepLink(want: Want): string {
    const uri: string | undefined = want.uri;
    if (uri === undefined || uri.length === 0) {
      return '';
    }
    if (!isAllowedMuseHost(uri)) {
      appLogger.warn(TAG, 'deep link rejected (host not allowed)');
      return '';
    }
    return uri;
  }

  // ==================== Locale ====================

  /**
   * Forces the en-US app preferred language so the Web HTTP
   * `Accept-Language` header aligns with the mobile-US persona. Guarded by
   * the persisted preference (default true); wrapped in try/catch because
   * the setting only takes effect after a cold start.
   */
  private applyUsLocale(): void {
    let force: boolean = US_LOCALE_DEFAULT;
    try {
      if (CoreServices.prefs.isReady()) {
        force = CoreServices.prefs.getBoolean(US_LOCALE_FORCE_ENABLED, US_LOCALE_DEFAULT);
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'read US_LOCALE_FORCE_ENABLED exception', err as Object);
    }
    if (!force) {
      return;
    }
    try {
      i18n.System.setAppPreferredLanguage('en-US');
      appLogger.info(TAG, 'app preferred language set to en-US');
    } catch (err) {
      appLogger.errorObject(TAG, 'setAppPreferredLanguage exception', err as Object);
    }
  }

  // ==================== Dark mode ====================

  private publishDarkMode(): void {
    const isDark: boolean = this.resolveIsDarkMode();
    const previous: boolean | undefined = AppStorage.get<boolean>(IS_DARK_MODE);
    if (previous !== isDark) {
      AppStorage.setOrCreate(IS_DARK_MODE, isDark);
    }
  }

  /** Configuration defaults to light; only DARK is treated as dark. */
  private resolveIsDarkMode(): boolean {
    const config: Configuration = this.context.config;
    return config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  // ==================== Window metrics (vp) ====================

  /**
   * Publishes window size in vp. Uses the UIContext px2vp so the density
   * conversion always matches the running page.
   */
  private publishWindowMetrics(windowClass: window.Window): void {
    try {
      const rect: window.Rect = windowClass.getWindowProperties().windowRect;
      this.writeSize(rect.width, rect.height);
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowProperties exception', err as Object);
    }
  }

  /**
   * Publishes safe-area insets in vp:
   * - top: TYPE_SYSTEM top rect (status bar)
   * - bottom: TYPE_NAVIGATION_INDICATOR bottom rect (gesture bar), with
   *   TYPE_SYSTEM bottom as fallback.
   */
  private publishAvoidAreaInsets(windowClass: window.Window): void {
    try {
      const systemArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      this.writeTopInset(systemArea.topRect.height);
      if (systemArea.bottomRect.height > 0) {
        this.writeBottomInset(systemArea.bottomRect.height);
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowAvoidArea TYPE_SYSTEM exception', err as Object);
    }
    try {
      const indicatorArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      if (indicatorArea.bottomRect.height > 0) {
        this.writeBottomInset(indicatorArea.bottomRect.height);
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowAvoidArea TYPE_NAVIGATION_INDICATOR exception', err as Object);
    }
  }

  private writeTopInset(px: number): void {
    const vp: number = this.px2vp(px);
    if (vp <= 0 || vp === this.publishedTopVp) {
      return;
    }
    this.publishedTopVp = vp;
    AppStorage.setOrCreate(INSET_TOP_VP, vp);
  }

  private writeBottomInset(px: number): void {
    const vp: number = this.px2vp(px);
    if (vp <= 0 || vp === this.publishedBottomVp) {
      return;
    }
    this.publishedBottomVp = vp;
    AppStorage.setOrCreate(INSET_BOTTOM_VP, vp);
  }

  private writeSize(widthPx: number, heightPx: number): void {
    const widthVp: number = this.px2vp(widthPx);
    const heightVp: number = this.px2vp(heightPx);
    if (widthVp === this.publishedWidthVp && heightVp === this.publishedHeightVp) {
      return;
    }
    this.publishedWidthVp = widthVp;
    this.publishedHeightVp = heightVp;
    AppStorage.setOrCreate(SCREEN_WIDTH_VP, widthVp);
    AppStorage.setOrCreate(SCREEN_HEIGHT_VP, heightVp);
  }

  /** Density conversion through the window's UIContext (falls back to 1:1). */
  private px2vp(px: number): number {
    const win: window.Window | null = this.mainWindow;
    if (win === null) {
      return px;
    }
    try {
      return win.getUIContext().px2vp(px);
    } catch (err) {
      appLogger.errorObject(TAG, 'px2vp exception', err as Object);
      return px;
    }
  }

  // ==================== Window listeners ====================

  private subscribeWindowListeners(windowClass: window.Window): void {
    // Detach first so repeated entry never accumulates listeners.
    this.detachWindowListeners();

    const avoidAreaCb: (data: window.AvoidAreaOptions) => void =
      (data: window.AvoidAreaOptions): void => {
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM) {
          this.writeTopInset(data.area.topRect.height);
          if (data.area.bottomRect.height > 0) {
            this.writeBottomInset(data.area.bottomRect.height);
          }
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          if (data.area.bottomRect.height > 0) {
            this.writeBottomInset(data.area.bottomRect.height);
          }
        }
      };
    const sizeCb: (size: window.Size) => void = (size: window.Size): void => {
      this.writeSize(size.width, size.height);
    };

    try {
      windowClass.on('avoidAreaChange', avoidAreaCb);
      this.onAvoidAreaChangeCallback = avoidAreaCb;
    } catch (err) {
      appLogger.errorObject(TAG, 'avoidAreaChange subscribe exception', err as Object);
    }
    try {
      windowClass.on('windowSizeChange', sizeCb);
      this.onWindowSizeChangeCallback = sizeCb;
    } catch (err) {
      appLogger.errorObject(TAG, 'windowSizeChange subscribe exception', err as Object);
    }
  }

  private detachWindowListeners(): void {
    const windowClass: window.Window | null = this.mainWindow;
    const avoidAreaCb: ((data: window.AvoidAreaOptions) => void) | null =
      this.onAvoidAreaChangeCallback;
    const sizeCb: ((size: window.Size) => void) | null = this.onWindowSizeChangeCallback;
    this.onAvoidAreaChangeCallback = null;
    this.onWindowSizeChangeCallback = null;
    if (windowClass === null) {
      return;
    }
    if (avoidAreaCb !== null) {
      try {
        windowClass.off('avoidAreaChange', avoidAreaCb);
      } catch (err) {
        appLogger.errorObject(TAG, 'avoidAreaChange unsubscribe exception', err as Object);
      }
    }
    if (sizeCb !== null) {
      try {
        windowClass.off('windowSizeChange', sizeCb);
      } catch (err) {
        appLogger.errorObject(TAG, 'windowSizeChange unsubscribe exception', err as Object);
      }
    }
  }

  // ==================== Window chrome ====================

  /**
   * Pre-first-frame chrome: edge-to-edge layout, dark-mode window background
   * (no white flash), hidden status/navigation bars, hidden window decor.
   *
   * setWindowLayoutFullScreen(true) + applyImmersiveBars() make HarmonyOS
   * hand the whole screen to the page: the top status bar and the bottom
   * gesture indicator (小白条) are both hidden, so the Web host renders
   * 100% edge-to-edge without any top/bottom padding.
   */
  private applyWindowChrome(windowClass: window.Window): void {
    const isDark: boolean = this.resolveIsDarkMode();
    try {
      windowClass.setWindowBackgroundColor(isDark ? '#111317' : '#FFFFFF');
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowBackgroundColor exception', err as Object);
    }
    try {
      windowClass.setWindowLayoutFullScreen(true)
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'setWindowLayoutFullScreen failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowLayoutFullScreen exception', err as Object);
    }
    // True full-immersive: hide the top status bar and the bottom gesture
    // indicator (小白条) so the web host owns every pixel of the screen.
    this.applyImmersiveBars(windowClass);
    this.applySystemBarProperties(windowClass, isDark);
    // Hide the system-drawn window decor (title bar) — it overlaps the
    // status bar row on phones and is meaningless for a full-bleed web host.
    try {
      windowClass.setWindowDecorVisible(false);
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowDecorVisible exception', err as Object);
    }
    // 2in1 devices also expose a decor height knob.
    if (deviceInfo.deviceType === '2in1') {
      try {
        windowClass.setWindowDecorHeight(40);
      } catch (err) {
        appLogger.errorObject(TAG, 'setWindowDecorHeight exception', err as Object);
      }
    }
  }

  /**
   * Hides the top status bar and the bottom navigation indicator (小白条).
   * Each call is guarded twice — a synchronous try/catch for unsupported
   * device types and a Promise `.catch` for asynchronous rejection — so a
   * device that does not expose these bars can never crash the ability.
   */
  private applyImmersiveBars(windowClass: window.Window): void {
    if (deviceInfo.deviceType === '2in1') {
      return;
    }
    try {
      windowClass.setSpecificSystemBarEnabled('status', false)
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'hide status bar failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'hide status bar exception', err as Object);
    }
    try {
      windowClass.setSpecificSystemBarEnabled('navigationIndicator', false)
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'hide navigation indicator failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'hide navigation indicator exception', err as Object);
    }
    // Defensive fallback: an empty name list disables both system bars.
    try {
      windowClass.setWindowSystemBarEnable([])
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'setWindowSystemBarEnable([]) failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowSystemBarEnable([]) exception', err as Object);
    }
  }

  /** Re-applies the full window chrome if the main window already exists. */
  private reapplyWindowChrome(): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null) {
      return;
    }
    this.applyWindowChrome(windowClass);
  }

  /** Transparent system bars with content color following the theme. */
  private applySystemBarProperties(windowClass: window.Window, isDark: boolean): void {
    if (deviceInfo.deviceType === '2in1') {
      return;
    }
    try {
      const barProperties: window.SystemBarProperties = {
        statusBarColor: '#00000000',
        navigationBarColor: '#00000000',
        statusBarContentColor: isDark ? '#FFFFFF' : '#000000'
      };
      windowClass.setWindowSystemBarProperties(barProperties)
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'setWindowSystemBarProperties failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowSystemBarProperties exception', err as Object);
    }
  }

  /** Re-apply surface + system bar colors after a day/night mode switch. */
  private applyDarkModeChrome(isDark: boolean): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null) {
      return;
    }
    try {
      windowClass.setWindowBackgroundColor(isDark ? '#111317' : '#FFFFFF');
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowBackgroundColor (config) exception', err as Object);
    }
    this.applySystemBarProperties(windowClass, isDark);
  }

  /** OFFSET keeps the web viewport height stable while the keyboard shows. */
  private applyKeyboardAvoidMode(windowClass: window.Window): void {
    try {
      windowClass.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.OFFSET);
      appLogger.info(TAG, 'keyboard avoid mode = OFFSET');
    } catch (err) {
      appLogger.errorObject(TAG, 'setKeyboardAvoidMode exception', err as Object);
    }
  }
}
