/**
 * ChainedProxyCard.ets — OpenWrt Mihomo `dialer-proxy` Studio (Tab 3 left).
 *
 * Ports `_refs/analysis-openwrt.md` §2.5 / §2.6 / §4.6 "Chain" control set:
 *   - Master toggle switching ProxyMode CHAINED ↔ STANDARD.
 *   - 2-hop visual topology [前置中转] ──▶ [落地出口] with the 1-hop vs 2-hop
 *     attribution badge (`attribute_active` semantics) + diagnostic button.
 *   - Landing exit editor: HTTP | SOCKS5 | VLESS | Trojan, quick import
 *     (`host:port:user:pass` / `http(s)://u:p@h:p` / `socks5://...`),
 *     password masked via InputType.Password, HUKS storage note badge.
 *   - Transit pool & resilience: mode chips, pinned transit picker, slots,
 *     pool size, fail threshold, cooldown, protocol gate, QUIC reject,
 *     separate transit probe, always-on airport-domain bypass badge.
 *   - Primary action: 保存链式配置并重启生效.
 */

import {
  ChainAdvancedConfig,
  HopAttributionResult,
  HopAttributionStatus,
  LandingExitConfig,
  LandingProtocol,
  ProxyMode,
  ProxyNode,
  TransitSelectionMode
} from '../../contracts/ProxyContracts';
import {
  ProxyUiColors,
  formatAttributionLabel,
  attributionColor,
  formatDelayText,
  parseQuickLandingPreview,
  QuickLandingDraft,
  quickDraftIsComplete
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  ToggleRow,
  NumberFieldRow,
  PrimaryButton,
  GhostButton,
  ErrorBanner,
  MIN_TOUCH_VP
} from '../proxy/ProxyUiWidgets';

/** Immutable chip definition pairing an enum value with its label. */
class ChipDef {
  readonly value: string;
  readonly label: string;

  constructor(value: string, label: string) {
    this.value = value;
    this.label = label;
  }
}

/** Chip definition whose value keeps its enum type (protocol chips). */
class ProtocolChip {
  readonly value: LandingProtocol;
  readonly label: string;

  constructor(value: LandingProtocol, label: string) {
    this.value = value;
    this.label = label;
  }
}

/** Protocol chip labels in display order. */
const PROTOCOL_CHIPS: Array<ProtocolChip> = [
  new ProtocolChip(LandingProtocol.HTTP, 'HTTP'),
  new ProtocolChip(LandingProtocol.SOCKS5, 'SOCKS5'),
  new ProtocolChip(LandingProtocol.VLESS, 'VLESS'),
  new ProtocolChip(LandingProtocol.TROJAN, 'Trojan')
];

/** Transit selection mode chips (OpenWrt v3.1 semantics). */
const TRANSIT_MODE_CHIPS: Array<ChipDef> = [
  new ChipDef(TransitSelectionMode.AUTO_FALLBACK_POOL, '自动容灾优选池'),
  new ChipDef(TransitSelectionMode.SINGLE_NODE, '指定单一前置'),
  new ChipDef(TransitSelectionMode.REGION_PRIORITY, '按地区优选')
];

/** True when the landing protocol exposes a username field. */
function protocolHasUsername(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.HTTP || protocol === LandingProtocol.SOCKS5;
}

/** True when the landing protocol exposes an SNI field. */
function protocolHasSni(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.VLESS || protocol === LandingProtocol.TROJAN;
}

@Component
export struct ChainedProxyCard {
  // ---- data ---------------------------------------------------------------
  @Prop chainEnabled: boolean = false;
  @Prop config: ChainAdvancedConfig = defaultChainConfig();
  @Prop attribution: HopAttributionResult = defaultAttribution();
  @Prop currentMode: ProxyMode = ProxyMode.DIRECT;
  @Prop transitCandidates: Array<ProxyNode> = [];
  @Prop saving: boolean = false;
  @Prop lastError: string = '';

