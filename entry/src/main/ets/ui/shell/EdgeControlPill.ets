/**
 * EdgeControlPill.ets — right-edge floating status capsule (Phase 2C).
 *
 * Pragmatic Gemini-style pill docked to the right screen edge:
 * 1. Collapsed: 40x68 capsule with a 24vp circular account badge and an 8vp
 *    proxy status dot (plus a tiny second dot in chained mode).
 * 2. Single tap immediately opens the Control Hub — no two-tap dance.
 * 3. Vertical drag repositions the pill; the position is committed on drag
 *    end via onPositionCommitted so it persists across cold starts.
 *
 * Fixes over the ArkWeb-ChatGPT ProxyFab reference: strict bottom clamp
 * (see clampFabTop) and persisted position. Hit testing stays default —
 * never HitTestMode.Transparent (broke taps in the reference app).
 */
import { ProxyMode, ProxyRuntimeState } from '../../contracts/ProxyContracts';
import {
  Palette,
  FONT_CAPTION,
  WEIGHT_BOLD,
  getPalette,
  proxyStateColor,
  proxyStateLabel
} from '../theme/DesignTokens';

/** Height of the pill (vp). */
const PILL_HEIGHT_VP: number = 68;
/** Width of the docked pill (vp). */
const PILL_WIDTH_VP: number = 40;
/** Minimum clearance above (below top inset) and below the pill (vp). */
const EDGE_MARGIN_VP: number = 56;

/**
 * Clamps a candidate pill top position to the visible screen area.
 * Strictly bounds the result to
 * [topInsetVp + 56, max(topInsetVp + 56, screenHeightVp - bottomInsetVp - pillHeightVp - 56)]
 * so the pill can never be dragged below the screen bottom or above the
 * status bar area (fixes the ProxyFab bottom-escape defect).
 */
export function clampFabTop(candidateTop: number, topInsetVp: number, bottomInsetVp: number,
  screenHeightVp: number, pillHeightVp: number): number {
  const minTop: number = topInsetVp + EDGE_MARGIN_VP;
  const rawMaxTop: number = screenHeightVp - bottomInsetVp - pillHeightVp - EDGE_MARGIN_VP;
  const maxTop: number = Math.max(minTop, rawMaxTop);
  let clamped: number = candidateTop;
  if (!isFinite(clamped)) {
    clamped = minTop;
  }
  if (clamped < minTop) {
    return minTop;
  }
  if (clamped > maxTop) {
    return maxTop;
  }
  return clamped;
}

/** Compact one-line route summary for the pill accessibility text. */
export function pillRouteSummary(state: ProxyRuntimeState, mode: ProxyMode, activeDelayMs: number): string {
  if (state === ProxyRuntimeState.ERROR) {
    return '异常';
  }
  if (state === ProxyRuntimeState.STARTING || state === ProxyRuntimeState.STOPPING) {
    return proxyStateLabel(state) + '...';
  }
  if (state !== ProxyRuntimeState.RUNNING) {
    return '直连';
  }
  if (mode === ProxyMode.CHAINED) {
    return '链式 · ' + Math.round(activeDelayMs).toString() + 'ms';
  }
  if (mode === ProxyMode.STANDARD) {
    return '代理 · ' + Math.round(activeDelayMs).toString() + 'ms';
  }
  return '直连';
}

@Component
export struct EdgeControlPill {
  /** 2-char account badge (e.g. "M1"). */
  @Prop activeProfileBadge: string = 'M1';
  /** Active account display name. */
  @Prop activeProfileName: string = '账号';
  /** Accent tint of the active account. */
  @Prop activeProfileAccent: string = '#0A59F7';
  /** Live proxy runtime state. */
  @Prop proxyState: ProxyRuntimeState = ProxyRuntimeState.IDLE;
  /** Live proxy routing mode. */
  @Prop proxyMode: ProxyMode = ProxyMode.DIRECT;
  /** Measured delay of the active route (ms). */
  @Prop activeDelayMs: number = 0;
  /** Current color mode. */
  @Prop isDark: boolean = false;
  /** Top safe-area inset (vp). */
  @Prop topInsetVp: number = 0;
  /** Bottom safe-area inset (vp). */
  @Prop bottomInsetVp: number = 0;
  /** Full screen height (vp). */
  @Prop screenHeightVp: number = 0;
  /** Persisted top position from the last cold start (vp). */
  @Prop initialTopVp: number = 120;

