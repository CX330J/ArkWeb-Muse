/**
 * MuseWebHost.ets — modular ArkWeb host component.
 *
 * Owns the `<Web>` component, cold-start single-load initialization
 * (UA + Client Hints set before the first loadUrl), smoothness/rendering
 * attributes verified against SDK 26 `component/web.d.ts`, scheme routing,
 * renderer-crash recovery, and the error page fallback. Permissions, file
 * chooser, downloads, OAuth sheet and context menu UI are delegated to the
 * parent through callbacks (owned by other workers).
 *
 * Performance additions (API 26 verified):
 * - `cacheMode(CacheMode.Default)` reuses HTTP disk/memory cache.
 * - `renderMode: RenderMode.ASYNC_RENDER` (WebOptions, not a modifier)
 *   decouples ArkWeb GPU composition from the ArkUI main thread.
 * - `overScrollMode(OverScrollMode.NEVER)` avoids double overscroll with
 *   HarmonyOS edge gestures (the documented default is already NEVER).
 * - `metaViewport(true)` makes the mobile viewport authoritative, avoiding
 *   a 980 px fallback layout + reflow on every load.
 * - `onRenderProcessNotResponding`/`onRenderProcessResponding` feed
 *   RenderAnrPolicy: one grace period, then a bounded terminate/reload.
 * - Progress state is published to the parent only on 0/25/50/75/100
 *   crossings, not on every onProgressChange sample.
 * - FCP/FMP/LCP callbacks feed WebPerfTracker and log numeric-only timings.
 * - A document-end CSS hint keeps vertical overscroll inside the page.
 *
 * `enableSmoothDragResize` is NOT declared in API 26 `web.d.ts` (verified),
 * so it is intentionally omitted.
 */
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { MobileUsFingerprint, SecChBrandVersion } from '../contracts/ProfileContracts';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { appLogger } from '../core/logging/SafeLogger';
import { buildDefaultEnhancementScripts } from './WebEnhancementScripts';
import {
  ANR_GRACE_PERIOD_MS,
  BF_CACHE_DEFAULT_SIZE,
  BF_CACHE_DEFAULT_TTL_SEC,
  NOTIFY_BRIDGE_METHOD_LIST,
  RenderAnrPolicy,
  RenderRecoveryPolicy,
  WebPerfSnapshot,
  WebPerfTracker,
  buildNotifyBridgePermission,
  buildScrollSmoothnessScript,
  configureControllerPerformance,
  formatPerfLog,
  isMuseOrigin,
  prewarmMuseOrigins,
  resolveLargestContentfulPaintMs,
  shouldPublishProgress
} from './WebLifecycle';
import {
  SchemeActionKind,
  SchemeDecision,
  dispatchExternalScheme,
  evaluateWebViewLoadIntercept
} from './WebSchemeRouter';

const TAG: string = 'MuseWebHost';
const DEFAULT_IN_APP_HOSTS: Array<string> = ['muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai'];
const HOME_URL: string = 'https://muse.ai';
const ERROR_PAGE_RAWFILE: string = 'web_error.html';
/** Sentinel tag used by notifyPayload() so the host can parse JSON. */
const PAYLOAD_TAG: string = '__payload__';
/** Stable permission JSON — built once, reused across every re-render. */
const NOTIFY_BRIDGE_PERMISSION: string = buildNotifyBridgePermission();

/**
 * Bridge object exposed to the page as `window.museNotifyBridge`.
 *
 * Legacy `notify(title, body, tag)` is unchanged for WEB_NOTIFICATION_BRIDGE_JS
 * and existing `onWebNotificationCallback` consumers. Worker 2 / AppCoordinator
 * can additionally call `notifyPayload(json)`, which arrives through the same
 * callback as `(json, '', '__payload__')` — no signature break.
 */
export class MuseNotifyBridge {
  onNotify: (title: string, body: string, tag: string) => void =
    (title: string, body: string, tag: string): void => {
    };
  onCancel: (tag: string) => void = (tag: string): void => {
  };
  /** Parent-provided capability probes; defaults preserve legacy behavior. */
  isEnabledProvider: () => boolean = (): boolean => true;
  isForegroundProvider: () => boolean = (): boolean => true;