  // ---- callbacks ----------------------------------------------------------
  onChainToggle: (enabled: boolean) => void = () => {};
  onRunAttributionProbe: () => void = () => {};
  onConfigChange: (config: ChainAdvancedConfig) => void = () => {};
  onSave: () => void = () => {};

  // ---- quick import state -------------------------------------------------
  @State quickImportText: string = '';
  @State quickImportMessage: string = '';
  @State quickImportOk: boolean = false;

  // ---- landing editor working state (secrets masked, never echoed) --------
  @State editName: string = '';
  @State editProtocol: LandingProtocol = LandingProtocol.HTTP;
  @State editServer: string = '';
  @State editPortText: string = '8080';
  @State editUsername: string = '';
  @State editSecret: string = '';
  @State editSni: string = '';
  @State editSkipCertVerify: boolean = false;
  @State editorDirty: boolean = false;

  aboutToAppear(): void {
    this.syncFromConfig(this.config);
  }

  /** Copies contract config into the editor's working fields. */
  private syncFromConfig(config: ChainAdvancedConfig): void {
    this.editName = config.landing.name;
    this.editProtocol = config.landing.protocol;
    this.editServer = config.landing.server;
    this.editPortText = config.landing.port.toString();
    this.editUsername = config.landing.username;
    this.editSni = config.landing.sni;
    this.editSkipCertVerify = config.landing.skipCertVerify;
    // The encrypted secret is never decrypted into the editor; editing it
    // requires re-entry (masked input starts empty).
    this.editSecret = '';
    this.editorDirty = false;
  }

  /** Builds a config patch from current editor state and emits it. */
  private emitConfig(): void {
    const landing: LandingExitConfig = {
      enabled: true,
      name: this.editName,
      protocol: this.editProtocol,
      server: this.editServer,
      port: parsePortOr(this.editPortText, this.config.landing.port),
      username: this.editUsername,
      passwordEncrypted: this.editSecret.length > 0 ? this.editSecret
        : this.config.landing.passwordEncrypted,
      uuidOrSecretEncrypted: this.editSecret.length > 0 ? this.editSecret
        : this.config.landing.uuidOrSecretEncrypted,
      sni: this.editSni,
      skipCertVerify: this.editSkipCertVerify
    };
    const next: ChainAdvancedConfig = {
      enabled: this.config.enabled,
      transitMode: this.config.transitMode,
      pinnedTransitNode: this.config.pinnedTransitNode,
      landing: landing,
      probeTransitSeparately: this.config.probeTransitSeparately,
      consecutiveFailThreshold: this.config.consecutiveFailThreshold,
      switchCooldownSeconds: this.config.switchCooldownSeconds,
      fallbackPoolSize: this.config.fallbackPoolSize,
      maxSlotsPerSharedHost: this.config.maxSlotsPerSharedHost,
      strictProtocolGate: this.config.strictProtocolGate,
      rejectOverseasQuic: this.config.rejectOverseasQuic,
      bypassAirportDomains: this.config.bypassAirportDomains
    };
    this.onConfigChange(next);
  }

  /** Applies a quick-import draft to the editor fields. */
  private applyQuickDraft(draft: QuickLandingDraft): void {
    this.editProtocol = draft.protocol;
    this.editServer = draft.server;
    this.editPortText = draft.port.toString();
    this.editUsername = draft.username;
    this.editSecret = draft.secret;
    this.editorDirty = true;
  }

  private runQuickImport(): void {
    const draft: QuickLandingDraft | null = parseQuickLandingPreview(this.quickImportText);
    if (draft === null) {
      this.quickImportOk = false;
      this.quickImportMessage = '无法解析：支持 host:port:user:pass、http://user:pass@host:port、socks5://...';
      return;
    }
    if (!quickDraftIsComplete(draft)) {
      this.quickImportOk = false;
      this.quickImportMessage = '解析结果缺少服务器或端口';
      return;
    }
    this.applyQuickDraft(draft);
    this.quickImportOk = true;
    this.quickImportMessage = '已解析填入：' + draft.server + ':' + draft.port.toString()
      + '（' + (draft.protocol === LandingProtocol.SOCKS5 ? 'SOCKS5' : 'HTTP') + '）';
    this.quickImportText = '';
  }

