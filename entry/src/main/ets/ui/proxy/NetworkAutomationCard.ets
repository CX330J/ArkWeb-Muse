/**
 * NetworkAutomationCard.ets — Highly Customizable Wi-Fi SSID & Cellular
 * Network Automation card for Tab 2.
 *
 * Header: master toggle + live network pill + last decision line.
 * Base transport rules: cellular / default-unmatched-Wi-Fi / offline, each
 * with an inline segmented action pill row (保持 / 关代理(直连) / 普通代理 /
 * 链式代理).
 * Custom Wi-Fi SSID rules: "+ 添加当前 Wi-Fi" 1-tap shortcut, inline add /
 * edit form (SSID pattern, match mode chips, action chips, note), existing
 * rule list with per-rule enable toggle + delete.
 * Bottom: manual-override hysteresis switch + run-once button.
 */

import {
  UiNetworkAutomationState,
  UiNetworkEnv,
  UiNetworkAutoAction,
  UiSsidMatchMode,
  UiWifiSsidRule,
  ProxyUiColors,
  networkPillText,
  actionLabel,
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
const BASE_RULE_LABELS: Array<string> = ['蜂窝移动网络', '默认未匹配 Wi-Fi', '网络离线'];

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

  private beginAddRule(): void {
    this.editingRuleId = '';
    this.formPattern = this.currentEnv.transport === 'wifi' ? this.currentEnv.ssid : '';
    this.formMatchMode = 'exact';
    this.formAction = 'disable_proxy';
    this.formNote = '';
    this.formError = '';
    this.expanded = true;
  }

  private beginEditRule(rule: UiWifiSsidRule): void {
    this.editingRuleId = rule.id;
    this.formPattern = rule.pattern;
    this.formMatchMode = rule.matchMode;
    this.formAction = rule.action;
    this.formNote = rule.note;
    this.formError = '';
    this.expanded = true;
  }

  private saveForm(): void {
    const pattern: string = this.formPattern.trim();
    if (pattern.length === 0) {
      this.formError = 'SSID 规则文本不能为空';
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
    this.editingRuleId = '';
    this.formPattern = '';
    this.formNote = '';
    this.formError = '';
  }

  @Builder
  actionChipRow(current: UiNetworkAutoAction, onPick: (a: UiNetworkAutoAction) => void) {
    Row({ space: 6 }) {
      ForEach(ACTION_CHOICES, (choice: UiNetworkAutoAction) => {
        FilterChip({
          label: actionLabel(choice),
          selected: current === choice,
          onChipClick: () => onPick(choice)
        })
      }, (choice: UiNetworkAutoAction) => choice)
    }
  }

  @Builder
  baseRuleRow(index: number) {
    Column({ space: 8 }) {
      Row() {
        Text(BASE_RULE_LABELS[index])
          .fontSize(14)
          .fontColor(ProxyUiColors.text(isAutoDark()))
          .layoutWeight(1)
        Text(actionLabel(this.baseActionFor(index)))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.actionColorFor(this.baseActionFor(index), isAutoDark()))
      }
      .width('100%')

      this.actionChipRow(this.baseActionFor(index), (picked: UiNetworkAutoAction) => {
        this.onBaseActionChange(this.baseKeyFor(index), picked);
      })
    }
    .width('100%')
    .padding({ top: 8, bottom: 8 })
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
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Column({ space: 3 }) {
          Text(rule.pattern)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(rule.enabled ? ProxyUiColors.text(isAutoDark())
              : ProxyUiColors.textTertiary(isAutoDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          if (rule.note.length > 0) {
            Text(rule.note)
              .fontSize(11)
              .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: rule.enabled })
          .accessibilityText('启用规则 ' + rule.pattern + (rule.enabled ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => this.onToggleSsidRule(rule.id, on))
      }
      .width('100%')

      Row({ space: 6 }) {
        Text(matchModeLabel(rule.matchMode))
          .fontSize(11)
          .fontColor(ProxyUiColors.primary(isAutoDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isAutoDark()))
          .borderRadius(8)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })
        Text(actionLabel(rule.action))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.actionColorFor(rule.action, isAutoDark()))
          .backgroundColor(ProxyUiColors.chipRest(isAutoDark()))
          .borderRadius(8)
          .padding({ left: 7, right: 7, top: 2, bottom: 2 })

        Blank()

        Text('编辑')
          .fontSize(12)
          .fontColor(ProxyUiColors.primary(isAutoDark()))
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .onClick(() => this.beginEditRule(rule))
        Text('删除')
          .fontSize(12)
          .fontColor(ProxyUiColors.danger(isAutoDark()))
          .padding({ left: 8, right: 8, top: 6, bottom: 6 })
          .onClick(() => this.onDeleteSsidRule(rule.id))
      }
      .width('100%')
    }
    .width('100%')
    .padding(12)
    .borderRadius(12)
    .backgroundColor(ProxyUiColors.field(isAutoDark()))
  }

  @Builder
  ruleForm() {
    Column({ space: 10 }) {
      Text(this.editingRuleId.length > 0 ? '编辑 SSID 规则' : '新建 SSID 规则')
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.text(isAutoDark()))

      TextInput({ placeholder: 'SSID 规则文本（如 MyOpenWrt-5G）', text: this.formPattern })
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
      Row({ space: 6 }) {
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

      Text('命中后执行')
        .fontSize(12)
        .fontColor(ProxyUiColors.textSecondary(isAutoDark()))
      this.actionChipRow(this.formAction, (picked: UiNetworkAutoAction) => {
        this.formAction = picked;
      })

      TextInput({ placeholder: '备注（可选，如：家里 OpenWrt 直连）', text: this.formNote })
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
          .onClick(() => {
            this.editingRuleId = '';
            this.formPattern = '';
            this.formNote = '';
            this.formError = '';
          })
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
        Column({ space: 3 }) {
          Text('网络环境自动代理')
            .fontSize(16)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isAutoDark()))
          Text('按 Wi-Fi SSID 与蜂窝网络自动切换代理模式')
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.state.enabled })
          .accessibilityText('网络环境自动代理总开关' + (this.state.enabled ? '，当前开启' : '，当前关闭'))
          .onChange((on: boolean) => this.onMasterToggle(on))
      }
      .width('100%')

      // Live network pill + decision line (visible even when collapsed)
      Row({ space: 8 }) {
        Text(networkPillText(this.currentEnv))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(this.currentEnv.online ? ProxyUiColors.success(isAutoDark())
            : ProxyUiColors.textTertiary(isAutoDark()))
          .backgroundColor(ProxyUiColors.chipRest(isAutoDark()))
          .borderRadius(10)
          .padding({ left: 10, right: 10, top: 4, bottom: 4 })
        if (this.state.enabled) {
          Text('→ ' + actionLabel(resolveNetworkAction(this.state, this.currentEnv)))
            .fontSize(12)
            .fontColor(ProxyUiColors.primary(isAutoDark()))
        }
      }
      .width('100%')

      if (this.state.lastDecisionText.length > 0) {
        Text(this.state.lastDecisionText)
          .fontSize(11)
          .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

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
        Text('基础网络规则')
          .fontSize(13)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(isAutoDark()))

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

        // ---- Custom Wi-Fi SSID rules --------------------------------------
        Row() {
          Text('Wi-Fi SSID 专属规则')
            .fontSize(13)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isAutoDark()))
            .layoutWeight(1)
          Text(this.state.ssidRules.length.toString() + ' 条')
            .fontSize(12)
            .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
        }
        .width('100%')

        // 1-tap shortcut when currently on Wi-Fi
        if (this.currentEnv.transport === 'wifi' && this.currentEnv.ssid.length > 0) {
          Button('+ 添加当前 Wi-Fi（' + this.currentEnv.ssid + '）')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.primary(isAutoDark()))
            .backgroundColor(ProxyUiColors.primarySoft(isAutoDark()))
            .borderRadius(12)
            .height(MIN_TOUCH_VP)
            .width('100%')
            .onClick(() => this.beginAddRule())
        } else {
          Button('+ 新建 SSID 规则')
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
          Text('尚无 SSID 规则。加入家庭 OpenWrt Wi-Fi 后一键添加，即可回家自动直连。')
            .fontSize(12)
            .fontColor(ProxyUiColors.textTertiary(isAutoDark()))
        }

        // Inline add/edit form (shows after tapping the shortcut / 编辑)
        if (this.formPattern.length > 0 || this.editingRuleId.length > 0) {
          this.ruleForm()
        }

        Divider()
          .color(ProxyUiColors.divider(isAutoDark()))

        // ---- Bottom controls ----------------------------------------------
        ToggleRow({
          label: '同网络下手动切换代理后暂不覆盖',
          hint: '手动选择保持到网络环境变化为止',
          isOn: this.state.respectManualOverrideUntilNetworkChanges,
          onToggle: (on: boolean) => this.onManualOverrideToggle(on)
        })

        PrimaryButton({
          label: '立即按当前网络执行一次',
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