  notify(title: string, body: string, tag: string): void {
    this.onNotify(title, body, tag);
  }

  /** Structured notification payload → `(payloadJson, '', '__payload__')`. */
  notifyPayload(payloadJson: string): void {
    this.onNotify(payloadJson, '', PAYLOAD_TAG);
  }

  /** Whether native notifications are currently permitted. */
  isEnabled(): boolean {
    return this.isEnabledProvider();
  }

  /** Whether the host app is currently in the foreground. */
  isForeground(): boolean {
    return this.isForegroundProvider();
  }

  /** Cancel/withdraw a tagged notification. */
  cancel(tag: string): void {
    this.onCancel(tag);
  }
}

@Component
export struct MuseWebHost {
  /** Account profile id backing this web view (isolation bookkeeping). */
  @Prop profileId: string = '';
  /** Incognito mode for the underlying ArkWeb profile. */
  @Prop isIncognito: boolean = false;
  /** Mobile-US fingerprint driving UA / Client Hints / Accept-Language. */
  @Prop fingerprint: MobileUsFingerprint = defaultFingerprint();
  /** First URL to load (deferred until controller attach, see below). */
  @Prop initialUrl: string = HOME_URL;
  /** Document-start scripts passed by the parent (fingerprint bootstrap etc.). */
  @Prop documentStartScripts: Array<ScriptItem> = [];
  /** Safe-area insets for the top bar layout. */
  @Prop topInsetVp: number = 0;
  @Prop bottomInsetVp: number = 0;
  /** Dark mode — drives the Web surface color (no white flash on load). */
  @Prop isDark: boolean = false;
  /** In-app host allowlist (defaults to Muse origins). */
  @Prop inAppHosts: Array<string> = DEFAULT_IN_APP_HOSTS;

  /**
   * Imperative navigation command tick from the parent UI.
   *
   * ORDER MATTERS: @Prop values are synchronized in declaration order, so
   * `pendingNavCommand` MUST be declared before the watched tick. Otherwise
   * the @Watch callback can observe the stale default (RELOAD) — the bug
   * that made 指纹自检 / OPEN_FP_TEST load the current page instead of the
   * self-test page. `onCommandTick` additionally defers one microtask so
   * every parent @Prop update in the same render has settled.
   */
  @Prop pendingNavCommand: WebNavCommand = WebNavCommand.RELOAD;
  @Prop @Watch('onCommandTick') navCommandTick: number = 0;

  /** Parent callbacks — permissions / file chooser / new window / menu UI. */
  onControllerReady?: (controller: webview.WebviewController) => void;
  onLoadStateChange?: (state: WebLoadState) => void;
  onShowFileSelectorCallback?: (event: OnShowFileSelectorEvent) => boolean;
  onPermissionRequestCallback?: (event: OnPermissionRequestEvent) => void;
  onWindowNewCallback?: (targetUrl: string, isUserTrigger: boolean, handler: ControllerHandler) => void;
  onContextMenuShowCallback?: (event: OnContextMenuShowEvent) => boolean;
  onTitleChange?: (title: string) => void;
  onRenderRecovered?: (reason: string) => void;
  /** Web `window.Notification` events forwarded through the JS bridge. */
  onWebNotificationCallback?: (title: string, body: string, tag: string) => void;
  /** Optional bridge capability probes (Worker 2 / AppCoordinator wiring). */
  isNotificationEnabledProvider?: () => boolean;
  isAppForegroundProvider?: () => boolean;
  /** Optional cancel/withdraw sink for `museNotifyBridge.cancel(tag)`. */
  onWebNotificationCancel?: (tag: string) => void;

  private controller: webview.WebviewController = new webview.WebviewController();
  private recoveryPolicy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
  private anrPolicy: RenderAnrPolicy = new RenderAnrPolicy();
  private perfTracker: WebPerfTracker = new WebPerfTracker();
  private firstLoadDone: boolean = false;
  private lastTitle: string = '';
  private readonly notifyBridge: MuseNotifyBridge = new MuseNotifyBridge();
  @State lastProgress: number = 0;
  @State isLoading: boolean = false;

