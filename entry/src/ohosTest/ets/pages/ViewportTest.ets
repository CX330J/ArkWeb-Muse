import { webview } from '@kit.ArkWeb';
import { restoreImeViewport, WebImeRecovery } from '../../../main/ets/web/WebImeRecovery';

// All values in this isolated page are synthetic. The probe reports only dimensions, event counts
// and whether the same draft survived. There is no text bridge, form submission or network access.
const DOCUMENT: string = '<!doctype html><meta name="viewport" content="width=device-width, initial-scale=1">' +
  '<meta http-equiv="Content-Security-Policy" content="default-src &#39;none&#39;; style-src &#39;unsafe-inline&#39;; script-src &#39;unsafe-inline&#39;">' +
  '<style>body{margin:0;background:aliceblue;font:18px sans-serif}footer{position:fixed;left:0;right:0;' +
  'bottom:0;padding:12px;background:teal;color:white}input,button{font:18px sans-serif;padding:10px}' +
  'input{width:75%}nav{height:36px;line-height:36px}</style><main>Offline viewport fixture</main>' +
  '<button id="blur">Dismiss</button><button id="stale">Freeze footer</button>' +
  '<footer><input id="draft" value="local-draft"><nav>Bottom navigation</nav></footer>' +
  '<script>const f=document.querySelector("footer"), d=document.getElementById("draft");' +
  'let updates=0;function report(){document.title="vp/"+[innerHeight,Math.round(visualViewport.height),' +
  'Math.round(f.getBoundingClientRect().bottom),d.value==="local-draft"?1:0,updates].join("/");}' +
  'function resize(){updates++;f.style.bottom="0px";requestAnimationFrame(report);}' +
  'addEventListener("resize",resize);visualViewport.addEventListener("resize",report);' +
  'document.getElementById("blur").onclick=()=>{d.blur();report()};' +
  'document.getElementById("stale").onclick=()=>{f.style.bottom="190px";report()};' +
  'addEventListener("load",()=>requestAnimationFrame(report));</script>';

@Entry
@Component
struct ViewportTest {
  private controller: webview.WebviewController = new webview.WebviewController();
  @StorageProp('qaImePx') @Watch('onImeHeight') private imePx: number = 0;
  @StorageProp('qaActive') @Watch('onActiveChanged') private active: boolean = true;
  @State private useSystem: boolean = false;
  @StorageProp('qaHideCount') private hideCount: number = 0;
  @State private surface: number = 0;
  @State private sample: string = 'waiting';
  @State private corrections: number = 0;
  private keyboard: WebKeyboardController = new WebKeyboardController();
  private recovery: WebImeRecovery = new WebImeRecovery((height: number): void => {
    this.corrections++;
    restoreImeViewport(this.controller, height);
  });

  private onActiveChanged(): void {
    this.recovery.setForeground(this.active);
  }

  private onImeHeight(): void {
    if (this.useSystem) {
      this.recovery.heightChanged(this.getUIContext().px2vp(this.imePx));
    }
  }

  aboutToDisappear(): void {
    this.recovery.reset();
  }

  @Builder
  keyboardPanel() {
    Column({ space: 12 }) {
      Text('Offline keypad')
      Button('Close keypad').onClick((): void => { this.keyboard.close(); })
    }
    .width('100%')
    .height(252)
    .backgroundColor('#E4EAF2')
    .justifyContent(FlexAlign.Center)
    .onAppear((): void => { this.recovery.heightChanged(252); })
    .onDisAppear((): void => { this.recovery.heightChanged(0); })
  }

  build() {
    Column() {
      Row({ space: 16 }) {
        Text('qa/' + this.surface + '/' + this.imePx + '/' + this.hideCount).fontSize(14)
        Text('repairs/' + this.corrections).fontSize(14)
        Text(this.useSystem ? 'System IME' : 'Local IME').fontSize(14).fontColor('#145CCA')
          .onClick((): void => {
            if (this.imePx === 0) {
              this.recovery.reset();
              this.useSystem = !this.useSystem;
            }
          })
      }
      Text(this.sample).fontSize(14)
      Row({ space: 8 }) {
        Button('Inset').onClick((): void => { this.controller.avoidVisibleViewportBottom(190); })
        Button('Restore').onClick((): void => {
          this.recovery.attach(190, true);
          this.recovery.heightChanged(0);
        })
        Button('Measure').onClick((): void => {
          this.controller.runJavaScript('report()').catch((): void => { this.sample = 'measure failed'; });
        })
      }.height(52)
      Web({ src: '', controller: this.controller, renderMode: RenderMode.ASYNC_RENDER })
        .width('100%').layoutWeight(1)
        .onSizeChange((_old: SizeOptions, size: SizeOptions): void => {
          this.surface = Math.round(Number(size.height));
        })
        .javaScriptAccess(true)
        .fileAccess(false)
        .keyboardAvoidMode(WebKeyboardAvoidMode.RESIZE_CONTENT)
        .onInterceptKeyboardAttach((info: WebKeyboardCallbackInfo): WebKeyboardOptions => {
          if (this.useSystem) {
            this.recovery.attach(this.getUIContext().px2vp(this.imePx), this.active);
            return { useSystemKeyboard: true };
          }
          this.keyboard = info.controller;
          this.recovery.attach(0, true);
          return { useSystemKeyboard: false, customKeyboard: (): void => { this.keyboardPanel(); } };
        })
        .onControllerAttached((): void => {
          this.controller.setSoftKeyboardBehaviorMode(
            webview.WebSoftKeyboardBehaviorMode.DISABLE_AUTO_KEYBOARD_ON_ACTIVE);
          this.controller.loadData(encodeURIComponent(DOCUMENT), 'text/html', 'UTF-8');
        })
        .onTitleReceive((event: OnTitleReceiveEvent): void => {
          if (/^vp(\/\d+){5}$/.test(event.title)) {
            this.sample = event.title;
          }
        })
    }.width('100%').height('100%')
  }
}
