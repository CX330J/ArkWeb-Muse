/**
 * EdgeControlPill.ets — right-edge floating status capsule (Phase 2C).
 *
 * Pragmatic Gemini-style pill docked to the right screen edge:
 * 1. Collapsed: 40x68 capsule with a 24vp circular account badge and an 8vp
 *    proxy status dot (plus a tiny second dot in chained mode).
 * 2. 1st tap expands the capsule to 176x68, revealing the active account
 *    name, the live route summary and a chevron. It auto-collapses after
 *    3500ms if untouched.
 * 3. 2nd tap (while expanded) cancels the timer, collapses the capsule and
 *    opens the Control Hub.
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
  FONT_BODY_SM,
  FONT_CAPTION,
  WEIGHT_BOLD,
  WEIGHT_SEMI,
  getPalette,
  proxyStateColor,
  proxyStateLabel
} from '../theme/DesignTokens';

/** Height of the pill (vp). */
const PILL_HEIGHT_VP: number = 68;
/** Width of the docked collapsed pill (vp). */
const PILL_WIDTH_VP: number = 40;
/** Width of the expanded pill showing account + route summary (vp). */
const PILL_EXPANDED_WIDTH_VP: number = 176;
/** Minimum clearance above (below top inset) and below the pill (vp). */
const EDGE_MARGIN_VP: number = 56;
/** Auto-collapse delay after the 1st tap (ms). */
const AUTO_COLLAPSE_MS: number = 3500;
/** Expand / collapse animation duration (ms). */
const PILL_ANIM_MS: number = 220;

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
  /** Called on the 2nd tap (expanded pill). */
  onOpenHub: () => void = () => {
  };

  @State private fabTopVp: number = 120;
  /** False = 40vp badge-only capsule, true = 176vp account/summary capsule. */
  @State private expanded: boolean = false;

  private dragStartTopVp: number = 120;
  private autoCollapseTimer: number = -1;

  aboutToAppear(): void {
    this.fabTopVp = clampFabTop(this.initialTopVp, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
  }

  aboutToDisappear(): void {
    this.clearAutoCollapse();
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

  private clearAutoCollapse(): void {
    if (this.autoCollapseTimer !== -1) {
      clearTimeout(this.autoCollapseTimer);
      this.autoCollapseTimer = -1;
    }
  }

  /** Starts the 3500ms auto-collapse window after the 1st tap. */
  private scheduleAutoCollapse(): void {
    this.clearAutoCollapse();
    this.autoCollapseTimer = setTimeout(() => {
      this.autoCollapseTimer = -1;
      this.getUIContext().animateTo({ duration: PILL_ANIM_MS, curve: Curve.EaseOut }, () => {
        this.expanded = false;
      });
    }, AUTO_COLLAPSE_MS);
  }

  /**
   * 1st tap: expand + arm auto-collapse.
   * 2nd tap: cancel timer, collapse, open the Control Hub.
   */
  private handleTap(): void {
    if (this.expanded) {
      this.clearAutoCollapse();
      this.getUIContext().animateTo({ duration: PILL_ANIM_MS, curve: Curve.EaseOut }, () => {
        this.expanded = false;
      });
      this.onOpenHub();
      return;
    }
    this.getUIContext().animateTo({ duration: PILL_ANIM_MS, curve: Curve.EaseOut }, () => {
      this.expanded = true;
    });
    this.scheduleAutoCollapse();
  }

  @Builder
  private badgeCircle() {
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
  }

  @Builder
  private statusDotRow() {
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
    .alignItems(VerticalAlign.Center)
    .accessibilityText('代理状态 ' + proxyStateLabel(this.proxyState) +
      (this.proxyMode === ProxyMode.CHAINED ? '，链式模式' : ''))
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.expanded) {
        // Expanded: badge + account name + route summary + chevron.
        Row() {
          this.badgeCircle()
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
              .margin({ top: 3 })
          }
          .alignItems(HorizontalAlign.Start)
          .layoutWeight(1)
          .margin({ left: 8 })

          Text('❯')
            .fontSize(FONT_BODY_SM)
            .fontWeight(WEIGHT_BOLD)
            .fontColor(this.palette().textMuted)
            .margin({ left: 4 })
        }
        .width('100%')
        .height('100%')
        .padding({ left: 10, right: 10 })
        .alignItems(VerticalAlign.Center)
      } else {
        // Collapsed: 24vp badge over the 8vp proxy status dot.
        Column() {
          this.badgeCircle()
          Row() {
            this.statusDotRow()
          }
          .margin({ top: 7 })
        }
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      }
    }
    .width(this.expanded ? PILL_EXPANDED_WIDTH_VP : PILL_WIDTH_VP)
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
    // 1st tap expands; 2nd tap opens the Control Hub.
    .onClick(() => {
      this.handleTap();
    })
    .accessibilityText(this.expanded
      ? '控制悬浮条已展开，当前 ' + this.activeProfileName + '，' +
        pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs) +
        '，再次点击打开控制中枢'
      : '控制悬浮条，当前 ' + this.activeProfileName + '，' +
        pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs) +
        '，点击展开')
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