  aboutToAppear(): void {
    // Engine-level BFCache flags live in MyAbilityStage (app-global); the
    // controller-scoped sizing happens after attach via applyControllerBfCache.
    // Startup prewarm is shared/debounced with AbilityStage, so mounting a
    // tab does not spam prepareForPageLoad.
    this.perfTracker.markColdStart();
    prewarmMuseOrigins();
    this.notifyBridge.onNotify = (title: string, body: string, tag: string): void => {
      if (this.onWebNotificationCallback) {
        this.onWebNotificationCallback(title, body, tag);
      }
    };
    this.notifyBridge.onCancel = (tag: string): void => {
      if (this.onWebNotificationCancel) {
        this.onWebNotificationCancel(tag);
      }
    };
    this.notifyBridge.isEnabledProvider = (): boolean => {
      return this.isNotificationEnabledProvider ? this.isNotificationEnabledProvider() : true;
    };
    this.notifyBridge.isForegroundProvider = (): boolean => {
      return this.isAppForegroundProvider ? this.isAppForegroundProvider() : true;
    };
  }

  /** Per-controller back/forward cache sizing (after attach). */
  private applyControllerBfCache(): void {
    configureControllerPerformance(this.controller, BF_CACHE_DEFAULT_SIZE, BF_CACHE_DEFAULT_TTL_SEC);
  }

  /** Issue the deferred first load with the fingerprint Accept-Language. */
  private loadInitialUrl(): void {
    if (this.firstLoadDone || this.initialUrl.length === 0) {
      return;
    }
    this.firstLoadDone = true;
    try {
      const headers: Array<Header> = [
        { headerKey: 'Accept-Language', headerValue: this.fingerprint.acceptLanguage }
      ];
      this.controller.loadUrl(this.initialUrl, headers);
    } catch (err) {
      // Defensively swallowed: onControllerAttached guarantees attach order.
    }
  }

  private buildUserAgentMetadata(): webview.UserAgentMetadata {
    const metadata: webview.UserAgentMetadata = new webview.UserAgentMetadata();
    const brands: Array<webview.UserAgentBrandVersion> = [];
    for (let i = 0; i < this.fingerprint.brands.length; i++) {
      const brand: webview.UserAgentBrandVersion = new webview.UserAgentBrandVersion();
      brand.setBrand(this.fingerprint.brands[i].brand);
      brand.setMajorVersion(this.fingerprint.brands[i].majorVersion);
      brand.setFullVersion(this.fingerprint.brands[i].fullVersion);
      brands.push(brand);
    }
    metadata.setBrandVersionList(brands);
    metadata.setMobile(true);
    metadata.setPlatform('Android');
    metadata.setFormFactors([webview.UserAgentFormFactor.MOBILE]);
    metadata.setModel(this.fingerprint.deviceModel);
    metadata.setPlatformVersion(this.fingerprint.platformVersion);
    metadata.setFullVersion(this.fingerprint.chromeFullVersion);
    metadata.setBitness('64');
    metadata.setWow64(false);
    return metadata;
  }

  private publishState(hasError: boolean, errorDescription: string): void {
    let canGoBack: boolean = false;
    let canGoForward: boolean = false;
    try {
      canGoBack = this.controller.accessBackward();
      canGoForward = this.controller.accessForward();
    } catch (err) {
      // Controller not attached yet — defaults stand.
    }
    const state: WebLoadState = {
      currentUrl: this.currentUrlSafe(), title: this.lastTitle, progress: this.lastProgress,
      isLoading: this.isLoading, canGoBack: canGoBack, canGoForward: canGoForward,
      hasError: hasError, errorDescription: errorDescription
    };
    if (this.onLoadStateChange) {
      this.onLoadStateChange(state);
    }
  }

  private currentUrlSafe(): string {
    try {
      return this.controller.getUrl();
    } catch (err) {
      return '';
    }
  }

  /**
   * @Watch handler for `navCommandTick`. Defers one microtask so every
   * parent @Prop assignment in the same render (notably pendingNavCommand)
   * is applied before the command is read. The captured tick also drops
   * stale microtasks when several ticks arrive in one batch — the latest
   * command wins.
   */
  onCommandTick(): void {
    const observedTick: number = this.navCommandTick;
    Promise.resolve().then((): void => {
      if (observedTick !== this.navCommandTick) {
        return;
      }
      this.executePendingNavCommand();
    });
  }