  /** Called with the settled top position after a drag ends. */
  onPositionCommitted: (newTopVp: number) => void = (newTopVp: number) => {
  };
  /** Called when the pill is tapped. */
  onOpenHub: () => void = () => {
  };

  @State private fabTopVp: number = 120;

  private dragStartTopVp: number = 120;

  aboutToAppear(): void {
    this.fabTopVp = clampFabTop(this.initialTopVp, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private pillSurfaceColor(): string {
    // Clean solid high-opacity surface in both themes (no blur, no glow).
    if (this.isDark) {
      return this.palette().bgElevated;
    }
    return this.palette().bgCard;
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      Column() {
        // 24vp crisp circular account badge.
        Stack({ alignContent: Alignment.Center }) {
          Text(this.activeProfileBadge)
            .fontSize(FONT_CAPTION)
            .fontWeight(WEIGHT_BOLD)
            .fontColor('#FFFFFF')
            .maxLines(1)
        }
        .width(24)
        .height(24)
        .borderRadius(12)
        .backgroundColor(this.activeProfileAccent)
        .accessibilityText('当前账号徽标 ' + this.activeProfileBadge)

        // 8vp proxy status dot, plus a tiny 4vp dot when chained.
        Row() {
          Circle()
            .width(8)
            .height(8)
            .fill(proxyStateColor(this.proxyState, this.isDark))
          if (this.proxyMode === ProxyMode.CHAINED) {
            Circle()
              .width(4)
              .height(4)
              .fill(proxyStateColor(this.proxyState, this.isDark))
              .margin({ left: 3 })
          }
        }
        .margin({ top: 7 })
        .alignItems(VerticalAlign.Center)
        .accessibilityText('代理状态 ' + proxyStateLabel(this.proxyState) +
          (this.proxyMode === ProxyMode.CHAINED ? '，链式模式' : ''))
      }
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
    }
    .width(PILL_WIDTH_VP)
    .height(PILL_HEIGHT_VP)
    .borderRadius({
      topLeft: 20,
      bottomLeft: 20,
      topRight: 0,
      bottomRight: 0
    })
    .backgroundColor(this.pillSurfaceColor())
    .border({
      width: { left: 1, top: 1, bottom: 1, right: 0 },
      color: this.palette().border
    })
    .shadow({
      radius: 10,
      color: this.isDark ? '#66000000' : '#1F000000',
      offsetX: -2,
      offsetY: 2
    })
    .clip(true)
    // Dock to the right edge regardless of parent alignment.
    .position({ x: '100%', y: this.fabTopVp })
    .markAnchor({ x: '100%', y: 0 })
    // Single tap opens the Control Hub immediately.
    .onClick(() => {
      this.onOpenHub();
    })
    .accessibilityText('控制悬浮条，当前 ' + this.activeProfileName + '，' +
      pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs) +
      '，点击打开控制中枢')
    .gesture(
      PanGesture({ direction: PanDirection.Vertical, distance: 5 })
        .onActionStart((event: GestureEvent) => {
          this.dragStartTopVp = this.fabTopVp;
        })
        .onActionUpdate((event: GestureEvent) => {
          this.fabTopVp = clampFabTop(this.dragStartTopVp + event.offsetY, this.topInsetVp,
            this.bottomInsetVp, this.screenHeightVp, PILL_HEIGHT_VP);
        })
        .onActionEnd((event: GestureEvent) => {
          this.fabTopVp = clampFabTop(this.fabTopVp, this.topInsetVp, this.bottomInsetVp,
            this.screenHeightVp, PILL_HEIGHT_VP);
          // Persist the settled position across cold starts.
          this.onPositionCommitted(this.fabTopVp);
        })
    )
  }
}
