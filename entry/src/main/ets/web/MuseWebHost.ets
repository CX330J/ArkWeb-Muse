/**
 * MuseWebHost.ets — modular ArkWeb host component.
 *
 * Owns the `<Web>` component, cold-start single-load initialization
 * (UA + Client Hints set before the first loadUrl), smoothness/rendering
 * attributes verified against SDK 26 `component/web.d.ts`, scheme routing,
 * renderer-crash recovery, and the error page fallback. Permissions, file
 * chooser, downloads, OAuth sheet and context menu UI are delegated to the
 * parent through callbacks (owned by other workers).
 */
import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { MobileUsFingerprint, SecChBrandVersion } from '../contracts/ProfileContracts';
import { WebLoadState, WebNavCommand } from '../contracts/WebContracts';
import { buildDefaultEnhancementScripts } from './WebEnhancementScripts';
import { RenderRecoveryPolicy, configureControllerPerformance, prewarmOrigin } from './WebLifecycle';
import {
  SchemeActionKind,
  SchemeDecision,
  dispatchExternalScheme,
  evaluateWebViewLoadIntercept
} from './WebSchemeRouter';

const DEFAULT_IN_APP_HOSTS: Array<string> = ['muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai'];
const HOME_URL: string = 'https://muse.ai';
const ERROR_PAGE_RAWFILE: string = 'web_error.html';
const PREWARM_SOCKETS: number = 4;

/**
 * Bridge object exposed to the page as `window.museNotifyBridge`.
 * WEB_NOTIFICATION_BRIDGE_JS calls `notify(title, body, tag)` from the
 * page's `window.Notification` shim; the sink forwards it to the host.
 */
class MuseNotifyBridge {
  onNotify: (title: string, body: string, tag: string) => void =
    (title: string, body: string, tag: string): void => {
    };

  notify(title: string, body: string, tag: string): void {
    this.onNotify(title, body, tag);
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

  /** Imperative navigation command tick from the parent UI. */
  @Prop @Watch('onCommandTick') navCommandTick: number = 0;
  @Prop pendingNavCommand: WebNavCommand = WebNavCommand.RELOAD;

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

  private controller: webview.WebviewController = new webview.WebviewController();
  private recoveryPolicy: RenderRecoveryPolicy = new RenderRecoveryPolicy();
  private firstLoadDone: boolean = false;
  private lastTitle: string = '';
  private readonly notifyBridge: MuseNotifyBridge = new MuseNotifyBridge();
  @State lastProgress: number = 0;
  @State isLoading: boolean = false;

  aboutToAppear(): void {
    // Engine-level BFCache flags live in MyAbilityStage (app-global); the
    // controller-scoped sizing happens after attach via applyControllerBfCache.
    prewarmOrigin(this.initialUrl, PREWARM_SOCKETS);
    this.notifyBridge.onNotify = (title: string, body: string, tag: string): void => {
      if (this.onWebNotificationCallback) {
        this.onWebNotificationCallback(title, body, tag);
      }
    };
  }

  /** Per-controller back/forward cache sizing (after attach). */
  private applyControllerBfCache(): void {
    configureControllerPerformance(this.controller, 3, 1200);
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

  onCommandTick(): void {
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

        Web({ src: '', controller: this.controller, incognitoMode: this.isIncognito })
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
          // --- rendering / smoothness (verified web.d.ts names) ---
          .darkMode(WebDarkMode.Auto)
          .horizontalScrollBarAccess(false)
          .verticalScrollBarAccess(false)
          .runJavaScriptOnDocumentStart(this.documentStartScripts.length > 0
            ? this.documentStartScripts
            : buildDefaultEnhancementScripts())
          // window.Notification shim target (WEB_NOTIFICATION_BRIDGE_JS).
          .javaScriptProxy({
            object: this.notifyBridge,
            name: 'museNotifyBridge',
            methodList: ['notify'],
            controller: this.controller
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
            this.lastProgress = event.newProgress;
            this.publishState(false, '');
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            this.isLoading = true;
            this.publishState(false, '');
          })
          .onPageEnd((event: OnPageEndEvent) => {
            this.isLoading = false;
            this.recoveryPolicy.onSuccessfulPageEnd();
            this.publishState(false, '');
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