  /** Execute the settled navigation command (post-@Prop-sync). */
  private executePendingNavCommand(): void {
    try {
      switch (this.pendingNavCommand) {
        case WebNavCommand.RELOAD:
          this.controller.refresh();
          break;
        case WebNavCommand.BACK:
          if (this.controller.accessStep(-1)) {
            this.controller.backward();
          }
          break;
        case WebNavCommand.FORWARD:
          if (this.controller.accessStep(1)) {
            this.controller.forward();
          }
          break;
        case WebNavCommand.HOME: {
          const headers: Array<Header> = [
            { headerKey: 'Accept-Language', headerValue: this.fingerprint.acceptLanguage }
          ];
          this.controller.loadUrl(HOME_URL, headers);
          break;
        }
        case WebNavCommand.OPEN_FP_TEST:
          this.controller.loadUrl($rawfile('fp_selftest.html'));
          break;
        default:
          break;
      }
      this.publishState(false, '');
    } catch (err) {
      // accessStep / navigation before attach — swallowed by design.
    }
  }

  /** Log one numeric-only perf line (never contains URLs or page text). */
  private logPerf(): void {
    const snapshot: WebPerfSnapshot = this.perfTracker.snapshot();
    appLogger.info(TAG, formatPerfLog(snapshot));
  }

  /**
   * Inject the idempotent overscroll-containment style on Muse origins only.
   * Async by design: never blocks the UI thread and failures are invisible.
   */
  private applyScrollSmoothnessHint(): void {
    try {
      const script: string = buildScrollSmoothnessScript();
      const pending: Promise<string> = this.controller.runJavaScript(script);
      pending.catch((): void => {
        // Page navigated away / CSP refused the style — non-fatal.
      });
    } catch (err) {
      // Controller detached — non-fatal.
    }
  }

  /**
   * Renderer ANR handling (`onRenderProcessNotResponding`, web.d.ts @since 12):
   * grant exactly one grace period, then terminate the stuck renderer. The
   * existing `onRenderExited` handler owns the reload/backoff, so recovery
   * never double-loads. RenderAnrPolicy bounds repeated recoveries with a
   * cooldown and a sliding-window cap, so a page that reliably hangs cannot
   * thrash the app; the ANR callback itself repeats while the renderer stays
   * stuck, which is what re-arms the grace timer after a blocked attempt.
   */
  private handleRenderNotResponding(reason: number): void {
    if (!this.anrPolicy.onNotResponding(reason)) {
      return;
    }
    setTimeout(() => {
      if (!this.anrPolicy.onGraceElapsed()) {
        return;
      }
      let terminated: boolean = false;
      try {
        terminated = this.controller.terminateRenderProcess();
      } catch (err) {
        // Controller detached or renderer already gone — nothing to do.
      }
      if (terminated) {
        this.anrPolicy.onRecoveryPerformed();
        if (this.onRenderRecovered) {
          this.onRenderRecovered('renderer-anr-terminated');
        }
      }
    }, ANR_GRACE_PERIOD_MS);
  }

  /**
   * Web engine error codes that are normal traffic, never a real failure:
   * - -3  (net::ERR_ABORTED): fired routinely on HTTP 302 redirects and
   *   script-driven navigations. Rendering the error page here caused the
   *   blank screen after the muse.ai → auth.muse.ai redirect.
   * - -400 (net::ERR_CACHE_MISS): transient cache miss on revalidation.
   */
  private isTransientWebError(code: number): boolean {
    return code === -3 || code === -400;
  }

  private handleMainFrameError(request: WebResourceRequest, description: string): boolean {
    if (!request.isMainFrame()) {
      return false;
    }
    try {
      this.controller.loadUrl($rawfile(ERROR_PAGE_RAWFILE));
      this.publishState(true, description);
      return true;
    } catch (err) {
      return false;
    }
  }

