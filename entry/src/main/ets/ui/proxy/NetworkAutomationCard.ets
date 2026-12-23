/**
 * NetworkAutomationCard.ets — Wi-Fi SSID & cellular network automation card
 * for Tab 2.
 *
 * Collapsed: one horizontal row — `网络切换` title, a live pill
 * (`Wi-Fi → 链式` / `蜂窝 → 链式` / `已关闭` / `已手动覆盖`), the guarded
 * master toggle and a `规则` chevron. No second header row, no wasted
 * vertical margin. Expanded: base transport rules (cellular / Wi-Fi / offline), each
 * with a compact single-row 4-option segmented bar (保持 / 直连 / 标准 / 链式);
 * Wi-Fi rules with one-tap "+ 添加当前 Wi-Fi" (exact match → 关闭代理), a
 * compact custom-rule form and a 1-line rule list; bottom manual-override
 * switch + run-once button.
 *
 * Deliberately subtitle-free: crisp titles and live status values only.
 */

import {
  PROXY_UI_DARK_KEY,
  UiDisplayedAutomationVerdict,
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiSsidMatchMode,
  UiWifiSsidRule,
  ProxyUiColors,
  isProxyUiDark,
  resolveDisplayedAutomationVerdict,
  readableForegroundOn
} from './ProxyUiModels';
import {
  DropdownIndicator,
  SegmentedBar,
  SegmentOption,
  ToggleRow,
  PrimaryButton,
  TOGGLE_VISUAL_HEIGHT,
  touchBandHeight,
  touchBandOffsetY
} from './ProxyUiWidgets';
import {
  DROPDOWN_ANIM_MS, dropdownCurve, dropdownExpandTransition,
  SPACE_XS,
  SPACE_SM,
  SPACE_MD,
  CARD_RADIUS,
  CARD_BORDER,
  CARD_PADDING,
  CONTROL_RADIUS,
  FIELD_HEIGHT,
  FIELD_PLACEHOLDER,
  SEGMENT_BAR_HEIGHT,
  SEGMENT_LABEL,
  TITLE_SECTION,
  TITLE_ROW,
  BODY,
  BUTTON_PRIMARY,
  BUTTON_COMPACT,
  CAPTION,
  BADGE,
  FONT_ICON,
  BUTTON_PRIMARY_HEIGHT,
  BUTTON_PRIMARY_RADIUS,
  BUTTON_COMPACT_HEIGHT,
  BUTTON_COMPACT_RADIUS,
  PRIMARY_INSETS,
  COMPACT_INSETS,
  WEIGHT_REGULAR,
  WEIGHT_MEDIUM,
  WEIGHT_SEMI
} from '../theme/DesignTokens';
import { animateAt120Hz } from '../../core/performance/FrameRateHelper';

/** The four automation actions as compact single-row segments. */
const ACTION_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('keep', '保持'),
  new SegmentOption('disable_proxy', '直连'),
  new SegmentOption('enable_standard', '标准'),
  new SegmentOption('enable_chained', '链式')
];

/** The four SSID match modes as compact single-row segments. */
const MATCH_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('exact', '精确'),
  new SegmentOption('prefix', '前缀'),
  new SegmentOption('contains', '包含'),
  new SegmentOption('wildcard', '通配符')
];

/** Crisp, everyday action labels for chips and badges. */
function autoActionLabel(action: UiNetworkAutoAction): string {
  if (action === 'disable_proxy') {
    return '关闭代理';
  }
  if (action === 'enable_standard') {
    return '标准代理';
  }
  if (action === 'enable_chained') {
    return '链式代理';
  }
  return '保持';
}

/** Maps a segment value back to the typed action union. */
function toAutoAction(value: string): UiNetworkAutoAction {
  if (value === 'disable_proxy') {
    return 'disable_proxy';
  }
  if (value === 'enable_standard') {
    return 'enable_standard';
  }
  if (value === 'enable_chained') {
    return 'enable_chained';
  }
  return 'keep';
}

