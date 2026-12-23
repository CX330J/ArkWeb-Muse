/**
 * EntryAbility — Stage-model UI ability.
 *
 * Responsibilities (Phase 1A):
 * - Kick off CoreServices.init as early as possible.
 * - Publish safe-area insets / window size (vp) and dark-mode state into
 *   AppStorage BEFORE first frame, and keep them updated via listeners.
 * - Stable root layout during IME transitions, hidden window decor,
 *   edge-to-edge layout with a VISIBLE adaptive status bar (the camera
 *   punch-hole row hosts it) and a HIDDEN bottom gesture bar (小白条).
 * - Validate muse.ai deep links (cold start + onNewWant) into AppStorage.
 * - Force the en-US app preferred language (mobile-US persona) when the
 *   stored preference allows it.
 *
 * loadContent('pages/Index') stays intact — Phase 2 wires the full host.
 */
import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { display, KeyboardAvoidMode, window } from '@kit.ArkUI';
import { BusinessError, deviceInfo, emitter } from '@kit.BasicServicesKit';
import { i18n } from '@kit.LocalizationKit';
import { pushService } from '@kit.PushKit';
import { initializeDevicePushToken, releaseDevicePushTokenContext,
  saveDevicePushToken } from '../core/notifications/PushTokenStore';
import { PushTokenFrameCallback, shouldStartPushTokenRequest } from '../core/notifications/PushTokenPolicy';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { CoreServices } from '../core/CoreServices';
import { AppCoordinator } from '../app/AppCoordinator';
import { appLogger } from '../core/logging/SafeLogger';
import { extractStrictMuseHttpsUrl } from '../core/constants/AppConfig';
import {
  getCloudPushDeliveryId,
  NOTIFY_PAIRED_PROFILE_KEY,
  validNotifyPairedProfileId
} from '../core/notifications/CloudPushService';
import {
  INSET_TOP_VP,
  INSET_BOTTOM_VP,
  SCREEN_WIDTH_VP,
  SCREEN_HEIGHT_VP,
  IME_HEIGHT_VP,
  IS_DARK_MODE,
  DEEP_LINK_URL,
  STAGE_STARTED_AT_MS,
  US_LOCALE_FORCE_ENABLED,
  CLOUD_PUSH_NOTIFY_PROFILE_ID
} from '../core/constants/StorageKeys';
import {
  APP_FOREGROUND_KEY,
  MAX_NOTIFICATION_ROUTE_FIELD_LENGTH,
  NotificationRoute,
  serializeNotificationRoute
} from '../core/notifications/NotificationModels';
import { isFilePickerActive } from '../web/WebFileChooser';
import {
  WEB_BACKGROUND_TIMER_ACTIVITY,
  pauseAllWebTimersIfIdle,
  resumeAllWebTimers
} from '../web/WebLifecycle';

const TAG: string = 'ArkWebMuseAbility';
const WEB_THEME_EVENT: string = 'museWebTheme';
interface WebThemeReport {
  dark: boolean;
  source: string;
  epoch: number;
}
const TRANSIENT_REMAINING_QUERY_TIMEOUT_MS: number = 1000;
const LOAD_CONTENT_RETRY_DELAYS_MS: Array<number> = [100, 400];

/** Default for US_LOCALE_FORCE_ENABLED before preferences exist. */
const US_LOCALE_DEFAULT: boolean = true;

/**
 * Clamp for the `muse.notificationId` Want parameter (positive signed
 * 32-bit): notification ids are small integers and the OS APIs that consume
 * them are int32-scoped.
 */
export const MAX_WANT_NUMBER: number = 2147483647;

/**
 * Clamp for the `muse.nonce` Want parameter (P2-8 / audit-2).
 *
 * The nonce is a `Date.now()`-scale millisecond timestamp (~1.7e12). The
 * old shared 32-bit clamp truncated every nonce to 2147483647, so two taps
 * (and every later tap) carried the SAME nonce and lost monotonic tap
 * identity. Nonces are compared/serialized as JS numbers, so the correct
 * ceiling is Number.MAX_SAFE_INTEGER.
 */
export const MAX_WANT_NONCE: number = Number.MAX_SAFE_INTEGER;

/**
 * AppStorage key carrying how long the app stayed in background before the
 * latest foreground return (ms, 0 when unknown). HarmonyOS freezes sockets
 * after ~2 s and releases them after ~12 s in background, so transport
 * recovery can key off this duration without changing coordinator signatures.
 */
export const BACKGROUND_DURATION_MS_KEY: string = 'muse_background_duration_ms';

/**
 * Manual non-negative integer parse with an explicit ceiling (no parseInt
 * dependency in ArkTS). Parsing stops at the first non-digit; a value that
 * would exceed `maxValue` is clamped EXACTLY to `maxValue`.
 */
export function parseBoundedWantNumber(text: string, maxValue: number): number {
  let value: number = 0;
  for (let i = 0; i < text.length; i++) {
    const code: number = text.charCodeAt(i);
    if (code < 48 || code > 57) {
      return value;
    }
    value = value * 10 + (code - 48);
    if (value > maxValue) {
      return maxValue;
    }
  }
  return value;
}

/**
 * Pure publication policy for a bottom safe-area sample (P2-16).
 *
 * `writeBottomInset` ignores invalid samples and any zero that arrives
 * BEFORE the first real measurement (pre-layout / API failure), but once a
 * positive inset has been measured a later zero is a REAL value (gesture
 * bar hidden, rotation, desktop mode) and must be published so the UI
 * collapses its spacer. Extracted so the mirrored unit tests can pin the
 * whole truth table without a live window.
 */
export function shouldPublishBottomInsetVp(vp: number, measured: boolean): boolean {
  if (!Number.isFinite(vp) || vp < 0) {
    return false;
  }
  if (vp <= 0 && !measured) {
    return false;
  }
  return true;
}

/**
 * Keep the root layout and Web surface at their full size during IME changes.
 * MuseWebHost resizes the web viewports. Native sheets keep their own policy
 * and EdgeControlPill follows IME_HEIGHT_VP independently.
 */
export const APP_KEYBOARD_AVOID_MODE: KeyboardAvoidMode = KeyboardAvoidMode.NONE;

/**
 * Resolves the IME height (px) carried by an `avoidAreaChange` sample.
 *
 * HarmonyOS keeps updating the `AvoidAreaType.TYPE_KEYBOARD` bottom rect when
 * the Huawei IME candidate bar / emoji panel grows or shrinks while the
 * keyboard is already open, WITHOUT always re-firing `keyboardHeightChange`
 * (Iteration 29A, Pura 80 API26 v12 sign-off). Both signals therefore feed
 * `writeImeHeight`, whose unchanged-vp dedupe makes the duplicate a no-op and
 * whose publish keeps the edge pill's 132vp IME clearance live at 120Hz.
 *
 * @param type avoid-area type of the sample.
 * @param typeKeyboardValue the `AvoidAreaType.TYPE_KEYBOARD` enum value.
 * @param bottomRectHeightPx sampled keyboard bottom-rect height in px.
 * @returns the clamped (>= 0) keyboard height in px when the sample is the
 *   keyboard area, or null for every other avoid-area type.
 */