  private handleSchemeDecision(decision: SchemeDecision, request: WebResourceRequest): boolean {
    if (decision.action === SchemeActionKind.BLOCK_UNSAFE) {
      return true; // swallow javascript: & friends
    }
    if (decision.action === SchemeActionKind.ALLOW_IN_WEB) {
      return false; // let ArkWeb proceed
    }
    // OPEN_EXTERNAL_WANT / DIAL_PHONE need a UIAbility context.
    const context: common.UIAbilityContext | undefined = this.resolveContext();
    if (context === undefined) {
      return true; // no context — refuse silently rather than leak out
    }
    dispatchExternalScheme(context, decision);
    return true;
  }

  private resolveContext(): common.UIAbilityContext | undefined {
    try {
      const ctx: common.Context | undefined = this.getUIContext().getHostContext();
      // Official documented idiom (JsEtsAPIReference topic 0000002583499628):
      // `getHostContext() as common.UIAbilityContext` — UIAbilityContext is a
      // type alias, so instanceof narrowing is not expressible here.
      return (ctx === undefined) ? undefined : (ctx as common.UIAbilityContext);
    } catch (err) {
      return undefined;
    }
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        // Physical status-bar spacer: a real layout node pushes the web
        // surface below the camera cutout / Dynamic Island, so muse.ai's
        // top header never renders underneath the system status bar.
        if (this.topInsetVp > 0) {
          Row()
            .width('100%')
            .height(this.topInsetVp)
            .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
        }

        Web({
          src: '',
          controller: this.controller,
          incognitoMode: this.isIncognito,
          // Async GPU composition keeps feed/chat fling off the ArkUI main
          // thread. Max Web size in this mode is 7680 px — fine on phones.
          renderMode: RenderMode.ASYNC_RENDER
        })
          .width('100%')
          .layoutWeight(1)
          // Match the theme surface so cold loads never flash white in dark mode.
          .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
          // NOTE: no padding on <Web> itself — ArkWeb ignores padding on the
          // component node, which is exactly why the physical spacer above is
          // required. Bottom stays flush: the bottom bar already looks clean.
          // --- core access switches ---
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .databaseAccess(true)
          .onlineImageAccess(true)
          .imageAccess(true)
          .fileAccess(true)
          .mixedMode(MixedMode.Compatible)
          .zoomAccess(false)
          .geolocationAccess(false)
          // Parse the page's <meta name="viewport"> even when a UA ever lacks
          // the Mobile token: the mobile layout is used immediately instead
          // of laying out at 980 px and reflowing (visible zoom/scroll lag).
          .metaViewport(true)
          // --- rendering / smoothness (verified web.d.ts names) ---
          // Reuse HTTP disk + memory cache for JS bundles, avatars and images
          // instead of re-downloading on every navigation/tab switch. Cookie
          // and localStorage isolation stays per-profile (SessionIsolator).
          .cacheMode(CacheMode.Default)
          .darkMode(WebDarkMode.Auto)
          .horizontalScrollBarAccess(false)
          .verticalScrollBarAccess(false)
          // NEVER (the documented default): the web page owns its overscroll,
          // so HarmonyOS edge effects cannot double-apply during a fling.
          .overScrollMode(OverScrollMode.NEVER)
          .runJavaScriptOnDocumentStart(this.documentStartScripts.length > 0
            ? this.documentStartScripts
            : buildDefaultEnhancementScripts())
          // window.Notification shim target (WEB_NOTIFICATION_BRIDGE_JS).
          // The permission JSON restricts every method to Muse HTTPS hosts;
          // notifyPayload() carries structured JSON with the legacy callback
          // signature untouched.
          .javaScriptProxy({
            object: this.notifyBridge,
            name: 'museNotifyBridge',
            methodList: NOTIFY_BRIDGE_METHOD_LIST,
            controller: this.controller,
            permission: NOTIFY_BRIDGE_PERMISSION
          })
          .optimizeParserBudget(true)
          .bypassVsyncCondition(WebBypassVsyncCondition.SCROLLBY_FROM_ZERO_OFFSET)
          .enableFollowSystemFontWeight(true)
          .enableFullscreenVideoOverlay(true)
          .enableMediaNetworkProxy(true)
          .keyboardAppearance(WebKeyboardAppearanceMode.IMMERSIVE)
          // --- multi window ---
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          // --- lifecycle wiring ---
          .onControllerAttached(() => {
            try {
              this.controller.setCustomUserAgent(this.fingerprint.userAgent);
              this.controller.setUserAgentMetadata(this.fingerprint.userAgent, this.buildUserAgentMetadata());
              webview.WebCookieManager.putAcceptThirdPartyCookieEnabled(true);
            } catch (err) {
              // UA setup failure is non-fatal; load proceeds with defaults.
            }
            this.perfTracker.markControllerAttached();
            this.logPerf();
            this.applyControllerBfCache();
            this.loadInitialUrl();
            if (this.onControllerReady) {
              this.onControllerReady(this.controller);
            }
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            try {
              // NEVER abort http(s): server redirects (muse.ai → auth.muse.ai →
              // SSO hosts) must render in place. Only non-web schemes are
              // dispatched or blocked here.
              const decision: SchemeDecision =
                evaluateWebViewLoadIntercept(event.data.getRequestUrl());
              return this.handleSchemeDecision(decision, event.data);
            } catch (err) {
              return false;
            }
          })
          .onProgressChange((event: OnProgressChangeEvent) => {
            const previous: number = this.lastProgress;
            this.lastProgress = event.newProgress;
            // The local @State drives the 2vp bar on every sample; the parent
            // only hears about 0/25/50/75/100 crossings (plus begin/end),
            // which cuts parent ArkUI state churn by ~80 % per load.
            if (shouldPublishProgress(previous, event.newProgress)) {
              this.publishState(false, '');
            }
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            this.perfTracker.markPageBegin();
            this.isLoading = true;
            // Reset the bar for the new navigation (previous page may have
            // ended at 100 and the bar must not start stale).
            this.lastProgress = 0;
            this.publishState(false, '');
          })
          .onPageEnd((event: OnPageEndEvent) => {
            this.perfTracker.markPageEnd();
            this.logPerf();
            this.isLoading = false;
            this.recoveryPolicy.onSuccessfulPageEnd();
            // Document-end smoothness hint on Muse origins only; the IIFE is
            // idempotent and async so it never blocks the main thread.
            if (isMuseOrigin(event.url)) {
              this.applyScrollSmoothnessHint();
            }
            // Re-warm sockets dropped during an idle tab; debounced.
            prewarmMuseOrigins();
            this.publishState(false, '');
          })
          .onFirstContentfulPaint((event: OnFirstContentfulPaintEvent) => {
            this.perfTracker.markFirstContentfulPaint(event.firstContentfulPaintMs);
            this.logPerf();
          })
          .onFirstMeaningfulPaint((event: FirstMeaningfulPaint) => {
            const metric: number | undefined = event.firstMeaningfulPaintTime;
            this.perfTracker.markFirstMeaningfulPaint(metric === undefined ? -1 : metric);
            this.logPerf();
          })
          .onLargestContentfulPaint((event: LargestContentfulPaint) => {
            const metric: number = resolveLargestContentfulPaintMs(
              event.largestImagePaintTime, event.largestTextPaintTime);
            this.perfTracker.markLargestContentfulPaint(metric);
            this.logPerf();
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            this.lastTitle = event.title;
            if (this.onTitleChange) {
              this.onTitleChange(event.title);
            }
            this.publishState(false, '');
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            const code: number = event.error.getErrorCode();
            if (this.isTransientWebError(code)) {
              // ERR_ABORTED / ERR_CACHE_MISS: normal redirect & JS navigation
              // noise — never replace the live page with web_error.html.
              return;
            }
            const description: string = event.error.getErrorInfo();
            this.handleMainFrameError(event.request, description);
          })
          .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
            if (!event.request.isMainFrame()) {
              return;
            }
            const code: number = event.response.getResponseCode();
            if (code >= 500) {
              this.handleMainFrameError(event.request, 'HTTP ' + code);
            }
          })
          .onRenderExited((event: OnRenderExitedEvent) => {
            this.recoveryPolicy.onRenderExited(RenderRecoveryPolicy.reasonFromEnum(event.renderExitReason));
            if (this.recoveryPolicy.shouldReloadNow2()) {
              const delayMs: number = this.recoveryPolicy.getBackoffDelayMs();
              this.recoveryPolicy.consumeReload();
              setTimeout(() => {
                try {
                  const url: string = this.currentUrlSafe();
                  this.controller.loadUrl(url.length > 0 ? url : HOME_URL);
                } catch (err) {
                  // Renderer restart race — next onRenderExited retries.
                }
                if (this.onRenderRecovered) {
                  this.onRenderRecovered('renderer-exit-backoff-' + delayMs + 'ms');
                }
              }, delayMs);
            } else if (this.onRenderRecovered) {
              this.onRenderRecovered('renderer-exit-deferred-or-capped');
            }
          })
          .onRenderProcessNotResponding((data: RenderProcessNotRespondingData) => {
            this.handleRenderNotResponding(data.reason);
          })
          .onRenderProcessResponding(() => {
            // The renderer recovered on its own before the grace timer:
            // cancel the pending termination.
            this.anrPolicy.onResponding();
          })
          .onWindowNew((event: OnWindowNewEvent) => {
            if (this.onWindowNewCallback) {
              this.onWindowNewCallback(event.targetUrl, event.isUserTrigger, event.handler);
            } else {
              event.handler.setWebController(new webview.WebviewController());
            }
          })
          .onShowFileSelector((event: OnShowFileSelectorEvent) => {
            if (this.onShowFileSelectorCallback) {
              return this.onShowFileSelectorCallback(event);
            }
            return false;
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            if (this.onPermissionRequestCallback) {
              this.onPermissionRequestCallback(event);
            } else {
              event.request.deny();
            }
          })
          .onContextMenuShow((event: OnContextMenuShowEvent) => {
            if (this.onContextMenuShowCallback) {
              return this.onContextMenuShowCallback(event);
            }
            return false;
          })
          .onGestureRecognizerJudgeBegin((event: BaseGestureEvent, current: GestureRecognizer,
            recognizers: Array<GestureRecognizer>) => {
            // Preserve page scrolling: never steal pan gestures from the web.
            return GestureJudgeResult.CONTINUE;
          })
      }
      .width('100%')
      .height('100%')
      .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')

      // Thin top progress bar (2vp) while loading — below the status bar.
      if (this.isLoading && this.lastProgress < 100) {
        Row()
          .width(this.lastProgress + '%')
          .height(2)
          .backgroundColor('#4F6EF7')
          .borderRadius(1)
          .margin({ top: this.topInsetVp })
      }
    }
    .width('100%')
    .height('100%')
    .alignContent(Alignment.TopStart)
    .backgroundColor(this.isDark ? '#111317' : '#FFFFFF')
  }
}