/** Maps a segment value back to the typed SSID match mode union. */
function toMatchMode(value: string): UiSsidMatchMode {
  if (value === 'prefix') {
    return 'prefix';
  }
  if (value === 'contains') {
    return 'contains';
  }
  if (value === 'wildcard') {
    return 'wildcard';
  }
  return 'exact';
}

@Component
export struct NetworkAutomationCard {
  // ---- data ---------------------------------------------------------------
  @Prop state: UiNetworkAutomationState = defaultAutomationState();
  @Prop currentEnv: UiNetworkEnv = defaultNetworkEnv();
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- callbacks (host wires these to the automation engine) --------------
  onMasterToggle: (enabled: boolean) => void = () => {};
  onBaseActionChange: (transport: string, action: UiNetworkAutoAction) => void = () => {};
  onSaveSsidRule: (rule: UiWifiSsidRule) => Promise<boolean> = (): Promise<boolean> => Promise.resolve(true);
  onDeleteSsidRule: (ruleId: string) => void = () => {};
  onToggleSsidRule: (ruleId: string, enabled: boolean) => void = () => {};
  onManualOverrideToggle: (enabled: boolean) => void = () => {};
  onRunOnceNow: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State expanded: boolean = false;
  @State private rulesExpanded: boolean = false;
  @State formVisible: boolean = false;
  @State editingRuleId: string = '';
  @State formPattern: string = '';
  @State formMatchMode: UiSsidMatchMode = 'exact';
  @State formAction: UiNetworkAutoAction = 'disable_proxy';
  @State formNote: string = '';
  @State formError: string = '';
  /** True while an async rule save is in flight (keeps the form open). */
  @State private formSaving: boolean = false;

  /** True after unmount — animation callbacks must not mutate state. */
  private disposed: boolean = false;
  private lifecycleEpoch: number = 0;

  private animationEpoch: number = 0;

  private animateState(durationMs: number, update: () => void): void {
    if (this.disposed) { return; }
    const epoch: number = this.lifecycleEpoch;
    const animation: number = ++this.animationEpoch;
    animateAt120Hz(this.getUIContext(), durationMs,
      dropdownCurve(), (): void => {
        if (!this.disposed && epoch === this.lifecycleEpoch && animation === this.animationEpoch) {
          update();
        }
      });
  }

  aboutToAppear(): void {
    this.disposed = false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.lifecycleEpoch++;
  }

  /**
   * Action chip ink. Every value clears AA (>= 4.5:1) on the resting chip
   * surface in BOTH modes — the shared `primary`/`warn`/`danger` tokens are
   * tuned for solid fills and were only 3.96 / 4.40 / 4.23:1 on `chipRest`.
   */
  private actionColorFor(action: UiNetworkAutoAction, dark: boolean): string {
    if (action === 'disable_proxy') {
      return ProxyUiColors.chipRestText(dark);
    }
    if (action === 'enable_standard') {
      return dark ? '#93C5FD' : '#0A59F7';
    }
    if (action === 'enable_chained') {
      return ProxyUiColors.warn(dark);
    }
    return ProxyUiColors.textTertiary(dark);
  }

  /** AA-safe success ink for the live pill (light `success` is 4.49:1). */
  private pillInkColor(): string {
    return ProxyUiColors.success(this.darkMode);
  }

  private isOnWifi(): boolean {
    return this.currentEnv.transport === 'wifi' && this.currentEnv.ssid.length > 0;
  }

  /**
   * True while a manual proxy action (enable / disable / mode switch) on this
   * network suppresses the rule engine's verdict. The header pill and the
   * expanded status line both spell this out so a paused rule never looks
   * like a bug; 立即执行一次 clears the override and re-applies the rule.
   */
  private isManualOverrideSuppressed(): boolean {
    return this.displayedVerdict().manualOverride;
  }

  /** Single authoritative source for pill text/surface/ink. */
  private displayedVerdict(): UiDisplayedAutomationVerdict {
    return resolveDisplayedAutomationVerdict(this.state, this.currentEnv);
  }

