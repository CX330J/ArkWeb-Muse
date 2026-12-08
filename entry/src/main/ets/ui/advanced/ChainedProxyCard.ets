/**
 * ChainedProxyCard.ets — plain-language OpenWrt `dialer-proxy` chained exit.
 *
 * Radical simplification for normal users:
 *   - Card 1: `链式出口` master switch + a compact one-line `落地代理`
 *     summary (protocol badge · server:port · encryption tag) that expands
 *     the editor inline only when the user taps `修改`. A saved landing
 *     starts collapsed; an empty landing starts expanded.
 *   - Card 2: `中转方式` (auto pool vs one pinned node), the `链路检测`
 *     attribution pill, equal-width save/probe buttons and the
 *     default-collapsed `高级参数` drawer.
 *   - Every router-grade knob stays folded into that drawer
 *     (`@State advancedExpanded`).
 *
 * Both surfaces are sibling HarmonyOS 7 cards (radius 14 / padding 14 /
 * hairline border) — no nested bordered card-in-card boxes.
 *
 * The full backend engine is untouched: ProxyMode CHAINED ↔ STANDARD,
 * landing exit editor (HTTP / SOCKS5 / VLESS / Trojan), transit pool,
 * QUIC gate, airport-domain bypass and 1-hop/2-hop attribution all still
 * flow through the same @Prop / callback contract.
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
  isProxyUiDark,
  parseQuickLandingPreview,
  QuickLandingDraft,
  quickDraftIsComplete
} from '../proxy/ProxyUiModels';
import {
  FilterChip,
  SegmentedBar,
  SegmentOption,
  ToggleRow,
  NumberFieldRow,
  ErrorBanner
} from '../proxy/ProxyUiWidgets';
import { HUKS_PAYLOAD_PREFIX } from '../../core/security/HuksVault';

/**
 * Protocol segments in display order. `LandingProtocol` has no SS member and
 * the chain builder has no Shadowsocks landing branch, so SS is not offered
 * (showing it would silently emit the wrong mihomo proxy type).
 */
const PROTOCOL_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('socks5', 'SOCKS5'),
  new SegmentOption('http', 'HTTP'),
  new SegmentOption('vless', 'VLESS'),
  new SegmentOption('trojan', 'Trojan')
];

/** Transit-selection segments (auto pool vs one pinned node). */
const TRANSIT_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption('auto', '自动优选'),
  new SegmentOption('pinned', '指定节点')
];

/** Maps a protocol segment value back to the typed enum. */
function toLandingProtocol(value: string): LandingProtocol {
  if (value === 'http') {
    return LandingProtocol.HTTP;
  }
  if (value === 'vless') {
    return LandingProtocol.VLESS;
  }
  if (value === 'trojan') {
    return LandingProtocol.TROJAN;
  }
  return LandingProtocol.SOCKS5;
}

/** True when the landing protocol exposes a username field. */
function protocolHasUsername(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.HTTP || protocol === LandingProtocol.SOCKS5;
}

/** True when the landing protocol exposes an SNI field. */
function protocolHasSni(protocol: LandingProtocol): boolean {
  return protocol === LandingProtocol.VLESS || protocol === LandingProtocol.TROJAN;
}

/** Short badge label for a landing protocol. */
export function landingProtocolLabel(protocol: LandingProtocol): string {
  if (protocol === LandingProtocol.SOCKS5) {
    return 'SOCKS5';
  }
  if (protocol === LandingProtocol.VLESS) {
    return 'VLESS';
  }
  if (protocol === LandingProtocol.TROJAN) {
    return 'Trojan';
  }
  return 'HTTP';
}

/**
 * Secret state of a persisted landing:
 * 0 = no secret configured, 1 = plaintext draft not yet persisted,
 * 2 = HUKS envelope (`huks1:` prefix) persisted by saveChainConfig.
 */
