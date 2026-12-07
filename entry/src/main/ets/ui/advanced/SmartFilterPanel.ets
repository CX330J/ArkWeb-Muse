/**
 * SmartFilterPanel.ets — plain-language smart node filtering.
 *
 * Radical simplification for normal users:
 *   - Card 1 `智能筛选`: one primary action, compact progress, apply button.
 *   - Card 2 `常用偏好`: only three plain-language controls + save.
 *   - Card 3: a default-collapsed `高级参数` drawer that folds every
 *     router-grade rule (blocked regions, dedupe, multiplier, ISP,
 *     strict-unknown penalty, scoring weights).
 *
 * The screening engine, static filter engine and scoring pipeline are
 * untouched; this file only projects the same @Prop / callback contract
 * with zero subtitles and zero horizontal overflow.
 */

import {
  NodeFilterConfig,
  ScreeningPhase,
  ScreeningProgress,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  screeningPercent,
  normalizeScoreWeightsSum
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  ToggleRow,
  NumberFieldRow,
  PrimaryButton,
  ErrorBanner,
  WeightSliderRow,
  MIN_TOUCH_VP
} from '../proxy/ProxyUiWidgets';

/** Immutable chip definition pairing a value with its label. */
class ChipDef {
  readonly value: string;
  readonly label: string;

  constructor(value: string, label: string) {
    this.value = value;
    this.label = label;
  }
}

/** Blocked-region chip set (OpenWrt BLOCKED_RULE coverage). */
const BLOCKED_REGIONS: Array<string> =
  ['HK', 'MO', 'CN', 'RU', 'IR', 'KP', 'CU', 'SY', 'BY', 'VE', 'MM', 'SD'];

/** Dedupe mode chips (values match the filter engine's canonical keys). */
const DEDUPE_CHIPS: Array<ChipDef> = [
  new ChipDef('name', '按名称'),
  new ChipDef('server_port', '按地址'),
  new ChipDef('exit_ip', '按出口IP')
];

/** ISP allow-list chips (empty value = no ISP filter). */
const ISP_CHIPS: Array<ChipDef> = [
  new ChipDef('', '不限'),
  new ChipDef('电信', '电信'),
  new ChipDef('联通', '联通'),
  new ChipDef('移动', '移动'),
  new ChipDef('CN2', 'CN2')
];

/** Preferred-region presets (plain-language, no region jargon). */
const PREF_US: Array<string> = ['US', 'JP', 'SG'];
const PREF_APAC: Array<string> = ['JP', 'SG', 'US'];
const PREF_NONE: Array<string> = [];

/** Order-sensitive region list equality for preset selection. */
function regionsEqual(a: Array<string>, b: Array<string>): boolean {
  if (a.length !== b.length) {
    return false;
  }
  for (let i = 0; i < a.length; i++) {
    if (a[i] !== b[i]) {
      return false;
    }
  }
  return true;
}

@Component
export struct SmartFilterPanel {
  // ---- data ---------------------------------------------------------------
  @Prop filterConfig: NodeFilterConfig = defaultFilterConfig();
  @Prop progress: ScreeningProgress = defaultProgress();
  @Prop screeningActive: boolean = false;
  @Prop hasPendingResult: boolean = false;
  @Prop lastError: string = '';
  @Prop saving: boolean = false;

  // ---- callbacks ----------------------------------------------------------
  onStartScreening: () => void = () => {};
  onCancelScreening: () => void = () => {};
  onApplyResult: () => void = () => {};
  onConfigChange: (config: NodeFilterConfig) => void = () => {};
  onSave: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State private expertExpanded: boolean = false;
  @State multiplierText: string = '';

  aboutToAppear(): void {
    this.syncFromConfig(this.filterConfig);
  }

  private syncFromConfig(config: NodeFilterConfig): void {
    this.multiplierText = config.maxMultiplier > 0 ? config.maxMultiplier.toString() : '0';
  }

  /**
   * Emits the draft config. Legacy defaults are normalized first: the engine
   * treats an empty ISP string as "no ISP filter" (not the literal `any`) and
   * `server_port` as the address dedupe key (not `host_port`).
   */
  private emitConfig(): void {
    if (this.filterConfig.ispFilter === 'any') {
      this.filterConfig.ispFilter = '';
    }
    if (this.filterConfig.dedupeMode === 'host_port') {
      this.filterConfig.dedupeMode = 'server_port';
    }
    this.onConfigChange(this.filterConfig);
  }