/** Fallback fingerprint so the component stays constructible in previews. */
function defaultFingerprint(): MobileUsFingerprint {
  const fullVer: string = '131.0.6778.81';
  const chromiumBrand: SecChBrandVersion = { brand: 'Chromium', majorVersion: '131', fullVersion: fullVer };
  const chromeBrand: SecChBrandVersion = { brand: 'Google Chrome', majorVersion: '131', fullVersion: fullVer };
  const brands: Array<SecChBrandVersion> = [chromiumBrand, chromeBrand];
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01', deviceLabel: 'Pixel 8 (US)', deviceModel: 'Pixel 8',
    androidVersion: '14', buildId: 'UD1A.230803.024', chromeMajor: 131, chromeFullVersion: fullVer,
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: brands, platform: 'Android', platformVersion: '14.0.0',
    screenWidth: 1080, screenHeight: 2400, devicePixelRatio: 2.625,
    hardwareConcurrency: 8, deviceMemory: 8, maxTouchPoints: 5,
    webglVendor: 'Qualcomm', webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York', timezoneOffsetMinutes: -300,
    locale: 'en-US', languages: ['en-US', 'en'], acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789, fingerprintHash: 'deadbeef',
    canvasNoiseEnabled: true, webglNoiseEnabled: true, audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true, webrtcProtectionEnabled: true, hideWebViewArtifacts: true
  };
  return fp;
}