export function landingSecretStateOf(
  passwordEncrypted: string,
  uuidOrSecretEncrypted: string
): number {
  if (passwordEncrypted.startsWith(HUKS_PAYLOAD_PREFIX)
    || uuidOrSecretEncrypted.startsWith(HUKS_PAYLOAD_PREFIX)) {
    return 2;
  }
  if (passwordEncrypted.length > 0 || uuidOrSecretEncrypted.length > 0) {
    return 1;
  }
  return 0;
}

/**
 * Parses `vless://uuid@host:port?...#name` and `trojan://secret@host:port`
 * share links. The shared quick parser only understands HTTP/SOCKS5.
 * Returns null for every other input.
 */
function parseExtendedLanding(raw: string): QuickLandingDraft | null {
  const input: string = raw.trim();
  const lower: string = input.toLowerCase();
  let protocol: LandingProtocol = LandingProtocol.VLESS;
  let rest: string = '';
  if (lower.indexOf('vless://') === 0) {
    protocol = LandingProtocol.VLESS;
    rest = input.substring('vless://'.length);
  } else if (lower.indexOf('trojan://') === 0) {
    protocol = LandingProtocol.TROJAN;
    rest = input.substring('trojan://'.length);
  } else {
    return null;
  }

  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }

  let query: string = '';
  const question: number = rest.indexOf('?');
  if (question >= 0) {
    query = rest.substring(question + 1);
    rest = rest.substring(0, question);
  }

  const slash: number = rest.indexOf('/');
  if (slash >= 0) {
    rest = rest.substring(0, slash);
  }

  let secret: string = '';
  const at: number = rest.lastIndexOf('@');
  if (at >= 0) {
    secret = rest.substring(0, at);
    rest = rest.substring(at + 1);
  }

  const colon: number = rest.lastIndexOf(':');
  if (colon <= 0) {
    return null;
  }
  const server: string = rest.substring(0, colon).trim();
  const port: number = Number.parseInt(rest.substring(colon + 1).trim(), 10);
  if (server.length === 0 || isNaN(port) || port <= 0 || port > 65535) {
    return null;
  }

  let sni: string = '';
  const params: Array<string> = query.split('&');
  for (let i = 0; i < params.length; i++) {
    const pair: string = params[i];
    const eq: number = pair.indexOf('=');
    if (eq > 0) {
      const key: string = pair.substring(0, eq).toLowerCase();
      if (key === 'sni' || key === 'servername' || key === 'peer') {
        sni = pair.substring(eq + 1);
      }
    }
  }

  const draft: QuickLandingDraft = {
    protocol: protocol,
    name: '落地出口 ' + server,
    server: server,
    port: port,
    username: '',
    secret: secret,
    sni: sni
  };
  return draft;
}

@Component
export struct ChainedProxyCard {
  // ---- data ---------------------------------------------------------------
  @Prop chainEnabled: boolean = false;
  @Prop @Watch('onConfigPropChanged') config: ChainAdvancedConfig = defaultChainConfig();
  @Prop @Watch('onAttributionPropChanged') attribution: HopAttributionResult = defaultAttribution();
  @Prop currentMode: ProxyMode = ProxyMode.DIRECT;
  @Prop transitCandidates: Array<ProxyNode> = [];
  @Prop @Watch('onSavingPropChanged') saving: boolean = false;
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

  // ---- collapsed expert drawer -------------------------------------------
  @State private advancedExpanded: boolean = false;

  /**
   * Landing editor visibility. A saved landing starts collapsed into the
   * one-line summary row; an empty landing starts expanded so first-time
   * setup is effortless. Auto-collapses again after a clean save.
   */
  @State private landingExpanded: boolean = false;

  /** True once the user tapped 修改/收起 (never auto-collapse afterwards). */
  private landingUserToggled: boolean = false;

  /** Previous `saving` value, used to detect the true → false transition. */
  private wasSaving: boolean = false;

  /** True when the in-flight save came from the `保存配置` button. */
  private saveRequested: boolean = false;

