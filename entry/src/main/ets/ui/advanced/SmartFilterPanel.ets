/**
 * SmartFilterPanel.ets — OpenWrt Smart Node Filtering & Purity Scoring
 * Studio (Tab 3 right).
 *
 * Ports `_refs/analysis-openwrt.md` §3 + §4.6 "Filter"/"Scoring" control set:
 *   - Live smart screening runner (network → screen → planning → verify →
 *     evaluated) with progress, qualified count, and apply button.
 *   - Static filter rules: metadata-node exclusion, blocked-region chips
 *     (HK/MO/CN/RU/IR/KP/CU/SY/BY/VE/MM/SD), preferred-region presets,
 *     dedupe mode, and the OpenWrt-gap NEW features (multiplier ceiling,
 *     ISP allow-list, native/residential tag).
 *   - Scoring & anti-flap: 9-weight sliders normalized live to 100%, strict
 *     `unknown ≠ clean`, min samples, dwell, +15 / ×1.25 hysteresis.
 */

import {
  NodeFilterConfig,
  ScreeningPhase,
  ScreeningProgress,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  screeningPhaseLabel,
  screeningPercent,
  normalizeScoreWeightsSum
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  ToggleRow,
  NumberFieldRow,
  PrimaryButton,
  GhostButton,
  ErrorBanner,
  WeightSliderRow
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

/** Dedupe mode chips. */
const DEDUPE_CHIPS: Array<ChipDef> = [
  new ChipDef('name', '按名称'),
  new ChipDef('host_port', '按主机端口'),
  new ChipDef('exit_ip', '按出口IP')
];

/** ISP allow-list chips (OpenWrt gap feature: parse from node name text). */
const ISP_CHIPS: Array<ChipDef> = [
  new ChipDef('any', '不限'),
  new ChipDef('电信', '电信'),
  new ChipDef('联通', '联通'),
  new ChipDef('移动', '移动'),
  new ChipDef('CN2', 'CN2')
];

/** Preferred-region presets (§3.8.2 documented order ambiguity resolved
 * deliberately: US-first and latency-near-first both offered). */
const PRESET_US_FIRST: string = '美国优先 US→JP→SG';
const PRESET_NEAR_FIRST: string = '低延迟近邻 JP→SG→US';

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
  @State scoringExpanded: boolean = true;
  @State multiplierText: string = '';
  @State minSamplesText: string = '';
  @State dwellText: string = '';
  @State replaceDeltaText: string = '';
  @State replaceRatioText: string = '';
  @State preferredOrderText: string = '';

  aboutToAppear(): void {
    this.syncFromConfig(this.filterConfig);
  }

  private syncFromConfig(config: NodeFilterConfig): void {
    this.multiplierText = config.maxMultiplier > 0 ? config.maxMultiplier.toString() : '0';
    this.minSamplesText = config.minSamples.toString();
    this.dwellText = config.dwellSeconds.toString();
    this.replaceDeltaText = config.replacePointDelta.toString();
    this.replaceRatioText = formatRatio(config.replaceRatio);
    this.preferredOrderText = joinRegions(config.preferredRegions);
  }

  private emitConfig(): void {
    this.onConfigChange(this.filterConfig);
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

  private setPreferredOrder(codes: Array<string>): void {
    this.filterConfig.preferredRegions = codes;
    this.preferredOrderText = joinRegions(codes);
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
    } else if (key === 'social') {
      w.social = value;
    } else if (key === 'streaming') {
      w.streaming = value;
    } else if (key === 'gaming') {
      w.gaming = value;
    } else if (key === 'ecommerce') {
      w.ecommerce = value;
    } else if (key === 'email') {
      w.email = value;
    }
    normalizeScoreWeightsSum(w);
    this.filterConfig.weights = w;
    this.emitConfig();
  }

  @Builder
  runnerCard() {
    Column({ space: 12 }) {
      Text('智能筛选运行器')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isFilterDark()))

      Text('流程：网络探测 → 节点筛查（连通性 + Muse + IPure/IPCECE）→ 冻结候选 → 复验 → 完成')
        .fontSize(11)
        .fontColor(ProxyUiColors.textTertiary(isFilterDark()))
        .lineHeight(16)

      PrimaryButton({
        label: this.screeningActive ? '取消筛选' : '开始智能筛选',
        onButtonClick: () => {
          if (this.screeningActive) {
            this.onCancelScreening();
          } else {
            this.onStartScreening();
          }
        }
      })

      // Live progress
      Row({ space: 8 }) {
        Text(screeningPhaseLabel(this.progress.phase))
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isFilterDark()))
        Blank()
        Text(this.progress.completed.toString() + ' / ' + this.progress.total.toString())
          .fontSize(13)
          .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
      }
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

      Row({ space: 8 }) {
        Text('合格节点数: ' + this.progress.qualifiedCount.toString())
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.success(isFilterDark()))
        Blank()
        if (this.progress.message.length > 0) {
          Text(this.progress.message)
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isFilterDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .width('100%')

      if (this.screeningActive) {
        Row({ space: 10 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color(ProxyUiColors.primary(isFilterDark()))
          Text('筛选进行中，可随时取消；结果将在完成后可应用。')
            .fontSize(12)
            .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
        }
        .width('100%')
      }

      if (this.hasPendingResult) {
        GhostButton({
          label: '应用筛选结果',
          onButtonClick: () => this.onApplyResult()
        })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** Equal-width preset button so both presets fit inside the card. */
  @Builder
  presetButton(label: string, order: Array<string>) {
    Button(label)
      .fontSize(13)
      .fontWeight(FontWeight.Medium)
      .fontColor(ProxyUiColors.primary(isFilterDark()))
      .backgroundColor(ProxyUiColors.primarySoft(isFilterDark()))
      .borderRadius(10)
      .height(40)
      .layoutWeight(1)
      .padding({ left: 10, right: 10 })
      .onClick(() => {
        this.setPreferredOrder(order);
      })
      .accessibilityText('优先地区预设 ' + label)
  }

  @Builder
  staticRulesCard() {
    Column({ space: 12 }) {
      Text('静态筛选规则')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isFilterDark()))

      ToggleRow({
        label: '剔除流量/到期/官网/交流群等无效节点',
        hint: 'OpenWrt METADATA 正则：剩余流量 / 套餐到期 / 官网 / 交流群 …',
        isOn: this.filterConfig.excludeMetadataNodes,
        onToggle: (on: boolean) => {
          this.filterConfig.excludeMetadataNodes = on;
          this.emitConfig();
        }
      })

      Text('屏蔽地区（OpenWrt BLOCKED 名单）')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(BLOCKED_REGIONS, (code: string) => {
          FilterChip({
            label: code,
            selected: this.filterConfig.blockedRegions.indexOf(code) >= 0,
            onChipClick: () => this.toggleBlockedRegion(code)
          })
        }, (code: string) => code)
      }
      .width('100%')

      Text('优先地区顺序')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
      Text(this.preferredOrderText.length > 0 ? this.preferredOrderText : '未设置')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.primary(isFilterDark()))
      Row({ space: 8 }) {
        this.presetButton('美区优先 US→JP', ['US', 'JP', 'SG'])
        this.presetButton('亚太近邻 JP→SG', ['JP', 'SG', 'US'])
      }
      .width('100%')

      Text('去重方式')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
      Row({ space: 6 }) {
        ForEach(DEDUPE_CHIPS, (chip: ChipDef) => {
          FilterChip({
            label: chip.label,
            selected: this.filterConfig.dedupeMode === chip.value,
            onChipClick: () => {
              this.filterConfig.dedupeMode = chip.value;
              this.emitConfig();
            }
          })
        }, (chip: ChipDef) => chip.value)
      }
      .width('100%')

      Divider()
        .color(ProxyUiColors.divider(isFilterDark()))

      Text('名称标签加成筛选（OpenWrt 新增能力）')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))

      NumberFieldRow({
        label: '倍率上限',
        hint: '0 = 不限；如 1.0 只保留 ≤1.0x 倍率节点（解析 -N倍 名称标签）',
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

      Text('运营商偏好（解析节点名称中的 ISP 标签）')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isFilterDark()))
      Scroll() {
        Row({ space: 6 }) {
          ForEach(ISP_CHIPS, (chip: ChipDef) => {
            FilterChip({
              label: chip.label,
              selected: this.filterConfig.ispFilter === chip.value,
              onChipClick: () => {
                this.filterConfig.ispFilter = chip.value;
                this.emitConfig();
              }
            })
          }, (chip: ChipDef) => chip.value)
        }
      }
      .scrollable(ScrollDirection.Horizontal)
      .scrollBar(BarState.Off)
      .width('100%')

      ToggleRow({
        label: '仅保留家宽/原生标签',
        hint: '要求节点名称含 家宽/原生 标签或实测住宅类型',
        isOn: this.filterConfig.nativeOnly,
        onToggle: (on: boolean) => {
          this.filterConfig.nativeOnly = on;
          this.emitConfig();
        }
      })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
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
  scoringCard() {
    Column({ space: 12 }) {
      Row() {
        Text('综合评分与防抖动')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(isFilterDark()))
          .layoutWeight(1)
        Text(this.scoringExpanded ? '收起 ▲' : '展开 ▼')
          .fontSize(12)
          .fontColor(ProxyUiColors.primary(isFilterDark()))
          .padding({ left: 12, right: 4, top: 8, bottom: 8 })
          .onClick(() => {
            this.scoringExpanded = !this.scoringExpanded;
          })
      }
      .width('100%')

      if (this.scoringExpanded) {
        Text('四维权重（其余五维 AI 场景权重固定 0，保存时自动归一化到 100%）')
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isFilterDark()))

        this.weightRow('AI 权重', 'ai')
        this.weightRow('IPure 纯净度', 'ipure')
        this.weightRow('链路质量', 'quality')
        this.weightRow('IPCECE', 'ipcece')

        Divider()
          .color(ProxyUiColors.divider(isFilterDark()))

        ToggleRow({
          label: '严格模式：未知 IP 不视为纯净 (Unknown ≠ Clean)',
          hint: '未知来源按 30 分惩罚，与 OpenWrt `purity or 30` 对齐',
          isOn: this.filterConfig.requireStrictUnknownNotClean,
          onToggle: (on: boolean) => {
            this.filterConfig.requireStrictUnknownNotClean = on;
            this.emitConfig();
          }
        })

        Divider()
          .color(ProxyUiColors.divider(isFilterDark()))

        NumberFieldRow({
          label: '最少样本数',
          hint: '低于该样本数不参与排名（默认 6）',
          fieldValue: this.minSamplesText,
          onFieldChange: (value: string) => {
            this.minSamplesText = value;
            const parsed: number = Number.parseInt(value, 10);
            if (!isNaN(parsed) && parsed >= 0) {
              this.filterConfig.minSamples = parsed;
              this.emitConfig();
            }
          }
        })

        NumberFieldRow({
          label: '最低驻留时长 (秒)',
          hint: '节点入选后最短驻留，防抖动（默认 21600 = 6 小时）',
          fieldValue: this.dwellText,
          onFieldChange: (value: string) => {
            this.dwellText = value;
            const parsed: number = Number.parseInt(value, 10);
            if (!isNaN(parsed) && parsed >= 0) {
              this.filterConfig.dwellSeconds = parsed;
              this.emitConfig();
            }
          }
        })

        NumberFieldRow({
          label: '替换需领先分数',
          hint: '与倍率同时满足才允许替换（默认 +15）',
          fieldValue: this.replaceDeltaText,
          onFieldChange: (value: string) => {
            this.replaceDeltaText = value;
            const parsed: number = Number.parseInt(value, 10);
            if (!isNaN(parsed) && parsed >= 0) {
              this.filterConfig.replacePointDelta = parsed;
              this.emitConfig();
            }
          }
        })

        NumberFieldRow({
          label: '替换倍率 (×)',
          hint: '与分数差同时满足才允许替换（默认 1.25×）',
          fieldValue: this.replaceRatioText,
          onFieldChange: (value: string) => {
            this.replaceRatioText = value;
            const parsed: number = Number.parseFloat(value);
            if (!isNaN(parsed) && parsed >= 1) {
              this.filterConfig.replaceRatio = parsed;
              this.emitConfig();
            }
          }
        })

        Text('防抖动规则：替换要求 新分数 ≥ 旧分数 + 15 且 ≥ 旧分数 × 1.25（驻留期内禁止替换）')
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isFilterDark()))
          .lineHeight(16)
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
        this.staticRulesCard()
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor(ProxyUiColors.card(isFilterDark()))
      .alignItems(HorizontalAlign.Start)

      Column({ space: 12 }) {
        this.scoringCard()
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor(ProxyUiColors.card(isFilterDark()))
      .alignItems(HorizontalAlign.Start)

      PrimaryButton({
        label: this.saving ? '保存中…' : '保存筛选策略',
        isEnabled: !this.saving,
        onButtonClick: () => this.onSave()
      })

      Blank().height(12)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}

/** Formats a ratio as `1.25` style text. */
function formatRatio(ratio: number): string {
  const fixed: string = ratio.toFixed(2);
  if (fixed.indexOf('.') >= 0) {
    let end: number = fixed.length;
    while (end > 0 && fixed.charAt(end - 1) === '0') {
      end--;
    }
    if (end > 0 && fixed.charAt(end - 1) === '.') {
      end--;
    }
    return fixed.substring(0, end);
  }
  return fixed;
}

/** Joins region codes as US→JP→SG. */
function joinRegions(codes: Array<string>): string {
  let result: string = '';
  for (let i = 0; i < codes.length; i++) {
    if (i > 0) {
      result = result + '→';
    }
    result = result + codes[i];
  }
  return result;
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
    ispFilter: 'any',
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