  /** Short transport word for the one-row collapsed pill. */
  private compactTransportLabel(): string {
    if (this.currentEnv.transport === 'wifi') {
      return 'Wi-Fi';
    }
    if (this.currentEnv.transport === 'cellular') {
      return '蜂窝';
    }
    if (this.currentEnv.transport === 'ethernet') {
      return '以太网';
    }
    if (this.currentEnv.transport === 'offline') {
      return '离线';
    }
    return '网络';
  }

  /** Short action word for the one-row collapsed pill. */
  private compactActionLabel(action: UiNetworkAutoAction): string {
    if (action === 'disable_proxy') {
      return '直连';
    }
    if (action === 'enable_standard') {
      return '标准';
    }
    if (action === 'enable_chained') {
      return '链式';
    }
    return '保持';
  }

  /**
   * Collapsed summary, e.g. `Wi-Fi → 链式`, `蜂窝 → 链式` or `已关闭`.
   * Automation OFF wins over every env/action detail: nothing will switch.
   * A live manual override replaces the action summary with `已手动覆盖`,
   * because the rule's own target is intentionally NOT being applied.
   */
  private compactPillText(): string {
    if (!this.state.enabled) {
      return '已关闭';
    }
    const verdict: UiDisplayedAutomationVerdict = this.displayedVerdict();
    if (verdict.manualOverride) {
      return '已手动覆盖';
    }
    return this.compactTransportLabel() + ' → ' + this.compactActionLabel(verdict.action);
  }

  /** AA-safe warn ink for the manual-override pill (`warn` on `warnSoft`). */
  private overridePillInkColor(): string {
    return ProxyUiColors.warn(this.darkMode);
  }

  /** Pill ink: override warn, hold neutral, live success, offline secondary. */
  private pillTextColor(verdict: UiDisplayedAutomationVerdict): string {
    if (!this.state.enabled) {
      return ProxyUiColors.textTertiary(this.darkMode);
    }
    if (verdict.manualOverride) {
      return this.overridePillInkColor();
    }
    if (verdict.holdDirect) {
      return ProxyUiColors.textSecondary(this.darkMode);
    }
    return this.currentEnv.online ? this.pillInkColor()
      : ProxyUiColors.textSecondary(this.darkMode);
  }

  /** Pill surface: warn while overridden, neutral while holding, else status. */
  private pillSurfaceColor(): string {
    const verdict: UiDisplayedAutomationVerdict = this.displayedVerdict();
    if (verdict.manualOverride) {
      return ProxyUiColors.warnSoft(this.darkMode);
    }
    if (verdict.holdDirect) {
      return ProxyUiColors.chipRest(this.darkMode);
    }
    return this.state.enabled && this.currentEnv.online
      ? ProxyUiColors.successSoft(this.darkMode) : ProxyUiColors.chipRest(this.darkMode);
  }

  private beginAddRule(): void {
    if (this.disposed) {
      return;
    }
    if (this.editingRuleId !== '') {
      this.editingRuleId = '';
    }
    const nextPattern: string = this.currentEnv.transport === 'wifi' ? this.currentEnv.ssid : '';
    if (this.formPattern !== nextPattern) {
      this.formPattern = nextPattern;
    }
    if (this.formMatchMode !== 'exact') {
      this.formMatchMode = 'exact';
    }
    if (this.formAction !== 'disable_proxy') {
      this.formAction = 'disable_proxy';
    }
    if (this.formNote !== '') {
      this.formNote = '';
    }
    if (this.formError !== '') {
      this.formError = '';
    }
    this.animateState(DROPDOWN_ANIM_MS, (): void => {
        if (this.disposed) {
          return;
        }
        if (!this.formVisible) {
          this.formVisible = true;
        }
        if (!this.expanded) {
          this.expanded = true;
        }
      });
  }

  private beginEditRule(rule: UiWifiSsidRule): void {
    if (this.disposed) {
      return;
    }
    if (this.editingRuleId !== rule.id) {
      this.editingRuleId = rule.id;
    }
    if (this.formPattern !== rule.pattern) {
      this.formPattern = rule.pattern;
    }
    if (this.formMatchMode !== rule.matchMode) {
      this.formMatchMode = rule.matchMode;
    }
    if (this.formAction !== rule.action) {
      this.formAction = rule.action;
    }
    if (this.formNote !== rule.note) {
      this.formNote = rule.note;
    }
    if (this.formError !== '') {
      this.formError = '';
    }
    this.animateState(DROPDOWN_ANIM_MS, (): void => {
        if (this.disposed) {
          return;
        }
        if (!this.formVisible) {
          this.formVisible = true;
        }
        if (!this.expanded) {
          this.expanded = true;
        }
      });
  }