  private isIspSelected(value: string): boolean {
    if (value.length === 0) {
      return this.filterConfig.ispFilter.length === 0 || this.filterConfig.ispFilter === 'any';
    }
    return this.filterConfig.ispFilter === value;
  }

  private isDedupeSelected(value: string): boolean {
    if (value === 'name') {
      return this.filterConfig.dedupeMode === 'name'
        || this.filterConfig.dedupeMode === 'none';
    }
    if (value === 'server_port') {
      return this.filterConfig.dedupeMode === 'server_port'
        || this.filterConfig.dedupeMode === 'host_port';
    }
    return this.filterConfig.dedupeMode === value;
  }

  private toggleBlockedRegion(code: string): void {
    const regions: Array<string> = this.filterConfig.blockedRegions;
    const index: number = regions.indexOf(code);
    if (index >= 0) {
      regions.splice(index, 1);
    } else {
      regions.push(code);
    }
    this.filterConfig.blockedRegions = regions;
    this.emitConfig();
  }

  private isRegionBlocked(code: string): boolean {
    return this.filterConfig.blockedRegions.indexOf(code) >= 0;
  }

  private applyPreferredPreset(order: Array<string>): void {
    const copy: Array<string> = [];
    for (let i = 0; i < order.length; i++) {
      copy.push(order[i]);
    }
    this.filterConfig.preferredRegions = copy;
    this.emitConfig();
  }

  /** Normalized share (0-100) of one weight dimension for the slider row. */
  private normalizedShare(weight: number): number {
    const w: ScoreWeights = this.filterConfig.weights;
    const total: number = w.ai + w.ipure + w.quality + w.ipcece
      + w.social + w.streaming + w.gaming + w.ecommerce + w.email;
    if (total <= 0 || weight <= 0) {
      return 0;
    }
    return Math.round((weight / total) * 100);
  }

  private setWeight(key: string, value: number): void {
    const w: ScoreWeights = this.filterConfig.weights;
    if (key === 'ai') {
      w.ai = value;
    } else if (key === 'ipure') {
      w.ipure = value;
    } else if (key === 'quality') {
      w.quality = value;
    } else if (key === 'ipcece') {
      w.ipcece = value;
    }
    normalizeScoreWeightsSum(w);
    this.filterConfig.weights = w;
    this.emitConfig();
  }

  private weightOf(key: string): number {
    const w: ScoreWeights = this.filterConfig.weights;
    if (key === 'ai') {
      return w.ai;
    }
    if (key === 'ipure') {
      return w.ipure;
    }
    if (key === 'quality') {
      return w.quality;
    }
    if (key === 'ipcece') {
      return w.ipcece;
    }
    return 0;
  }

  @Builder
  runnerCard() {
    Column({ space: 12 }) {
      Text('智能筛选')
        .fontSize(14)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isFilterDark()))

      PrimaryButton({
        label: this.screeningActive ? '停止筛选' : '一键智能筛选',
        onButtonClick: () => {
          if (this.screeningActive) {
            this.onCancelScreening();
          } else {
            // Push the normalized draft first so the pipeline never starts
            // with a legacy `any` ISP filter.
            this.emitConfig();
            this.onStartScreening();
          }
        }
      })

      Text('已筛 ' + this.progress.completed.toString() + ' / '
        + this.progress.total.toString() + ' · 合格 '
        + this.progress.qualifiedCount.toString())
        .fontSize(13)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')

      Progress({
        value: screeningPercent(this.progress.completed, this.progress.total),
        total: 100,
        type: ProgressType.Linear
      })
        .width('100%')
        .height(8)
        .color(ProxyUiColors.primary(isFilterDark()))
        .backgroundColor(ProxyUiColors.field(isFilterDark()))

