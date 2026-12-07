/**
 * ProxyUiWidgets.ets — small shared building blocks for the proxy/advanced
 * tabs (Gemini-style clean, pragmatic cards; zero glow gimmicks).
 *
 * All widgets read the dark flag via AppStorage `proxyUiDarkMode` so they
 * stay in sync with the shell theme without Worker 7 dependencies.
 */

import { ProxyUiColors, isNeutralStatusColor } from './ProxyUiModels';

/** Minimum touch target per HarmonyOS UX guidance. */
export const MIN_TOUCH_VP: number = 44;

// ---------------------------------------------------------------------------
// Chip
// ---------------------------------------------------------------------------

@Component
export struct FilterChip {
  @Prop label: string = '';
  @Prop selected: boolean = false;
  onChipClick: () => void = () => {};

  build() {
    Text(this.label)
      .fontSize(12)
      .fontWeight(this.selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.selected ? ProxyUiColors.chipSelectedText(isProxyUiDarkLocal())
        : ProxyUiColors.chipRestText(isProxyUiDarkLocal()))
      .backgroundColor(this.selected ? ProxyUiColors.chipSelected(isProxyUiDarkLocal())
        : ProxyUiColors.chipRest(isProxyUiDarkLocal()))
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
 * `barHeight` is the total track height; each segment is `barHeight - 6`
 * (3vp track inset). The active segment is either the blue accent or, with
 * `neutralActive`, a subtle elevated surface (for neutral tab switchers).
 */
@Component
export struct SegmentedBar {
  @Prop options: Array<SegmentOption> = [];
  @Prop selectedValue: string = '';
  @Prop barHeight: number = 36;
  @Prop segmentFontSize: number = 12;
  @Prop neutralActive: boolean = false;
  onSelect: (value: string) => void = (value: string): void => {
  };

  private segmentHeight(): number {
    return this.barHeight - 6;
  }

  private trackColor(): string {
    return isProxyUiDarkLocal() ? '#111317' : '#ECEEF2';
  }

  private activeBackground(): string {
    if (this.neutralActive) {
      return isProxyUiDarkLocal() ? '#272D38' : '#FFFFFF';
    }
    return ProxyUiColors.chipSelected(isProxyUiDarkLocal());
  }

  private activeTextColor(): string {
    if (this.neutralActive) {
      return ProxyUiColors.text(isProxyUiDarkLocal());
    }
    return '#FFFFFF';
  }

  build() {
    Row({ space: 2 }) {
      ForEach(this.options, (option: SegmentOption) => {
        Text(option.label)
          .fontSize(this.segmentFontSize)
          .fontWeight(this.selectedValue === option.value
            ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(this.selectedValue === option.value ? this.activeTextColor()
            : ProxyUiColors.textSecondary(isProxyUiDarkLocal()))
          .backgroundColor(this.selectedValue === option.value
            ? this.activeBackground() : Color.Transparent)
          .borderRadius(8)
          .height(this.segmentHeight())
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .textAlign(TextAlign.Center)
          .accessibilityText(option.label
            + (this.selectedValue === option.value ? '，已选中' : '，未选中'))
          .onClick(() => this.onSelect(option.value))
      }, (option: SegmentOption) => option.value
        + (this.selectedValue === option.value ? '_on' : '_off'))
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

  private isNeutral(): boolean {
    return this.neutral || isNeutralStatusColor(this.dotColor);
  }

  private neutralSurfaceColor(): string {
    // Delay pills sit on a slightly cooler neutral than idle state pills.
    if (this.text === '未测速') {
      return ProxyUiColors.neutralSurfaceAlt(isProxyUiDarkLocal());
    }
    return ProxyUiColors.neutralSurface(isProxyUiDarkLocal());
  }

  build() {
    Row({ space: 6 }) {
      Circle()
        .width(8)
        .height(8)
        .fill(this.isNeutral() ? ProxyUiColors.neutralDot(isProxyUiDarkLocal()) : this.dotColor)
      Text(this.text)
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.isNeutral() ? ProxyUiColors.neutralText(isProxyUiDarkLocal())
          : (this.solid ? '#FFFFFF' : this.dotColor))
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

  build() {
    Column() {
      Text(this.label)
        .fontSize(13)
        .fontColor(ProxyUiColors.text(isProxyUiDarkLocal()))
      if (this.hint.length > 0) {
        Text(this.hint)
          .fontSize(11)
          .fontColor(this.hintColor.length > 0 ? this.hintColor
            : ProxyUiColors.textTertiary(isProxyUiDarkLocal()))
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
  onToggle: (on: boolean) => void = () => {};

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(isProxyUiDarkLocal()))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isProxyUiDarkLocal()))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      Toggle({ type: ToggleType.Switch, isOn: this.isOn })
        .accessibilityText(this.label + (this.isOn ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => this.onToggle(on))
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
  }
}

// ---------------------------------------------------------------------------
// Numeric field row (TextInput.Number with a caption)
// ---------------------------------------------------------------------------

@Component
export struct NumberFieldRow {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop fieldValue: string = '';
  onFieldChange: (value: string) => void = () => {};

  build() {
    Row() {
      Column() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(isProxyUiDarkLocal()))
        if (this.hint.length > 0) {
          Text(this.hint)
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isProxyUiDarkLocal()))
            .margin({ top: 2 })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      TextInput({ text: this.fieldValue, placeholder: '0' })
        .type(InputType.Number)
        .width(88)
        .height(36)
        .fontSize(13)
        .textAlign(TextAlign.Center)
        .backgroundColor(ProxyUiColors.field(isProxyUiDarkLocal()))
        .fontColor(ProxyUiColors.text(isProxyUiDarkLocal()))
        .borderRadius(8)
        .onChange((value: string) => this.onFieldChange(value))
    }
    .width('100%')
    .padding({ top: 4, bottom: 4 })
    .constraintSize({ minHeight: 40 })
  }
}

// ---------------------------------------------------------------------------
// Weight slider row with live normalized percentage
// ---------------------------------------------------------------------------

@Component
export struct WeightSliderRow {
  @Prop label: string = '';
  @Prop weightValue: number = 0;
  @Prop normalizedPct: number = 0;
  onWeightChange: (value: number) => void = () => {};

  build() {
    Column() {
      Row() {
        Text(this.label)
          .fontSize(13)
          .fontColor(ProxyUiColors.text(isProxyUiDarkLocal()))
          .layoutWeight(1)
        Text(this.weightValue.toString() + ' → ' + this.normalizedPct.toString() + '%')
          .fontSize(11)
          .fontColor(ProxyUiColors.primary(isProxyUiDarkLocal()))
          .fontWeight(FontWeight.Medium)
      }
      .width('100%')

      Slider({
        value: this.weightValue,
        min: 0,
        max: 100,
        step: 1,
        style: SliderStyle.OutSet
      })
        .width('100%')
        .trackColor(ProxyUiColors.field(isProxyUiDarkLocal()))
        .selectedColor(ProxyUiColors.primary(isProxyUiDarkLocal()))
        .blockColor(ProxyUiColors.primary(isProxyUiDarkLocal()))
        .constraintSize({ minHeight: MIN_TOUCH_VP })
        .onChange((value: number, mode: SliderChangeMode) => {
          if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
            this.onWeightChange(Math.round(value));
          } else if (mode === SliderChangeMode.Moving) {
            this.onWeightChange(Math.round(value));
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
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor('#FFFFFF')
      .backgroundColor(this.isEnabled ? ProxyUiColors.chipSelected(isProxyUiDarkLocal())
        : ProxyUiColors.divider(isProxyUiDarkLocal()))
      .borderRadius(8)
      .height(36)
      .width('100%')
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

@Component
export struct GhostButton {
  @Prop label: string = '';
  @Prop isEnabled: boolean = true;
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor(ProxyUiColors.primary(isProxyUiDarkLocal()))
      .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDarkLocal()))
      .borderRadius(8)
      .height(32)
      .constraintSize({ minWidth: 32 })
      .padding({ left: 12, right: 12 })
      .enabled(this.isEnabled)
      .accessibilityText(this.label + (this.isEnabled ? '' : '，不可用'))
      .onClick(() => this.onButtonClick())
  }
}

@Component
export struct DangerGhostButton {
  @Prop label: string = '';
  onButtonClick: () => void = () => {};

  build() {
    Button(this.label)
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor(ProxyUiColors.danger(isProxyUiDarkLocal()))
      .backgroundColor(ProxyUiColors.dangerSoft(isProxyUiDarkLocal()))
      .borderRadius(8)
      .height(32)
      .constraintSize({ minWidth: 32 })
      .padding({ left: 12, right: 12 })
      .onClick(() => this.onButtonClick())
  }
}

// ---------------------------------------------------------------------------
// Error banner
// ---------------------------------------------------------------------------

@Component
export struct ErrorBanner {
  @Prop message: string = '';

  build() {
    Row({ space: 8 }) {
      Text('!')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.danger(isProxyUiDarkLocal()))
        .width(20)
        .height(20)
        .borderRadius(10)
        .backgroundColor(ProxyUiColors.dangerSoft(isProxyUiDarkLocal()))
        .textAlign(TextAlign.Center)
      Text(this.message)
        .fontSize(12)
        .fontColor(ProxyUiColors.danger(isProxyUiDarkLocal()))
        .layoutWeight(1)
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
    .width('100%')
    .padding(10)
    .borderRadius(10)
    .backgroundColor(ProxyUiColors.dangerSoft(isProxyUiDarkLocal()))
    .alignItems(VerticalAlign.Center)
  }
}

// ---------------------------------------------------------------------------
// Dark helper local re-export (keeps this file dependency-light)
// ---------------------------------------------------------------------------

export function isProxyUiDarkLocal(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
