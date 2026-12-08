/**
 * SubscriptionSheet.ets — multi-subscription manager sheet for Tab 2.
 *
 * Two clearly separated interaction models:
 *   - CHAINED (链式前置池): every saved subscription is a pool member, each
 *     card owns a native Switch that includes/excludes it from the merged
 *     front-transit pool. The header reports `已启用 X/Y 个订阅 · 共 N 节点`.
 *   - STANDARD (普通代理): exactly ONE subscription is the live single-hop
 *     exit. The active card carries a non-interactive `✓ 使用中` status pill;
 *     inactive cards carry an explicit outlined `切换` action (tapping the
 *     card's left side switches too).
 *
 * Cards are compact: name + node-count caption on the left, the mode control
 * on the right, and one tight 更新 · 删除 action row beneath. The add form
 * accepts BOTH a 订阅链接 URL and pasted YAML / node-URI payload, with a
 * loading state and a sanitized error banner. Crisp titles only — no helper
 * paragraphs.
 */

import {
  SubscriptionRecord
} from '../../contracts/ProxyContracts';
import {
  PROXY_UI_DARK_KEY,
  ProxyUiColors,
  isProxyUiDark
} from './ProxyUiModels';
import {
  ErrorBanner,
  PrimaryButton,
  SegmentedBar,
  SegmentOption
} from './ProxyUiWidgets';
import {
  EMPTY_SUBSCRIPTION_HEADER,
  formatSubscriptionHeaderSummary,
  isSubscriptionEnabledInPool
} from './SubscriptionSheetLogic';
import { CARD_BORDER, CARD_RADIUS } from '../theme/DesignTokens';

/** Source kind chosen for the add form. */
enum AddSourceKind {
  URL = 'url',
  PASTE = 'paste'
}

/** Full-width source selector segments for the add form. */
const SUBSCRIPTION_SOURCE_SEGMENTS: Array<SegmentOption> = [
  new SegmentOption(AddSourceKind.URL, '订阅链接 (Clash)'),
  new SegmentOption(AddSourceKind.PASTE, '粘贴配置 / 节点')
];

/** Safety window after which a refresh spinner clears (ms). */
const REFRESH_SPINNER_TIMEOUT_MS: number = 6000;

/**
 * WCAG-AA inks for the compact card controls, measured against the exact
 * surfaces they paint on (the shared palette's brand blue on `primarySoft`
 * and red on `dangerSoft` land at ~3.8-4.2:1):
 *   - light status `#166534` on `#E7F6EC`  ≈ 6.4:1
 *   - dark  status `#4ADE80` on `#14301F`  ≈ 8.2:1
 *   - light action `#0A59F7` on `#EEF0F4`  ≈ 4.9:1 (outlined 切换)
 *   - dark  action `#93B4F8` on `#252932`  ≈ 7.0:1
 *   - light 更新  `#0A59F7` on `#E8F0FE`  ≈ 4.8:1
 *   - dark  更新  `#93B4F8` on `#1E2B45`  ≈ 6.8:1
 *   - light 删除  `#B91C1C` on `#FDECEC`  ≈ 5.7:1
 *   - dark  删除  `#F87171` on `#3B1D1D`  ≈ 5.5:1
 */
const STATUS_INK_LIGHT: string = '#166534';
const ACTION_INK_LIGHT: string = '#0A59F7';
const ACTION_INK_DARK: string = '#93B4F8';
const DANGER_INK_LIGHT: string = '#B91C1C';

/**
 * Error-banner text sanitizer.
 *
 * Subscription failures often quote the subscription URL, whose query string
 * may carry an access token. Strip every http(s) URL down to scheme://host/path
 * (query + fragment removed) and cap the banner length so a hostile or verbose
 * error can never dump credentials into the UI.
 */
export function sanitizeSubscriptionErrorText(raw: string): string {
  let text: string = raw.trim();
  if (text.length === 0) {
    return '';
  }
  text = text.replace(/https?:\/\/[^\s"'<>]+/gi, (match: string): string => {
    const queryAt: number = match.indexOf('?');
    const fragmentAt: number = match.indexOf('#');
    let cut: number = match.length;
    if (queryAt >= 0 && queryAt < cut) {
      cut = queryAt;
    }
    if (fragmentAt >= 0 && fragmentAt < cut) {
      cut = fragmentAt;
    }
    return cut < match.length ? match.substring(0, cut) : match;
  });
  if (text.length > 160) {
    text = text.substring(0, 160) + '…';
  }
  return text;
}