  /**
   * Instant local "链路检测 in flight" flag. Set synchronously on tap and
   * cleared when a fresh attribution result lands (checkedAt changes), so the
   * button acknowledges the tap on the same frame even before the host starts
   * its probe.
   */
  @State private probing: boolean = false;

  aboutToAppear(): void {
    this.syncFromConfig(this.config);
    this.landingExpanded = this.config.landing.server.length === 0;
    this.wasSaving = this.saving;
  }

  /**
   * Re-hydrates the editor when a persisted landing arrives from the host
   * (e.g. after reopening the tab) and the editor is still empty. A non-empty
   * `editServer` means the user is already typing, so it is never overwritten.
   */
  onConfigPropChanged(): void {
    if (this.editServer.length === 0 && this.config.landing.server.length > 0) {
      this.syncFromConfig(this.config);
      // A persisted landing can arrive after mount (async settings load):
      // adopt the collapsed default unless the user explicitly opened the form.
      if (!this.landingUserToggled) {
        this.landingExpanded = false;
      }
    }
  }

  /** A fresh attribution snapshot landed → the probe is no longer pending. */
  onAttributionPropChanged(): void {
    if (this.probing) {
      this.probing = false;
    }
  }

  /**
   * Collapse the landing editor once a `保存配置` save cleanly finishes.
   * Saves triggered elsewhere (e.g. the chain master toggle) leave the
   * editor's expanded state untouched. Deferred one
   * microtask because a single host publish flips `saving` and `lastError`
   * together, and @Watch runs per-prop in declaration order — `lastError`
   * must be settled before deciding the save succeeded.
   */
  onSavingPropChanged(): void {
    const finished: boolean = this.wasSaving && !this.saving;
    this.wasSaving = this.saving;
    if (!finished) {
      return;
    }
    Promise.resolve().then((): void => {
      const requested: boolean = this.saveRequested;
      this.saveRequested = false;
      if (requested && !this.saving && this.lastError.length === 0
        && this.config.landing.server.length > 0) {
        this.landingExpanded = false;
        this.landingUserToggled = false;
      }
    });
  }

  /** Fires the probe and shows instant local feedback on the same frame. */
  private runAttributionProbe(): void {
    this.probing = true;
    this.onRunAttributionProbe();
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
    this.editName = draft.name;
    this.editServer = draft.server;
    this.editPortText = draft.port.toString();
    this.editUsername = draft.username;
    this.editSecret = draft.secret;
    this.editSni = draft.sni;
  }

  private runQuickImport(): void {
    let draft: QuickLandingDraft | null = parseQuickLandingPreview(this.quickImportText);
    if (draft === null) {
      draft = parseExtendedLanding(this.quickImportText);
    }
    if (draft === null) {
      this.quickImportOk = false;
      this.quickImportMessage = '无法解析';
      return;
    }
    if (!quickDraftIsComplete(draft)) {
      this.quickImportOk = false;
      this.quickImportMessage = '缺少服务器或端口';
      return;
    }
    this.applyQuickDraft(draft);
    // Push the parsed landing into the host draft immediately: 保存配置 reads
    // the coordinator's config, so without this emit the freshly imported
    // server would be lost and the stale empty landing would be persisted.
    this.emitConfig();
    this.quickImportOk = true;
    this.quickImportMessage = '已填入 ' + draft.server + ':' + draft.port.toString();
    this.quickImportText = '';
  }

  /** Secret state of the persisted landing (0 none / 1 draft / 2 encrypted). */
  private landingSecretState(): number {
    return landingSecretStateOf(this.config.landing.passwordEncrypted,
      this.config.landing.uuidOrSecretEncrypted);
  }

  /** `server:port` of the persisted landing (the collapsed summary line). */
  private landingAddressText(): string {
    return this.config.landing.server + ':' + this.config.landing.port.toString();
  }

  private toggleLandingEditor(): void {
    this.landingUserToggled = true;
    this.landingExpanded = !this.landingExpanded;
  }

