/**
 * NetworkAutomationCard.ets — Wi-Fi SSID & cellular network automation card
 * for Tab 2.
 *
 * Header: master toggle + live network pill + resolved action.
 * Base transport rules: cellular / default Wi-Fi / offline, each with an
 * inline wrapping action chip row (保持 / 关闭代理 / 标准代理 / 链式代理).
 * Wi-Fi rules: one-tap "+ 添加当前 Wi-Fi" (exact match → 关闭代理), a compact
 * custom-rule form, and a 1-line rule list with enable toggle + delete.
 * Bottom: manual-override switch + run-once button.
 *
 * Deliberately subtitle-free: crisp titles and live status values only.
 */

import {
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiSsidMatchMode,
  UiWifiSsidRule,
  ProxyUiColors,
  matchModeLabel,
  resolveNetworkAction
} from './ProxyUiModels';
import { FilterChip, ToggleRow, PrimaryButton, MIN_TOUCH_VP } from './ProxyUiWidgets';

/** The four available automation actions, in chip order. */
const ACTION_CHOICES: Array<UiNetworkAutoAction> = [
  'keep',
  'disable_proxy',
  'enable_standard',
  'enable_chained'
];

/** The four SSID match modes, in chip order. */
const MATCH_CHOICES: Array<UiSsidMatchMode> = ['exact', 'prefix', 'contains', 'wildcard'];

/** The three base transport rule rows. */
const BASE_RULE_LABELS: Array<string> = ['蜂窝网络', '默认 Wi-Fi', '离线'];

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

@Component
export struct NetworkAutomationCard {
  // ---- data ---------------------------------------------------------------
  @Prop state: UiNetworkAutomationState = defaultAutomationState();
  @Prop currentEnv: UiNetworkEnv = defaultNetworkEnv();

  // ---- callbacks (host wires these to the automation engine) --------------
  onMasterToggle: (enabled: boolean) => void = () => {};
  onBaseActionChange: (transport: string, action: UiNetworkAutoAction) => void = () => {};
  onSaveSsidRule: (rule: UiWifiSsidRule) => void = () => {};
  onDeleteSsidRule: (ruleId: string) => void = () => {};
  onToggleSsidRule: (ruleId: string, enabled: boolean) => void = () => {};
  onManualOverrideToggle: (enabled: boolean) => void = () => {};
  onRunOnceNow: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State expanded: boolean = false;
  @State formVisible: boolean = false;
  @State editingRuleId: string = '';
  @State formPattern: string = '';
  @State formMatchMode: UiSsidMatchMode = 'exact';
  @State formAction: UiNetworkAutoAction = 'disable_proxy';
  @State formNote: string = '';
  @State formError: string = '';

  private actionColorFor(action: UiNetworkAutoAction, dark: boolean): string {
    if (action === 'disable_proxy') {
      return ProxyUiColors.textSecondary(dark);
    }
    if (action === 'enable_standard') {
      return ProxyUiColors.primary(dark);
    }
    if (action === 'enable_chained') {
      return ProxyUiColors.warn(dark);
    }
    return ProxyUiColors.textTertiary(dark);
  }

  private isOnWifi(): boolean {
    return this.currentEnv.transport === 'wifi' && this.currentEnv.ssid.length > 0;
  }

  private livePillText(): string {
    if (this.currentEnv.transport === 'wifi') {
      return this.currentEnv.ssid.length > 0 ? 'Wi-Fi · ' + this.currentEnv.ssid : 'Wi-Fi';
    }
    if (this.currentEnv.transport === 'cellular') {
      return '蜂窝网络';
    }
    if (this.currentEnv.transport === 'ethernet') {
      return '以太网';
    }
    if (this.currentEnv.transport === 'offline') {
      return '离线';
    }
    return '未知网络';
  }

  private beginAddRule(): void {
    this.editingRuleId = '';
    this.formPattern = this.currentEnv.transport === 'wifi' ? this.currentEnv.ssid : '';
    this.formMatchMode = 'exact';
    this.formAction = 'disable_proxy';
    this.formNote = '';
    this.formError = '';
    this.formVisible = true;
    this.expanded = true;
  }

  private beginEditRule(rule: UiWifiSsidRule): void {
    this.editingRuleId = rule.id;
    this.formPattern = rule.pattern;
    this.formMatchMode = rule.matchMode;
    this.formAction = rule.action;
    this.formNote = rule.note;
    this.formError = '';
    this.formVisible = true;
    this.expanded = true;
  }

  /**
   * One-tap "add current Wi-Fi": exact-match the live SSID and route it to
   * 关闭代理. Reuses an existing exact rule id so repeated taps are idempotent.
   */
  private addCurrentWifiRule(): void {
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
    this.onSaveSsidRule(saved);
  }

  private closeForm(): void {
    this.formVisible = false;
    this.editingRuleId = '';
    this.formPattern = '';
    this.formNote = '';
    this.formError = '';
  }

