/**
 * WebOAuthSheet.ets — pragmatic sheet for OAuth / SSO popups and plain
 * target="_blank" article links opened by the host page's onWindowNew /
 * onWindowNewExt handler (HarmonyOS 7 / API 26).
 *
 * Contract with the host:
 *   1. Host creates `new webview.WebviewController()` for the popup and
 *      passes the EXACT reference. `popupController` is intentionally NOT
 *      decorated with @Prop: @Prop deep-copies a WebviewController, so the
 *      <Web> would mount a detached clone while the host bound the original
 *      to ControllerHandler — Chromium's OnWindowNew wait then deadlocks
 *      and the whole app freezes.
 *   2. True OAuth popups (Google / Apple / Meta / GitHub / about:blank)
 *      need the opener: host calls
 *      `event.handler.setWebController(popupController)` immediately and
 *      keeps `loadUrlOnAttach` false (the opener writes into the window).
 *   3. Plain http(s) links do not need an opener: host calls
 *      `event.handler.setWebController(null)` immediately and sets
 *      `loadUrlOnAttach` true so this sheet loads `popupUrl` on attach.
 *   4. Host listens to onRequestClose to hide the sheet; onWindowExit fires
 *      when the popup closes itself (sign-in finished) and routes here.
 *
 * The inner Web inherits the active account's mobile-US environment: the host
 * passes the exact UA string + webview.UserAgentMetadata and `isIncognito`
 * from the MuseAccountProfile; this component applies them plus the safe
 * baseline attributes (javaScriptAccess, domStorageAccess, multiWindowAccess
 * so second-level popups load in-place instead of stalling).
 *
 * Performance parity with MuseWebHost (verified API 26 web.d.ts): async
 * render mode, HTTP cache reuse, parser-budget optimization, default VSync
 * for scroll-from-zero, contained overscroll, hidden scrollbars, immersive
 * keyboard, media proxy, meta-viewport parsing, per-controller BFCache
 * (4 pages / 5 min), Accept-Language on the deferred load and the same
 * idempotent document-end scroll-smoothness hint.
 *
 * Strict ArkTS: no `any`, no deprecated getContext(), no bare promptAction.
 */
import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { appLogger } from '../core/logging/SafeLogger';
import {
  DisplaySync120HzBooster,
  FRAME_BOOST_FLING_MS,
  isFrameBoostReleaseTouch,
  shouldRearmFrameBoost
} from '../core/performance/FrameRateHelper';
import { getPalette } from '../ui/theme/DesignTokens';
import { FRAME_BOOST_IDLE_MS, shouldUpdateProgressBar } from './MuseWebHost';
import {
  buildAcceptLanguageHeaders,
  buildProxyGateBlockedResponse,
  buildScrollSmoothnessScript,
  configureControllerPerformance,
  continueResourceRequest,
  shouldBlockUrlForProxyGate
} from './WebLifecycle';
import {
  dispatchExternalScheme,
  evaluateWebViewLoadIntercept,
  extractWebUrlHost,
  SchemeActionKind,
  SchemeDecision
} from './WebSchemeRouter';

import { FullscreenVideoOverlayModifier, MetaViewportModifier } from './WebAttributeModifiers';
import { describeCatchError } from './WebErrorText';
import { WebEgressGate } from '../proxy/core/WebEgressGate';

// One shared, device-gated instance (see WebAttributeModifiers).
const FULLSCREEN_VIDEO_OVERLAY: FullscreenVideoOverlayModifier = new FullscreenVideoOverlayModifier();
const META_VIEWPORT: MetaViewportModifier = new MetaViewportModifier();

const TAG: string = 'WebOAuthSheet';