  /**
   * One-tap "add current Wi-Fi": exact-match the live SSID and route it to
   * 关闭代理. Reuses an existing exact rule id so repeated taps are idempotent.
   */
  private async addCurrentWifiRule(): Promise<void> {
    if (this.disposed) { return; }
    const ssid: string = this.currentEnv.ssid.trim();
    if (ssid.length === 0) {
      this.beginAddRule();
      return;
    }
    let existing: UiWifiSsidRule | null = null;
    for (let i = 0; i < this.state.ssidRules.length; i++) {
      const rule: UiWifiSsidRule = this.state.ssidRules[i];
      if (rule.pattern === ssid && rule.matchMode === 'exact') {
        existing = rule;
        break;
      }
    }
    const saved: UiWifiSsidRule = {
      id: existing !== null ? existing.id : genRuleId(),
      pattern: ssid,
      matchMode: 'exact',
      action: 'disable_proxy',
      enabled: true,
      note: existing !== null ? existing.note : ''
    };
    let ok: boolean = false;
    try {
      ok = (await this.onSaveSsidRule(saved)) !== false;
    } catch (err) {
      ok = false;
    }
    if (this.disposed || ok) {
      return;
    }
    if (this.formError !== '网络规则保存失败，请重试') {
      this.formError = '网络规则保存失败，请重试';
    }
  }

  private closeForm(): void {
    if (this.disposed) {
      return;
    }
    this.animateState(DROPDOWN_ANIM_MS, (): void => {
        if (this.disposed) {
          return;
        }
        if (this.formVisible) {
          this.formVisible = false;
        }
        if (this.editingRuleId !== '') {
          this.editingRuleId = '';
        }
        if (this.formPattern !== '') {
          this.formPattern = '';
        }
        if (this.formNote !== '') {
          this.formNote = '';
        }
        if (this.formError !== '') {
          this.formError = '';
        }
      });
  }

  private async saveForm(): Promise<void> {
    if (this.disposed || this.formSaving) {
      return;
    }
    const pattern: string = this.formPattern.trim();
    if (pattern.length === 0) {
      if (this.formError !== '规则不能为空') {
        this.formError = '规则不能为空';
      }
      return;
    }
    // Editing an existing rule must preserve its enabled state — saving a
    // disabled rule used to silently re-enable it.
    let enabled: boolean = true;
    if (this.editingRuleId.length > 0) {
      for (let i = 0; i < this.state.ssidRules.length; i++) {
        const existing: UiWifiSsidRule = this.state.ssidRules[i];
        if (existing.id === this.editingRuleId) {
          enabled = existing.enabled;
          break;
        }
      }
    }
    const rule: UiWifiSsidRule = {
      id: this.editingRuleId.length > 0 ? this.editingRuleId : genRuleId(),
      pattern: pattern,
      matchMode: this.formMatchMode,
      action: this.formAction,
      enabled: enabled,
      note: this.formNote.trim()
    };
    const epoch: number = this.lifecycleEpoch;
    this.formSaving = true;
    if (this.formError.length > 0) {
      this.formError = '';
    }
    let saved: boolean = false;
    try {
      saved = (await this.onSaveSsidRule(rule)) !== false;
    } catch (err) {
      saved = false;
    }
    if (this.disposed || epoch !== this.lifecycleEpoch) {
      return;
    }
    this.formSaving = false;
    if (saved) {
      this.closeForm();
      return;
    }
    // Persistence/validation rejected the rule: keep every field so the user
    // can retry, and spell out the failure instead of silently closing.
    if (this.formError !== '网络规则保存失败，请重试') {
      this.formError = '网络规则保存失败，请重试';
    }
  }