export function resolveImeHeightFromAvoidArea(type: number, typeKeyboardValue: number,
  bottomRectHeightPx: number): number | null {
  if (type !== typeKeyboardValue) {
    return null;
  }
  if (!Number.isFinite(bottomRectHeightPx) || bottomRectHeightPx < 0) {
    return 0;
  }
  return bottomRectHeightPx;
}

export default class EntryAbility extends UIAbility {
  private mainWindow: window.Window | null = null;
  private chromeIsDark: boolean = false;
  private systemIsDark: boolean = false;
  private chromeWindow: window.Window | null = null;
  private chromeSurfaceReady: boolean = false;
  private systemBarEpoch: number = 0;
  private systemBarUpdate: Promise<void> = Promise.resolve();
  private webTheme: WebThemeReport | null = null;
  private webThemeSequence: number = 0;
  private readonly onWebThemeReport: Callback<emitter.GenericEventData<string>> =
    (eventData: emitter.GenericEventData<string>): void => {
      try {
        const report: WebThemeReport = JSON.parse(eventData.data ?? '');
        if (!Number.isFinite(report.epoch) || report.epoch <= this.webThemeSequence ||
          typeof report.dark !== 'boolean') { return; }
        this.webThemeSequence = report.epoch;
        this.webTheme = report;
        this.reapplyWindowChrome();
      } catch (err) {
        appLogger.warn(TAG, 'web theme report rejected');
      }
    };
  private abilityVisible: boolean = true;
  /** Background transition timestamp for socket-freeze/release duration tracking. */
  private lastBackgroundAtMs: number = 0;
  private lastBackgroundDurationMs: number = 0;
  private transientEpoch: number = 0;
  private transientRequestId: number = -1;
  private transientTimer: number = -1;
  // A restored stage can replace mainWindow before we unsubscribe the old one.
  private listenerWindow: window.Window | null = null;
  private onKeyboardHiddenCallback: ((info: window.KeyboardInfo) => void) | null = null;
  private imeHiddenAtMs: number = -1;
  // Named callback members: window.off() only unregisters when handed the
  // same function reference, so re-entry does not accumulate listeners.
  private onAvoidAreaChangeCallback: ((data: window.AvoidAreaOptions) => void) | null = null;
  private onWindowSizeChangeCallback: ((size: window.Size) => void) | null = null;
  private onKeyboardHeightChangeCallback: ((heightPx: number) => void) | null = null;
  // Last values published to AppStorage — skip writes when unchanged.
  private publishedTopVp: number = -1;
  private publishedBottomVp: number = -1;
  private publishedWidthVp: number = -1;
  private publishedHeightVp: number = -1;
  /** Last soft keyboard height published to AppStorage (vp, 0 = closed). */
  private publishedImeHeightVp: number = 0;
  /**
   * True once a POSITIVE inset has been measured. Before that, a zero sample
   * (pre-layout / API failure) is ignored so the first frame keeps its
   * spacer; afterwards zero is a REAL value (system bars hidden, rotation,
   * desktop mode) and must be published so the UI collapses the spacer
   * (P2-APP-13).
   */
  private topInsetMeasured: boolean = false;
  private bottomInsetMeasured: boolean = false;
  /** True once loadContent succeeded — window APIs are safe to re-apply. */
  private contentLoaded: boolean = false;
  private contentLoadAttempt: number = 0;
  private contentLoadRetryTimer: number = -1;
  private activeLoadContentStage: window.WindowStage | null = null;
  private pushTokenSubscribed: boolean = false;
  private pushTokenRequestInFlight: boolean = false;
  private pushTokenRequestStarted: boolean = false;
  private readonly onPushTokenChanged: Callback<string> = (token: string): void => {
    saveDevicePushToken(this.context, token).catch((): void => {
      appLogger.warn(TAG, 'Push Kit token refresh could not be stored');
    });
    AppCoordinator.acquireShared().refreshCloudPush(true);
  };

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    emitter.on<string>(WEB_THEME_EVENT, this.onWebThemeReport);
    // Iter 42B: bootstrap the PROCESS-SHARED AppCoordinator HERE, before
    // onWindowStageCreate() even runs. CoreServices (prefs + HUKS vault),
    // ProfileRepository.init(), settings, the core load and the startup proxy
    // boot now overlap window chrome setup and loadContent('pages/Index')
    // instead of starting only after Index.aboutToAppear() (which cost ~1.7 s
    // of stageToInit on the live emulator). init() is single-flight, so the
    // page joins the same promise; the AbilityStage timestamp keeps the
    // startup timeline anchored to the real process start.
    // Run BEFORE registerNotificationWant(): the bound background-push
    // account is read from preferences synchronously and a bound deep link
    // must queue onto the shared coordinator, never a throwaway instance.
    try {
      AppCoordinator.preloadForAbility(this.context, this.resolveLaunchAnchorMs());
    } catch (err) {
      appLogger.errorObject(TAG, 'coordinator preload exception', err as Object);
    }
    // Restore the bound background-push account before the account list
    // renders so only that card shows the 「推送」 badge right after launch.
    try {
      AppStorage.setOrCreate(CLOUD_PUSH_NOTIFY_PROFILE_ID, this.boundNotifyProfileId());
    } catch (err) {
      // Non-UI harness: AppStorage is unavailable.
    }
    const hasNotification: boolean = this.registerNotificationWant(want, true);
    if (canIUse('SystemCapability.Push.PushService')) {
      try {
        pushService.on('tokenUpdate', this, this.onPushTokenChanged);
        this.pushTokenSubscribed = true;
      } catch (err) {
        appLogger.warn(TAG, 'Push Kit token callback unavailable');
      }
    }

    // ArkWeb engine warm-up is owned EXCLUSIVELY by MyAbilityStage.onCreate
    // (the module `srcEntry`, which always runs before any UIAbility in this
    // process). That single call already loads the local Chromium binary in
    // parallel with mihomo startup, opens ZERO network sockets (proxy-gate
    // safe) and shaves the engine boot off the first <Web> attach. The former
    // duplicate call here carried its own module-scoped boolean — two
    // independent one-shot flags for one documented global one-shot API
    // (iter23b §1.1) — and was removed in Iteration 25B. If the stage warm-up
    // ever fails, the engine still lazy-initializes on the first attach.