/** Accessibility labels (fixed strings; single-language host). */
const A11Y_BACK: string = '返回上一页';
const A11Y_RELOAD: string = '重新加载';
const A11Y_CLOSE: string = '关闭登录窗口';
const TOP_BAR_HEIGHT_VP: number = 48;
/** Sheet-local BFCache sizing: 4 pages / 5 minutes (short-lived popups). */
const POPUP_BF_CACHE_SIZE: number = 4;
const POPUP_BF_CACHE_TTL_SEC: number = 300;

/**
 * Pure attach-time load policy (P2-13 / audit-2).
 *
 * Only an opener-RELEASED plain http(s) link (`loadUrlOnAttach === true`,
 * host already called `setWebController(null)`) may be stopped + reloaded by
 * this sheet. Opener-bound OAuth popups (`window.open('', name)` + form
 * submit / `about:blank`) keep `loadUrlOnAttach === false`: the opener owns
 * the document and writes the login form into it, so a `stop()` + reload
 * here would destroy that form and hang the sign-in flow.
 */
export function shouldLoadPopupOnAttach(loadUrlOnAttach: boolean, popupUrl: string): boolean {
  if (!loadUrlOnAttach) {
    return false;
  }
  return extractWebUrlHost(popupUrl).length > 0;
}

@Component
export struct WebOAuthSheet {
  /**
   * EXACT controller the host associated via ControllerHandler. Never
   * decorate this with @Prop/@State: ArkUI would deep-copy the controller,
   * the <Web> would mount the clone, and OnWindowNew would deadlock.
   */
  popupController: webview.WebviewController = new webview.WebviewController();
  /** Popup target URL (informational; the controller is already loading). */
  @Prop popupUrl: string = '';
  @Prop stayInApp: boolean = false;
  /** Optional display title from the host. */
  @Prop popupTitle: string = '';
  /**
   * True for plain external/article links whose opener was released with
   * setWebController(null): load popupUrl once the Web is attached.
   */
  @Prop loadUrlOnAttach: boolean = false;
  /** Active account's mobile-US UA (setCustomUserAgent is per web context). */
  @Prop accountUserAgent: string = '';
  /**
   * Active account's mobile-US Accept-Language (P2-12). Popup loads must
   * send the SAME header as the main host instead of a hardcoded literal,
   * so an account with a different persona never diverges between the main
   * web view and its OAuth popups.
   */
  @Prop acceptLanguage: string = 'en-US,en;q=0.9';
  /** Active account's UA client hints metadata (may be omitted). */
  @Prop userAgentMetadata: webview.UserAgentMetadata | null = null;
  /** Active account's incognito flag — popup inherits it. */
  @Prop isIncognito: boolean = false;
  /** True when the host renders the dark theme. */
  @Prop isDark: boolean = false;
  /**
   * Fingerprint + WebRTC-shield document-start scripts. Attached to the
   * popup <Web> so OAuth/SSO pages and target="_blank" articles never see
   * the real device fingerprint or leak WebRTC candidates/IPs.
   */
  @Prop documentStartScripts: Array<ScriptItem> = [];
  /**
   * Fail-closed proxy gate. Defaults to FALSE: a caller that forgets to wire
   * it can never load a popup directly. While false, no http(s) popup URL is
   * loaded, every http(s) navigation AND subresource intercept is answered
   * with a local 403, and a live popup is torn down (P1-APP-11).
   */
  @Prop @Watch('onProxyGateChanged') proxyGateReady: boolean = false;

  /** Whether the popup web has navigable history (back button visibility). */
  @State canGoBack: boolean = false;
  /** Live page title, truncated by the Text itself. */
  @State pageTitle: string = '';
  /** Last navigation URL — host fallback while a new page has no title yet. */
  @State currentUrl: string = '';
  /** Main-frame load progress (0–100); drives the 2vp bar under the top bar. */
  @State progress: number = 0;
  /** Non-empty = main-frame load failed; the overlay offers a retry. */
  @State loadError: string = '';

  /** Host must close the sheet (mask tap / × button / onWindowExit). */
  onRequestClose: () => void = (): void => {
  };
  /** Optional host hook when the inner Web attaches. */
  onSheetWebAttached: (controller: webview.WebviewController) => void = (_c: webview.WebviewController) => {
  };

