/**
 * EdgeControlPill.ets — right-edge floating status capsule (Phase 2C).
 *
 * Pragmatic Gemini-style pill docked to the right screen edge:
 * 1. Collapsed: 26x54 compact account badge + proxy status dot.
 * 2. First tap: expand (200ms EaseOut) with route summary; auto-collapse 3.5s.
 * 3. Second tap while expanded (or swipe-left): open the Control Hub.
 * 4. Vertical drag repositions the pill; the position is committed on drag
 *    end via onPositionCommitted so it persists across cold starts.
 *
 * Fixes over the ArkWeb-ChatGPT ProxyFab reference: strict bottom clamp
 * (see clampFabTop) and persisted position. Hit testing stays default —
 * never HitTestMode.Transparent (broke taps in the reference app).
 */
import { ProxyMode, ProxyRuntimeState } from '../../contracts/ProxyContracts';
import {
  Palette,
  SPACE_SM,
  SPACE_MD,
  FONT_CAPTION,
  FONT_BODY_SM,
  WEIGHT_SEMI,
  getPalette,
  proxyStateColor,
  proxyStateLabel
} from '../theme/DesignTokens';

/** Height of the pill in both states (vp). */
const PILL_HEIGHT_VP: number = 54;
/** Collapsed pill width (vp). */
const PILL_COLLAPSED_WIDTH_VP: number = 26;
/** Expanded pill width (vp). */
const PILL_EXPANDED_WIDTH_VP: number = 144;
/** Minimum clearance above (below top inset) and below the pill (vp). */
const EDGE_MARGIN_VP: number = 56;
/** Auto-collapse delay after expanding (ms). */
const AUTO_COLLAPSE_MS: number = 3500;
/** Horizontal swipe-left threshold that opens the hub (vp). */
const SWIPE_OPEN_THRESHOLD_VP: number = 24;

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

/** Compact one-line route summary for the expanded pill state. */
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
  /** Called when the user finishes the expand-open gesture. */
  onOpenHub: () => void = () => {
  };

  @State private isExpanded: boolean = false;
  @State private fabTopVp: number = 120;

  private autoCollapseTimerId: number = -1;
  private dragStartTopVp: number = 120;

  aboutToAppear(): void {
    this.fabTopVp = clampFabTop(this.initialTopVp, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
  }

  aboutToDisappear(): void {
    this.clearAutoCollapseTimer();
  }

  private palette(): Palette {
    return getPalette(this.isDark);
  }

  private clearAutoCollapseTimer(): void {
    if (this.autoCollapseTimerId >= 0) {
      clearTimeout(this.autoCollapseTimerId);
      this.autoCollapseTimerId = -1;
    }
  }

  private startAutoCollapseTimer(): void {
    this.clearAutoCollapseTimer();
    this.autoCollapseTimerId = setTimeout(() => {
      this.autoCollapseTimerId = -1;
      if (this.isExpanded) {
        this.setExpanded(false);
      }
    }, AUTO_COLLAPSE_MS);
  }

  private setExpanded(expanded: boolean): void {
    if (this.isExpanded === expanded) {
      return;
    }
    this.getUIContext().animateTo({ duration: 200, curve: Curve.EaseOut }, () => {
      this.isExpanded = expanded;
    });
  }

  private handlePillTap(): void {
    if (!this.isExpanded) {
      this.setExpanded(true);
      this.startAutoCollapseTimer();
      return;
    }
    // Second tap while expanded: collapse and open the Control Hub.
    this.clearAutoCollapseTimer();
    this.setExpanded(false);
    this.onOpenHub();
  }

  private pillWidth(): number {
    if (this.isExpanded) {
      return PILL_EXPANDED_WIDTH_VP;
    }
    return PILL_COLLAPSED_WIDTH_VP;
  }

  private pillSurfaceColor(): string {
    const palette: Palette = this.palette();
    // Clean solid high-opacity surface in both themes (no blur, no glow).
    if (this.isDark) {
      return palette.bgElevated;
    }
    return palette.bgCard;
  }

  build() {
    Stack() {
      // --- Collapsed content: badge on top, proxy dots below ---
      Column() {
        Text(this.activeProfileBadge)
          .fontSize(FONT_CAPTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor('#FFFFFF')
          .textAlign(TextAlign.Center)
          .maxLines(1)
          .width(18)
          .height(18)
          .borderRadius(9)
          .backgroundColor(this.activeProfileAccent)
          .accessibilityText('当前账号徽标 ' + this.activeProfileBadge)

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
        .margin({ top: 6 })
        .alignItems(VerticalAlign.Center)
        .accessibilityText('代理状态 ' + proxyStateLabel(this.proxyState) +
          (this.proxyMode === ProxyMode.CHAINED ? '，链式模式' : ''))
      }
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)

      // --- Expanded overlay: details cover the collapsed content ---
      if (this.isExpanded) {
        Row() {
          Column() {
            Text(this.activeProfileName + ' 🇺🇸')
              .fontSize(FONT_BODY_SM)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Text(pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs))
              .fontSize(FONT_CAPTION)
              .fontColor(this.palette().textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .margin({ top: 2 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)

          Text('❯')
            .fontSize(FONT_BODY_SM)
            .fontColor(this.palette().textMuted)
            .accessibilityText('再次点击打开控制中枢')
        }
        .width('100%')
        .height('100%')
        .padding({ left: SPACE_SM, right: SPACE_MD })
        .alignItems(VerticalAlign.Center)
        .backgroundColor(this.pillSurfaceColor())
      }
    }
    .width(this.pillWidth())
    .height(PILL_HEIGHT_VP)
    .borderRadius({
      topLeft: 14,
      bottomLeft: 14,
      topRight: 0,
      bottomRight: 0
    })
    .backgroundColor(this.pillSurfaceColor())
    .border({
      width: { left: 0.5, top: 0.5, bottom: 0.5, right: 0 },
      color: this.palette().border
    })
    .clip(true)
    .alignContent(Alignment.TopStart)
    // Dock to the right edge regardless of parent alignment.
    .position({ x: '100%', y: this.fabTopVp })
    .markAnchor({ x: '100%', y: 0 })
    .onClick(() => {
      this.handlePillTap();
    })
    .accessibilityText('控制悬浮条，当前 ' + this.activeProfileName + '，' +
      proxyStateLabel(this.proxyState) + '，点击展开控制中枢')
    .gesture(
      PanGesture({ direction: PanDirection.Vertical, distance: 5 })
        .onActionStart((event: GestureEvent) => {
          this.dragStartTopVp = this.fabTopVp;
          this.clearAutoCollapseTimer();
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
          if (this.isExpanded) {
            this.startAutoCollapseTimer();
          }
        })
    )
    .parallelGesture(
      PanGesture({ direction: PanDirection.Left, distance: 10 })
        .onActionEnd((event: GestureEvent) => {
          if (event.offsetX < -SWIPE_OPEN_THRESHOLD_VP) {
            this.clearAutoCollapseTimer();
            this.setExpanded(false);
            this.onOpenHub();
          }
        })
    )
  }
}
