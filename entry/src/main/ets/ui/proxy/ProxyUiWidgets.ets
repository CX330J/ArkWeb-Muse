/**
 * ProxyUiWidgets.ets — small shared building blocks for the proxy/advanced
 * tabs (Gemini-style clean, pragmatic cards; zero glow gimmicks).
 *
 * Every widget subscribes to the app-level dark flag through
 * `@StorageProp(PROXY_UI_DARK_KEY)` (seeded from `isProxyUiDark()`), so a
 * system theme flip re-renders every tab, sheet and chip immediately instead
 * of waiting for the next host snapshot.
 */

import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isNeutralStatusColor,
  isProxyUiDark,
  readableForegroundOn
} from './ProxyUiModels';

/** Minimum touch target per HarmonyOS UX guidance. */
export const MIN_TOUCH_VP: number = 44;

/** Fallback window after which an unconfirmed segment tap reverts (ms). */
const SEGMENT_OPTIMISTIC_FALLBACK_MS: number = 500;

/** Debounce before a typed numeric field is committed to the host (ms). */
const NUMBER_FIELD_COMMIT_DEBOUNCE_MS: number = 600;

// ---------------------------------------------------------------------------
// Chip
// ---------------------------------------------------------------------------

@Component
export struct FilterChip {
  @Prop label: string = '';
  @Prop selected: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onChipClick: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(12)
      .fontWeight(this.selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.selected ? ProxyUiColors.chipSelectedText(this.darkMode)
        : ProxyUiColors.chipRestText(this.darkMode))
      .backgroundColor(this.selected ? ProxyUiColors.chipSelected(this.darkMode)
        : ProxyUiColors.chipRest(this.darkMode))
      .borderRadius(8)
      .height(30)
      .padding({ left: 11, right: 11 })
      .margin({ right: 6, bottom: 6 })
      .maxLines(1)
      .textOverflow({ overflow: TextOverflow.Ellipsis })
      .textAlign(TextAlign.Center)
      .accessibilityText(this.label + (this.selected ? '，已选中' : '，未选中'))
      .onClick(() => this.onChipClick())
  }
}

// ---------------------------------------------------------------------------
// Single-row segmented bar (recessed track, equal-width segments)
// ---------------------------------------------------------------------------

/** One immutable segment definition (value + display label). */
export class SegmentOption {
  readonly value: string;
  readonly label: string;

  constructor(value: string, label: string) {
    this.value = value;
    this.label = label;
  }
}

/**
 * Crisp single-row segmented control. Renders N equal-width segments inside a
 * recessed track so labels never wrap or orphan onto a second row.
 *
 * HarmonyOS 7 neutral segmented style: the active segment is an ELEVATED CARD
 * surface (white with a soft shadow in light mode, `#2C3340` with a hairline
 * outline in dark mode) with primary ink — solid brand blue is reserved for
 * primary CTAs, so a segmented bar never competes with `保存配置` /
 * `一键智能筛选` for attention.
 *
 * `barHeight` is the total track height; each segment is `barHeight - 6`
 * (3vp track inset).
 */
@Component
export struct SegmentedBar {
  @Prop options: Array<SegmentOption> = [];
  @Prop @Watch('onSelectedPropChanged') selectedValue: string = '';
  @Prop barHeight: number = 36;
  @Prop segmentFontSize: number = 12;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onSelect: (value: string) => void = (value: string): void => {
  };

  /**
   * Local optimistic selection. A tap flips this synchronously on touch-up so
   * the highlight pill jumps in the same frame, without waiting for the host
   * to round-trip a new @Prop value (which used to visibly lag the finger).
   */
  @State private optimisticValue: string = '';

  /**
   * Fallback timer: if the host rejects (or never echoes) the tap, the
   * optimistic highlight must not stay stuck on the wrong segment.
   */
  private fallbackTimer: number = -1;

  aboutToDisappear(): void {
    this.clearFallbackTimer();
  }

  private clearFallbackTimer(): void {
    if (this.fallbackTimer !== -1) {
      clearTimeout(this.fallbackTimer);
      this.fallbackTimer = -1;
    }
  }

  /** Host prop arrived → adopt it as the new truth. */
  private onSelectedPropChanged(): void {
    this.clearFallbackTimer();
    this.optimisticValue = this.selectedValue;
  }