  /** Confirms before deleting an SSID rule (pattern shown in the dialog). */
  private confirmDeleteRule(rule: UiWifiSsidRule): void {
    const epoch: number = this.lifecycleEpoch;
    const params: AlertDialogParamWithButtons = {
      title: '删除 Wi-Fi 规则',
      message: '确定删除规则「' + rule.pattern + '」？',
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: (): void => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: ProxyUiColors.danger(this.darkMode),
        action: (): void => {
          if (!this.disposed && epoch === this.lifecycleEpoch) {
            this.onDeleteSsidRule(rule.id);
          }
        }
      }
    };
    this.getUIContext().showAlertDialog(params);
  }

  @Builder
  ssidRuleRow(rule: UiWifiSsidRule) {
    Row({ space: 6 }) {
      Text(rule.pattern)
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(rule.enabled ? ProxyUiColors.text(this.darkMode)
          : ProxyUiColors.textTertiary(this.darkMode))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .accessibilityText('编辑规则 ' + rule.pattern)
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.97 })
        .responseRegion({
          x: 0,
          y: touchBandOffsetY(20),
          width: '100%',
          height: touchBandHeight(20)
        })
        .onClick(() => this.beginEditRule(rule))

      Text(this.compactActionLabel(rule.action))
        .fontSize(BADGE)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(this.actionColorFor(rule.action, this.darkMode))
        .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
        .borderRadius(8)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .maxLines(1)
        .accessibilityText('规则动作 ' + autoActionLabel(rule.action))

      Toggle({ type: ToggleType.Switch, isOn: rule.enabled })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .responseRegion({
          x: 0,
          y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
          width: '100%',
          height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
        })
        .accessibilityText('启用规则 ' + rule.pattern + (rule.enabled ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => {
          // Programmatic echo guard — a state refresh must not re-fire the
          // host toggle (which used to double-apply the automation rule).
          if (on === rule.enabled) {
            return;
          }
          this.onToggleSsidRule(rule.id, on);
        })

      Text('✕')
        .fontSize(FONT_ICON)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.danger(this.darkMode))
        .width(BUTTON_COMPACT_HEIGHT)
        .height(BUTTON_COMPACT_HEIGHT)
        .textAlign(TextAlign.Center)
        .responseRegion({ x: -6, y: -4, width: 44, height: 40 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
        .accessibilityText('删除规则 ' + rule.pattern)
        .onClick(() => this.confirmDeleteRule(rule))
    }
    .width('100%')
    .height(FIELD_HEIGHT)
    .padding({ left: SPACE_MD, right: SPACE_XS })
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  ruleForm() {
    Column({ space: 8 }) {
      Text(this.editingRuleId.length > 0 ? '编辑 Wi-Fi 规则' : '新建 Wi-Fi 规则')
        .fontSize(TITLE_SECTION)
        .fontWeight(WEIGHT_SEMI)
        .fontColor(ProxyUiColors.text(this.darkMode))

      TextInput({ placeholder: 'Wi-Fi 名称或通配符', text: this.formPattern })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.bg(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('Wi-Fi 名称或通配符')
        .onChange((value: string) => {
          if (this.formPattern !== value) {
            this.formPattern = value;
          }
        })

      Text('匹配方式')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
      SegmentedBar({
        options: MATCH_SEGMENTS,
        selectedValue: this.formMatchMode,
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: SEGMENT_LABEL,
        onSelect: (value: string) => {
          const nextMode: UiSsidMatchMode = toMatchMode(value);
          if (this.formMatchMode !== nextMode) {
            this.formMatchMode = nextMode;
          }
        }
      })

      Text('命中后执行')
        .fontSize(TITLE_ROW)
        .fontWeight(WEIGHT_MEDIUM)
        .fontColor(ProxyUiColors.textSecondary(this.darkMode))
      SegmentedBar({
        options: ACTION_SEGMENTS,
        selectedValue: this.formAction,
        barHeight: SEGMENT_BAR_HEIGHT,
        segmentFontSize: SEGMENT_LABEL,
        onSelect: (value: string) => {
          const nextAction: UiNetworkAutoAction = toAutoAction(value);
          if (this.formAction !== nextAction) {
            this.formAction = nextAction;
          }
        }
      })

      TextInput({ placeholder: '备注（可选）', text: this.formNote })
        .fontSize(BODY)
        .fontWeight(WEIGHT_REGULAR)
        .backgroundColor(ProxyUiColors.bg(this.darkMode))
        .fontColor(ProxyUiColors.text(this.darkMode))
        .borderRadius(CONTROL_RADIUS)
        .height(FIELD_HEIGHT)
        .padding({ left: SPACE_MD, right: SPACE_MD })
        .placeholderFont(FIELD_PLACEHOLDER)
        .placeholderColor(ProxyUiColors.textTertiary(this.darkMode))
        .accessibilityText('规则备注')
        .onChange((value: string) => {
          if (this.formNote !== value) {
            this.formNote = value;
          }
        })

      if (this.formError.length > 0) {
        Text(this.formError)
          .fontSize(CAPTION)
          .fontWeight(WEIGHT_REGULAR)
          .fontColor(ProxyUiColors.danger(this.darkMode))
      }

      Row({ space: 8 }) {
        Button('取消', { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(ProxyUiColors.textSecondary(this.darkMode))
          .backgroundColor(ProxyUiColors.chipRest(this.darkMode))
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(1)
          .accessibilityText('取消编辑 Wi-Fi 规则')
          .onClick(() => this.closeForm())
        Button(this.formSaving ? '保存中…' : (this.editingRuleId.length > 0 ? '保存修改' : '保存规则'), { type: ButtonType.Normal })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .fontSize(BUTTON_PRIMARY)
          .fontWeight(WEIGHT_MEDIUM)
          .fontColor(readableForegroundOn(ProxyUiColors.chipSelected(this.darkMode)))
          .backgroundColor(ProxyUiColors.chipSelected(this.darkMode))
          .height(BUTTON_PRIMARY_HEIGHT)
          .borderRadius(BUTTON_PRIMARY_RADIUS)
          .padding(PRIMARY_INSETS)
          .enabled(!this.formSaving)
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .layoutWeight(2)
          .accessibilityText(this.editingRuleId.length > 0 ? '保存修改的 Wi-Fi 规则' : '保存新 Wi-Fi 规则')
          .onClick(() => { this.saveForm(); })
      }
      .width('100%')
    }
    .width('100%')
    .padding(CARD_PADDING)
    .borderRadius(CONTROL_RADIUS)
    .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
    .clip(true)
    .transition(dropdownExpandTransition())
  }

  build() {
    Column() {
      // ---- Collapsed header: ONE sleek horizontal row ----------------------
      // title · live pill · master toggle · 规则 / 收起
      Row({ space: 8 }) {
        Text('网络切换')
          .fontSize(TITLE_SECTION)
          .fontWeight(WEIGHT_SEMI)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .maxLines(1)

        // Let long SSIDs yield space to the switch and rules action.
        Row() {
          Text(this.compactPillText())
            .fontSize(BADGE)
            .fontWeight(WEIGHT_MEDIUM)
            .fontColor(this.pillTextColor(this.displayedVerdict()))
            .backgroundColor(this.pillSurfaceColor())
            .borderRadius(8)
            .padding({ left: 7, right: 7, top: 2, bottom: 2 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .accessibilityText('网络切换状态 ' + this.compactPillText())
        }
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.state.enabled })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(TOGGLE_VISUAL_HEIGHT),
            width: '100%',
            height: touchBandHeight(TOGGLE_VISUAL_HEIGHT)
          })
          .accessibilityText('网络自动切换总开关' + (this.state.enabled ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => {
            // Ignore programmatic echoes from the host snapshot.
            if (on === this.state.enabled) {
              return;
            }
            this.onMasterToggle(on);
          })

        DropdownIndicator({
          open: this.expanded, label: this.expanded ? '收起' : '规则',
          ink: ProxyUiColors.primary(this.darkMode)
        })
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
          // The chevron visual is compact; its tap band reaches 36vp.
          .responseRegion({
            x: 0,
            y: touchBandOffsetY(BUTTON_COMPACT_HEIGHT),
            width: '100%',
            height: touchBandHeight(BUTTON_COMPACT_HEIGHT)
          })
          .onClick(() => {
            this.animateState(DROPDOWN_ANIM_MS, (): void => {
              this.expanded = !this.expanded;
            });
          })
          .accessibilityText(this.expanded ? '收起网络自动切换设置' : '展开网络自动切换规则')
      }
      .width('100%')
      .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
      .alignItems(VerticalAlign.Center)

      if (this.expanded) {
        Column({ space: 8 }) {
          // Last engine decision — one calm caption line, hidden when empty.
          // Manual-override suppression is highlighted in warn ink because it
          // is the direct answer to "why did my Wi-Fi rule not apply?".
          if (this.state.lastDecisionText.length > 0) {
            Text(this.state.lastDecisionText)
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(this.isManualOverrideSuppressed()
                ? ProxyUiColors.warn(this.darkMode)
                : ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText('上次自动切换结果 ' + this.state.lastDecisionText)
          }

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Base transport rules (inline for direct state reactivity) ----
          Row({ space: 8 }) {
            Text('蜂窝网络')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.cellularAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: SEGMENT_LABEL,
                onSelect: (value: string) => {
                  this.onBaseActionChange('cellular', toAutoAction(value));
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('Wi-Fi')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.defaultWifiAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: SEGMENT_LABEL,
                onSelect: (value: string) => {
                  this.onBaseActionChange('wifi', toAutoAction(value));
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('以太网')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.ethernetAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: SEGMENT_LABEL,
                onSelect: (value: string) => {
                  this.onBaseActionChange('ethernet', toAutoAction(value));
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          Row({ space: 8 }) {
            Text('离线')
              .fontSize(TITLE_ROW)
              .fontWeight(WEIGHT_MEDIUM)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              .width(70)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
            Column() {
              SegmentedBar({
                options: ACTION_SEGMENTS,
                selectedValue: this.state.offlineAction,
                barHeight: SEGMENT_BAR_HEIGHT,
                segmentFontSize: SEGMENT_LABEL,
                onSelect: (value: string) => {
                  this.onBaseActionChange('offline', toAutoAction(value));
                }
              })
            }
            .layoutWeight(1)
          }
          .width('100%')
          .padding({ top: 3, bottom: 3 })
          .alignItems(VerticalAlign.Center)

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Wi-Fi rules -------------------------------------------------
          Row({ space: SPACE_SM }) {
            Text('Wi-Fi 规则')
              .fontSize(TITLE_SECTION)
              .fontWeight(WEIGHT_SEMI)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .layoutWeight(1)
            Text(this.state.ssidRules.length.toString() + ' 条')
              .fontSize(CAPTION)
              .fontWeight(WEIGHT_REGULAR)
              .fontColor(ProxyUiColors.textSecondary(this.darkMode))
            DropdownIndicator({ open: this.rulesExpanded, ink: ProxyUiColors.primary(this.darkMode) })
          }
          .width('100%')
          .constraintSize({ minHeight: BUTTON_COMPACT_HEIGHT })
          .alignItems(VerticalAlign.Center)
          .accessibilityGroup(true)
          .accessibilityText('Wi-Fi 规则，' + this.state.ssidRules.length + ' 条，' + (this.rulesExpanded ? '收起' : '展开'))
          .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.98 })
          .onClick(() => {
            if (this.disposed) { return; }
            const epoch: number = this.lifecycleEpoch;
            animateAt120Hz(this.getUIContext(), DROPDOWN_ANIM_MS,
              dropdownCurve(), (): void => {
                if (this.disposed || epoch !== this.lifecycleEpoch) { return; }
                this.rulesExpanded = !this.rulesExpanded;
              });
          })

          if (this.rulesExpanded) {
            Column({ space: SPACE_SM }) {
              Row({ space: SPACE_SM }) {
                if (this.isOnWifi()) {
                  Button('当前 Wi-Fi 直连', { type: ButtonType.Normal })
                    .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
                    .fontSize(BUTTON_PRIMARY)
                    .fontWeight(WEIGHT_MEDIUM)
                    .fontColor(ProxyUiColors.primary(this.darkMode))
                    .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                    .layoutWeight(1)
                    .height(BUTTON_PRIMARY_HEIGHT)
                    .borderRadius(BUTTON_PRIMARY_RADIUS)
                    .padding(PRIMARY_INSETS)
                    .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                    .accessibilityText('添加当前 Wi-Fi 为直连规则')
                    .onClick(() => { this.addCurrentWifiRule(); })
                }
                Button({ type: ButtonType.Normal }) {
                  Row({ space: SPACE_XS }) {
                    Text(this.formVisible ? '收起编辑' : (this.isOnWifi() ? '自定义规则' : '新建 Wi-Fi 规则'))
                      .fontSize(BUTTON_PRIMARY)
                      .fontWeight(WEIGHT_MEDIUM)
                      .fontColor(ProxyUiColors.primary(this.darkMode))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    DropdownIndicator({ open: this.formVisible, ink: ProxyUiColors.primary(this.darkMode) })
                  }
                  .justifyContent(FlexAlign.Center)
                  .alignItems(VerticalAlign.Center)
                }
                .layoutWeight(1)
                .height(BUTTON_PRIMARY_HEIGHT)
                .borderRadius(BUTTON_PRIMARY_RADIUS)
                .padding(PRIMARY_INSETS)
                .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
                .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.96 })
                .accessibilityText(this.formVisible ? '收起规则编辑' : (this.isOnWifi() ? '自定义 Wi-Fi 规则' : '新建 Wi-Fi 规则'))
                .onClick(() => {
                  if (this.formVisible) { this.closeForm(); } else { this.beginAddRule(); }
                })
              }
              .width('100%')
              if (this.formVisible) {
                this.ruleForm()
              }
              ForEach(this.state.ssidRules, (rule: UiWifiSsidRule) => {
                this.ssidRuleRow(rule)
              }, (rule: UiWifiSsidRule) => rule.id + '_' + rule.pattern + '_'
                + rule.matchMode + '_' + rule.action + '_' + (rule.enabled ? '1' : '0')
                + '_' + rule.note)
            }
            .width('100%')
            .clip(true)
            .transition(dropdownExpandTransition())
          }

          Divider()
            .color(ProxyUiColors.divider(this.darkMode))
            .strokeWidth(CARD_BORDER)

          // ---- Bottom controls ---------------------------------------------
          ToggleRow({
            label: '手动操作优先',
            hint: '',
            isOn: this.state.respectManualOverrideUntilNetworkChanges,
            onToggle: (on: boolean) => this.onManualOverrideToggle(on)
          })

          PrimaryButton({
            label: '立即执行一次',
            onButtonClick: () => this.onRunOnceNow()
          })
        }
        .width('100%')
        .padding({ top: 8 })
        .alignItems(HorizontalAlign.Start)
        .clip(true)
        .transition(dropdownExpandTransition())
      }
    }
    .width('100%')
    .padding(CARD_PADDING)
    .backgroundColor(ProxyUiColors.card(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
    .borderRadius(CARD_RADIUS)
    .clip(true)
    .alignItems(HorizontalAlign.Start)
  }
}

/** Default state factory keeps the @Prop initializer type-clean. */
export function defaultAutomationState(): UiNetworkAutomationState {
  const state: UiNetworkAutomationState = {
    enabled: false,
    respectManualOverrideUntilNetworkChanges: true,
    cellularAction: 'enable_standard',
    defaultWifiAction: 'keep',
    ethernetAction: 'keep',
    offlineAction: 'keep',
    ssidRules: [],
    lastDecisionText: '',
    suppressedByManualOverride: false
  };
  return state;
}

/** Default env factory. */
export function defaultNetworkEnv(): UiNetworkEnv {
  const env: UiNetworkEnv = {
    transport: 'unknown',
    ssid: '',
    networkKey: '',
    online: false
  };
  return env;
}

/** Rule id generator (time + counter, no UUID dependency). */
let ruleSeq: number = 0;
export function genRuleId(): string {
  ruleSeq++;
  return 'ssid-rule-' + Date.now().toString() + '-' + ruleSeq.toString();
}