  private attached: boolean = false;
  /** A popup load was deferred because the gate was closed at attach time. */
  private deferredLoadPending: boolean = false;
  /** Set once the sheet leaves the tree; a disposed booster never re-arms. */
  private disposed: boolean = false;
  private lastUserGestureMs: number = 0;

  private popupNetworkReady(): boolean {
    return !this.disposed && this.proxyGateReady && WebEgressGate.isProtected() &&
      WebEgressGate.isOpen() && !WebEgressGate.isWaitingForRoute();
  }

  private recentUserGesture(): boolean {
    const elapsed: number = Date.now() - this.lastUserGestureMs;
    return this.lastUserGestureMs > 0 && elapsed >= 0 && elapsed <= 1000;
  }

  // ---- 120 Hz touch window (same policy as MuseWebHost) ----
  /**
   * Shared lifecycle-safe 120 Hz pump (`FrameRateHelper`). Every touch sample
   * re-arms its idle timeout; the booster relaxes itself as soon as the
   * gesture stops, so a static OAuth page never burns battery.
   */
  private frameBooster: DisplaySync120HzBooster = new DisplaySync120HzBooster();
  /** Set once displaySync is unavailable (previewer / engine refusal). */
  private frameBoostUnavailable: boolean = false;
  /** Wall-clock timestamp of the last forwarded boost arm (0 = none yet). */
  private lastFrameBoostArmMs: number = 0;

  private themeBg(): string {
    return this.isDark ? '#171717' : '#FFFFFF';
  }

  private themeText(): string {
    return this.isDark ? '#E5E5E5' : '#182431';
  }

  private themeDivider(): string {
    return this.isDark ? '#2B2B2B' : '#E5E5E5';
  }

  private themeButtonBg(): string {
    return this.isDark ? '#262626' : '#F1F3F5';
  }

  // Keep high-frequency Web callbacks from writing the same render state.
  private setProgress(next: number): void {
    if (this.progress !== next) {
      this.progress = next;
    }
  }

  private setLoadError(next: string): void {
    if (this.loadError !== next) {
      this.loadError = next;
    }
  }

  private setPageTitle(next: string): void {
    if (this.pageTitle !== next) {
      this.pageTitle = next;
    }
  }

  private setCurrentUrl(next: string): void {
    if (this.currentUrl !== next) {
      this.currentUrl = next;
    }
  }

  private setCanGoBack(next: boolean): void {
    if (this.canGoBack !== next) {
      this.canGoBack = next;
    }
  }

  aboutToDisappear(): void {
    this.disposed = true;
    // Always drop the 120 Hz request and its idle timer: a detached sheet
    // must never keep the panel at 120 Hz while the user reads statically.
    this.frameBooster.dispose();
    if (this.attached) {
      try {
        this.popupController.stop();
      } catch (err) {
        appLogger.warn(TAG, 'stop failed: ' + describeCatchError(err));
      }
    }
    this.attached = false;
  }

  /**
   * Arm the 120 Hz window from a hot `<Web>` `onTouch` sample (parity with
   * MuseWebHost): Down/Up/Cancel arm immediately, Move samples inside the
   * 250 ms coalescing window are swallowed, and Up/Cancel get the longer
   * inertial-fling budget. No @State write and no allocation on the hot path;
   * the engine clamps the request to the panel's real capability.
   */
  private armFrameRateBoost(touchKind: number): void {
    if (this.frameBoostUnavailable || this.disposed) {
      return;
    }
    const nowMs: number = Date.now();
    if (!shouldRearmFrameBoost(touchKind, this.lastFrameBoostArmMs, nowMs)) {
      return;
    }
    this.lastFrameBoostArmMs = nowMs;
    const budgetMs: number = isFrameBoostReleaseTouch(touchKind)
      ? FRAME_BOOST_FLING_MS
      : FRAME_BOOST_IDLE_MS;
    this.frameBooster.boostFor(budgetMs);
    if (!this.frameBooster.isRunning()) {
      // Previewer or an engine without DisplaySync: never retry per move.
      this.frameBoostUnavailable = true;
    }
  }

