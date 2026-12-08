/**
 * EdgeControlPill.ets — minimal ringed right-edge status capsule (Phase 5).
 *
 * Ultra-compact Gemini-style pill docked to the right screen edge:
 * 1. Collapsed: a 34x38 handle containing ONLY a 26vp circular account
 *    badge ("M1") wrapped in a 2.5vp status ring. The ring color encodes
 *    the proxy runtime state + routing mode (see pillRingColor).
 * 2. 1st tap expands the capsule to a content-hugging 42vp row (auto width,
 *    capped at 140vp), revealing the ringed badge, a concise account name
 *    ("Muse 1" / "Muse 2" / "无痕"), the live route summary and a chevron.
 *    It auto-collapses after 3500ms if untouched.
 * 3. 2nd tap (while expanded) cancels the timer, collapses the capsule and
 *    opens the Control Hub.
 * 4. Vertical drag repositions the pill; the position is committed on drag
 *    end via onPositionCommitted so it persists across cold starts.
 *
 * The ring replaces the old separate status dot: smaller, sleeker and less
 * intrusive while still communicating proxy health at a glance.
 */
import { curves } from '@kit.ArkUI';
import { ProxyMode, ProxyRuntimeState } from '../../contracts/ProxyContracts';
import {
  Palette,
  FONT_CAPTION,
  WEIGHT_BOLD,
  WEIGHT_SEMI,
  getPalette,
  proxyStateLabel
} from '../theme/DesignTokens';

/** Height of the pill used for drag clamping (expanded height, vp). */
const PILL_HEIGHT_VP: number = 42;
/** Width of the docked collapsed pill (vp). */
const PILL_WIDTH_VP: number = 34;
/** Max width of the expanded pill; actual width hugs its content (vp). */
const PILL_EXPANDED_MAX_WIDTH_VP: number = 140;
/** Collapsed pill height (vp). */
const PILL_COLLAPSED_HEIGHT_VP: number = 38;
/** Expanded pill height (vp). */
const PILL_EXPANDED_HEIGHT_VP: number = 42;
/** Corner radius of the expanded pill's left edge (vp). */
const PILL_EXPANDED_RADIUS_VP: number = 21;
/** Corner radius of the collapsed pill's left edge (vp). */
const PILL_COLLAPSED_RADIUS_VP: number = 19;
/** Maximum characters shown for a user-renamed pill label. */
const PILL_NAME_MAX_CHARS: number = 10;
/** Account badge diameter (vp). */
const BADGE_SIZE_VP: number = 26;
/** Status ring stroke width around the badge (vp). */
const BADGE_RING_WIDTH_VP: number = 2.5;
/** Minimum clearance above (below top inset) and below the pill (vp). */
const EDGE_MARGIN_VP: number = 56;
/** Auto-collapse delay after the 1st tap (ms). */
const AUTO_COLLAPSE_MS: number = 3500;
/** Expand / collapse animation duration (ms). */
const PILL_ANIM_MS: number = 180;
/**
 * Vertical pan recognition threshold (vp). A normal tap moves the finger by
 * only 1–3vp, so a 12vp gate keeps the tap recognizer out of the pan gesture
 * arena entirely — taps resolve on touch-up with zero disambiguation delay.
 */
const PILL_PAN_DISTANCE_VP: number = 12;

/**
 * Returns the slot digits when the badge is exactly "M" + digits
 * ("M1" → "1", "M12" → "12"); returns '' for any other badge.
 */
function badgeSlotDigits(badge: string): string {
  const trimmed: string = badge.trim();
  if (trimmed.length < 2 || trimmed.charAt(0) !== 'M') {
    return '';
  }
  const digits: string = trimmed.substring(1);
  for (let i = 0; i < digits.length; i++) {
    const code: number = digits.charCodeAt(i);
    if (code < 48 || code > 57) {
      return '';
    }
  }
  return digits;
}

/** Trims a custom pill label to PILL_NAME_MAX_CHARS without dangling separators. */
function truncatePillName(name: string): string {
  if (name.length <= PILL_NAME_MAX_CHARS) {
    return name;
  }
  let cut: string = name.substring(0, PILL_NAME_MAX_CHARS).trim();
  while (cut.length > 0) {
    const last: string = cut.charAt(cut.length - 1);
    if (last === '·' || last === '-' || last === ' ') {
      cut = cut.substring(0, cut.length - 1).trim();
    } else {
      break;
    }
  }
  return cut.length > 0 ? cut : name.substring(0, PILL_NAME_MAX_CHARS);
}