  /** Rendered selection: optimistic while pending, host value otherwise. */
  private effectiveSelected(): string {
    return this.optimisticValue.length > 0 ? this.optimisticValue : this.selectedValue;
  }

  private selectOption(value: string): void {
    if (this.effectiveSelected() === value) {
      return;
    }
    this.optimisticValue = value;
    this.onSelect(value);
    // The host is expected to echo selectedValue; if it does not, revert to
    // the last accepted value after a short grace period.
    this.clearFallbackTimer();
    this.fallbackTimer = setTimeout(() => {
      this.fallbackTimer = -1;
      this.optimisticValue = '';
    }, SEGMENT_OPTIMISTIC_FALLBACK_MS);
  }

  private segmentHeight(): number {
    return this.barHeight - 6;
  }

  private trackColor(): string {
    return ProxyUiColors.segmentedTrack(this.darkMode);
  }

  private activeBackground(): string {
    return ProxyUiColors.segmentedActiveSurface(this.darkMode);
  }

  private activeTextColor(): string {
    return ProxyUiColors.text(this.darkMode);
  }

  /** Soft elevated-thumb shadow for the active pill in light mode only. */
  private segmentShadow(isActive: boolean): ShadowOptions {
    if (!isActive || this.darkMode) {
      return { radius: 0, color: '#00000000' };
    }
    return { radius: 4, color: '#14000000', offsetX: 0, offsetY: 1 };
  }

  build() {
    Row({ space: 2 }) {
      ForEach(this.options, (option: SegmentOption) => {
        Text(option.label)
          .fontSize(this.segmentFontSize)
          .fontWeight(this.effectiveSelected() === option.value ? 600 : 500)
          .fontColor(this.effectiveSelected() === option.value ? this.activeTextColor()
            : ProxyUiColors.textSecondary(this.darkMode))
          .backgroundColor(this.effectiveSelected() === option.value
            ? this.activeBackground() : Color.Transparent)
          .borderRadius(8)
          .border({
            width: this.effectiveSelected() === option.value && this.darkMode ? 0.5 : 0,
            color: ProxyUiColors.segmentedActiveBorder(this.darkMode)
          })
          .shadow(this.segmentShadow(this.effectiveSelected() === option.value))
          .height(this.segmentHeight())
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .accessibilityText(option.label
            + (this.effectiveSelected() === option.value ? '，已选中' : '，未选中'))
          .onClick(() => this.selectOption(option.value))
      }, (option: SegmentOption) => option.value
        + (this.effectiveSelected() === option.value ? '_on' : '_off'))
    }
    .width('100%')
    .height(this.barHeight)
    .padding(3)
    .borderRadius(10)
    .backgroundColor(this.trackColor())
    .alignItems(VerticalAlign.Center)
  }
}

// ---------------------------------------------------------------------------
// Status pill (dot + text)
// ---------------------------------------------------------------------------

@Component
export struct StatusPill {
  @Prop text: string = '';
  @Prop dotColor: string = '#9CA3AF';
  @Prop solid: boolean = false;
  /** Force the calm neutral treatment (idle / stopped / untested). */
  @Prop neutral: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  private isNeutral(): boolean {
    return this.neutral || isNeutralStatusColor(this.dotColor);
  }

  private neutralSurfaceColor(): string {
    // Delay pills sit on a slightly cooler neutral than idle state pills.
    if (this.text === '未测速') {
      return ProxyUiColors.neutralSurfaceAlt(this.darkMode);
    }
    return ProxyUiColors.neutralSurface(this.darkMode);
  }

  /**
   * Solid pills paint the dot color as their fill; the dot and label must
   * flip to a readable ink (near-black on bright dark-mode green / amber,
   * white on darker fills) so contrast stays >= 4.5:1 in both themes.
   */
  private solidForeground(): string {
    return readableForegroundOn(this.dotColor);
  }

  build() {
    Row({ space: 6 }) {
      Circle()
        .width(8)
        .height(8)
        .fill(this.isNeutral() ? ProxyUiColors.neutralDot(this.darkMode)
          : (this.solid ? this.solidForeground() : this.dotColor))
      Text(this.text)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.isNeutral() ? ProxyUiColors.neutralText(this.darkMode)
          : (this.solid ? this.solidForeground() : this.dotColor))
    }
    .padding({ left: 9, right: 9, top: 3, bottom: 3 })
    .borderRadius(8)
    .backgroundColor(this.isNeutral() ? this.neutralSurfaceColor()
      : (this.solid ? this.dotColor : this.dotColor + '1A'))
    .alignItems(VerticalAlign.Center)
    .accessibilityText(this.text)
  }
}