  /** Compact display host, e.g. https://accounts.google.com/o/oauth2 → accounts.google.com. */
  private displayHost(): string {
    // Page titles and URL userinfo are controlled by the remote document.
    const raw: string = this.currentUrl.length > 0 ? this.currentUrl : this.popupUrl;
    const host: string = extractWebUrlHost(raw);
    return host.length > 0 ? host : '登录';
  }

  private resolveHostContext(): common.UIAbilityContext | null {
    try {
      const ctx: common.Context | undefined = this.getUIContext().getHostContext();
      return ctx === undefined ? null : ctx as common.UIAbilityContext;
    } catch (err) {
      return null;
    }
  }

  /**
   * Sheet-local navigation policy: every renderable http(s)/about/blob/data
   * navigation renders in place; tel:/mailto:/sms: and known app schemes are
   * handed to the system; javascript: and unknown schemes are refused.
   * Returns true to abort the navigation.
   */
  private handleLoadIntercept(requestUrl: string, mainFrame: boolean = false): boolean {
    // FAIL-CLOSED PROXY GATE (checked FIRST): abort every http(s) navigation
    // while the proxy is not confirmed, so an OAuth popup can never open a
    // direct socket outside the tunnel and leak the real IP.
    if (shouldBlockUrlForProxyGate(requestUrl, this.popupNetworkReady())) {
      return true;
    }
    const decision: SchemeDecision = evaluateWebViewLoadIntercept(requestUrl);
    if (decision.action === SchemeActionKind.BLOCK_UNSAFE) {
      return true;
    }
    if (decision.action === SchemeActionKind.ALLOW_IN_WEB) {
      return false;
    }
    if (this.stayInApp || this.isIncognito || !this.popupNetworkReady() || !mainFrame || !this.recentUserGesture()) {
      return true;
    }
    const context: common.UIAbilityContext | null = this.resolveHostContext();
    if (context === null) {
      return true;
    }
    this.lastUserGestureMs = 0;
    dispatchExternalScheme(context, decision);
    return true;
  }

  /** Applies the account's mobile-US UA + client hints to this web context. */
  private applyIdentity(): void {
    try {
      if (this.accountUserAgent.length > 0) {
        const metadata: webview.UserAgentMetadata | null = this.userAgentMetadata;
        this.popupController.setCustomUserAgent(this.accountUserAgent);
        if (metadata !== null) {
          this.popupController.setUserAgentMetadata(this.accountUserAgent, metadata);
        }
      }
    } catch (err) {
      appLogger.warn(TAG, 'setCustomUserAgent failed: ' + describeCatchError(err));
    }
  }

  /**
   * Loads `popupUrl` through the verified proxy.
   *
   * A ControllerHandler-bound OAuth popup may have started its first
   * navigation with the DEFAULT UA before this sheet mounted (P1-APP-15);
   * `stop()` first guarantees the document that actually renders was
   * requested with the spoofed identity and the document-start scripts.
   */
  private loadPopupUrl(): void {
    if (!this.attached || !this.popupNetworkReady() ||
      !shouldLoadPopupOnAttach(true, this.popupUrl)) {
      return;
    }
    this.setLoadError('');
    this.deferredLoadPending = false;
    try {
      this.popupController.stop();
    } catch (err) {
      // No load in flight — fine.
    }
    try {
      // P2-12: the popup carries the SAME sanitized Accept-Language as the
      // main host (account fingerprint) — never a hardcoded literal.
      const headers: Array<Header> = buildAcceptLanguageHeaders(this.acceptLanguage);
      this.popupController.loadUrl(this.popupUrl, headers);
    } catch (err) {
      appLogger.error(TAG, 'loadUrl failed: ' + describeCatchError(err));
      this.setLoadError('登录页面加载失败');
    }
  }