/**
 * Short, effortless label for the expanded pill:
 * - incognito profiles              → "无痕"
 * - default Muse slots (M1/M2 ...)  → "Muse 1" / "Muse 2"
 * - user renames                    → trimmed to ~10 chars
 */
export function formatShortPillName(badge: string, fullName: string): string {
  const trimmedName: string = fullName.trim();
  if (trimmedName.startsWith('无痕') || badge.trim() === '无') {
    return '无痕';
  }
  const digits: string = badgeSlotDigits(badge);
  if (digits.length > 0 && trimmedName.startsWith('Muse')) {
    return 'Muse ' + digits;
  }
  if (trimmedName.length === 0) {
    return badge.trim();
  }
  return truncatePillName(trimmedName);
}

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

/**
 * Compact one-line route summary for the pill accessibility text.
 * An unmeasured / non-positive delay never renders `0ms` / `-1ms`; it reads
 * `链式 · 已连接` / `代理 · 已连接` instead.
 */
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
  const hasDelay: boolean = activeDelayMs > 0;
  if (mode === ProxyMode.CHAINED) {
    return hasDelay ? '链式 · ' + Math.round(activeDelayMs).toString() + 'ms' : '链式 · 已连接';
  }
  if (mode === ProxyMode.STANDARD) {
    return hasDelay ? '代理 · ' + Math.round(activeDelayMs).toString() + 'ms' : '代理 · 已连接';
  }
  return '直连';
}

/**
 * Status ring color for the account badge:
 * - ERROR                         → red     (异常)
 * - STARTING                      → amber   (启动中)
 * - RUNNING + CHAINED             → cyan    (链式两跳代理)
 * - RUNNING + STANDARD            → green   (普通代理已连接)
 * - RUNNING + DIRECT / IDLE       → slate   (直连 — never green)
 */