  private saveForm(): void {
    const pattern: string = this.formPattern.trim();
    if (pattern.length === 0) {
      this.formError = '规则不能为空';
      return;
    }
    const rule: UiWifiSsidRule = {
      id: this.editingRuleId.length > 0 ? this.editingRuleId : genRuleId(),
      pattern: pattern,
      matchMode: this.formMatchMode,
      action: this.formAction,
      enabled: true,
      note: this.formNote.trim()
    };
    this.onSaveSsidRule(rule);
    this.closeForm();
  }

  @Builder
  actionChipRow(current: UiNetworkAutoAction, onPick: (a: UiNetworkAutoAction) => void) {
    Flex({ wrap: FlexWrap.Wrap }) {
      ForEach(ACTION_CHOICES, (choice: UiNetworkAutoAction) => {
        FilterChip({
          label: autoActionLabel(choice),
          selected: current === choice,
          onChipClick: () => onPick(choice)
        })
      }, (choice: UiNetworkAutoAction) => choice)
    }
    .width('100%')
  }

  @Builder
  baseRuleRow(index: number) {
    Column({ space: 6 }) {
      Text(BASE_RULE_LABELS[index])
        .fontSize(14)
        .fontColor(ProxyUiColors.text(isAutoDark()))
        .width('100%')

      this.actionChipRow(this.baseActionFor(index), (picked: UiNetworkAutoAction) => {
        this.onBaseActionChange(this.baseKeyFor(index), picked);
      })
    }
    .width('100%')
    .padding({ top: 6, bottom: 6 })
  }

  private baseActionFor(index: number): UiNetworkAutoAction {
    if (index === 0) {
      return this.state.cellularAction;
    }
    if (index === 1) {
      return this.state.defaultWifiAction;
    }
    return this.state.offlineAction;
  }

  private baseKeyFor(index: number): string {
    if (index === 0) {
      return 'cellular';
    }
    if (index === 1) {
      return 'wifi';
    }
    return 'offline';
  }