  /**
   * @Watch handler for `proxyGateReady`.
   *
   * Gate opens (false → true): replay the deferred popup load with the
   * custom UA/metadata applied first. Gate closes (true → false): tear the
   * popup document down (stop + about:blank) so no live OAuth socket keeps
   * talking directly to the network (P1-APP-11, same policy as MuseWebHost).
   */
  onProxyGateChanged(): void {
    if (this.popupNetworkReady()) {
      this.setLoadError('');
      if (this.deferredLoadPending && this.popupUrl.length > 0) {
        this.applyIdentity();
        // P2-13: replay the deferred load ONLY for opener-released http(s)
        // links. An opener-bound popup must not be stopped + reloaded even
        // when the gate reopens.
        if (shouldLoadPopupOnAttach(this.loadUrlOnAttach, this.popupUrl)) {
          this.loadPopupUrl();
        } else {
          this.deferredLoadPending = false;
        }
      }
      return;
    }
    this.deferredLoadPending = true;
    if (this.attached) {
      try {
        this.popupController.stop();
      } catch (err) {
        // Popup already idle.
      }
      try {
        this.popupController.loadUrl('about:blank');
      } catch (err) {
        // Controller detached — sheet teardown handles it.
      }
    }
  }

  /** Retry button: clear the error and reload through the verified proxy. */
  private retryLoad(): void {
    this.setLoadError('');
    if (!this.popupNetworkReady()) {
      return;
    }
    this.applyIdentity();
    this.loadPopupUrl();
  }

  private goBack(): void {
    if (!this.popupNetworkReady()) { return; }
    try {
      if (this.popupController.accessStep(-1)) {
        this.popupController.backward();
      }
    } catch (err) {
      appLogger.warn(TAG, 'goBack failed: ' + describeCatchError(err));
    }
  }

  private reload(): void {
    if (!this.popupNetworkReady()) { return; }
    this.setLoadError('');
    try {
      this.popupController.refresh();
    } catch (err) {
      appLogger.warn(TAG, 'reload failed: ' + describeCatchError(err));
    }
  }

  private syncBackState(): void {
    try {
      this.setCanGoBack(this.popupController.accessStep(-1));
    } catch (err) {
      this.setCanGoBack(false);
    }
  }

  /**
   * Same idempotent, async CSS-only smoothness hint as the main host.
   * OAuth pages are scrollable too (consent/account pickers); the style is
   * harmless off-origin, never blocks the UI thread and failures vanish.
   */
  private applyScrollSmoothnessHint(): void {
    try {
      const pending: Promise<string> =
        this.popupController.runJavaScript(buildScrollSmoothnessScript());
      pending.catch((): void => {
        // Navigation raced the hint / CSP refused the style — non-fatal.
      });
    } catch (err) {
      // Controller detached — non-fatal.
    }
  }