    // Follow the system dark/light mode; publish before first frame so the
    // page can pick the right background without a white flash.
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      appLogger.errorObject(TAG, 'setColorMode exception', err as Object);
    }
    this.publishDarkMode();

    // The soft keyboard is closed at launch: publish the zero baseline so the
    // shell's @StorageProp(IME_HEIGHT_VP) starts from a real value instead of
    // a stale height left by a previous ability instance.
    this.publishedImeHeightVp = 0;
    AppStorage.setOrCreate(IME_HEIGHT_VP, 0);

    // Cold-start deep link: validate want.uri before anything else.
    const coldStartUrl: string = hasNotification ? '' : this.extractAllowedDeepLink(want);
    AppStorage.setOrCreate(DEEP_LINK_URL, coldStartUrl);
    if (!hasNotification) {
    }
    if (coldStartUrl.length > 0) {
      appLogger.info(TAG, 'cold start deep link accepted');
    }

    // Align the app language with the mobile-US persona (default on).
    this.applyUsLocale();
    appLogger.info(TAG, 'ability onCreate');
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    if (this.registerNotificationWant(want)) {
      return;
    }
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

    this.cancelLoadContentRetry();
    this.activeLoadContentStage = windowStage;
    this.loadContentWithRetry(windowStage, windowClass);
  }

  private loadContentWithRetry(windowStage: window.WindowStage, windowClass: window.Window | null): void {
    if (this.activeLoadContentStage !== windowStage) {
      return;
    }
    this.contentLoadAttempt++;
    let callbackHandled: boolean = false;
    try {
      windowStage.loadContent('pages/Index', (err: BusinessError) => {
        if (callbackHandled) {
          return;
        }
        callbackHandled = true;
        if (this.activeLoadContentStage !== windowStage) {
          return;
        }
        if (err && err.code !== 0) {
          appLogger.errorObject(TAG, 'loadContent failed on attempt ' + this.contentLoadAttempt.toString(), err);
          this.scheduleLoadContentRetry(windowStage, windowClass);
          return;
        }
        appLogger.info(TAG, 'loadContent ok');
        this.activeLoadContentStage = null;
        this.contentLoadAttempt = 0;
        // A stage destroyed or replaced before the async callback settles must
        // never re-apply chrome or republish metrics for a dead window.
        if (windowClass === null || this.mainWindow !== windowClass) {
          return;
        }
        this.contentLoaded = true;
        // The window is fully alive only now: re-publish metrics/insets (the
        // early UIContext px2vp can fail with 1300002) and re-assert the
        // immersive chrome / window background that failed pre-first-frame.
        this.publishWindowMetrics(windowClass);
        this.publishAvoidAreaInsets(windowClass);
        this.reapplyWindowChrome();
        // Keyboard avoidance is a UIContext call; after content load is the
        // safe point and does not block first frame.
        this.applyKeyboardAvoidMode(windowClass);
        windowClass.getUIContext().postFrameCallback(new PushTokenFrameCallback((): void => {
          if (this.mainWindow === windowClass && this.contentLoaded) {
            this.startPushTokenInitialization();
          }
        }));
      });
    } catch (err) {
      if (!callbackHandled && this.activeLoadContentStage === windowStage) {
        callbackHandled = true;
        appLogger.errorObject(TAG, 'loadContent threw on attempt ' + this.contentLoadAttempt.toString(), err as Object);
        this.scheduleLoadContentRetry(windowStage, windowClass);
      }
    }
  }

  private scheduleLoadContentRetry(windowStage: window.WindowStage, windowClass: window.Window | null): void {
    if (this.contentLoadRetryTimer >= 0) {
      clearTimeout(this.contentLoadRetryTimer);
      this.contentLoadRetryTimer = -1;
    }
    const retryIndex: number = this.contentLoadAttempt - 1;
    if (retryIndex >= LOAD_CONTENT_RETRY_DELAYS_MS.length) {
      this.activeLoadContentStage = null;
      appLogger.error(TAG, 'loadContent exhausted bounded retries; terminating ability');
      try {
        this.context.terminateSelf().catch((err: Object): void => {
          appLogger.errorObject(TAG, 'terminateSelf after loadContent failure failed', err);
        });
      } catch (err) {
        appLogger.errorObject(TAG, 'terminateSelf after loadContent failure threw', err as Object);
      }
      return;
    }
    const retryDelayMs: number = LOAD_CONTENT_RETRY_DELAYS_MS[retryIndex];
    this.contentLoadRetryTimer = setTimeout((): void => {
      this.contentLoadRetryTimer = -1;
      if (this.activeLoadContentStage === windowStage) {
        this.loadContentWithRetry(windowStage, windowClass);
      }
    }, retryDelayMs);
  }

  private cancelLoadContentRetry(): void {
    if (this.contentLoadRetryTimer >= 0) {
      clearTimeout(this.contentLoadRetryTimer);
      this.contentLoadRetryTimer = -1;
    }
    this.activeLoadContentStage = null;
    this.contentLoadAttempt = 0;
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const darkMode: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    const lightMode: ConfigurationConstant.ColorMode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    if (newConfig.colorMode !== darkMode && newConfig.colorMode !== lightMode) {
      return;
    }
    const isDark: boolean = newConfig.colorMode === darkMode;
    this.systemIsDark = isDark;
    this.chromeIsDark = isDark;
    const previous: boolean | undefined = AppStorage.get<boolean>(IS_DARK_MODE);
    if (previous !== isDark) {
      AppStorage.setOrCreate(IS_DARK_MODE, isDark);
      appLogger.info(TAG, 'dark mode updated: ' + (isDark ? 'dark' : 'light'));
    }
    // Use the explicit incoming mode; the unified applier preserves web and
    // overlay overrides while still rewriting bars when the mode is unchanged.
    this.reapplyWindowChrome();
  }

  onWindowStageRestore(windowStage: window.WindowStage): void {
    // Restored from a saved state: re-acquire the window and re-assert
    // edge-to-edge + adaptive system bars before content renders again.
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
      this.reapplyWindowChrome();
      this.applyKeyboardAvoidMode(windowClass);
      this.reconcileImeHeight(windowClass, false);
    }
    appLogger.info(TAG, 'ability onWindowStageRestore');
  }

  onForeground(): void {
    resumeAllWebTimers((): void => {
      try {
        webview.WebviewController.resumeAllTimers();
      } catch (err) {
        appLogger.warn(TAG, 'web timer resume unavailable');
      }
    });
    this.abilityVisible = true;
    this.cancelBackgroundTailDelay();
    const backgroundDurationMs: number = this.lastBackgroundAtMs > 0
      ? Math.max(0, Date.now() - this.lastBackgroundAtMs) : 0;
    this.lastBackgroundAtMs = 0;
    this.lastBackgroundDurationMs = backgroundDurationMs;
    AppStorage.setOrCreate(BACKGROUND_DURATION_MS_KEY, backgroundDurationMs);
    if (backgroundDurationMs > 0) {
      appLogger.info(TAG, 'backgroundDurationMs=' + backgroundDurationMs.toString());
    }
    const foregroundWindow: window.Window | null = this.mainWindow;
    if (foregroundWindow !== null) {
      this.publishWindowMetrics(foregroundWindow);
      this.publishAvoidAreaInsets(foregroundWindow);
    }
    if (this.mainWindow !== null && this.publishedImeHeightVp > 0) {
      // The IME may have disappeared while this window had no focus.
      this.reconcileImeHeight(this.mainWindow, false);
    }
    const coordinator: AppCoordinator = AppCoordinator.acquireShared();
    coordinator.onAbilityForeground(backgroundDurationMs);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportPicker(isFilePickerActive(), true);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportDownloadPicker(false, true);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportBackgroundWork(false, true);
    AppStorage.setOrCreate(APP_FOREGROUND_KEY, true);
    this.reapplyForegroundStatusBar();
  }

  onBackground(): void {
    if (!this.abilityVisible) { return; }
    this.lastBackgroundAtMs = Date.now();
    // The process may still be alive with the WebSocket running; the page
    // uses this flag to decide whether a new event deserves a notification.
    const coordinator: AppCoordinator = AppCoordinator.acquireShared();
    this.abilityVisible = false;
    coordinator.onAbilityBackground();
    AppStorage.setOrCreate(APP_FOREGROUND_KEY, false);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportPicker(isFilePickerActive(), true);
    WEB_BACKGROUND_TIMER_ACTIVITY.reportBackgroundWork(coordinator.hasPendingBackgroundTail(), true);
    pauseAllWebTimersIfIdle(true, WEB_BACKGROUND_TIMER_ACTIVITY.snapshot(), (): void => {
      try {
        webview.WebviewController.pauseAllTimers();
      } catch (err) {
        appLogger.warn(TAG, 'web timer pause unavailable');
      }
    });
    this.requestBackgroundTailDelay(coordinator).catch((): void => {
      appLogger.warn(TAG, 'transient tail unavailable');
    });
  }

  private cancelBackgroundTailDelay(): void {
    this.transientEpoch++;
    if (this.transientTimer >= 0) { clearTimeout(this.transientTimer); }
    this.transientTimer = -1;
    const id: number = this.transientRequestId;
    this.transientRequestId = -1;
    if (id >= 0) {
      try { backgroundTaskManager.cancelSuspendDelay(id); } catch (err) {
        appLogger.warn(TAG, 'transient task cancellation unavailable');
      }
    }
  }

  /** Only this Ability background transition may request a bounded tail lease. */
  private async requestBackgroundTailDelay(coordinator: AppCoordinator): Promise<void> {
    this.cancelBackgroundTailDelay();
    const epoch: number = this.transientEpoch;
    if (!coordinator.hasPendingBackgroundTail()) { return; }
    const stop = (): void => {
      if (epoch !== this.transientEpoch) { return; }
      this.cancelBackgroundTailDelay();
      coordinator.cancelBackgroundTail();
    };
    try {
      const info: backgroundTaskManager.TransientTaskInfo =
        await backgroundTaskManager.getTransientTaskInfo();
      if (epoch !== this.transientEpoch || this.abilityVisible ||
        !coordinator.hasPendingBackgroundTail()) { return; }
      if (!Number.isFinite(info.remainingQuota) || info.remainingQuota <= 0 ||
        info.transientTasks.length > 0) { return; }
      const grant: backgroundTaskManager.DelaySuspendInfo =
        backgroundTaskManager.requestSuspendDelay('完成本次回复或用户操作尾部', stop);
      if (epoch !== this.transientEpoch || this.abilityVisible) {
        try { backgroundTaskManager.cancelSuspendDelay(grant.requestId); } catch (err) {
          appLogger.warn(TAG, 'transient task cancellation unavailable');
        }
        return;
      }
      this.transientRequestId = grant.requestId;
      const grantBudget: number = Math.min(30000, grant.actualDelayTime, info.remainingQuota);
      if (!Number.isFinite(grantBudget) || grantBudget <= 0) { stop(); return; }
      const deadlineMs: number = Date.now() + grantBudget;
      // Own a watchdog BEFORE querying the OS. A hung query must neither
      // hold the lease nor keep this async method pending indefinitely.
      this.transientTimer = setTimeout((): void => {
        appLogger.info(TAG, 'transient remaining-time query timed out');
        stop();
      }, Math.min(TRANSIENT_REMAINING_QUERY_TIMEOUT_MS, grantBudget));
      backgroundTaskManager.getRemainingDelayTime(grant.requestId).then((remainingMs: number): void => {
        if (epoch !== this.transientEpoch) { return; }
        clearTimeout(this.transientTimer);
        this.transientTimer = -1;
        const budget: number = Math.min(remainingMs, deadlineMs - Date.now());
        if (this.abilityVisible || !Number.isFinite(budget) || budget <= 0 ||
          !coordinator.hasPendingBackgroundTail()) { stop(); return; }
        this.transientTimer = setTimeout(stop, budget);
        coordinator.startBackgroundTail(stop);
      }).catch((): void => {
        stop();
        appLogger.info(TAG, 'transient remaining-time query unavailable');
      });
    } catch (err) {
      stop();
      appLogger.info(TAG, 'transient tail granted=0');
    }
  }

  /**
   * System memory pressure (Ability.onMemoryLevel, since API 9).
   *
   * Forwarded synchronously to the live AppCoordinator, which evaluates the
   * pure MemoryPressurePolicy and trims only rebuildable caches (fingerprint
   * script LRU + ArkWeb inactive engine caches). It never clears session
   * cookies, never remounts/kills the live muse.ai WebView and never weakens
   * the proxy gate. With no live coordinator (cold start / page rebuild)
   * this is a safe no-op.
   */
  onMemoryLevel(level: AbilityConstant.MemoryLevel): void {
    if (level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_CRITICAL ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_LOW ||
      level === AbilityConstant.MemoryLevel.MEMORY_LEVEL_BACKGROUND_CRITICAL) {
      const snapshotTickKey: string = 'muse_continuity_snapshot_evict_tick';
      const previousTick: number | undefined = AppStorage.get<number>(snapshotTickKey);
      AppStorage.setOrCreate(snapshotTickKey, (previousTick === undefined ? 0 : previousTick) + 1);
    }
    AppCoordinator.dispatchMemoryLevel(level);
  }

  onWindowStageDestroy(): void {
    this.cancelLoadContentRetry();
    this.detachWindowListeners();
    this.mainWindow = null;
    this.contentLoaded = false;
    // A destroyed stage cannot keep a stale keyboard height alive across a
    // restore; the next stage starts from the closed-keyboard baseline.
    this.publishedImeHeightVp = 0;
    AppStorage.setOrCreate(IME_HEIGHT_VP, 0);
    appLogger.info(TAG, 'ability onWindowStageDestroy');
  }

  onDestroy(): void {
    this.cancelLoadContentRetry();
    releaseDevicePushTokenContext(this.context);
    this.abilityVisible = false;
    this.cancelBackgroundTailDelay();
    if (this.pushTokenSubscribed) {
      try {
        pushService.off('tokenUpdate', this.onPushTokenChanged);
      } catch (err) {
        appLogger.warn(TAG, 'Push Kit token callback cleanup failed');
      }
      this.pushTokenSubscribed = false;
    }
    emitter.off<string>(WEB_THEME_EVENT, this.onWebThemeReport);
    // Defensive teardown: onWindowStageDestroy normally runs first, but an
    // ability destroyed without it must not retain window listeners/window.
    this.detachWindowListeners();
    this.mainWindow = null;
    this.contentLoaded = false;
    // Iter 42B: the REAL ability exit tears down the process-shared
    // coordinator (proxy manager listeners, traffic timer, emitter handlers,
    // background keeper) and resets the singleton, so a recreated ability
    // preloads a clean instance. Index.aboutToDisappear() only detaches its
    // UI listener and never destroys the shared bootstrap.
    AppCoordinator.disposeShared();
    appLogger.info(TAG, 'ability onDestroy');
  }

  // ==================== Bootstrap ====================

  /**
   * Iter 42B: the monotonic anchor for the shared coordinator's startup
   * timeline. `MyAbilityStage.onCreate()` always runs first and publishes the
   * real process-entry timestamp; when AppStorage is unavailable (non-UI
   * harness) the ability's own start time is the honest fallback.
   */
  private resolveLaunchAnchorMs(): number {
    try {
      const stageAtMs: number | undefined = AppStorage.get<number>(STAGE_STARTED_AT_MS);
      if (stageAtMs !== undefined && Number.isFinite(stageAtMs) && stageAtMs > 0) {
        return stageAtMs;
      }
    } catch (err) {
      // Non-UI harness: fall through to the local clock.
    }
    return Date.now();
  }

  // ==================== Deep links ====================

  /**
   * Returns a canonical HTTPS URL on an allowed muse.ai host,
   * otherwise '' (never throws, never logs the raw URL).
   */
  private extractAllowedDeepLink(want: Want): string {
    const uri: string | undefined = want.uri;
    if (uri === undefined || uri.length === 0) {
      return '';
    }
    if (uri === 'musearkweb://main' || uri === 'musearkweb://main/') { return 'https://muse.ai/'; }
    const threadMatch: RegExpMatchArray | null =
      uri.match(/^musearkweb:\/\/thread\/([A-Za-z0-9_-][A-Za-z0-9._~-]{0,127})$/);
    if (threadMatch !== null && threadMatch[0] === uri) {
      return 'https://muse.ai/thread/' + encodeURIComponent(threadMatch[1]);
    }
    const canonicalUrl: string = extractStrictMuseHttpsUrl(uri);
    if (canonicalUrl.length === 0) {
      appLogger.warn(TAG, 'deep link rejected (host not allowed)');
      return '';
    }
    return canonicalUrl;
  }

  /** Account locally bound to this device's background-push notify pairing. */
  private boundNotifyProfileId(): string {
    try {
      return validNotifyPairedProfileId(
        CoreServices.prefs.getString(NOTIFY_PAIRED_PROFILE_KEY, ''));
    } catch (err) {
      return '';
    }
  }

  /**
   * Routes an allowed `musearkweb://main` / `musearkweb://thread/<id>` deep
   * link to the account bound to background push, so a tap arriving while a
   * different account is active switches accounts BEFORE loading the target.
   * Returns '' for every other Want or when no bound account exists; the
   * legacy DEEP_LINK_URL flow then applies unchanged.
   */
  private extractBoundDeepLinkRoute(want: Want): string {
    const uri: string | undefined = want.uri;
    if (uri === undefined || !uri.startsWith('musearkweb://')) {
      return '';
    }
    const url: string = this.extractAllowedDeepLink(want);
    if (url.length === 0) {
      return '';
    }
    const boundProfileId: string = this.boundNotifyProfileId();
    if (boundProfileId.length === 0) {
      return '';
    }
    const route: NotificationRoute = {
      profileId: boundProfileId,
      sessionId: '',
      mainConversation: url === 'https://muse.ai/',
      url: url,
      notificationId: 0,
      action: 'open'
    };
    return serializeNotificationRoute(route);
  }

  private startPushTokenInitialization(): void {
    if (!shouldStartPushTokenRequest(canIUse('SystemCapability.Push.PushService'), this.contentLoaded,
      this.pushTokenRequestInFlight) || this.pushTokenRequestStarted) {
      return;
    }
    this.pushTokenRequestStarted = true;
    this.pushTokenRequestInFlight = true;
    initializeDevicePushToken(this.context).catch((): void => {
      this.pushTokenRequestStarted = false;
      appLogger.warn(TAG, 'Push Kit token initialization unavailable');
    }).finally((): void => {
      this.pushTokenRequestInFlight = false;
    });
  }

  /**
   * Extracts the notification routing record from WantAgent parameters.
   * Returns '' when the want carries no notification data (normal launch /
   * deep link). Unsafe URLs are dropped; the route itself is still usable
   * for account switching.
   */
  private registerNotificationWant(want: Want, cold: boolean = false): boolean {
    const cloudDelivery: string = getCloudPushDeliveryId(want.uri ?? '');
    if (cloudDelivery.length > 0) {
      AppCoordinator.acquireShared().queueCloudDelivery(cloudDelivery);
      return true;
    }
    const parameters: Record<string, Object> | undefined = want.parameters;
    const hasNotificationAction: boolean = parameters !== undefined && parameters !== null &&
      parameters['muse.action'] !== undefined;
    if (!hasNotificationAction) {
      const boundRoute: string = this.extractBoundDeepLinkRoute(want);
      if (boundRoute.length > 0) {
        AppCoordinator.acquireShared().queueNotificationRoute(boundRoute);
        return true;
      }
    }
    const route: string = this.extractNotificationRoute(want);
    if (route.length === 0) {
      // A malformed notification Want is consumed and dropped. Letting it fall
      // through to the generic URI handler could open an unrelated deep link.
      return hasNotificationAction;
    }
    AppCoordinator.acquireShared().queueNotificationRoute(route);
    return true;
  }

  private extractNotificationRoute(want: Want): string {
    const parameters: Record<string, Object> | undefined = want.parameters;
    if (parameters === undefined || parameters === null) {
      return '';
    }
    if (this.hasOversizedWantField(parameters, 'muse.profileId') ||
      this.hasOversizedWantField(parameters, 'muse.sessionId') ||
      this.hasOversizedWantField(parameters, 'muse.url') ||
      this.hasOversizedWantField(parameters, 'muse.mainConversation') ||
      this.hasOversizedWantField(parameters, 'muse.notificationId') ||
      this.hasOversizedWantField(parameters, 'muse.action') ||
      this.hasOversizedWantField(parameters, 'muse.serviceId') ||
      this.hasOversizedWantField(parameters, 'muse.nonce')) {
      return '';
    }
    const profileId: string = this.readWantString(parameters, 'muse.profileId');
    const sessionId: string = this.readWantString(parameters, 'muse.sessionId');
    const rawUrl: string = this.readWantString(parameters, 'muse.url');
    const url: string = extractStrictMuseHttpsUrl(rawUrl);
    if (profileId.length === 0 && sessionId.length === 0 && url.length === 0) {
      return '';
    }
    const route: NotificationRoute = {
      profileId: profileId,
      sessionId: sessionId,
      mainConversation: this.readWantString(parameters, 'muse.mainConversation') === 'true',
      url: url,
      notificationId: this.readWantNumber(parameters, 'muse.notificationId', MAX_WANT_NUMBER),
      action: this.readWantString(parameters, 'muse.action')
    };
    // Preserve the WantAgent's monotonic nonce so two taps targeting the same
    // muse.ai URL still serialize differently (onNewWant's dedupe guard) and
    // the exact tap identity survives to the coordinator. P2-8: the nonce is
    // a Date.now()-scale value and MUST use the 53-bit ceiling — the shared
    // 32-bit clamp truncated every nonce to 2147483647.
    const nonce: number = this.readWantNumber(parameters, 'muse.nonce', MAX_WANT_NONCE);
    if (nonce > 0) {
      route.nonce = nonce;
    }
    return serializeNotificationRoute(route);
  }

  private readWantString(parameters: Record<string, Object>, key: string): string {
    const value: Object | undefined = parameters[key];
    if (value === undefined || value === null) {
      return '';
    }
    const valueType: string = typeof value;
    if (valueType !== 'string' && valueType !== 'number' && valueType !== 'boolean') {
      return '';
    }
    try {
      return value.toString();
    } catch (err) {
      return '';
    }
  }

  private hasOversizedWantField(parameters: Record<string, Object>, key: string): boolean {
    const value: Object | undefined = parameters[key];
    if (value === undefined || value === null) {
      return false;
    }
    const valueType: string = typeof value;
    if (valueType === 'string') {
      const stringValue: string = value.toString();
      return stringValue.length > MAX_NOTIFICATION_ROUTE_FIELD_LENGTH;
    }
    // Want parameters only need primitive scalars. Refuse objects instead of
    // invoking arbitrary conversion methods while validating launch input.
    return valueType !== 'number' && valueType !== 'boolean';
  }

  /** Manual non-negative integer parse with an explicit per-field ceiling. */
  private readWantNumber(parameters: Record<string, Object>, key: string, maxValue: number): number {
    return parseBoundedWantNumber(this.readWantString(parameters, key), maxValue);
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
    this.systemIsDark = isDark;
    this.chromeIsDark = isDark;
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
   * - top: TYPE_SYSTEM top rect (status bar), raised to the camera cutout
   *   height when that is taller, so the Web host never renders under the
   *   punch-hole camera.
   * - bottom: TYPE_NAVIGATION_INDICATOR bottom rect (gesture bar), with
   *   TYPE_SYSTEM bottom as fallback.
   */
  private publishAvoidAreaInsets(windowClass: window.Window): void {
    let topPx: number = 0;
    try {
      const systemArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      topPx = systemArea.topRect.height;
      if (systemArea.bottomRect.height > 0) {
        this.writeBottomInset(systemArea.bottomRect.height);
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowAvoidArea TYPE_SYSTEM exception', err as Object);
    }
    try {
      const cutoutArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_CUTOUT);
      if (cutoutArea.topRect.height > topPx) {
        topPx = cutoutArea.topRect.height;
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowAvoidArea TYPE_CUTOUT exception', err as Object);
    }
    this.writeTopInset(topPx);
    try {
      const indicatorArea: window.AvoidArea =
        windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      // P2-16: pass the height UNCONDITIONALLY. writeBottomInset ignores
      // pre-measurement zeros itself and honors a real 0 after the first
      // positive sample (gesture bar hidden / rotation / desktop mode), so a
      // stale positive inset can never keep the bottom spacer inflated.
      this.writeBottomInset(indicatorArea.bottomRect.height);
    } catch (err) {
      appLogger.errorObject(TAG, 'getWindowAvoidArea TYPE_NAVIGATION_INDICATOR exception', err as Object);
    }
  }

  private writeTopInset(px: number): void {
    const vp: number = this.px2vp(px);
    if (!Number.isFinite(vp) || vp < 0) {
      return;
    }
    if (vp <= 0 && !this.topInsetMeasured) {
      // Never publish zero before the first real measurement.
      return;
    }
    if (vp > 0) {
      this.topInsetMeasured = true;
    }
    if (vp === this.publishedTopVp) {
      return;
    }
    this.publishedTopVp = vp;
    AppStorage.setOrCreate(INSET_TOP_VP, vp);
  }

  private writeBottomInset(px: number): void {
    const vp: number = this.px2vp(px);
    // P2-16: shared pure policy — invalid samples are dropped, zero is
    // ignored only BEFORE the first positive measurement, and a real zero
    // after that is published (collapsing the spacer).
    if (!shouldPublishBottomInsetVp(vp, this.bottomInsetMeasured)) {
      return;
    }
    if (vp > 0) {
      this.bottomInsetMeasured = true;
    }
    if (vp === this.publishedBottomVp) {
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

  /** Px → vp for the IME height, clamping an invalid / negative sample to 0. */
  private toVp(px: number): number {
    const vp: number = this.px2vp(px);
    if (!Number.isFinite(vp) || vp < 0) {
      return 0;
    }
    return vp;
  }

  /**
   * Publishes the soft keyboard height (vp) for the shell's IME-aware edge
   * pill clamp. Writes AppStorage ONLY when the value changed; closing the
   * keyboard publishes 0 so the pill glides back to its docked yRatio.
   */
  private writeImeHeight(px: number): void {
    const vp: number = this.toVp(px);
    if (vp === this.publishedImeHeightVp) {
      return;
    }
    this.publishedImeHeightVp = vp;
    AppStorage.setOrCreate(IME_HEIGHT_VP, vp);
  }

  /**
   * Density conversion. The per-window UIContext path is exact but can throw
   * WINDOW_STATE_ABNORMAL (1300002) before the window is shown, so fall back
   * to the physical display density instead of a wrong 1:1 px→vp guess.
   */
  private px2vp(px: number): number {
    const win: window.Window | null = this.mainWindow;
    if (win !== null) {
      try {
        return win.getUIContext().px2vp(px);
      } catch (err) {
        // Window not ready yet — use the display density fallback below.
      }
    }
    try {
      const density: number = display.getDefaultDisplaySync().densityPixels;
      if (density > 0) {
        return px / density;
      }
    } catch (err) {
      appLogger.errorObject(TAG, 'display density exception', err as Object);
    }
    return px;
  }

  // ==================== Window listeners ====================

  private readImeOverlap(windowClass: window.Window): number | null {
    try {
      const px: number = windowClass.getWindowAvoidArea(window.AvoidAreaType.TYPE_KEYBOARD).bottomRect.height;
      return Number.isFinite(px) && px >= 0 ? px : null;
    } catch (_err) {
      return null;
    }
  }

  private reconcileImeHeight(windowClass: window.Window, didHide: boolean): void {
    const overlap: number | null = this.readImeOverlap(windowClass);
    // A delayed hide event must not clear a keyboard that has already reopened.
    if (overlap === null && !didHide) { return; }
    this.imeHiddenAtMs = (overlap ?? 0) === 0 ? Date.now() : -1;
    this.writeImeHeight(overlap ?? 0);
  }

  private acceptImeHeight(windowClass: window.Window, heightPx: number): void {
    if (heightPx > 0 && this.imeHiddenAtMs >= 0) {
      // Confirm the first positive sample after hide. A late candidate-panel
      // callback can otherwise strand both the pill and the page above the IME.
      // A new keyboard can publish its height before getWindowAvoidArea catches
      // up, so this extra read only guards the tail of the closing animation.
      if (Date.now() - this.imeHiddenAtMs < 350 && this.readImeOverlap(windowClass) === 0) { return; }
      this.imeHiddenAtMs = -1;
    }
    this.writeImeHeight(heightPx);
  }

  private subscribeWindowListeners(windowClass: window.Window): void {
    // Detach first so repeated entry never accumulates listeners.
    this.detachWindowListeners();
    this.listenerWindow = windowClass;
    this.imeHiddenAtMs = -1;

    const avoidAreaCb: (data: window.AvoidAreaOptions) => void =
      (data: window.AvoidAreaOptions): void => {
        if (this.listenerWindow !== windowClass) { return; }
        if (data.type === window.AvoidAreaType.TYPE_SYSTEM
          || data.type === window.AvoidAreaType.TYPE_CUTOUT) {
          // Recompute instead of trusting one rect: the top inset must be
          // max(status bar, camera cutout) even when only one of them changes.
          const win: window.Window | null = this.mainWindow;
          if (win !== null) {
            this.publishAvoidAreaInsets(win);
          }
        } else if (data.type === window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR) {
          // P2-16: unconditional — a real 0 (hidden gesture bar) must
          // collapse the bottom inset, not be swallowed by a > 0 guard.
          this.writeBottomInset(data.area.bottomRect.height);
        } else if (data.type === window.AvoidAreaType.TYPE_KEYBOARD) {
          // Mid-session IME resizes (candidate bar / emoji panel) update this
          // avoid area without always re-firing keyboardHeightChange. Publish
          // through the same deduped writer: an unchanged height is a
          // zero-cost no-op, a changed one glides the edge pill immediately.
          const imeHeightPx: number | null = resolveImeHeightFromAvoidArea(
            data.type, window.AvoidAreaType.TYPE_KEYBOARD, data.area.bottomRect.height);
          if (imeHeightPx !== null) {
            this.acceptImeHeight(windowClass, imeHeightPx);
          }
        }
      };
    const sizeCb: (size: window.Size) => void = (size: window.Size): void => {
      if (this.listenerWindow === windowClass) { this.writeSize(size.width, size.height); }
    };
    // The floating pill still needs the keyboard height in vp when the root stays fixed.
    const keyboardCb: (heightPx: number) => void = (heightPx: number): void => {
      if (this.listenerWindow === windowClass) { this.acceptImeHeight(windowClass, heightPx); }
    };
    const hiddenCb: (info: window.KeyboardInfo) => void = (_info: window.KeyboardInfo): void => {
      if (this.listenerWindow === windowClass) { this.reconcileImeHeight(windowClass, true); }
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
    try {
      windowClass.on('keyboardHeightChange', keyboardCb);
      this.onKeyboardHeightChangeCallback = keyboardCb;
    } catch (err) {
      appLogger.errorObject(TAG, 'keyboardHeightChange subscribe exception', err as Object);
    }
    try {
      windowClass.on('keyboardDidHide', hiddenCb);
      this.onKeyboardHiddenCallback = hiddenCb;
    } catch (_err) {
      // Height and avoid-area events still work on devices without this event.
      appLogger.warn(TAG, 'Keyboard hide completion unavailable');
    }
  }

  private detachWindowListeners(): void {
    const windowClass: window.Window | null = this.listenerWindow;
    const hiddenCb: ((info: window.KeyboardInfo) => void) | null = this.onKeyboardHiddenCallback;
    this.listenerWindow = null;
    this.onKeyboardHiddenCallback = null;
    const avoidAreaCb: ((data: window.AvoidAreaOptions) => void) | null =
      this.onAvoidAreaChangeCallback;
    const sizeCb: ((size: window.Size) => void) | null = this.onWindowSizeChangeCallback;
    const keyboardCb: ((heightPx: number) => void) | null = this.onKeyboardHeightChangeCallback;
    this.onAvoidAreaChangeCallback = null;
    this.onWindowSizeChangeCallback = null;
    this.onKeyboardHeightChangeCallback = null;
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
    if (keyboardCb !== null) {
      try {
        windowClass.off('keyboardHeightChange', keyboardCb);
      } catch (err) {
        appLogger.errorObject(TAG, 'keyboardHeightChange unsubscribe exception', err as Object);
      }
    }
    if (hiddenCb !== null) {
      try {
        windowClass.off('keyboardDidHide', hiddenCb);
      } catch (_err) {
        appLogger.warn(TAG, 'Keyboard hide listener cleanup unavailable');
      }
    }
  }

  // ==================== Window chrome ====================

  /**
   * Pre-first-frame chrome: edge-to-edge layout, visible adaptive status bar,
   * hidden bottom gesture indicator (小白条).
   *
   * Window-surface calls (`setWindowBackgroundColor` / `setWindowDecorVisible`)
   * are deferred until `contentLoaded` is true: invoking them before
   * `loadContent` completes throws WINDOW_STATE_ABNORMAL (1300002) into
   * hilog on every cold start. The loadContent callback re-invokes this
   * method after setting `contentLoaded`, so both still apply before the
   * first visible frame.
   */
  private applyWindowChrome(windowClass: window.Window, isDark: boolean = this.chromeIsDark,
    epoch: number = ++this.systemBarEpoch): void {
    this.chromeWindow = windowClass;
    this.chromeSurfaceReady = this.contentLoaded;
    try {
      windowClass.setWindowLayoutFullScreen(true)
        .catch((err: BusinessError) => {
          appLogger.errorObject(TAG, 'setWindowLayoutFullScreen failed: ' + err.message, err);
        });
    } catch (err) {
      appLogger.errorObject(TAG, 'setWindowLayoutFullScreen exception', err as Object);
    }
    // Adaptive immersive: keep the status bar (it hosts the punch-hole row)
    // and hide only the bottom gesture indicator (小白条).
    this.applySystemBars(windowClass);
    this.applySystemBarProperties(windowClass, isDark, epoch);
    if (!this.contentLoaded) {
      return;
    }
    this.applyWindowSurfaceChrome(windowClass, isDark);
  }

  /**
   * Window-surface-only chrome. Valid strictly AFTER `loadContent` completes;
   * every call is wrapped so a rejected window API can never crash startup.
   */
  private applyWindowSurfaceChrome(windowClass: window.Window, isDark: boolean): void {
    // WindowManager background API is optional per SysCap; guard it so the
    // static analyzer knows the call is device-gated (try/catch stays).
    if (canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
      try {
        windowClass.setWindowBackgroundColor(isDark ? '#111317' : '#FFFFFF');
      } catch (err) {
        appLogger.errorObject(TAG, 'setWindowBackgroundColor exception', err as Object);
      }
    }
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
   * Shows the top status bar and hides only the bottom navigation indicator
   * (小白条). The status bar keeps the camera punch-hole area occupied by
   * system chrome, so it never overlaps the muse.ai top logo; the hidden
   * gesture bar gives the Web host the full bottom edge.
   *
   * Each call is guarded twice — a synchronous try/catch for unsupported
   * device types and a Promise `.catch` for asynchronous rejection — so a
   * device that does not expose these bars can never crash the ability.
   */
  private applySystemBars(windowClass: window.Window): void {
    // Inlined (not an early return) so static analysis sees the 2in1 guard
    // directly around every call these APIs are unsupported on 2in1.
    if (deviceInfo.deviceType !== '2in1') {
      try {
        windowClass.setSpecificSystemBarEnabled('status', true)
          .catch((err: BusinessError) => {
            appLogger.errorObject(TAG, 'show status bar failed: ' + err.message, err);
          });
      } catch (err) {
        appLogger.errorObject(TAG, 'show status bar exception', err as Object);
      }
      try {
        windowClass.setSpecificSystemBarEnabled('navigationIndicator', false)
          .catch((err: BusinessError) => {
            appLogger.errorObject(TAG, 'hide navigation indicator failed: ' + err.message, err);
          });
      } catch (err) {
        appLogger.errorObject(TAG, 'hide navigation indicator exception', err as Object);
      }
      // Defensive fallback: keep only 'status' enabled. NEVER pass [] here —
      // an empty list would hide the status bar as well.
      const bars: Array<'status'> = ['status'];
      try {
        windowClass.setWindowSystemBarEnable(bars)
          .catch((err: BusinessError) => {
            appLogger.errorObject(TAG, 'setWindowSystemBarEnable([status]) failed: ' + err.message, err);
          });
      } catch (err) {
        appLogger.errorObject(TAG, 'setWindowSystemBarEnable([status]) exception', err as Object);
      }
    }
  }

  /** Re-applies the full window chrome once the window is fully alive. */
  private reapplyForegroundStatusBar(): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null || !this.contentLoaded) {
      return;
    }
    this.reapplyWindowChrome();
  }

  private resolveChromeDark(): boolean {
    const overlay: boolean | undefined = AppStorage.get<boolean>('muse_native_overlay_dark_mode');
    if (overlay !== undefined) { return overlay; }
    if (this.webTheme !== null && this.webTheme.source !== 'system') { return this.webTheme.dark; }
    return this.systemIsDark;
  }

  private reapplyWindowChrome(): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null || !this.contentLoaded) { return; }
    const epoch: number = ++this.systemBarEpoch;
    const dark: boolean = this.resolveChromeDark();
    this.chromeIsDark = dark;
    this.applyWindowChrome(windowClass, dark, epoch);
  }

  /** Transparent system bars with content color following the theme. */
  private applySystemBarProperties(windowClass: window.Window, isDark: boolean,
    epoch: number = ++this.systemBarEpoch): void {
    // Inlined 2in1 guard: setWindowSystemBarProperties is unsupported there.
    if (deviceInfo.deviceType !== '2in1') {
      const update: Promise<void> = this.systemBarUpdate.then(async (): Promise<void> => {
        if (epoch !== this.systemBarEpoch || this.mainWindow !== windowClass) {
          return;
        }
        const barProperties: window.SystemBarProperties = {
          statusBarColor: '#00000000',
          navigationBarColor: '#00000000',
          statusBarContentColor: isDark ? '#FFFFFF' : '#000000'
        };
        await windowClass.setWindowSystemBarProperties(barProperties);
      });
      this.systemBarUpdate = update.catch((err: BusinessError): void => {
        if (epoch === this.systemBarEpoch) {
          appLogger.errorObject(TAG, 'setWindowSystemBarProperties failed: ' + err.message, err);
        }
      });
    }
  }

  /** Re-apply surface + system bar colors after a day/night mode switch. */
  private applyDarkModeChrome(isDark: boolean): void {
    const windowClass: window.Window | null = this.mainWindow;
    if (windowClass === null) {
      return;
    }
    this.chromeIsDark = isDark;
    // The window surface does not exist before loadContent completes; skip
    // the background call (1300002) and only sync the system-bar ink.
    if (this.contentLoaded && canIUse('SystemCapability.WindowManager.WindowManager.Core')) {
      try {
        windowClass.setWindowBackgroundColor(isDark ? '#111317' : '#FFFFFF');
      } catch (err) {
        appLogger.errorObject(TAG, 'setWindowBackgroundColor (config) exception', err as Object);
      }
    }
    this.applySystemBarProperties(windowClass, isDark);
  }

  private applyKeyboardAvoidMode(windowClass: window.Window): void {
    try {
      windowClass.getUIContext().setKeyboardAvoidMode(APP_KEYBOARD_AVOID_MODE);
      appLogger.info(TAG, 'keyboard avoid mode = NONE');
    } catch (err) {
      appLogger.errorObject(TAG, 'setKeyboardAvoidMode exception', err as Object);
    }
  }
}