  @Builder
  ssidRuleRow(rule: UiWifiSsidRule) {
    Row({ space: 8 }) {
      Text(rule.pattern)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(rule.enabled ? ProxyUiColors.text(isAutoDark())
          : ProxyUiColors.textTertiary(isAutoDark()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
        .accessibilityText('编辑规则 ' + rule.pattern)
        .onClick(() => this.beginEditRule(rule))

      Text(autoActionLabel(rule.action))
        .fontSize(11)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.actionColorFor(rule.action, isAutoDark()))
        .backgroundColor(ProxyUiColors.chipRest(isAutoDark()))
        .borderRadius(8)
        .padding({ left: 8, right: 8, top: 3, bottom: 3 })
        .maxLines(1)

      Toggle({ type: ToggleType.Switch, isOn: rule.enabled })
        .accessibilityText('启用规则 ' + rule.pattern + (rule.enabled ? '，当前开启' : '，当前关闭'))
        .onChange((on: boolean) => this.onToggleSsidRule(rule.id, on))

      Text('✕')
        .fontSize(14)
        .fontColor(ProxyUiColors.danger(isAutoDark()))
        .width(32)
        .height(32)
        .textAlign(TextAlign.Center)
        .accessibilityText('删除规则 ' + rule.pattern)
        .onClick(() => this.onDeleteSsidRule(rule.id))
    }
    .width('100%')
    .padding({ left: 12, right: 8, top: 6, bottom: 6 })
    .borderRadius(12)
    .backgroundColor(ProxyUiColors.field(isAutoDark()))
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  ruleForm() {
    Column({ space: 10 }) {
      Text(this.editingRuleId.length > 0 ? '编辑 Wi-Fi 规则' : '新建 Wi-Fi 规则')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.text(isAutoDark()))

      TextInput({ placeholder: 'Wi-Fi 名称或通配符', text: this.formPattern })
        .fontSize(14)
        .height(MIN_TOUCH_VP)
        .backgroundColor(ProxyUiColors.bg(isAutoDark()))
        .fontColor(ProxyUiColors.text(isAutoDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.formPattern = value;
        })

      Text('匹配方式')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isAutoDark()))
      Flex({ wrap: FlexWrap.Wrap }) {
        ForEach(MATCH_CHOICES, (mode: UiSsidMatchMode) => {
          FilterChip({
            label: matchModeLabel(mode),
            selected: this.formMatchMode === mode,
            onChipClick: () => {
              this.formMatchMode = mode;
            }
          })
        }, (mode: UiSsidMatchMode) => mode)
      }
      .width('100%')

      Text('命中后执行')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isAutoDark()))
      this.actionChipRow(this.formAction, (picked: UiNetworkAutoAction) => {
        this.formAction = picked;
      })

      TextInput({ placeholder: '备注（可选）', text: this.formNote })
        .fontSize(13)
        .height(MIN_TOUCH_VP)
        .backgroundColor(ProxyUiColors.bg(isAutoDark()))
        .fontColor(ProxyUiColors.text(isAutoDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.formNote = value;
        })

      if (this.formError.length > 0) {
        Text(this.formError)
          .fontSize(12)
          .fontColor(ProxyUiColors.danger(isAutoDark()))
      }

      Row({ space: 8 }) {
        Button('取消')
          .fontSize(13)
          .fontColor(ProxyUiColors.textSecondary(isAutoDark()))
          .backgroundColor(ProxyUiColors.chipRest(isAutoDark()))
          .borderRadius(10)
          .height(40)
          .layoutWeight(1)
          .onClick(() => this.closeForm())
        Button(this.editingRuleId.length > 0 ? '保存修改' : '保存规则')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(ProxyUiColors.chipSelected(isAutoDark()))
          .borderRadius(10)
          .height(40)
          .layoutWeight(2)
          .onClick(() => this.saveForm())
      }
      .width('100%')
    }
    .width('100%')
    .padding(12)
    .borderRadius(12)
    .backgroundColor(ProxyUiColors.primarySoft(isAutoDark()))
  }

  build() {
    Column({ space: 12 }) {
      // ---- Header ---------------------------------------------------------
      Row({ space: 10 }) {
        Text('网络自动切换')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(isAutoDark()))
          .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.state.enabled })
          .accessibilityText('网络自动切换总开关' + (this.state.enabled ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => this.onMasterToggle(on))
      }
      .width('100%')

      // Live network pill + resolved action (visible even when collapsed)
      Row({ space: 8 }) {
        Text(this.livePillText())
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.currentEnv.online ? ProxyUiColors.success(isAutoDark())
            : ProxyUiColors.textTertiary(isAutoDark()))
          .backgroundColor(this.currentEnv.online ? ProxyUiColors.successSoft(isAutoDark())
            : ProxyUiColors.chipRest(isAutoDark()))
          .borderRadius(10)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .constraintSize({ maxWidth: '70%' })
        if (this.state.enabled) {
          Text('→ ' + autoActionLabel(resolveNetworkAction(this.state, this.currentEnv)))
            .fontSize(12)
            .fontColor(ProxyUiColors.primary(isAutoDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Expand / collapse
      Text(this.expanded ? '收起设置 ▲' : '展开设置 ▼')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.primary(isAutoDark()))
        .padding({ top: 6, bottom: 6 })
        .onClick(() => {
          this.expanded = !this.expanded;
        })

      if (this.expanded) {
        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))

        // ---- Base transport rules -----------------------------------------
        this.baseRuleRow(0)
        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))
          .strokeWidth(0.5)
        this.baseRuleRow(1)
        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))
          .strokeWidth(0.5)
        this.baseRuleRow(2)

        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))

        // ---- Wi-Fi rules ---------------------------------------------------
        Row({ space: 8 }) {
          Text('Wi-Fi 规则')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isAutoDark()))
            .layoutWeight(1)
          if (this.isOnWifi()) {
            Text('+ 自定义规则')
              .fontSize(12)
              .fontColor(ProxyUiColors.primary(isAutoDark()))
              .padding({ left: 6, right: 6, top: 4, bottom: 4 })
              .onClick(() => this.beginAddRule())
          }
          Text(this.state.ssidRules.length.toString() + ' 条')
            .fontSize(12)
            .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
        }
        .width('100%')

        // 1-tap shortcut when currently on Wi-Fi
        if (this.isOnWifi()) {
          Button('+ 添加当前 Wi-Fi')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(isAutoDark()))
            .backgroundColor(ProxyUiColors.primarySoft(isAutoDark()))
            .borderRadius(12)
            .height(MIN_TOUCH_VP)
            .width('100%')
            .onClick(() => this.addCurrentWifiRule())
        } else {
          Button('+ 新建 Wi-Fi 规则')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(isAutoDark()))
            .backgroundColor(ProxyUiColors.primarySoft(isAutoDark()))
            .borderRadius(12)
            .height(MIN_TOUCH_VP)
            .width('100%')
            .onClick(() => this.beginAddRule())
        }

        if (this.state.ssidRules.length > 0) {
          Column({ space: 8 }) {
            ForEach(this.state.ssidRules, (rule: UiWifiSsidRule) => {
              this.ssidRuleRow(rule)
            }, (rule: UiWifiSsidRule) => rule.id)
          }
          .width('100%')
        } else {
          Text('暂无 Wi-Fi 规则')
            .fontSize(12)
            .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
        }

        // Inline add/edit form (shows after tapping the shortcut / 编辑)
        if (this.formVisible) {
          this.ruleForm()
        }

        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))

        // ---- Bottom controls ----------------------------------------------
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
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor(ProxyUiColors.card(isAutoDark()))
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
    offlineAction: 'disable_proxy',
    ssidRules: [],
    lastDecisionText: ''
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

/** Local dark helper. */
export function isAutoDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