  build() {
    Column() {
      // ---- Top bar: back (if history) · truncated host/title · reload · close ----
      Row({ space: 8 }) {
        if (this.canGoBack) {
          Button('‹')
            .width(40)
            .height(40)
            // P1-UI-22: a fixed 40x40 Button still applies its default
            // horizontal content padding, which clipped the glyph.
            .padding({ left: 0, right: 0 })
            .fontSize(22)
            .fontColor(this.themeText())
            .backgroundColor(Color.Transparent)
            .accessibilityText(A11Y_BACK)
            .onClick(() => {
              this.goBack();
            })
        }
        Text(this.displayHost())
          .fontSize(15)
          .fontColor(this.themeText())
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
          .textAlign(TextAlign.Start)
        Button('⟳')
          .width(40)
          .height(40)
          .padding({ left: 0, right: 0 })
          .fontSize(18)
          .fontColor(this.themeText())
          .backgroundColor(Color.Transparent)
          .accessibilityText(A11Y_RELOAD)
          .onClick(() => {
            this.reload();
          })
        Button('×')
          .width(40)
          .height(40)
          .padding({ left: 0, right: 0 })
          .fontSize(20)
          .fontColor(this.themeText())
          .backgroundColor(this.themeButtonBg())
          .borderRadius(20)
          .accessibilityText(this.stayInApp ? '关闭 Muse 令牌页' : A11Y_CLOSE)
          .onClick(() => {
            this.onRequestClose();
          })
      }
      .width('100%')
      .height(TOP_BAR_HEIGHT_VP)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)

      // Sleek 2vp load indicator: only while a page is actively loading.
      if (this.progress > 0 && this.progress < 100) {
        Progress({ value: this.progress, total: 100, type: ProgressType.Linear })
          .width('100%')
          .height(2)
          .style({ strokeWidth: 2 })
          .color(this.isDark ? '#4C8DFF' : '#0A59F7')
          .backgroundColor(Color.Transparent)
      }

      Divider()
        .color(this.themeDivider())
        .strokeWidth(1)

      // ---- Popup web content ----
      Stack({ alignContent: Alignment.Center }) {
        Web({
          src: '',
          controller: this.popupController,
          // Same engine smoothness as the main host: async GPU composition
          // keeps OAuth page flings off the ArkUI main thread.
          renderMode: RenderMode.ASYNC_RENDER,
          incognitoMode: this.isIncognito
        })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .onlineImageAccess(true)
          .imageAccess(true)
          .fileAccess(false)
          // OAuth pages never need the device location; denying it also
          // removes one more real-world signal from third-party SSO pages.
          .geolocationAccess(false)
          .darkMode(WebDarkMode.Auto)
          // P2-20: strict mixed content — an HTTPS OAuth page must never load
          // a cleartext HTTP subresource that a MITM could tamper with.
          .mixedMode(MixedMode.None)
          // Fingerprint + WebRTC-shield parity with the main host so popups
          // and in-app article links never leak the real fingerprint/IP.
          .runJavaScriptOnDocumentStart(this.documentStartScripts.length > 0
            ? this.documentStartScripts
            : [])
          // --- caching / rendering / smoothness (verified API 26 web.d.ts) ---
          .cacheMode(this.isIncognito ? CacheMode.None : CacheMode.Default)
          // 2in1-conditional attribute: applied via modifier (phone/tablet only).
          .attributeModifier(META_VIEWPORT)
          .optimizeParserBudget(true)
          // Match the main host's default compositor scheduling.
          .overScrollMode(OverScrollMode.NEVER)
          .horizontalScrollBarAccess(false)
          .verticalScrollBarAccess(false)
          .enableFollowSystemFontWeight(true)
          // 2in1-conditional attribute: applied via modifier (phone/tablet only).
          .attributeModifier(FULLSCREEN_VIDEO_OVERLAY)
          .enableMediaNetworkProxy(true)
          .keyboardAppearance(WebKeyboardAppearanceMode.IMMERSIVE)
          .backgroundColor(this.themeBg())
          .width('100%')
          .height('100%')
          .onControllerAttached(() => {
            this.attached = true;
            // P1-APP-15: apply the account identity IMMEDIATELY on attach,
            // before any document can be requested.
            this.applyIdentity();
            // Bind downloads before a plain-link popup issues its first load.
            this.onSheetWebAttached(this.popupController);
            // Per-controller back/forward cache sizing (4 pages / 5 min):
            // back from an SSO redirect is instant instead of a reload.
            configureControllerPerformance(
              this.popupController, this.isIncognito ? 0 : POPUP_BF_CACHE_SIZE,
              this.isIncognito ? 0 : POPUP_BF_CACHE_TTL_SEC);
            // P2-13: explicit load ONLY for opener-released plain http(s)
            // links (`loadUrlOnAttach === true`). A true OAuth popup keeps
            // the opener (`window.open('', name)` + form submit /
            // about:blank) and writes its login form itself — the old
            // unconditional stop()+load('about:blank') destroyed it. While
            // the gate is closed the load is deferred to
            // onProxyGateChanged() and re-checked there.
            if (this.popupUrl.length > 0) {
              if (!this.popupNetworkReady()) {
                this.deferredLoadPending = true;
              } else if (shouldLoadPopupOnAttach(this.loadUrlOnAttach, this.popupUrl)) {
                this.loadPopupUrl();
              }
              // Else: identity already applied above; the opener owns the
              // document and performs the navigation.
            }
            this.syncBackState();
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            if (event && event.title.length > 0) {
              if (!this.disposed) {
                this.setPageTitle(event.title);
              }
            }
          })
          .onProgressChange((event: OnProgressChangeEvent) => {
            // P2-5: onProgressChange fires 20–40 times per OAuth redirect;
            // repaint the 2vp bar only on 0/100, a regression or an >= 8 %
            // step (same coalescer as the main host) so a login redirect
            // stops triggering redundant full-sheet rebuilds.
            if (!this.disposed && shouldUpdateProgressBar(this.progress, event.newProgress)) {
              this.setProgress(event.newProgress);
            }
          })
          .onPageBegin((event: OnPageBeginEvent) => {
            if (this.disposed) {
              return;
            }
            this.setPageTitle('');
            // A new navigation supersedes any previous error overlay.
            this.setLoadError('');
            // Reset the 2vp bar so a new popup navigation never starts at
            // the previous page's 100 %.
            this.setProgress(0);
            if (event && event.url && event.url.length > 0) {
              this.setCurrentUrl(event.url);
            }
          })
          .onPageEnd(() => {
            this.syncBackState();
            // Idempotent, async, CSS-only: safe on every completed load.
            this.applyScrollSmoothnessHint();
          })
          .onLoadIntercept((event: OnLoadInterceptEvent) => {
            try {
              // Never abort http(s): redirects through SSO / CDN hosts must
              // render in-sheet. tel:/mailto:/app schemes hand off; only
              // javascript: and unknown schemes are swallowed.
              return this.handleLoadIntercept(event.data.getRequestUrl(), event.data.isMainFrame());
            } catch (err) {
              // P2-16: fail CLOSED. An introspection failure must never turn
              // into an allowed navigation (a direct-IP leak vector).
              appLogger.error(TAG, 'onLoadIntercept failed: ' + describeCatchError(err));
              return true;
            }
          })
          .onInterceptRequest((event: OnInterceptRequestEvent): WebResourceResponse => {
            // Subresource kill switch: OAuth popup fetch/XHR/script requests
            // must not reach the network while the gate is closed.
            try {
              const requestUrl: string = event.request.getRequestUrl();
              if (shouldBlockUrlForProxyGate(requestUrl, this.popupNetworkReady())) {
                return buildProxyGateBlockedResponse();
              }
              return continueResourceRequest();
            } catch (err) {
              return buildProxyGateBlockedResponse();
            }
          })
          .onErrorReceive((event: OnErrorReceiveEvent) => {
            try {
              if (!event.request.isMainFrame()) {
                return;
              }
              const code: number = event.error.getErrorCode();
              // -3 ERR_ABORTED / -400 ERR_CACHE_MISS are redirect noise.
              if (code === -3 || code === -400) {
                return;
              }
              if (!this.disposed) {
                this.setLoadError('网络错误 (' + code.toString() + ')');
              }
            } catch (err) {
              // Introspection failure — keep the current overlay state.
            }
          })
          .onHttpErrorReceive((event: OnHttpErrorReceiveEvent) => {
            try {
              if (!event.request.isMainFrame()) {
                return;
              }
              const code: number = event.response.getResponseCode();
              if (code >= 400) {
                if (!this.disposed) {
                  this.setLoadError('HTTP ' + code.toString());
                }
              }
            } catch (err) {
              // Introspection failure — keep the current overlay state.
            }
          })
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .onWindowNew((event: OnWindowNewEvent) => {
            if (!event) {
              return;
            }
            // Second-level popups: finish the handler immediately and load the
            // target in this sheet's web so the initiating page is released.
            try {
              event.handler.setWebController(null);
            } catch (err) {
              appLogger.warn(TAG, 'popup handler release failed: ' + describeCatchError(err));
            }
            const target: string = event.targetUrl;
            const decision: SchemeDecision = evaluateWebViewLoadIntercept(target);
            if (this.popupNetworkReady() && this.recentUserGesture() &&
              decision.action === SchemeActionKind.ALLOW_IN_WEB &&
              extractWebUrlHost(target).length > 0) {
              this.lastUserGestureMs = 0;
              try {
                this.popupController.loadUrl(target, buildAcceptLanguageHeaders(this.acceptLanguage));
              } catch (err) {
                appLogger.error(TAG, 'loadUrl(2nd popup) failed: ' + describeCatchError(err));
              }
            }
          })
          .onWindowExit(() => {
            // Popup closed itself (sign-in done) → host hides the sheet.
            this.onRequestClose();
          })
          .onPermissionRequest((event: OnPermissionRequestEvent) => {
            // OAuth pages never need camera/mic from this host.
            try {
              event.request.deny();
            } catch (err) {
              appLogger.warn(TAG, 'deny failed: ' + describeCatchError(err));
            }
          })
          // --- 120 Hz interaction window (zero-IPC, touch-driven) ---
          // `.onScroll` is deliberately NOT wired (per-frame ArkWeb→ArkTS
          // IPC); the window is derived from coalesced touch samples instead.
          .onTouch((event: TouchEvent): void => {
            if (event.type === TouchType.Down || event.type === TouchType.Up) {
              this.lastUserGestureMs = Date.now();
            }
            this.armFrameRateBoost(event.type);
          })

        // ---- Fail-closed overlay (gate closed / load failed) ----
        if (!this.popupNetworkReady() || this.loadError.length > 0) {
          Column({ space: 10 }) {
            if (!this.popupNetworkReady()) {
              LoadingProgress()
                .width(48)
                .height(48)
                .color(getPalette(this.isDark).accent)
              Text('代理未就绪，已拦截直连')
                .fontSize(16)
                .fontWeight(500)
                .fontColor(this.themeText())
                .textAlign(TextAlign.Center)
              Text('代理确认前不会向外部网络发送任何请求')
                .fontSize(13)
                .fontColor(this.isDark ? '#8A8A8A' : '#6B7280')
                .textAlign(TextAlign.Center)
            } else {
              Row({ space: 6 }) {
                Text('⚠')
                  .fontSize(18)
                  .fontColor(this.isDark ? '#FBBF24' : '#B45309')
                Text('页面加载失败')
                  .fontSize(16)
                  .fontWeight(600)
                  .fontColor(this.isDark ? '#FBBF24' : '#B45309')
              }
              Text(this.loadError)
                .fontSize(13)
                .fontColor(this.isDark ? '#D1D5DB' : '#4B5563')
                .textAlign(TextAlign.Center)
                .maxLines(3)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
              Button('重试')
                .height(38)
                .fontSize(14)
                .fontColor('#FFFFFF')
                // White ink needs the solid (AA-safe) accent, not the link accent.
                .backgroundColor(getPalette(this.isDark).accentSolid)
                .borderRadius(19)
                .accessibilityText('重新加载登录页面')
                .onClick(() => {
                  this.retryLoad();
                })
            }
          }
          .width('100%')
          .height('100%')
          .padding({ left: 24, right: 24 })
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .backgroundColor(this.themeBg())
        }
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.themeBg())
  }
}