@Component
export struct SubscriptionSheet {
  // ---- data ---------------------------------------------------------------
  @Prop @Watch('onSubscriptionsChanged') subscriptions: Array<SubscriptionRecord> = [];
  @Prop activeSubscriptionId: string = '';
  /**
   * Chained transit-pool mode. Standard mode (false) is a strict
   * single-subscription selection; chained mode shows one pool Toggle per
   * subscription. Optional with a safe default so existing hosts compile.
   */
  @Prop isChainedMode: boolean = false;
  /**
   * Subscriptions currently included in the chained front-transit pool.
   * EMPTY means "not wired yet" → every saved subscription is enabled
   * (resolved through SubscriptionSheetLogic for backward compatibility).
   */
  @Prop @Watch('onEnabledIdsChanged') enabledSubscriptionIds: Array<string> = [];
  @StorageProp(PROXY_UI_DARK_KEY) darkMode: boolean = isProxyUiDark();

  // ---- interaction callbacks (host wires these to the manager) ------------
  onRefreshSubscription: (id: string) => void = () => {};
  onActivateSubscription: (id: string) => void = () => {};
  onDeleteSubscription: (id: string) => void = () => {};
  /** Include/exclude one subscription in the chained transit pool. */
  onToggleSubscriptionEnabled: (id: string, enabled: boolean) => void = () => {};
  onAddSubscription: (name: string, url: string, pastePayload: string) => Promise<string> =
    async (): Promise<string> => '';
  onClose: () => void = () => {};

  // ---- local state --------------------------------------------------------
  @State addSource: AddSourceKind = AddSourceKind.URL;
  @State inputName: string = '';
  @State inputUrl: string = '';
  @State inputPaste: string = '';
  @State submitting: boolean = false;
  @State errorText: string = '';
  /** Subscription id whose refresh spinner is live ('' = none). */
  @State private refreshingId: string = '';
  /**
   * Optimistic chained-pool selection.
   *
   * The host contract is "empty `enabledSubscriptionIds` = not wired yet, so
   * every saved subscription is enabled". Without a local copy, a single
   * switch tap would have to be re-derived from an empty host list and every
   * OTHER switch would visually flip off until the host echoed a selection
   * (which Stage-1 hosts never do). So the sheet keeps its own concrete list
   * and only yields authority back to the host once it sends a non-empty one.
   */
  @State private poolEnabledIds: Array<string> = [];
  /** True while `poolEnabledIds` reflects local taps rather than the host. */
  @State private poolSelectionLocal: boolean = false;