  private setTransitMode(mode: TransitSelectionMode): void {
    if (this.config.transitMode !== mode) {
      this.config.transitMode = mode;
      this.emitConfig();
    }
  }

  private hasAttributionResult(): boolean {
    return this.attribution.checkedAt > 0
      || this.attribution.status !== HopAttributionStatus.UNKNOWN;
  }

  private attributionPillText(): string {
    let text: string = formatAttributionLabel(this.attribution.status);
    if (this.attribution.overheadMs >= 0) {
      text = text + ' · +' + this.attribution.overheadMs.toString() + 'ms';
    }
    return text;
  }

  /**
   * Compact one-line landing summary: protocol badge + `server:port` +
   * encryption tag on the left, 修改 ▾ / 收起 ▴ on the right.
   */
  @Builder
  landingSummaryRow() {
    Row({ space: 6 }) {
      Text(landingProtocolLabel(this.config.landing.protocol))
        .fontSize(10)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.primary(isProxyUiDark()))
        .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDark()))
        .borderRadius(6)
        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
        .maxLines(1)
        .accessibilityText('协议 ' + landingProtocolLabel(this.config.landing.protocol))

      Text(this.landingAddressText())
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.text(isProxyUiDark()))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)

      if (this.landingSecretState() === 2) {
        Text('密钥已加密')
          .fontSize(10)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.success(isProxyUiDark()))
          .backgroundColor(ProxyUiColors.successSoft(isProxyUiDark()))
          .borderRadius(6)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .maxLines(1)
          .accessibilityText('密钥已加密')
      } else if (this.landingSecretState() === 1) {
        Text('待保存加密')
          .fontSize(10)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.warn(isProxyUiDark()))
          .backgroundColor(ProxyUiColors.warnSoft(isProxyUiDark()))
          .borderRadius(6)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
          .maxLines(1)
          .accessibilityText('密钥待保存加密')
      }

      Text(this.landingExpanded ? '收起 ▴' : '修改 ▾')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(ProxyUiColors.primary(isProxyUiDark()))
        .padding({ left: 6, right: 2, top: 4, bottom: 4 })
        .clickEffect({ level: ClickEffectLevel.LIGHT, scale: 0.94 })
        .onClick(() => this.toggleLandingEditor())
        .accessibilityText(this.landingExpanded ? '收起落地代理编辑' : '修改落地代理配置')
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  /** Editable landing fields (shown inline inside card 1 when expanded). */
  @Builder
  landingForm() {
    Column({ space: 8 }) {
      Row({ space: 6 }) {
        TextInput({ placeholder: '粘贴代理链接 socks5:// / http:// / vless://',
          text: this.quickImportText })
          .fontSize(12)
          .height(38)
          .layoutWeight(1)
          .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.quickImportText = value;
          })
        Button('解析')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(ProxyUiColors.chipSelected(isProxyUiDark()))
          .borderRadius(8)
          .height(38)
          .width(58)
          .onClick(() => this.runQuickImport())
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.quickImportMessage.length > 0) {
        Text(this.quickImportMessage)
          .fontSize(11)
          .fontColor(this.quickImportOk ? ProxyUiColors.success(isProxyUiDark())
            : ProxyUiColors.danger(isProxyUiDark()))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }

      SegmentedBar({
        options: PROTOCOL_SEGMENTS,
        selectedValue: this.editProtocol,
        barHeight: 34,
        segmentFontSize: 12,
        onSelect: (value: string) => {
          this.editProtocol = toLandingProtocol(value);
        }
      })

      TextInput({ placeholder: '服务器', text: this.editServer })
        .fontSize(13)
        .height(38)
        .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
        .fontColor(ProxyUiColors.text(isProxyUiDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editServer = value;
        })

      TextInput({ placeholder: '端口', text: this.editPortText })
        .type(InputType.Number)
        .fontSize(13)
        .height(38)
        .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
        .fontColor(ProxyUiColors.text(isProxyUiDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editPortText = value;
        })

      if (protocolHasUsername(this.editProtocol)) {
        TextInput({ placeholder: '用户名', text: this.editUsername })
          .fontSize(13)
          .height(38)
          .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.editUsername = value;
          })
      }

      TextInput({ placeholder: '密码 / UUID', text: this.editSecret })
        .type(InputType.Password)
        .fontSize(13)
        .height(38)
        .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
        .fontColor(ProxyUiColors.text(isProxyUiDark()))
        .borderRadius(10)
        .onChange((value: string) => {
          this.editSecret = value;
        })

      if (protocolHasSni(this.editProtocol)) {
        TextInput({ placeholder: 'SNI', text: this.editSni })
          .fontSize(13)
          .height(38)
          .backgroundColor(ProxyUiColors.field(isProxyUiDark()))
          .fontColor(ProxyUiColors.text(isProxyUiDark()))
          .borderRadius(10)
          .onChange((value: string) => {
            this.editSni = value;
          })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** Landing section inside card 1: summary header + inline editor. */
  @Builder
  landingSection() {
    Column({ space: 10 }) {
      Text('落地代理')
        .fontSize(13)
        .fontWeight(600)
        .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))

      if (this.config.landing.server.length > 0) {
        this.landingSummaryRow()
      }

      if (this.landingExpanded || this.config.landing.server.length === 0) {
        this.landingForm()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }

  /** Card 2: transit selection + probe pill + actions + advanced drawer. */
  @Builder
  transitActionCard() {
    Column({ space: 10 }) {
      Text('中转方式')
        .fontSize(13)
        .fontWeight(600)
        .fontColor(ProxyUiColors.textSecondary(isProxyUiDark()))

      SegmentedBar({
        options: TRANSIT_SEGMENTS,
        selectedValue: this.config.transitMode === TransitSelectionMode.SINGLE_NODE
          ? 'pinned' : 'auto',
        barHeight: 34,
        segmentFontSize: 12,
        onSelect: (value: string) => {
          this.setTransitMode(value === 'pinned'
            ? TransitSelectionMode.SINGLE_NODE : TransitSelectionMode.AUTO_FALLBACK_POOL);
        }
      })

      if (this.config.transitMode === TransitSelectionMode.SINGLE_NODE) {
        if (this.transitCandidates.length === 0) {
          Text('暂无可用节点')
            .fontSize(11)
            .fontColor(ProxyUiColors.textTertiary(isProxyUiDark()))
            .width('100%')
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

      if (this.hasAttributionResult()) {
        Text(this.attributionPillText())
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor(attributionColor(this.attribution.status, isProxyUiDark()))
          .backgroundColor(ProxyUiColors.chipRest(isProxyUiDark()))
          .borderRadius(8)
          .padding({ left: 9, right: 9, top: 4, bottom: 4 })
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }

      Row({ space: 8 }) {
        Button(this.saving ? '保存中…' : '保存配置')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor('#FFFFFF')
          .backgroundColor(this.saving ? ProxyUiColors.divider(isProxyUiDark())
            : ProxyUiColors.chipSelected(isProxyUiDark()))
          .borderRadius(8)
          .height(36)
          .layoutWeight(1)
          .enabled(!this.saving)
          .onClick(() => {
            // Flush every editor field into the host draft first so 保存配置
            // never persists a stale landing (e.g. an empty server).
            this.emitConfig();
            this.saveRequested = true;
            this.onSave();
          })

        Button(this.probing ? '检测中…' : '链路检测')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isProxyUiDark()))
          .backgroundColor(ProxyUiColors.primarySoft(isProxyUiDark()))
          .borderRadius(8)
          .height(36)
          .layoutWeight(1)
          .enabled(!this.probing)
          .stateEffect(true)
          .onClick(() => this.runAttributionProbe())
      }
      .width('100%')

      Divider()
        .color(ProxyUiColors.divider(isProxyUiDark()))
        .strokeWidth(0.5)

      Row() {
        Text(this.advancedExpanded ? '高级参数 ▴' : '高级参数 ▾')
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor(ProxyUiColors.primary(isProxyUiDark()))
        Blank()
      }
      .width('100%')
      .constraintSize({ minHeight: 40 })
      .alignItems(VerticalAlign.Center)
      .onClick(() => {
        this.advancedExpanded = !this.advancedExpanded;
      })
      .accessibilityText(this.advancedExpanded ? '收起高级参数' : '展开高级参数')

      if (this.advancedExpanded) {
        ToggleRow({
          label: '跳过证书验证',
          isOn: this.editSkipCertVerify,
          onToggle: (on: boolean) => {
            this.editSkipCertVerify = on;
          }
        })

        ToggleRow({
          label: '拒绝海外 QUIC',
          isOn: this.config.rejectOverseasQuic,
          onToggle: (on: boolean) => {
            this.config.rejectOverseasQuic = on;
            this.emitConfig();
          }
        })

        Row() {
          Text('机场域名直连')
            .fontSize(13)
            .fontColor(ProxyUiColors.text(isProxyUiDark()))
            .layoutWeight(1)
          Text('已开启')
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(ProxyUiColors.success(isProxyUiDark()))
        }
        .width('100%')
        .padding({ top: 4, bottom: 4 })
        .constraintSize({ minHeight: 40 })
        .alignItems(VerticalAlign.Center)

        NumberFieldRow({
          label: '容灾池大小',
          fieldValue: this.config.fallbackPoolSize.toString(),
          onFieldChange: (value: string) => {
            this.config.fallbackPoolSize = clampInt(value, 4, 80, 60);
            this.emitConfig();
          }
        })

        NumberFieldRow({
          label: '故障阈值',
          fieldValue: this.config.consecutiveFailThreshold.toString(),
          onFieldChange: (value: string) => {
            this.config.consecutiveFailThreshold = clampInt(value, 1, 5, 3);
            this.emitConfig();
          }
        })

        NumberFieldRow({
          label: '冷却时间',
          fieldValue: this.config.switchCooldownSeconds.toString(),
          onFieldChange: (value: string) => {
            this.config.switchCooldownSeconds = clampInt(value, 60, 3600, 180);
            this.emitConfig();
          }
        })
      }
    }
    .width('100%')
    .padding(14)
    .borderRadius(14)
    .backgroundColor(ProxyUiColors.card(isProxyUiDark()))
    .border({ width: 0.5, color: ProxyUiColors.divider(isProxyUiDark()) })
    .alignItems(HorizontalAlign.Start)
  }

  build() {
    Column({ space: 10 }) {
      // Card 1 — master switch + collapsible landing summary/editor.
      Column({ space: 10 }) {
        Row({ space: 10 }) {
          Text('链式出口')
            .fontSize(14)
            .fontWeight(600)
            .fontColor(ProxyUiColors.text(isProxyUiDark()))
            .layoutWeight(1)

          Toggle({ type: ToggleType.Switch, isOn: this.chainEnabled })
            .onChange((on: boolean) => this.onChainToggle(on))
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.chainEnabled) {
          Divider()
            .color(ProxyUiColors.divider(isProxyUiDark()))
            .strokeWidth(0.5)

          this.landingSection()
        }
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor(ProxyUiColors.card(isProxyUiDark()))
      .border({ width: 0.5, color: ProxyUiColors.divider(isProxyUiDark()) })
      .alignItems(HorizontalAlign.Start)
      .accessibilityText('链式出口设置卡片')

      if (this.lastError.length > 0) {
        ErrorBanner({ message: this.lastError })
      }

      // Card 2 — transit selection, probe verdict, actions, advanced drawer.
      if (this.chainEnabled) {
        this.transitActionCard()
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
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
    switchCooldownSeconds: 180,
    fallbackPoolSize: 60,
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