// ---------------------------------------------------------------------------
// Labeled setting row: text on the left, control on the right
// ---------------------------------------------------------------------------

@Component
export struct SettingRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop hintColor: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  build() {
    Column() {
      Text(this.label)
        .fontSize(13)
        .fontColor(ProxyUiColors.text(this.darkMode))
      if (this.hint.length > 0) {
        Text(this.hint)
          .fontSize(11)
          .fontColor(this.hintColor.length > 0 ? this.hintColor
            : ProxyUiColors.textTertiary(this.darkMode))
          .margin({ top: 2 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
  }
}

/** Toggle row: SettingRow + right-aligned switch. */
@Component
export struct ToggleRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop isOn: boolean = false;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onToggle: (on: boolean) => void = () => {};

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(this.darkMode))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: this.isOn })
        .accessibilityText(this.label + (this.isOn ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => {
          // Programmatic prop echoes must never re-fire the host callback.
          if (on === this.isOn) {
            return;
          }
          this.onToggle(on);
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
  }
}

// ---------------------------------------------------------------------------
// Numeric field row (TextInput.Number with a caption)
// ---------------------------------------------------------------------------

/**
 * Numeric input that owns a local draft string.
 *
 * The host's clamped value is echoed back through `fieldValue`, but the field
 * only adopts it while unfocused — so typing `''`, `'1'`, `'12'` never gets
 * rewritten mid-keystroke, and the host is only notified on submit, blur or
 * a short debounce instead of on every key. The host remains the source of
 * truth: an invalid/empty draft snaps back to `fieldValue` on commit.
 */
@Component
export struct NumberFieldRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop @Watch('onFieldValueChanged') fieldValue: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onFieldChange: (value: string) => void = () => {};
  /** Optional focus transition hook (lets hosts pause external re-sync). */
  onEditingChange: (editing: boolean) => void = () => {};

  @State private draftText: string = '';

  private editing: boolean = false;
  private commitTimer: number = -1;
  private disposed: boolean = false;

  aboutToAppear(): void {
    this.draftText = this.fieldValue;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearCommitTimer();
  }

  /** External value changed → adopt it only when the user is not typing. */
  private onFieldValueChanged(): void {
    if (!this.editing) {
      this.draftText = this.fieldValue;
    }
  }

  private clearCommitTimer(): void {
    if (this.commitTimer !== -1) {
      clearTimeout(this.commitTimer);
      this.commitTimer = -1;
    }
  }

  /** Commits the current draft (empty input snaps back to the host value). */
  private commitDraft(): void {
    this.clearCommitTimer();
    if (this.disposed) {
      return;
    }
    const trimmed: string = this.draftText.trim();
    if (trimmed.length === 0) {
      this.draftText = this.fieldValue;
      return;
    }
    this.onFieldChange(trimmed);
  }

  private scheduleCommit(): void {
    this.clearCommitTimer();
    this.commitTimer = setTimeout(() => {
      this.commitTimer = -1;
      this.commitDraft();
    }, NUMBER_FIELD_COMMIT_DEBOUNCE_MS);
  }

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(this.darkMode))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      TextInput({ text: this.draftText, placeholder: '0' })
        .type(InputType.Number)
        .width(88)
        .height(36)
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .backgroundColor(ProxyUiColors.field(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(8)
        .accessibilityText(this.label + '数值输入框')
        .onChange((value: string) => {
          // Empty input is a legal transient draft; commit is deferred.
          this.draftText = value;
          this.scheduleCommit();
        })
        .onSubmit(() => {
          this.commitDraft();
        })
        .onEditChange((isEditing: boolean) => {
          const wasEditing: boolean = this.editing;
          this.editing = isEditing;
          if (wasEditing && !isEditing) {
            this.commitDraft();
          }
          this.onEditingChange(isEditing);
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
  }
}

// ---------------------------------------------------------------------------
// Weight slider row with live normalized percentage
// ---------------------------------------------------------------------------

/**
 * Slider row that keeps a local thumb value while the finger is down and
 * only publishes the settled value on release / click. Re-emitting the host
 * value on every `Moving` frame used to fight the gesture and jitter the
 * thumb; the host draft still updates once per drag.
 */
@Component
export struct WeightSliderRow {
  @Prop label: string = '';
  @Prop @Watch('onWeightValueChanged') weightValue: number = 0;
  @Prop normalizedPct: number = 0;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onWeightChange: (value: number) => void = () => {};

  @State private dragValue: number = 0;

  private dragging: boolean = false;

  aboutToAppear(): void {
    this.dragValue = this.weightValue;
  }

  /** Host value changed → adopt unless the user is actively dragging. */
  private onWeightValueChanged(): void {
    if (!this.dragging) {
      this.dragValue = this.weightValue;
    }
  }

  build() {
    Column() {
      Row() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Text(this.dragValue.toString() + ' → ' + this.normalizedPct.toString() + '%')
          .fontSize(11)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .fontWeight(FontWeight.Medium)
      }
      .width('100%')

      Slider({
        value: this.dragValue,
        min: 0,
        max: 100,
        step: 1,
        style: SliderStyle.OutSet
      })
        .width('100%')
        .trackColor(ProxyUiColors.field(this.darkMode))
        .selectedColor(ProxyUiColors.primary(this.darkMode))
        .blockColor(ProxyUiColors.primary(this.darkMode))
        .constraintSize({ minHeight: MIN_TOUCH_VP })
        .onChange((value: number, mode: SliderChangeMode) => {
          const rounded: number = Math.round(value);
          if (mode === SliderChangeMode.Moving) {
            // Track the finger locally; the host is not spammed per frame.
            this.dragging = true;
            this.dragValue = rounded;
            return;
          }
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            this.dragging = false;
            this.dragValue = rounded;
            this.onWeightChange(rounded);
          }
        })
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
  }
}

// ---------------------------------------------------------------------------
// Buttons
// ---------------------------------------------------------------------------

@Component
export struct PrimaryButton {
  @Prop label: string = '';
  @Prop isEnabled: boolean = true;
  /** Optional destructive styling (e.g. 停止筛选). */
  @Prop danger: boolean = false;
  /** Optional size overrides for taller sheet-level CTAs (defaults 36 / 8). */
  @Prop buttonHeight: number = 36;
  @Prop buttonRadius: number = 8;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onButtonClick: () => void = () => {};

  private resolvedBackgroundColor(): string {
    if (!this.isEnabled) {
      return ProxyUiColors.divider(this.darkMode);
    }
    return this.danger ? ProxyUiColors.danger(this.darkMode)
      : ProxyUiColors.chipSelected(this.darkMode);
  }

  private resolvedForegroundColor(): string {
    if (!this.isEnabled) {
      // Readable muted ink — never white-on-light-gray.
      return ProxyUiColors.textSecondary(this.darkMode);
    }
    if (this.danger) {
      return readableForegroundOn(ProxyUiColors.danger(this.darkMode));
    }
    return '#FFFFFF';
  }

  build() {
    Button(this.label)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.resolvedForegroundColor())
      .backgroundColor(this.resolvedBackgroundColor())
      .borderRadius(this.buttonRadius)
      .height(this.buttonHeight)
      .width('100%')
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

@Component
export struct GhostButton {
  @Prop label: string = '';
  @Prop isEnabled: boolean = true;
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor(ProxyUiColors.primary(this.darkMode))
      .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
      .borderRadius(8)
      .height(32)
      .constraintSize({ minWidth: 44 })
      .padding({ left: 12, right: 12 })
      // Visual height stays compact; the hit target reaches 44vp.
      .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

@Component
export struct DangerGhostButton {
  @Prop label: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor(ProxyUiColors.danger(this.darkMode))
      .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
      .borderRadius(8)
      .height(32)
      .constraintSize({ minWidth: 44 })
      .padding({ left: 12, right: 12 })
      .responseRegion({ x: 0, y: -6, width: '100%', height: 44 })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .onClick(() => this.onButtonClick())
  }
}

// ---------------------------------------------------------------------------
// Error banner
// ---------------------------------------------------------------------------

@Component
export struct ErrorBanner {
  @Prop message: string = '';
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  build() {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .width(20)
        .height(20)
        .borderRadius(10)
        .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
        .textAlign(TextAlign.Center)
      Text(this.message)
        .fontSize(12)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .layoutWeight(1)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding(10)
    .borderRadius(10)
    .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
    .alignItems(VerticalAlign.Center)
  }
}
