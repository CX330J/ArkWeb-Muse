/**
 * MuseWebOverlays.ets — lightweight overlay children for MuseWebHost.
 *
 * The host's `<Web>` attribute chain (onPageVisible, onFirstScreenPaint,
 * javaScriptProxy, runJavaScriptOnDocumentStart, …) must stay isolated from
 * volatile load state. Each overlay here owns its own @Component build graph
 * and receives ONLY primitive / string @Props:
 *
 * - progress ticks (`lastProgress`) repaint only MuseWebProgressBar;
 * - gate status / error text changes repaint only MuseWebGateOverlay;
 * - the retained-document affordance only repaints MuseWebRetainedRetryBar.
 *
 * No object/array @Prop is passed in on purpose: ArkUI V1 deep-copies and
 * unconditionally re-notifies object @Props on every parent prop sync, which
 * is exactly the fan-out that used to be able to reach the <Web> closure.
 * The parent conditions the overlays with its own `if` and only instantiates
 * a child while it is actually visible, so an idle overlay adds no layout
 * node and no hit-test surface over the Web content.
 */
import { StartupLoadingView } from '../ui/shell/StartupLoadingView';
import { getPalette } from '../ui/theme/DesignTokens';

/**
 * Thin (2vp) top progress bar shown while a document is loading. Mirrors the
 * old inline Row: width follows the coalesced `progress` percent, sits right
 * below the status-bar inset (margin top = `topInset`).
 */
@Component
export struct MuseWebProgressBar {
  @Prop progress: number = 0;
  @Prop dark: boolean = false;
  @Prop topInset: number = 0;

  build() {
    Row()
      .width(this.progress + '%')
      .height(2)
      .backgroundColor(getPalette(this.dark).accent)
      .borderRadius(1)
      .margin({ top: this.topInset })
  }
}

/**
 * Retained-document retry affordance: a compact bottom-anchored button shown
 * over the still-visible document when the gate reports a real error during a
 * handoff. The container is transparent to hit testing so only the button
 * itself intercepts touches.
 */
@Component
export struct MuseWebRetainedRetryBar {
  @Prop dark: boolean = false;
  onRetry?: () => void;

  build() {
    Column() {
      Button('网络暂停 · 重试')
        .height(36)
        .fontSize(13)
        .fontColor(getPalette(this.dark).textPrimary)
        .backgroundColor(getPalette(this.dark).bgCard)
        .accessibilityText('网络暂停，点击重试')
        .onClick((): void => { this.onRetry?.(); })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.End)
    .alignItems(HorizontalAlign.Center)
    .padding({ bottom: 24 })
    .hitTestBehavior(HitTestMode.Transparent)
  }
}

/**
 * Fail-closed gate overlay (shown while `proxyGateReady === false` and no
 * retained document is on screen). With an empty `errorText` it renders the
 * connecting state (`StartupLoadingView` with the proxies settings shortcut);
 * with a gate error it switches to the explicit "代理不可用" surface with
 * retry / settings actions.
 */
@Component
export struct MuseWebGateOverlay {
  @Prop dark: boolean = false;
  @Prop topInset: number = 0;
  @Prop errorText: string = '';
  onRetryProxyGate?: () => void;
  onOpenProxySettings?: () => void;

  build() {
    Column({ space: 12 }) {
      if (this.errorText.length === 0) {
        StartupLoadingView({
          dark: this.dark,
          connecting: true,
          onSettings: (): void => { this.onOpenProxySettings?.(); }
        })
      } else {
        Row({ space: 6 }) {
          Text('⚠')
            .fontSize(18)
            .fontColor(this.dark ? '#FBBF24' : '#B45309')
          Text('代理不可用')
            .fontSize(16)
            .fontWeight(600)
            .fontColor(this.dark ? '#FBBF24' : '#B45309')
        }
        Text(this.errorText)
          .fontSize(13)
          .fontColor(this.dark ? '#D1D5DB' : '#4B5563')
          .textAlign(TextAlign.Center)
          .maxLines(4)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Row({ space: 10 }) {
          Button('重试连接')
            .height(38)
            .fontSize(14)
            .fontColor('#FFFFFF')
            // White ink needs the solid (AA-safe) accent, not the link accent.
            .backgroundColor(getPalette(this.dark).accentSolid)
            .borderRadius(19)
            .accessibilityText('重试连接代理')
            .onClick((): void => { this.onRetryProxyGate?.(); })
          Button('代理设置')
            .height(38)
            .fontSize(14)
            .fontColor(this.dark ? '#9DB8FF' : '#2A54C7')
            .backgroundColor(this.dark ? '#1F2A44' : '#EEF3FF')
            .borderRadius(19)
            .accessibilityText('打开代理设置')
            .onClick((): void => { this.onOpenProxySettings?.(); })
        }
      }
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.topInset, left: 28, right: 28 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(this.dark ? '#111317' : '#FFFFFF')
  }
}