  @Builder
  topologyCard() {
    Column({ space: 12 }) {
      Text('两跳链路拓扑')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isChainDark()))

      // [前置中转] ──▶ [落地出口]
      Row({ space: 10 }) {
        Column({ space: 4 }) {
          Text('前置中转')
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isChainDark()))
          Text(this.attribution.activeFrontName.length > 0 ? this.attribution.activeFrontName : '未指定')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(isChainDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(formatDelayText(this.attribution.frontDelayMs))
            .fontSize(12)
            .fontColor(ProxyUiColors.textSecondary(isChainDark()))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .padding(10)
        .borderRadius(12)
        .backgroundColor(ProxyUiColors.field(isChainDark()))

        Text('──▶')
          .fontSize(16)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.diagramLine(isChainDark()))

        Column({ space: 4 }) {
          Text('落地出口')
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isChainDark()))
          Text(this.attribution.activeChainName.length > 0 ? this.attribution.activeChainName
            : (this.editName.length > 0 ? this.editName : '未配置'))
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.text(isChainDark()))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text((this.attribution.overheadMs >= 0
            ? '+' + this.attribution.overheadMs.toString() + 'ms' : '未测'))
            .fontSize(12)
            .fontColor(ProxyUiColors.textSecondary(isChainDark()))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)
        .padding(10)
        .borderRadius(12)
        .backgroundColor(ProxyUiColors.field(isChainDark()))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // Attribution badge + probe button
      Row({ space: 8 }) {
        Text(formatAttributionLabel(this.attribution.status))
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(attributionColor(this.attribution.status, isChainDark()))
          .backgroundColor(ProxyUiColors.chipRest(isChainDark()))
          .borderRadius(10)
          .padding({ left: 10, right: 10, top: 5, bottom: 5 })
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        GhostButton({
          label: '1跳/2跳归因诊断',
          onButtonClick: () => this.onRunAttributionProbe()
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
  }

  @Builder
  landingEditor() {
    Column({ space: 12 }) {
      Text('落地出口配置')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isChainDark()))

      // Quick import bar
      Row({ space: 8 }) {
        TextInput({ placeholder: 'host:port:user:pass 或 http(s)://… / socks5://…', text: this.quickImportText })
          .fontSize(13)
          .height(MIN_TOUCH_VP)
          .layoutWeight(1)
          .backgroundColor(ProxyUiColors.field(isChainDark()))
          .fontColor(ProxyUiColors.text(isChainDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.quickImportText = value;
          })
        Button('一键解析填入')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(ProxyUiColors.chipSelected(isChainDark()))
          .borderRadius(10)
          .height(MIN_TOUCH_VP)
          .onClick(() => this.runQuickImport())
      }
      .width('100%')

      if (this.quickImportMessage.length > 0) {
        Text(this.quickImportMessage)
          .fontSize(12)
          .fontColor(this.quickImportOk ? ProxyUiColors.success(isChainDark())
            : ProxyUiColors.danger(isChainDark()))
      }

      // Protocol chips
      Row({ space: 6 }) {
        ForEach(PROTOCOL_CHIPS, (chip: ProtocolChip) => {
          FilterChip({
            label: chip.label,
            selected: this.editProtocol === chip.value,
            onChipClick: () => {
              this.editProtocol = chip.value;
              this.editorDirty = true;
            }
          })
        }, (chip: ProtocolChip) => chip.value)
      }
      .width('100%')

      TextInput({ placeholder: '落地名称', text: this.editName })
        .fontSize(14)
        .height(MIN_TOUCH_VP)
        .backgroundColor(ProxyUiColors.field(isChainDark()))
        .fontColor(ProxyUiColors.text(isChainDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editName = value;
          this.editorDirty = true;
        })

      TextInput({ placeholder: '服务器地址', text: this.editServer })
        .fontSize(14)
        .height(MIN_TOUCH_VP)
        .backgroundColor(ProxyUiColors.field(isChainDark()))
        .fontColor(ProxyUiColors.text(isChainDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editServer = value;
          this.editorDirty = true;
        })

      Row({ space: 8 }) {
        Text('端口')
          .fontSize(14)
          .fontColor(ProxyUiColors.text(isChainDark()))
          .width(64)
        TextInput({ text: this.editPortText, placeholder: '8080' })
          .type(InputType.Number)
          .fontSize(14)
          .height(MIN_TOUCH_VP)
          .width(120)
          .textAlign(TextAlign.Center)
          .backgroundColor(ProxyUiColors.field(isChainDark()))
          .fontColor(ProxyUiColors.text(isChainDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.editPortText = value;
            this.editorDirty = true;
          })
        Blank()
      }
      .width('100%')

      if (protocolHasUsername(this.editProtocol)) {
        TextInput({ placeholder: '用户名', text: this.editUsername })
          .fontSize(14)
          .height(MIN_TOUCH_VP)
          .backgroundColor(ProxyUiColors.field(isChainDark()))
          .fontColor(ProxyUiColors.text(isChainDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.editUsername = value;
            this.editorDirty = true;
          })
      }

      TextInput({ placeholder: protocolHasUsername(this.editProtocol) ? '密码' : '密码 / UUID',
        text: this.editSecret })
        .type(InputType.Password)
        .fontSize(14)
        .height(MIN_TOUCH_VP)
        .backgroundColor(ProxyUiColors.field(isChainDark()))
        .fontColor(ProxyUiColors.text(isChainDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editSecret = value;
          this.editorDirty = true;
        })

      if (protocolHasSni(this.editProtocol)) {
        TextInput({ placeholder: 'SNI（VLESS / Trojan）', text: this.editSni })
          .fontSize(14)
          .height(MIN_TOUCH_VP)
          .backgroundColor(ProxyUiColors.field(isChainDark()))
          .fontColor(ProxyUiColors.text(isChainDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.editSni = value;
            this.editorDirty = true;
          })
      }

      ToggleRow({
        label: '跳过证书校验',
        hint: '仅自签落地建议开启；公网落地请保持关闭',
        isOn: this.editSkipCertVerify,
        onToggle: (on: boolean) => {
          this.editSkipCertVerify = on;
          this.editorDirty = true;
        }
      })

      // HUKS note badge — never print credentials in plaintext
      Row({ space: 6 }) {
        Text('🔒')
          .fontSize(12)
        Text('落地凭据经鸿蒙 HUKS 硬件加密存储，绝不明文落盘')
          .fontSize(11)
          .fontColor(ProxyUiColors.lockedBadgeText(isChainDark()))
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .borderRadius(10)
      .backgroundColor(ProxyUiColors.lockedBadge(isChainDark()))
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
  }

  @Builder
  transitPoolSettings() {
    Column({ space: 12 }) {
      Text('前置中转池与容灾')
        .fontSize(13)
        .fontWeight(FontWeight.Bold)
        .fontColor(ProxyUiColors.text(isChainDark()))

      // Transit mode chips
      Row({ space: 6 }) {
        ForEach(TRANSIT_MODE_CHIPS, (chip: ChipDef) => {
          FilterChip({
            label: chip.label,
            selected: this.config.transitMode === transitModeOf(chip.value),
            onChipClick: () => {
              this.config.transitMode = transitModeOf(chip.value);
              this.emitConfig();
            }
          })
        }, (chip: ChipDef) => chip.value)
      }
      .width('100%')

      // Pinned transit picker (SINGLE_NODE only)
      if (this.config.transitMode === TransitSelectionMode.SINGLE_NODE) {
        Column({ space: 6 }) {
          Text('指定前置节点')
            .fontSize(12)
            .fontColor(ProxyUiColors.textSecondary(isChainDark()))
          if (this.transitCandidates.length === 0) {
            Text('订阅中暂无可用前置节点')
              .fontSize(12)
              .fontColor(ProxyUiColors.textTertiary(isChainDark()))
          } else {
            Scroll() {
              Row({ space: 6 }) {
                ForEach(this.transitCandidates.slice(0, 24), (node: ProxyNode) => {
                  FilterChip({
                    label: node.name,
                    selected: this.config.pinnedTransitNode === node.name,
                    onChipClick: () => {
                      this.config.pinnedTransitNode = node.name;
                      this.emitConfig();
                    }
                  })
                }, (node: ProxyNode) => node.name)
              }
            }
            .scrollable(ScrollDirection.Horizontal)
            .scrollBar(BarState.Off)
            .width('100%')
          }
        }
        .width('100%')
      }

      NumberFieldRow({
        label: '单主机最大槽位 (1-4)',
        hint: '共享前置主机名的槽位上限，防止单点坍塌',
        fieldValue: this.config.maxSlotsPerSharedHost.toString(),
        onFieldChange: (value: string) => {
          this.config.maxSlotsPerSharedHost = clampInt(value, 1, 4, 4);
          this.emitConfig();
        }
      })

      NumberFieldRow({
        label: '优选池容量 (4-20)',
        hint: '自动容灾池成员数（参考实现 20）',
        fieldValue: this.config.fallbackPoolSize.toString(),
        onFieldChange: (value: string) => {
          this.config.fallbackPoolSize = clampInt(value, 4, 20, 20);
          this.emitConfig();
        }
      })

      NumberFieldRow({
        label: '连续失败切换阈值 (1-5)',
        hint: '连续 N 轮失败后切换前置',
        fieldValue: this.config.consecutiveFailThreshold.toString(),
        onFieldChange: (value: string) => {
          this.config.consecutiveFailThreshold = clampInt(value, 1, 5, 3);
          this.emitConfig();
        }
      })

      NumberFieldRow({
        label: '切换冷却秒数',
        hint: '切换后冷却期内不再自动切换',
        fieldValue: this.config.switchCooldownSeconds.toString(),
        onFieldChange: (value: string) => {
          this.config.switchCooldownSeconds = clampInt(value, 60, 3600, 1800);
          this.emitConfig();
        }
      })

      Divider()
        .color(ProxyUiColors.divider(isChainDark()))

      ToggleRow({
        label: '严格前置协议准入 (VLESS+Reality/WS/Trojan)',
        hint: '不符合的前置节点不进入链式池',
        isOn: this.config.strictProtocolGate,
        onToggle: (on: boolean) => {
          this.config.strictProtocolGate = on;
          this.emitConfig();
        }
      })

      ToggleRow({
        label: '拦截海外 QUIC (UDP/443)',
        hint: '落地 HTTP 出口无法承载 UDP；国内 QUIC 保持直连',
        isOn: this.config.rejectOverseasQuic,
        onToggle: (on: boolean) => {
          this.config.rejectOverseasQuic = on;
          this.emitConfig();
        }
      })

      ToggleRow({
        label: '独立探测前置节点归因',
        hint: '开启 1-hop 归因：区分前置故障与落地故障',
        isOn: this.config.probeTransitSeparately,
        onToggle: (on: boolean) => {
          this.config.probeTransitSeparately = on;
          this.emitConfig();
        }
      })

      // Read-only ON badge: airport domain bypass (anti-self-loop)
      Row({ space: 6 }) {
        Text('机场中转域名直连防自环 ✓')
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.lockedBadgeText(isChainDark()))
          .layoutWeight(1)
      }
      .width('100%')
      .padding({ left: 10, right: 10, top: 8, bottom: 8 })
      .borderRadius(10)
      .backgroundColor(ProxyUiColors.lockedBadge(isChainDark()))
    }
    .width('100%')
  }

  build() {
    Column({ space: 14 }) {
      // Master toggle
      Row({ space: 10 }) {
        Column({ space: 3 }) {
          Text('启用两跳链式代理（前置中转 → 落地出口）')
            .fontSize(15)
            .fontWeight(FontWeight.Bold)
            .fontColor(ProxyUiColors.text(isChainDark()))
          Text('开启后切换为链式模式，关闭后回到普通代理')
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isChainDark()))
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Toggle({ type: ToggleType.Switch, isOn: this.chainEnabled })
          .onChange((on: boolean) => this.onChainToggle(on))
      }
      .width('100%')

      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      if (this.chainEnabled) {
        Divider()
          .color(ProxyUiColors.divider(isChainDark()))

        this.topologyCard()

        Divider()
          .color(ProxyUiColors.divider(isChainDark()))

        this.landingEditor()

        Divider()
          .color(ProxyUiColors.divider(isChainDark()))

        this.transitPoolSettings()

        Divider()
          .color(ProxyUiColors.divider(isChainDark()))

        PrimaryButton({
          label: this.saving ? '保存中…' : '保存链式配置并重启生效',
          isEnabled: !this.saving,
          onButtonClick: () => this.onSave()
        })
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor(ProxyUiColors.card(isChainDark()))
    .alignItems(HorizontalAlign.Start)
    .accessibilityText('链式代理设置卡片')
  }
}

/** Parses a port string, falling back on invalid input. */
function parsePortOr(text: string, fallback: number): number {
  const parsed: number = Number.parseInt(text.trim(), 10);
  if (isNaN(parsed) || parsed <= 0 || parsed > 65535) {
    return fallback;
  }
  return parsed;
}

/** Clamp-parse an int field with fallback. */
function clampInt(text: string, min: number, max: number, fallback: number): number {
  const parsed: number = Number.parseInt(text.trim(), 10);
  if (isNaN(parsed)) {
    return fallback;
  }
  if (parsed < min) {
    return min;
  }
  if (parsed > max) {
    return max;
  }
  return parsed;
}

/** Converts a chip string value back to the TransitSelectionMode enum. */
function transitModeOf(value: string): TransitSelectionMode {
  if (value === TransitSelectionMode.SINGLE_NODE) {
    return TransitSelectionMode.SINGLE_NODE;
  }
  if (value === TransitSelectionMode.REGION_PRIORITY) {
    return TransitSelectionMode.REGION_PRIORITY;
  }
  return TransitSelectionMode.AUTO_FALLBACK_POOL;
}

/** Default chain config keeps the @Prop initializer type-clean. */
export function defaultChainConfig(): ChainAdvancedConfig {
  const landing: LandingExitConfig = {
    enabled: false,
    name: '',
    protocol: LandingProtocol.HTTP,
    server: '',
    port: 8080,
    username: '',
    passwordEncrypted: '',
    uuidOrSecretEncrypted: '',
    sni: '',
    skipCertVerify: false
  };
  const config: ChainAdvancedConfig = {
    enabled: false,
    transitMode: TransitSelectionMode.AUTO_FALLBACK_POOL,
    pinnedTransitNode: '',
    landing: landing,
    probeTransitSeparately: true,
    consecutiveFailThreshold: 3,
    switchCooldownSeconds: 1800,
    fallbackPoolSize: 20,
    maxSlotsPerSharedHost: 4,
    strictProtocolGate: true,
    rejectOverseasQuic: true,
    bypassAirportDomains: true
  };
  return config;
}

/** Default attribution keeps the @Prop initializer type-clean. */
export function defaultAttribution(): HopAttributionResult {
  const attribution: HopAttributionResult = {
    status: HopAttributionStatus.UNKNOWN,
    chainDelayMs: -1,
    frontDelayMs: -1,
    overheadMs: -1,
    activeChainName: '',
    activeFrontName: '',
    checkedAt: 0
  };
  return attribution;
}

/** Local dark helper. */
export function isChainDark(): boolean {
  return AppStorage.get<boolean>('proxyUiDarkMode') === true;
}