export function pillRingColor(state: ProxyRuntimeState, mode: ProxyMode): string {
  if (state === ProxyRuntimeState.ERROR) {
    return '#EF4444';
  }
  if (state === ProxyRuntimeState.STARTING) {
    return '#F59E0B';
  }
  if (state === ProxyRuntimeState.RUNNING) {
    if (mode === ProxyMode.CHAINED) {
      return '#38BDF8';
    }
    if (mode === ProxyMode.STANDARD) {
      return '#22C55E';
    }
    return '#64748B';
  }
  return '#64748B';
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
  /** Top safe-area inset (vp). Fold/unfold changes re-clamp the pill. */
  @Prop @Watch('reclampForBounds') topInsetVp: number = 0;
  /** Bottom safe-area inset (vp). Fold/unfold changes re-clamp the pill. */
  @Prop @Watch('reclampForBounds') bottomInsetVp: number = 0;
  /** Full screen height (vp). Rotation / resize re-clamps the pill. */
  @Prop @Watch('reclampForBounds') screenHeightVp: number = 0;
  /** Persisted top position from the last cold start (vp). */
  @Prop @Watch('onInitialTopChanged') initialTopVp: number = 120;

  /** Called with the settled top position after a drag ends. */
  onPositionCommitted: (newTopVp: number) => void = (newTopVp: number) => {
  };
  /** Called on the 2nd tap (expanded pill). */
  onOpenHub: () => void = () => {
  };

  @State private fabTopVp: number = 120;
  /** False = 34vp ringed-badge handle, true = content-hugging summary pill. */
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

  /**
   * Re-clamps the pill into the visible safe area whenever the window bounds
   * change (fold/unfold, rotation, inset updates) so it never drifts
   * off-screen between cold starts.
   */
  private reclampForBounds(): void {
    this.fabTopVp = clampFabTop(this.fabTopVp, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
  }

  /**
   * Persisted position arrived asynchronously after mount (settings load):
   * restore it immediately instead of waiting for the next drag.
   */
  private onInitialTopChanged(): void {
    this.fabTopVp = clampFabTop(this.initialTopVp, this.topInsetVp, this.bottomInsetVp,
      this.screenHeightVp, PILL_HEIGHT_VP);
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
      this.getUIContext().animateTo({
        duration: PILL_ANIM_MS,
        curve: curves.responsiveSpringMotion(0.28, 0.90)
      }, () => {
        this.expanded = false;
      });
    }, AUTO_COLLAPSE_MS);
  }

  /**
   * 1st tap: expand + arm auto-collapse.
   * 2nd tap: cancel timer, collapse, open the Control Hub.
   *
   * The 2nd tap fires `onOpenHub()` FIRST (synchronously, on touch-up) and only
   * then starts the collapse animation, so the hub sheet begins presenting on
   * the very next frame instead of waiting for the pill animation to finish.
   */
  private handleTap(): void {
    if (this.expanded) {
      this.clearAutoCollapse();
      this.onOpenHub();
      this.getUIContext().animateTo({
        duration: PILL_ANIM_MS,
        curve: curves.responsiveSpringMotion(0.28, 0.90)
      }, () => {
        this.expanded = false;
      });
      return;
    }
    this.getUIContext().animateTo({
      duration: PILL_ANIM_MS,
      curve: curves.responsiveSpringMotion(0.28, 0.90)
    }, () => {
      this.expanded = true;
    });
    this.scheduleAutoCollapse();
  }

  /**
   * The only visual element: a 26vp accent badge with bold white initials,
   * wrapped in a 2.5vp ring whose color encodes the proxy state.
   */
  @Builder
  private badgeCircle() {
    Stack({ alignContent: Alignment.Center }) {
      Text(this.activeProfileBadge)
        .fontSize(11)
        .fontWeight(WEIGHT_BOLD)
        .fontColor('#FFFFFF')
        .maxLines(1)
    }
    .width(BADGE_SIZE_VP)
    .height(BADGE_SIZE_VP)
    .borderRadius(BADGE_SIZE_VP / 2)
    .backgroundColor(this.activeProfileAccent)
    .border({
      width: BADGE_RING_WIDTH_VP,
      color: pillRingColor(this.proxyState, this.proxyMode)
    })
    .accessibilityText('当前账号徽标 ' + this.activeProfileBadge +
      '，代理状态 ' + proxyStateLabel(this.proxyState))
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      if (this.expanded) {
        // Expanded: ringed badge + concise account name + route + chevron.
        // No layoutWeight on the text column — the row hugs its content and
        // the chevron sits 8vp after the text (no dead gap in between).
        Row({ space: 8 }) {
          this.badgeCircle()
          Column() {
            Text(formatShortPillName(this.activeProfileBadge, this.activeProfileName))
              .fontSize(12)
              .fontWeight(WEIGHT_SEMI)
              .lineHeight(16)
              .fontColor(this.palette().textPrimary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs))
              .fontSize(FONT_CAPTION)
              .lineHeight(14)
              .fontColor(this.palette().textSecondary)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .alignItems(HorizontalAlign.Start)

          Text('❯')
            .fontSize(12)
            .fontWeight(WEIGHT_BOLD)
            .fontColor(this.palette().textMuted)
            .maxLines(1)
        }
        .height(PILL_EXPANDED_HEIGHT_VP)
        .padding({ left: 8, right: 10 })
        .alignItems(VerticalAlign.Center)
        .constraintSize({ maxWidth: PILL_EXPANDED_MAX_WIDTH_VP })
      } else {
        // Collapsed: the ringed badge alone — no separate status dot.
        Column() {
          this.badgeCircle()
        }
        .width(PILL_WIDTH_VP)
        .height(PILL_COLLAPSED_HEIGHT_VP)
        .justifyContent(FlexAlign.Center)
      }
    }
    .height(this.expanded ? PILL_EXPANDED_HEIGHT_VP : PILL_COLLAPSED_HEIGHT_VP)
    .borderRadius({
      topLeft: this.expanded ? PILL_EXPANDED_RADIUS_VP : PILL_COLLAPSED_RADIUS_VP,
      bottomLeft: this.expanded ? PILL_EXPANDED_RADIUS_VP : PILL_COLLAPSED_RADIUS_VP,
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
    // NOTE: no `.clip(true)` — clipping the capsule also clipped its drop
    // shadow, leaving a harsh square halo on the page background.
    // Dock to the right edge regardless of parent alignment.
    .position({ x: '100%', y: this.fabTopVp })
    .markAnchor({ x: '100%', y: 0 })
    // 1st tap expands; 2nd tap opens the Control Hub.
    .onClick(() => {
      this.handleTap();
    })
    .accessibilityText(this.expanded
      ? '控制悬浮条已展开，当前 ' +
        formatShortPillName(this.activeProfileBadge, this.activeProfileName) + '，' +
        pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs) +
        '，再次点击打开控制中枢'
      : '控制悬浮条，当前 ' +
        formatShortPillName(this.activeProfileBadge, this.activeProfileName) + '，' +
        pillRouteSummary(this.proxyState, this.proxyMode, this.activeDelayMs) +
        '，点击展开')
    .gesture(
      PanGesture({ direction: PanDirection.Vertical, distance: PILL_PAN_DISTANCE_VP })
        .onActionStart((event: GestureEvent) => {
          // A drag is user intent: cancel the pending auto-collapse so the
          // capsule never shrinks out from under the finger mid-drag.
          this.clearAutoCollapse();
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
