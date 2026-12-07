/**
 * WebOAuthSheet.ets — pragmatic half-screen sheet for OAuth / SSO popups
 * (Google / Apple / Meta / GitHub sign-in) opened by the host page's
 * onWindowNew / onWindowNewExt handler (HarmonyOS 7 / API 26).
 *
 * Contract with the host:
 *   1. Host creates `new webview.WebviewController()` for the popup.
 *   2. Inside its onWindowNew callback it MUST call
 *      `event.handler.setWebController(popupController)` immediately, then
 *      set `popupUrl` / flip `isVisible` to true so this component mounts
 *      with a controller already bound (binding later would block the new
 *      window and stall the popup).
 *   3. Host listens to onRequestClose to hide the sheet; onWindowExit fires
 *      when the popup closes itself (sign-in finished) and routes here.
 *
 * The inner Web inherits the active account's mobile-US environment: the host
 * passes the exact UA string + webview.UserAgentMetadata and `isIncognito`
 * from the MuseAccountProfile; this component applies them plus the safe
 * baseline attributes (javaScriptAccess, domStorageAccess, multiWindowAccess
 * so second-level popups load in-place instead of stalling).
 *
 * Strict ArkTS: no `any`, no deprecated getContext(), no bare promptAction.
 */
import { webview } from '@kit.ArkWeb';

/** Accessibility labels (fixed strings; single-language host). */
const A11Y_BACK: string = '返回上一页';
const A11Y_RELOAD: string = '重新加载';
const A11Y_CLOSE: string = '关闭登录窗口';
const TOP_BAR_HEIGHT_VP: number = 48;

/** Host-supplied identity of the popup (what to show in the top bar). */
export interface OAuthPopupDescriptor {
  /** Absolute URL the popup was opened with (event.targetUrl). */
  url: string;
  /** Optional page title; falls back to the compact host name. */
  title: string;
}

@Component
export struct WebOAuthSheet {
  /** Controller the host already associated via ControllerHandler. */
  @Prop popupController: webview.WebviewController = new webview.WebviewController();
  /** Popup target URL (informational; the controller is already loading). */
  @Prop popupUrl: string = '';
  /** Optional display title from the host. */
  @Prop popupTitle: string = '';
  /** Active account's mobile-US UA (setCustomUserAgent is per web context). */
  @Prop accountUserAgent: string = '';
  /** Active account's UA client hints metadata (may be omitted). */
  @Prop userAgentMetadata: webview.UserAgentMetadata | null = null;
  /** Active account's incognito flag — popup inherits it. */
  @Prop isIncognito: boolean = false;
  /** True when the host renders the dark theme. */
  @Prop isDark: boolean = false;

  /** Whether the popup web has navigable history (back button visibility). */
  @State canGoBack: boolean = false;
  /** Live page title, truncated by the Text itself. */
  @State pageTitle: string = '';

  /** Host must close the sheet (mask tap / × button / onWindowExit). */
  onRequestClose: () => void = (): void => {
  };
  /** Optional host hook when the inner Web attaches. */
  onSheetWebAttached: (controller: webview.WebviewController) => void = (_c: webview.WebviewController) => {
  };

  private attached: boolean = false;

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

  aboutToDisappear(): void {
    if (this.attached) {
      try {
        this.popupController.stop();
      } catch (err) {
        console.warn('WebOAuthSheet stop failed: ' + JSON.stringify(err));
      }
    }
    this.attached = false;
  }

  /** Compact display host, e.g. https://accounts.google.com/o/oauth2 → accounts.google.com. */
  private displayHost(): string {
    if (this.pageTitle.length > 0) {
      return this.pageTitle;
    }
    if (this.popupTitle.length > 0) {
      return this.popupTitle;
    }
    const raw: string = this.popupUrl;
    if (raw.length === 0) {
      return '登录';
    }
    const schemeEnd: number = raw.indexOf('://');
    const afterScheme: string = schemeEnd >= 0 ? raw.substring(schemeEnd + 3) : raw;
    const slashEnd: number = afterScheme.indexOf('/');
    const host: string = slashEnd >= 0 ? afterScheme.substring(0, slashEnd) : afterScheme;
    return host.length === 0 ? '登录' : host;
  }

  private goBack(): void {
    try {
      if (this.popupController.accessStep(-1)) {
        this.popupController.backward();
      }
    } catch (err) {
      console.warn('WebOAuthSheet goBack failed: ' + JSON.stringify(err));
    }
  }

  private reload(): void {
    try {
      this.popupController.refresh();
    } catch (err) {
      console.warn('WebOAuthSheet reload failed: ' + JSON.stringify(err));
    }
  }

  private syncBackState(): void {
    try {
      this.canGoBack = this.popupController.accessStep(-1);
    } catch (err) {
      this.canGoBack = false;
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
          .fontSize(20)
          .fontColor(this.themeText())
          .backgroundColor(this.themeButtonBg())
          .borderRadius(20)
          .accessibilityText(A11Y_CLOSE)
          .onClick(() => {
            this.onRequestClose();
          })
      }
      .width('100%')
      .height(TOP_BAR_HEIGHT_VP)
      .padding({ left: 8, right: 8 })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color(this.themeDivider())
        .strokeWidth(1)

      // ---- Popup web content ----
      Column() {
        Web({ src: '', controller: this.popupController, incognitoMode: this.isIncognito })
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .onlineImageAccess(true)
          .imageAccess(true)
          .fileAccess(false)
          .darkMode(WebDarkMode.Auto)
          .mixedMode(MixedMode.Compatible)
          .backgroundColor(this.themeBg())
          .width('100%')
          .layoutWeight(1)
          .onControllerAttached(() => {
            this.attached = true;
            // Inherit the active account's mobile-US identity (per web context).
            try {
              if (this.accountUserAgent.length > 0) {
                const metadata: webview.UserAgentMetadata | null = this.userAgentMetadata;
                this.popupController.setCustomUserAgent(this.accountUserAgent);
                if (metadata !== null) {
                  this.popupController.setUserAgentMetadata(this.accountUserAgent, metadata);
                }
              }
            } catch (err) {
              console.warn('WebOAuthSheet setCustomUserAgent failed: ' + JSON.stringify(err));
            }
            this.syncBackState();
            this.onSheetWebAttached(this.popupController);
          })
          .onTitleReceive((event: OnTitleReceiveEvent) => {
            if (event && event.title.length > 0) {
              this.pageTitle = event.title;
            }
          })
          .onPageEnd(() => {
            this.syncBackState();
          })
          .multiWindowAccess(true)
          .allowWindowOpenMethod(true)
          .onWindowNew((event: OnWindowNewEvent) => {
            if (!event) {
              return;
            }
            // Second-level popups: finish the handler immediately and load the
            // target in this sheet's web so the initiating page is released.
            event.handler.setWebController(null);
            const target: string = event.targetUrl;
            if (target.length > 0) {
              try {
                this.popupController.loadUrl(target);
              } catch (err) {
                console.error('WebOAuthSheet loadUrl(2nd popup) failed: ' + JSON.stringify(err));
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
              console.warn('WebOAuthSheet deny failed: ' + JSON.stringify(err));
            }
          })
      }
      .width('100%')
      .layoutWeight(1)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(this.themeBg())
  }
}