      if (this.hasPendingResult) {
        Button('应用筛选结果')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isFilterDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isFilterDark()))
          .borderRadius(10)
          .height(44)
          .width('100%')
          .onClick(() => this.onApplyResult())
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  prefChip(label: string, selected: boolean, order: Array<string>) {
    Text(label)
      .fontSize(13)
      .fontWeight(selected ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(selected ? '#FFFFFF' : ProxyUiColors.chipRestText(isFilterDark()))
      .backgroundColor(selected ? ProxyUiColors.chipSelected(isFilterDark())
        : ProxyUiColors.chipRest(isFilterDark()))
      .borderRadius(10)
      .height(40)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .onClick(() => this.applyPreferredPreset(order))
      .accessibilityText('地区偏好 ' + label + (selected ? '，已选中' : '，未选中'))
  }

  @Builder
  preferenceCard() {
    Column({ space: 12 }) {
      Text('常用偏好')
        .fontSize(14)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isFilterDark()))

      ToggleRow({
        label: '过滤无效节点',
        isOn: this.filterConfig.excludeMetadataNodes,
        onToggle: (on: boolean) => {
          this.filterConfig.excludeMetadataNodes = on;
          this.emitConfig();
        }
      })

      Column({ space: 8 }) {
        Text('地区偏好')
          .fontSize(14)
          .fontColor(ProxyUiColors.text(isFilterDark()))

        Row({ space: 8 }) {
          this.prefChip('美区优先',
            regionsEqual(this.filterConfig.preferredRegions, PREF_US), PREF_US)
          this.prefChip('亚太优先',
            regionsEqual(this.filterConfig.preferredRegions, PREF_APAC), PREF_APAC)
          this.prefChip('不限',
            this.filterConfig.preferredRegions.length === 0, PREF_NONE)
        }
        .width('100%')
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start)

      ToggleRow({
        label: '仅原生 / 家宽',
        isOn: this.filterConfig.nativeOnly,
        onToggle: (on: boolean) => {
          this.filterConfig.nativeOnly = on;
          this.emitConfig();
        }
      })

      PrimaryButton({
        label: this.saving ? '保存中…' : '保存偏好',
        isEnabled: !this.saving,
        onButtonClick: () => {
          this.emitConfig();
          this.onSave();
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  regionChip(code: string) {
    Text(code)
      .fontSize(12)
      .fontWeight(this.isRegionBlocked(code) ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.isRegionBlocked(code) ? '#FFFFFF'
        : ProxyUiColors.chipRestText(isFilterDark()))
      .backgroundColor(this.isRegionBlocked(code)
        ? ProxyUiColors.chipSelected(isFilterDark()) : ProxyUiColors.chipRest(isFilterDark()))
      .borderRadius(15)
      .height(30)
      .padding({ left: 10, right: 10 })
      .margin({ right: 6, bottom: 6 })
      .textAlign(TextAlign.Center)
      .onClick(() => this.toggleBlockedRegion(code))
  }

  @Builder
  dedupeChip(label: string, value: string) {
    Text(label)
      .fontSize(13)
      .fontWeight(this.isDedupeSelected(value)
        ? FontWeight.Medium : FontWeight.Normal)
      .fontColor(this.isDedupeSelected(value) ? '#FFFFFF'
        : ProxyUiColors.chipRestText(isFilterDark()))
      .backgroundColor(this.isDedupeSelected(value)
        ? ProxyUiColors.chipSelected(isFilterDark()) : ProxyUiColors.chipRest(isFilterDark()))
      .borderRadius(10)
      .height(38)
      .textAlign(TextAlign.Center)
      .layoutWeight(1)
      .onClick(() => {
        this.filterConfig.dedupeMode = value;
        this.emitConfig();
      })
  }

  @Builder
  weightRow(label: string, key: string) {
    WeightSliderRow({
      label: label,
      weightValue: this.weightOf(key),
      normalizedPct: this.normalizedShare(this.weightOf(key)),
      onWeightChange: (value: number) => this.setWeight(key, value)
    })
  }

  @Builder
  expertCard() {
    Column({ space: 12 }) {
      Row() {
        Text(this.expertExpanded ? '高级参数 ▴' : '高级参数 ▾')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isFilterDark()))
        Blank()
      }
      .width('100%')
      .constraintSize({ minHeight: MIN_TOUCH_VP })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.expertExpanded = !this.expertExpanded;
      })

      if (this.expertExpanded) {
        Divider()
          .color(ProxyUiColors.divider(isFilterDark()))

        Column({ space: 8 }) {
          Text('屏蔽地区')
            .fontSize(14)
            .fontColor(ProxyUiColors.text(isFilterDark()))

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(BLOCKED_REGIONS, (code: string) => {
              this.regionChip(code)
            }, (code: string) => code)
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        Column({ space: 8 }) {
          Text('去重方式')
            .fontSize(14)
            .fontColor(ProxyUiColors.text(isFilterDark()))

          Row({ space: 6 }) {
            ForEach(DEDUPE_CHIPS, (chip: ChipDef) => {
              this.dedupeChip(chip.label, chip.value)
            }, (chip: ChipDef) => chip.value)
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        NumberFieldRow({
          label: '倍率上限',
          fieldValue: this.multiplierText,
          onFieldChange: (value: string) => {
            this.multiplierText = value;
            const parsed: number = Number.parseFloat(value);
            if (!isNaN(parsed) && parsed >= 0) {
              this.filterConfig.maxMultiplier = parsed;
              this.emitConfig();
            }
          }
        })

        Column({ space: 8 }) {
          Text('运营商')
            .fontSize(14)
            .fontColor(ProxyUiColors.text(isFilterDark()))

          Flex({ wrap: FlexWrap.Wrap }) {
            ForEach(ISP_CHIPS, (chip: ChipDef) => {
              FilterChip({
                label: chip.label,
                selected: this.isIspSelected(chip.value),
                onChipClick: () => {
                  this.filterConfig.ispFilter = chip.value;
                  this.emitConfig();
                }
              })
            }, (chip: ChipDef) => chip.value)
          }
          .width('100%')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)

        ToggleRow({
          label: '严格未知扣分',
          isOn: this.filterConfig.requireStrictUnknownNotClean,
          onToggle: (on: boolean) => {
            this.filterConfig.requireStrictUnknownNotClean = on;
            this.emitConfig();
          }
        })

        Divider()
          .color(ProxyUiColors.divider(isFilterDark()))

        Column({ space: 4 }) {
          Text('评分权重')
            .fontSize(14)
            .fontColor(ProxyUiColors.text(isFilterDark()))

          this.weightRow('AI', 'ai')
          this.weightRow('IP纯净度', 'ipure')
          this.weightRow('线路质量', 'quality')
          this.weightRow('风险评分', 'ipcece')
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: 12 }) {
      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      Column({ space: 12 }) {
        this.runnerCard()
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor(ProxyUiColors.card(isFilterDark()))
      .alignItems(HorizontalAlign.Start)

      Column({ space: 12 }) {
        this.preferenceCard()
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor(ProxyUiColors.card(isFilterDark()))
      .alignItems(HorizontalAlign.Start)

      Column({ space: 12 }) {
        this.expertCard()
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor(ProxyUiColors.card(isFilterDark()))
      .alignItems(HorizontalAlign.Start)

      Blank().height(12)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** Default filter config keeps the @Prop initializer type-clean. */
export function defaultFilterConfig(): NodeFilterConfig {
  const weights: ScoreWeights = {
    ai: 40, ipure: 35, quality: 20, ipcece: 5, social: 0,
    streaming: 0, gaming: 0, ecommerce: 0, email: 0
  };
  const config: NodeFilterConfig = {
    excludeMetadataNodes: true,
    allowedProtocols: ['vless', 'trojan', 'vmess', 'ss', 'socks5', 'http'],
    blockedRegions: ['HK', 'MO', 'CN', 'RU', 'IR', 'KP', 'CU', 'SY', 'BY', 'VE', 'MM', 'SD'],
    preferredRegions: ['US', 'JP', 'SG'],
    dedupeMode: 'name',
    maxMultiplier: 0,
    ispFilter: '',
    nativeOnly: false,
    requireStrictUnknownNotClean: true,
    weights: weights,
    minSamples: 6,
    minSuccessRate: 0.65,
    maxEwmaFail: 0.35,
    dwellSeconds: 21600,
    replacePointDelta: 15,
    replaceRatio: 1.25
  };
  return config;
}

/** Default progress keeps the @Prop initializer type-clean. */
export function defaultProgress(): ScreeningProgress {
  const progress: ScreeningProgress = {
    phase: ScreeningPhase.IDLE,
    completed: 0,
    total: 0,
    qualifiedCount: 0,
    message: ''
  };
  return progress;
}

/** Local dark helper. */
export function isFilterDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