  /** Node count captured when the refresh started (detects completion). */
  private refreshStartCount: number = -1;
  private refreshTimer: number = -1;
  /** True after unmount — async continuations must not mutate state. */
  private disposed: boolean = false;

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearRefreshTimer();
  }

  private clearRefreshTimer(): void {
    if (this.refreshTimer !== -1) {
      clearTimeout(this.refreshTimer);
      this.refreshTimer = -1;
    }
  }

  private finishRefresh(): void {
    this.clearRefreshTimer();
    this.refreshingId = '';
    this.refreshStartCount = -1;
  }

  /**
   * Host snapshot arrived: a node-count change (or a deleted record) means
   * the refresh completed, so the per-row spinner can stop.
   */
  private onSubscriptionsChanged(): void {
    if (this.refreshingId.length === 0) {
      return;
    }
    for (let i = 0; i < this.subscriptions.length; i++) {
      const record: SubscriptionRecord = this.subscriptions[i];
      if (record.id === this.refreshingId) {
        if (record.nodeCount !== this.refreshStartCount) {
          this.finishRefresh();
        }
        return;
      }
    }
    this.finishRefresh();
  }

  private beginRefresh(record: SubscriptionRecord): void {
    this.refreshingId = record.id;
    this.refreshStartCount = record.nodeCount;
    this.onRefreshSubscription(record.id);
    this.clearRefreshTimer();
    // The host gives no completion callback; nodeCount @Watch normally clears
    // the spinner, and this safety window covers a no-op refresh.
    this.refreshTimer = setTimeout(() => {
      this.refreshTimer = -1;
      this.refreshingId = '';
    }, REFRESH_SPINNER_TIMEOUT_MS);
  }

  /** Confirms before deleting a subscription (name shown in the dialog). */
  private confirmDelete(record: SubscriptionRecord): void {
    const params: AlertDialogParamWithButtons = {
      title: '删除订阅',
      message: '确定删除「' + record.name + '」？该订阅的节点将一并移除。',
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
          this.onDeleteSubscription(record.id);
        }
      }
    };
    this.getUIContext().showAlertDialog(params);
  }

  private async validateAndSubmit(): Promise<void> {
    const name: string = this.inputName.trim();
    this.errorText = '';
    if (name.length === 0) {
      this.errorText = '请先填写订阅名称';
      return;
    }
    let url: string = '';
    let payload: string = '';
    if (this.addSource === AddSourceKind.URL) {
      url = this.inputUrl.trim();
      if (url.length === 0) {
        this.errorText = '请粘贴订阅链接';
        return;
      }
      if (url.indexOf('http://') !== 0 && url.indexOf('https://') !== 0) {
        this.errorText = '订阅链接必须以 http:// 或 https:// 开头';
        return;
      }
    } else {
      payload = this.inputPaste.trim();
      if (payload.length === 0) {
        this.errorText = '请粘贴 YAML 配置或节点 URI';
        return;
      }
    }
    this.submitting = true;
    this.errorText = '';
    try {
      const err: string = await this.onAddSubscription(name, url, payload);
      if (this.disposed) {
        return;
      }
      if (err.length > 0) {
        this.errorText = sanitizeSubscriptionErrorText(err);
      } else {
        this.inputName = '';
        this.inputUrl = '';
        this.inputPaste = '';
      }
    } catch (e) {
      if (!this.disposed) {
        // Code/message only — never JSON.stringify (it can embed the URL).
        this.errorText = sanitizeSubscriptionErrorText(
          e instanceof Error ? e.message : '添加订阅失败');
      }
    } finally {
      if (!this.disposed) {
        this.submitting = false;
      }
    }
  }

  // ---- mode-aware helpers -------------------------------------------------

  /**
   * Host selection arrived. A non-empty host list is authoritative and
   * retires the optimistic local copy; an empty one means "still unwired",
   * so local taps (if any) keep the sheet stable instead of snapping every
   * switch back on.
   */
  private onEnabledIdsChanged(): void {
    if (this.enabledSubscriptionIds.length > 0) {
      this.poolSelectionLocal = false;
      this.poolEnabledIds = [];
    }
  }

  /**
   * Effective chained-pool selection: local optimistic taps win while the
   * host has not echoed a non-empty selection; otherwise the host is truth.
   * An EMPTY result is a real "nothing enabled" state here (the default-all
   * compatibility rule is applied by the pure helpers only for the host prop).
   */
  private effectivePoolEnabledIds(): Array<string> {
    if (this.poolSelectionLocal) {
      return this.poolEnabledIds;
    }
    return this.enabledSubscriptionIds;
  }

  /** Section header: chained pool summary vs standard single-select summary. */
  private headerSummaryText(): string {
    return formatSubscriptionHeaderSummary(this.isChainedMode, this.subscriptions,
      this.effectivePoolEnabledIds(), this.activeSubscriptionId, !this.poolSelectionLocal);
  }

  /** True when this subscription is a member of the chained transit pool. */
  private isPoolEnabled(id: string): boolean {
    return isSubscriptionEnabledInPool(id, this.subscriptions,
      this.effectivePoolEnabledIds(), !this.poolSelectionLocal);
  }

  /** Toggle guard: programmatic snapshot echoes must never re-fire the host. */
  private onPoolToggle(record: SubscriptionRecord, isOn: boolean): void {
    if (isOn === this.isPoolEnabled(record.id)) {
      return;
    }
    // Materialize the CURRENT visual state first (the unwired host default is
    // "all enabled"), then flip just this one id.
    const next: Array<string> = [];
    for (let i = 0; i < this.subscriptions.length; i++) {
      const id: string = this.subscriptions[i].id;
      const enabledAfterTap: boolean = id === record.id ? isOn : this.isPoolEnabled(id);
      if (enabledAfterTap) {
        next.push(id);
      }
    }
    this.poolEnabledIds = next;
    this.poolSelectionLocal = true;
    this.onToggleSubscriptionEnabled(record.id, isOn);
  }

  /** AA-safe ink for the `✓ 使用中` status pill (both themes). */
  private statusInk(): string {
    return this.darkMode ? ProxyUiColors.success(true) : STATUS_INK_LIGHT;
  }

  /** AA-safe ink for the outlined `切换` action (both themes). */
  private actionInk(): string {
    return this.darkMode ? ACTION_INK_DARK : ACTION_INK_LIGHT;
  }

  /** AA-safe ink for the soft `更新` / `更新中` action (both themes). */
  private refreshInk(): string {
    return this.darkMode ? ACTION_INK_DARK : ACTION_INK_LIGHT;
  }

  /** AA-safe ink for the soft destructive `删除` action (both themes). */
  private dangerInk(): string {
    return this.darkMode ? ProxyUiColors.danger(true) : DANGER_INK_LIGHT;
  }

  /** Card identity key — every rendered state that changes the UI is in it. */
  private cardKey(record: SubscriptionRecord): string {
    const enabledFlag: string = this.isChainedMode
      ? (this.isPoolEnabled(record.id) ? 'e' : 'd') : 's';
    return record.id + '_' + record.nodeCount.toString()
      + '_' + (this.isChainedMode ? 'c' : 'n')
      + '_' + enabledFlag
      + '_' + (record.id === this.activeSubscriptionId ? 'a' : 'i')
      + '_' + (record.id === this.refreshingId ? 'r' : 'i')
      + '_' + record.name;
  }

  // ---- shared card pieces -------------------------------------------------

  /** Compact refresh action (spinner variant while this row is refreshing). */
  @Builder
  refreshAction(record: SubscriptionRecord) {
    if (this.refreshingId === record.id) {
      Row({ space: 4 }) {
        LoadingProgress()
          .width(11)
          .height(11)
          .color(ProxyUiColors.primary(this.darkMode))
        Text('更新中')
          .fontSize(12)
          .fontColor(this.refreshInk())
          .maxLines(1)
      }
      .height(28)
      .padding({ left: 8, right: 8 })
      .borderRadius(7)
      .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
      .alignItems(VerticalAlign.Center)
      .accessibilityText('正在更新订阅 ' + record.name)
    } else {
      Button('更新')
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.refreshInk())
        .backgroundColor(ProxyUiColors.primarySoft(this.darkMode))
        .borderRadius(7)
        .height(28)
        .padding({ left: 10, right: 10 })
        .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
        .enabled(!this.submitting)
        .accessibilityText('更新订阅 ' + record.name)
        .onClick(() => this.beginRefresh(record))
    }
  }

  /** Compact destructive action. */
  @Builder
  deleteAction(record: SubscriptionRecord) {
    Button('删除')
      .fontSize(12)
      .fontWeight(FontWeight.Medium)
      .fontColor(this.dangerInk())
      .backgroundColor(ProxyUiColors.dangerSoft(this.darkMode))
      .borderRadius(7)
      .height(28)
      .padding({ left: 10, right: 10 })
      .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
      .enabled(!this.submitting)
      .accessibilityText('删除订阅 ' + record.name)
      .onClick(() => this.confirmDelete(record))
  }

  /** Name + node-count caption column shared by both modes. */
  @Builder
  cardIdentity(record: SubscriptionRecord) {
    Column({ space: 1 }) {
      Text(record.name)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.identityNameColor(record))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
      Text(record.nodeCount.toString() + ' 个节点')
        .fontSize(12)
        .fontColor(this.identityCaptionColor(record))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
  }

  /**
   * Name ink. In chained mode an EXCLUDED pool member dims to the AA-safe
   * secondary ink (never opacity, which would drop below 4.5:1); standard
   * mode always uses primary ink.
   */
  private identityNameColor(record: SubscriptionRecord): string {
    if (this.isChainedMode && !this.isPoolEnabled(record.id)) {
      return ProxyUiColors.textSecondary(this.darkMode);
    }
    return ProxyUiColors.text(this.darkMode);
  }

  /** Caption ink, dimmed one AA-safe step for an excluded pool member. */
  private identityCaptionColor(record: SubscriptionRecord): string {
    if (this.isChainedMode && !this.isPoolEnabled(record.id)) {
      return ProxyUiColors.textTertiary(this.darkMode);
    }
    return ProxyUiColors.textSecondary(this.darkMode);
  }

  /** Bottom action row (right-aligned 更新 · 删除). */
  @Builder
  cardActions(record: SubscriptionRecord) {
    Row({ space: 6 }) {
      Blank()
      this.refreshAction(record)
      this.deleteAction(record)
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
  }

  // ---- chained mode card: native pool Toggle ------------------------------

  @Builder
  chainedCard(record: SubscriptionRecord) {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        // Narrow primary accent marks an INCLUDED pool member; an excluded
        // one keeps a transparent spacer so the text column never shifts.
        Column()
          .width(3)
          .height(30)
          .borderRadius(2)
          .backgroundColor(this.isPoolEnabled(record.id)
            ? ProxyUiColors.primary(this.darkMode) : Color.Transparent)

        Column() {
          this.cardIdentity(record)
        }
        .layoutWeight(1)
        Toggle({ type: ToggleType.Switch, isOn: this.isPoolEnabled(record.id) })
          .selectedColor(ProxyUiColors.primary(this.darkMode))
          .accessibilityText(record.name
            + (this.isPoolEnabled(record.id) ? '，已加入链式前置池' : '，未加入链式前置池'))
          .onChange((isOn: boolean) => this.onPoolToggle(record, isOn))
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.cardActions(record)
    }
    .width('100%')
    .padding({ left: 8, right: 10, top: 8, bottom: 8 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .border({ width: CARD_BORDER, color: ProxyUiColors.divider(this.darkMode) })
  }

  // ---- standard mode card: single-select status vs switch action ----------

  @Builder
  standardCard(record: SubscriptionRecord) {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        // Crisp left accent on the active subscription (not color-only: the
        // `✓ 使用中` pill below repeats the state as text).
        Column()
          .width(3)
          .height(30)
          .borderRadius(2)
          .backgroundColor(record.id === this.activeSubscriptionId
            ? ProxyUiColors.primary(this.darkMode) : Color.Transparent)

        // Tapping the identity area of an inactive card switches to it (the
        // outlined 切换 button remains the explicit, discoverable action).
        Column() {
          this.cardIdentity(record)
        }
        .layoutWeight(1)
        .accessibilityText(record.id === this.activeSubscriptionId
          ? record.name + '，当前使用中' : record.name + '，点击切换为使用')
        .onClick(() => {
          if (record.id !== this.activeSubscriptionId) {
            this.onActivateSubscription(record.id);
          }
        })

        if (record.id === this.activeSubscriptionId) {
          // Status indicator, NOT a button: soft success fill, success ink.
          Text('✓ 使用中')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.statusInk())
            .backgroundColor(ProxyUiColors.successSoft(this.darkMode))
            .borderRadius(8)
            .padding({ left: 8, right: 8, top: 3, bottom: 3 })
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .accessibilityText(record.name + '，当前使用中')
        } else {
          // Explicit outlined ACTION — visually distinct from the status pill.
          Button('切换')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.actionInk())
            .backgroundColor(Color.Transparent)
            .border({ width: 1, color: this.actionInk() })
            .borderRadius(8)
            .height(30)
            .constraintSize({ minWidth: 52 })
            .padding({ left: 10, right: 10 })
            .responseRegion({ x: 0, y: -7, width: '100%', height: 44 })
            .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
            .enabled(!this.submitting)
            .accessibilityText('切换为使用订阅 ' + record.name)
            .onClick(() => this.onActivateSubscription(record.id))
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      this.cardActions(record)
    }
    .width('100%')
    .padding({ left: 8, right: 10, top: 8, bottom: 8 })
    .borderRadius(CARD_RADIUS)
    .backgroundColor(ProxyUiColors.field(this.darkMode))
    .border({
      width: record.id === this.activeSubscriptionId ? 1 : CARD_BORDER,
      color: record.id === this.activeSubscriptionId ? ProxyUiColors.primary(this.darkMode)
        : ProxyUiColors.divider(this.darkMode)
    })
  }

  build() {
    Column() {
      // Header
      Row() {
        Text('管理订阅')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor(ProxyUiColors.text(this.darkMode))
          .layoutWeight(1)
        Button('完成')
          .fontSize(14)
          .fontColor(ProxyUiColors.primary(this.darkMode))
          .backgroundColor(Color.Transparent)
          .padding({ left: 8, right: 8 })
          .labelStyle({ maxLines: 1, overflow: TextOverflow.Ellipsis })
          .accessibilityText('关闭订阅管理')
          .onClick(() => this.onClose())
      }
      .width('100%')
      .padding({ left: 16, right: 12, top: 14, bottom: 6 })

      Scroll() {
        Column({ space: 10 }) {
          // Saved subscriptions — one left-aligned elevated card.
          Column({ space: 8 }) {
            Text(this.subscriptions.length > 0 ? this.headerSummaryText()
              : EMPTY_SUBSCRIPTION_HEADER)
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .lineHeight(19)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText(this.subscriptions.length > 0
                ? this.headerSummaryText() : EMPTY_SUBSCRIPTION_HEADER)

            if (this.subscriptions.length === 0) {
              Text('暂无订阅')
                .fontSize(13)
                .fontColor(ProxyUiColors.textTertiary(this.darkMode))
            } else {
              ForEach(this.subscriptions, (record: SubscriptionRecord) => {
                if (this.isChainedMode) {
                  this.chainedCard(record)
                } else {
                  this.standardCard(record)
                }
              }, (record: SubscriptionRecord) => this.cardKey(record))
            }
          }
          .width('100%')
          .padding(12)
          .borderRadius(CARD_RADIUS)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .alignItems(HorizontalAlign.Start)

          // Add form — matching left-aligned elevated card.
          Column({ space: 8 }) {
            Text('添加订阅')
              .fontSize(15)
              .fontWeight(FontWeight.Bold)
              .fontColor(ProxyUiColors.text(this.darkMode))
              .maxLines(1)

            Text('支持直接导入 Clash 订阅链接、YAML、Base64 或节点链接；多订阅自动合并入池')
              .fontSize(12)
              .lineHeight(17)
              .fontColor(ProxyUiColors.textTertiary(this.darkMode))
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .width('100%')
              .accessibilityText('订阅导入说明：支持 Clash 链接、YAML、Base64 或节点链接，多订阅自动合并入池')

            // Full-width neutral segmented source selector (never a floating
            // pair of chips): solid brand blue stays reserved for the CTA.
            SegmentedBar({
              options: SUBSCRIPTION_SOURCE_SEGMENTS,
              selectedValue: this.addSource,
              barHeight: 34,
              segmentFontSize: 12,
              onSelect: (value: string) => {
                this.addSource = value === AddSourceKind.PASTE
                  ? AddSourceKind.PASTE : AddSourceKind.URL;
                this.errorText = '';
              }
            })

            TextInput({ placeholder: '订阅名称', text: this.inputName })
              .fontSize(14)
              .height(40)
              .backgroundColor(ProxyUiColors.field(this.darkMode))
              .fontColor(ProxyUiColors.text(this.darkMode))
              .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
              .borderRadius(10)
              .padding({ left: 12, right: 12 })
              .accessibilityText('订阅名称输入框')
              .onChange((value: string) => {
                this.inputName = value;
              })

            if (this.addSource === AddSourceKind.URL) {
              TextInput({ placeholder: 'Clash 订阅链接 (https://…)', text: this.inputUrl })
                .fontSize(14)
                .height(40)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(10)
                .padding({ left: 12, right: 12 })
                .accessibilityText('订阅链接输入框')
                .onChange((value: string) => {
                  this.inputUrl = value;
                })
            } else {
              TextArea({ placeholder: '粘贴 Clash YAML / Base64 / 节点 URI', text: this.inputPaste })
                .fontSize(13)
                .height(96)
                .backgroundColor(ProxyUiColors.field(this.darkMode))
                .fontColor(ProxyUiColors.text(this.darkMode))
                .border({ width: 0.5, color: ProxyUiColors.divider(this.darkMode) })
                .borderRadius(10)
                .padding({ left: 12, right: 12, top: 8 })
                .accessibilityText('订阅配置粘贴框')
                .onChange((value: string) => {
                  this.inputPaste = value;
                })
            }

            if (this.errorText.length > 0) {
              ErrorBanner({ message: this.errorText })
            }

            if (this.submitting) {
              Row({ space: 10 }) {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color(ProxyUiColors.primary(this.darkMode))
                Text('正在添加…')
                  .fontSize(13)
                  .fontColor(ProxyUiColors.textSecondary(this.darkMode))
              }
              .width('100%')
              .justifyContent(FlexAlign.Center)
            }

            PrimaryButton({
              label: this.submitting ? '添加中…' : '添加订阅',
              isEnabled: !this.submitting,
              buttonHeight: 40,
              buttonRadius: 10,
              onButtonClick: () => this.validateAndSubmit()
            })
          }
          .width('100%')
          .padding(12)
          .borderRadius(CARD_RADIUS)
          .backgroundColor(ProxyUiColors.card(this.darkMode))
          .alignItems(HorizontalAlign.Start)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 4, bottom: 24 })
      }
      .align(Alignment.Top)
      .layoutWeight(1)
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(ProxyUiColors.bg(this.darkMode))
  }
}
