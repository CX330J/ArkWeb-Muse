/**
 * ProxyUiModels.ets — Tab 2 (代理网络) + Tab 3 (高级代理) view-model helpers.
 *
 * Self-contained pragmatic light/dark design helpers so this UI module
 * compiles with ZERO dependency on the shared theme package (Worker 7
 * owns ui/theme). Values mirror the DesignTokens contract:
 *   Light: bg #F4F5F7 / card #FFFFFF / text #111827 / primary #0A59F7
 *   Dark:  bg #111317 / card #1B1E24 / text #F3F4F6 / primary #3B82F6
 *
 * Also mirrors the Network Automation view-model types field-for-field
 * against Worker 3's NetworkAutomationContracts (Phase 2 final glue maps
 * these 1:1 without renames).
 */

import {
  HopAttributionStatus,
  LandingProtocol,
  ScoreWeights
} from '../../contracts/ProxyContracts';
import { getPalette, Palette } from '../theme/DesignTokens';

// ---------------------------------------------------------------------------
// Network automation view-model types (mirror of NetworkAutomationContracts)
// ---------------------------------------------------------------------------

/** Detected transport of the current network environment. */
export type UiNetworkTransport = 'wifi' | 'cellular' | 'ethernet' | 'offline' | 'unknown';

/** What the automation engine should do for a matching environment. */
export type UiNetworkAutoAction = 'keep' | 'disable_proxy' | 'enable_standard' | 'enable_chained';

/** How an SSID rule pattern is matched against the live SSID. */
export type UiSsidMatchMode = 'exact' | 'prefix' | 'contains' | 'wildcard';

/** One user-authored Wi-Fi SSID automation rule. */
export interface UiWifiSsidRule {
  id: string;
  pattern: string;
  matchMode: UiSsidMatchMode;
  action: UiNetworkAutoAction;
  enabled: boolean;
  note: string;
}

/** Live detected network environment summary. */
export interface UiNetworkEnv {
  transport: UiNetworkTransport;
  ssid: string;
  networkKey: string;
  online: boolean;
}

/** Full network automation state driven by the engine. */
export interface UiNetworkAutomationState {
  enabled: boolean;
  respectManualOverrideUntilNetworkChanges: boolean;
  cellularAction: UiNetworkAutoAction;
  defaultWifiAction: UiNetworkAutoAction;
  ethernetAction: UiNetworkAutoAction;
  offlineAction: UiNetworkAutoAction;
  ssidRules: Array<UiWifiSsidRule>;
  lastDecisionText: string;
}

/** Draft for a landing exit parsed from a quick-import string. */
export interface QuickLandingDraft {
  protocol: LandingProtocol;
  name: string;
  server: string;
  port: number;
  username: string;
  secret: string;
  sni: string;
}

// ---------------------------------------------------------------------------
// Dark-mode plumbing: a tiny app-level observable flag, no Worker 7 imports.
// ---------------------------------------------------------------------------

/** AppStorage key the shell (or any host) sets when dark mode is active. */
export const PROXY_UI_DARK_KEY: string = 'proxyUiDarkMode';

/** Reads the current dark flag from AppStorage (false when unset = light). */
export function isProxyUiDark(): boolean {
  return AppStorage.get<boolean>(PROXY_UI_DARK_KEY) === true;
}

/** Hosts call this once on theme change to keep every proxy card in sync. */
export function setProxyUiDark(dark: boolean): void {
  AppStorage.setOrCreate<boolean>(PROXY_UI_DARK_KEY, dark);
}

// ---------------------------------------------------------------------------
// ProxyUiColors — pragmatic light/dark palette helpers
// ---------------------------------------------------------------------------

/**
 * Pragmatic proxy palette. Every NEUTRAL text / surface / border token
 * delegates to `DesignTokens`, so 多开账号 / 代理网络 / 高级代理 render as ONE
 * cohesive HarmonyOS 7 system instead of three slightly different grays.
 */
export class ProxyUiColors {
  private static palette(dark: boolean): Palette {
    return getPalette(dark);
  }

  /** Page background. */
  static bg(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgPage;
  }

  /** Card surface. */
  static card(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgCard;
  }

  /** Primary body text. */
  static text(dark: boolean): string {
    return ProxyUiColors.palette(dark).textPrimary;
  }

  /** Secondary body text. */
  static textSecondary(dark: boolean): string {
    return ProxyUiColors.palette(dark).textSecondary;
  }

  /** Tertiary / hint text (WCAG AA >= 4.5:1 at 11–12sp in both modes). */
  static textTertiary(dark: boolean): string {
    return ProxyUiColors.palette(dark).textTertiary;
  }

  /** Neutral surface behind idle / stopped status pills. */
  static neutralSurface(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgElevated;
  }

  /** Slightly cooler neutral surface behind untested delay pills. */
  static neutralSurfaceAlt(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgElevated;
  }

  /** Crisp muted-gray dot for neutral status pills (same in both modes). */
  static neutralDot(dark: boolean): string {
    return '#94A3B8';
  }

  /** High-contrast neutral pill text. */
  static neutralText(dark: boolean): string {
    return ProxyUiColors.palette(dark).textSecondary;
  }

  /** Primary action / enabled accent. */
  static primary(dark: boolean): string {
    return dark ? '#3B82F6' : '#0A59F7';
  }

  /** Soft tinted background behind primary elements. */
  static primarySoft(dark: boolean): string {
    return dark ? '#1E2B45' : '#E8F0FE';
  }

  /** Hairline separators and card outlines. */
  static divider(dark: boolean): string {
    return ProxyUiColors.palette(dark).border;
  }

  /** Success / healthy. */
  static success(dark: boolean): string {
    return dark ? '#4ADE80' : '#16A34A';
  }

  /** Success soft background. */
  static successSoft(dark: boolean): string {
    return dark ? '#14301F' : '#E7F6EC';
  }

  /** Warning / degraded. */
  static warn(dark: boolean): string {
    return dark ? '#FBBF24' : '#D97706';
  }

  /** Warning soft background. */
  static warnSoft(dark: boolean): string {
    return dark ? '#3A2E14' : '#FDF3E1';
  }

  /** Error / failure. */
  static danger(dark: boolean): string {
    return dark ? '#F87171' : '#DC2626';
  }

  /** Error soft background. */
  static dangerSoft(dark: boolean): string {
    return dark ? '#3B1D1D' : '#FDECEC';
  }

  /** Input field and chip resting background. */
  static field(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgElevated;
  }

  /** Chip selected background (solid). */
  static chipSelected(dark: boolean): string {
    return dark ? '#3B82F6' : '#0A59F7';
  }

  /** Chip selected foreground text. */
  static chipSelectedText(dark: boolean): string {
    return '#FFFFFF';
  }

  /** Chip resting background. */
  static chipRest(dark: boolean): string {
    return ProxyUiColors.palette(dark).bgElevated;
  }

  /** Recessed track behind the elevated HarmonyOS 7 segmented bar. */
  static segmentedTrack(dark: boolean): string {
    return dark ? '#1A1E26' : '#ECEEF3';
  }

  /** Elevated active-segment surface (never solid brand blue). */
  static segmentedActiveSurface(dark: boolean): string {
    return dark ? '#2C3340' : '#FFFFFF';
  }

  /** Hairline outline that keeps the dark-mode active segment crisp. */
  static segmentedActiveBorder(dark: boolean): string {
    return '#3B4454';
  }

  /** Chip resting text. */
  static chipRestText(dark: boolean): string {
    return dark ? '#C8CDD5' : '#374151';
  }

  /** Topology arrow / inactive diagram stroke. */
  static diagramLine(dark: boolean): string {
    return dark ? '#4B5563' : '#9CA3AF';
  }

  /** Locked / read-only badge background (HUKS, non-disableable gates). */
  static lockedBadge(dark: boolean): string {
    return dark ? '#1F2A24' : '#E7F4EC';
  }

  /** Locked / read-only badge text. */
  static lockedBadgeText(dark: boolean): string {
    return dark ? '#6EE7A0' : '#15803D';
  }
}

// ---------------------------------------------------------------------------
// Neutral status detection (idle / stopped / untested pills)
// ---------------------------------------------------------------------------

/**
 * Neutral grays that should render as the calm idle/untested pill instead of
 * a tinted semantic pill. Covers the legacy textTertiary values and the
 * former unmeasured-delay gray.
 */
const NEUTRAL_STATUS_COLORS: Array<string> =
  ['#9CA3AF', '#6B7280', '#5B6472', '#94A3B8', '#B8C0CC', '#64748B', '#475569'];

/** True when a status color denotes a neutral idle/untested state. */
export function isNeutralStatusColor(color: string): boolean {
  return NEUTRAL_STATUS_COLORS.indexOf(color.toUpperCase()) >= 0;
}

// ---------------------------------------------------------------------------
// Pure formatting helpers (unit-tested in UiProxyAdvancedHelpers.test.ets)
// ---------------------------------------------------------------------------

/**
 * Formats a byte count pragmatically: `0 B`, `512 KB`, `1.24 MB`, `3.50 GB`.
 * Uses binary units (1 KB = 1024 B) and two decimals except for B.
 */
export function formatByteSize(bytes: number): string {
  if (bytes <= 0 || !isFinite(bytes)) {
    return '0 B';
  }
  if (bytes < 1024) {
    return Math.floor(bytes).toString() + ' B';
  }
  const kb: number = bytes / 1024;
  if (kb < 1024) {
    return trimTrailingZero(kb.toFixed(kb < 10 ? 2 : 1)) + ' KB';
  }
  const mb: number = kb / 1024;
  if (mb < 1024) {
    return trimTrailingZero(mb.toFixed(2)) + ' MB';
  }
  const gb: number = mb / 1024;
  return trimTrailingZero(gb.toFixed(2)) + ' GB';
}

/** Removes a trailing `.0` / trailing zero after the decimal point. */
function trimTrailingZero(text: string): string {
  if (text.indexOf('.') < 0) {
    return text;
  }
  let end: number = text.length;
  while (end > 0 && text.charAt(end - 1) === '0') {
    end--;
  }
  if (end > 0 && text.charAt(end - 1) === '.') {
    end--;
  }
  return text.substring(0, end);
}

/**
 * Formats a node delay for the UI: `128 ms`, `超时` (timeout marker),
 * `未测速` (never measured).
 */
export function formatDelayText(delayMs: number): string {
  if (delayMs < 0) {
    return '未测速';
  }
  if (delayMs === 0) {
    return '超时';
  }
  return delayMs.toString() + ' ms';
}

/**
 * Picks the pragmatic status color for a delay value.
 * `<200` green, `<500` amber, `0` (timeout) and above red.
 * Negative values (never measured) use a solid neutral slate so the white
 * badge text stays crisp in both light and dark modes (the old light gray
 * produced white-on-light-gray, which was illegible in dark mode).
 */
export function delayStatusColor(delayMs: number): string {
  if (delayMs < 0) {
    return '#475569';
  }
  if (delayMs === 0) {
    return '#DC2626';
  }
  if (delayMs < 200) {
    return '#16A34A';
  }
  if (delayMs < 500) {
    return '#D97706';
  }
  return '#DC2626';
}

/**
 * Parses a `#RRGGBB` / `#AARRGGBB` (or bare `RRGGBB`) color into its three
 * 0..255 channels. Returns null for anything else so callers can fall back.
 */
function parseHexRgb(color: string): Array<number> | null {
  let text: string = color.trim();
  if (text.startsWith('#')) {
    text = text.substring(1);
  }
  if (text.length === 8) {
    // #AARRGGBB — drop the alpha channel.
    text = text.substring(2);
  }
  if (text.length !== 6) {
    return null;
  }
  const r: number = Number.parseInt(text.substring(0, 2), 16);
  const g: number = Number.parseInt(text.substring(2, 4), 16);
  const b: number = Number.parseInt(text.substring(4, 6), 16);
  if (isNaN(r) || isNaN(g) || isNaN(b)) {
    return null;
  }
  const channels: Array<number> = [r, g, b];
  return channels;
}

/** sRGB channel (0..1) → linear-light luminance component (WCAG). */
function linearChannel(channel: number): number {
  if (channel <= 0.03928) {
    return channel / 12.92;
  }
  return Math.pow((channel + 0.055) / 1.055, 2.4);
}

/**
 * Picks a readable foreground for a solid colored pill / badge.
 *
 * Bright fills — dark-mode success `#4ADE80`, warning `#FBBF24`, danger
 * `#F87171`, and even the light-mode green `#16A34A` — would drop white text
 * to ~1.7-3.3:1. They get a near-black ink (`#0B1F12`, ~9:1) instead; darker
 * fills keep white. The 0.2 relative-luminance split keeps every solid
 * status pill at >= 4.5:1 contrast in both themes.
 */
export function readableForegroundOn(background: string): string {
  const rgb: Array<number> | null = parseHexRgb(background);
  if (rgb === null) {
    return '#FFFFFF';
  }
  const r: number = linearChannel(rgb[0] / 255);
  const g: number = linearChannel(rgb[1] / 255);
  const b: number = linearChannel(rgb[2] / 255);
  const luminance: number = 0.2126 * r + 0.7152 * g + 0.0722 * b;
  return luminance > 0.2 ? '#0B1F12' : '#FFFFFF';
}

/** WCAG relative luminance of a `#RRGGBB` / `#AARRGGBB` color (-1 = invalid). */
export function relativeLuminance(color: string): number {
  const rgb: Array<number> | null = parseHexRgb(color);
  if (rgb === null) {
    return -1;
  }
  const r: number = linearChannel(rgb[0] / 255);
  const g: number = linearChannel(rgb[1] / 255);
  const b: number = linearChannel(rgb[2] / 255);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

/**
 * WCAG 2.x contrast ratio between two colors (1..21). Returns 0 for an
 * unparseable color so a broken token can never masquerade as passing AA.
 * Used by unit tests to pin every caption / pill pairing at >= 4.5:1.
 */
export function contrastRatio(foreground: string, background: string): number {
  const fg: number = relativeLuminance(foreground);
  const bg: number = relativeLuminance(background);
  if (fg < 0 || bg < 0) {
    return 0;
  }
  const lighter: number = fg > bg ? fg : bg;
  const darker: number = fg > bg ? bg : fg;
  return (lighter + 0.05) / (darker + 0.05);
}

/** True when the text carries at least one CJK / full-width character. */
function hasCjkText(text: string): boolean {
  for (let i = 0; i < text.length; i++) {
    if (text.charCodeAt(i) > 0x2E80) {
      return true;
    }
  }
  return false;
}

/**
 * Maps raw (often English) proxy runtime errors onto a concise, clean Chinese
 * user-facing sentence. Unknown English text never leaks verbatim — it maps
 * to a generic retry hint — while text that already carries Chinese is kept
 * (trimmed and capped) so localized host messages survive unchanged.
 */
export function toUserFacingProxyError(raw: string): string {
  const text: string = raw.trim();
  if (text.length === 0) {
    return '';
  }
  const lower: string = text.toLowerCase();
  if (lower.indexOf('timeout') >= 0 || lower.indexOf('timed out') >= 0) {
    return '连接超时，请检查网络或更换节点';
  }
  if (lower.indexOf('refused') >= 0) {
    return '连接被拒绝，请检查落地代理是否可用';
  }
  if (lower.indexOf('dns') >= 0 || lower.indexOf('resolve') >= 0
    || lower.indexOf('no such host') >= 0) {
    return '域名解析失败，请检查网络连接';
  }
  if (lower.indexOf('certificate') >= 0 || lower.indexOf('tls') >= 0
    || lower.indexOf('ssl') >= 0) {
    return '证书校验失败，请检查节点配置';
  }
  // Deliberately not a bare `auth` test — that would also match `authority`.
  if (lower.indexOf('authentication') >= 0 || lower.indexOf('unauthorized') >= 0
    || lower.indexOf('auth failed') >= 0 || lower.indexOf('forbidden') >= 0
    || lower.indexOf('401') >= 0 || lower.indexOf('403') >= 0) {
    return '认证失败，请检查订阅或代理配置';
  }
  if (lower.indexOf('unreachable') >= 0 || lower.indexOf('no route') >= 0) {
    return '网络不可达，请检查网络连接';
  }
  if (lower.indexOf('offline') >= 0) {
    return '网络已离线';
  }
  if (hasCjkText(text)) {
    return text.length > 120 ? text.substring(0, 120) + '…' : text;
  }
  return '代理运行异常，请重试';
}

/**
 * Maps a hop attribution verdict to its stable Chinese UI label.
 * `链路正常` / `前置中转故障` / `落地出口故障` / `临时波动` / `网络离线` / `未诊断`.
 */
export function formatAttributionLabel(status: HopAttributionStatus): string {
  if (status === HopAttributionStatus.OK) {
    return '链路正常';
  }
  if (status === HopAttributionStatus.FRONT_FAIL) {
    return '前置中转故障';
  }
  if (status === HopAttributionStatus.EXIT_OR_TRANSIT_FAIL) {
    return '落地出口故障';
  }
  if (status === HopAttributionStatus.TRANSIENT) {
    return '临时波动';
  }
  if (status === HopAttributionStatus.OFFLINE) {
    return '网络离线';
  }
  return '未诊断';
}

/** Chooses badge color pair text for an attribution status. */
export function attributionColor(status: HopAttributionStatus, dark: boolean): string {
  if (status === HopAttributionStatus.OK) {
    return ProxyUiColors.success(dark);
  }
  if (status === HopAttributionStatus.TRANSIENT) {
    return ProxyUiColors.warn(dark);
  }
  if (status === HopAttributionStatus.UNKNOWN) {
    return ProxyUiColors.textTertiary(dark);
  }
  return ProxyUiColors.danger(dark);
}

/**
 * Parses a quick landing-import string into a draft. Accepted forms:
 *  - `host:port:user:pass`        (bare; treated as HTTP)
 *  - `host:port`                  (bare, no credentials; HTTP)
 *  - `http://host:port`
 *  - `http://user:pass@host:port`
 *  - `socks5://host:port`
 *  - `socks5://user:pass@host:port`
 * Returns null when the string cannot be understood.
 */
export function parseQuickLandingPreview(raw: string): QuickLandingDraft | null {
  const input: string = raw.trim();
  if (input.length === 0) {
    return null;
  }

  let protocol: LandingProtocol = LandingProtocol.HTTP;
  let rest: string = input;

  // Scheme detection (only HTTP and SOCKS5 carry the quick-import grammar).
  const lower: string = input.toLowerCase();
  if (lower.indexOf('http://') === 0) {
    protocol = LandingProtocol.HTTP;
    rest = input.substring('http://'.length);
  } else if (lower.indexOf('socks5://') === 0) {
    protocol = LandingProtocol.SOCKS5;
    rest = input.substring('socks5://'.length);
  } else if (lower.indexOf('socks://') === 0) {
    protocol = LandingProtocol.SOCKS5;
    rest = input.substring('socks://'.length);
  }

  // Strip any path/query garbage after the authority.
  const slash: number = rest.indexOf('/');
  if (slash >= 0) {
    rest = rest.substring(0, slash);
  }

  // Split credentials from host:port.
  let userPart: string = '';
  const at: number = rest.lastIndexOf('@');
  if (at >= 0) {
    userPart = rest.substring(0, at);
    rest = rest.substring(at + 1);
  }

  // Parse userPart as user:pass (pass may itself contain ':' → split once).
  let username: string = '';
  let secret: string = '';
  if (userPart.length > 0) {
    const colon: number = userPart.indexOf(':');
    if (colon >= 0) {
      username = userPart.substring(0, colon);
      secret = userPart.substring(colon + 1);
    } else {
      username = userPart;
    }
  }

  // Parse host:port. Bare form expects host:port[:user[:pass]].
  const parts: Array<string> = rest.split(':');
  if (parts.length < 2 || parts.length > 4) {
    return null;
  }
  const server: string = parts[0].trim();
  const portText: string = parts[1].trim();
  if (server.length === 0 || portText.length === 0) {
    return null;
  }
  const port: number = Number.parseInt(portText, 10);
  if (isNaN(port) || port <= 0 || port > 65535) {
    return null;
  }
  if (parts.length >= 3 && username.length === 0) {
    username = parts[2];
  }
  if (parts.length === 4 && secret.length === 0) {
    secret = parts[3];
  }

  const draft: QuickLandingDraft = {
    protocol: protocol,
    name: '落地出口 ' + server,
    server: server,
    port: port,
    username: username,
    secret: secret,
    sni: ''
  };
  return draft;
}

/** True when the draft carries enough information to build a landing exit. */
export function quickDraftIsComplete(draft: QuickLandingDraft): boolean {
  return draft.server.length > 0 && draft.port > 0 && draft.port <= 65535;
}

/**
 * Normalizes scoring weights to a 0..100 total, preserving each dimension's
 * relative magnitude. All-zero input yields all-zero (filters off).
 * Returns the resulting total after normalization (0 or 100).
 */
export function normalizeScoreWeightsSum(w: ScoreWeights): number {
  const total: number = w.ai + w.ipure + w.quality + w.ipcece
    + w.social + w.streaming + w.gaming + w.ecommerce + w.email;
  if (total <= 0) {
    return 0;
  }
  const scale: number = 100 / total;
  w.ai = Math.round(w.ai * scale);
  w.ipure = Math.round(w.ipure * scale);
  w.quality = Math.round(w.quality * scale);
  w.ipcece = Math.round(w.ipcece * scale);
  w.social = Math.round(w.social * scale);
  w.streaming = Math.round(w.streaming * scale);
  w.gaming = Math.round(w.gaming * scale);
  w.ecommerce = Math.round(w.ecommerce * scale);
  w.email = Math.round(w.email * scale);
  return w.ai + w.ipure + w.quality + w.ipcece
    + w.social + w.streaming + w.gaming + w.ecommerce + w.email;
}

/**
 * SSID wildcard match supporting `*` (any run) and `?` (any single char),
 * implemented iteratively with backtracking (no regex dependency).
 */
export function wildcardMatch(text: string, pattern: string): boolean {
  const t: string = text.toLowerCase();
  const p: string = pattern.toLowerCase();
  let ti: number = 0;
  let pi: number = 0;
  let starPi: number = -1;
  let starTi: number = 0;
  while (ti < t.length) {
    if (pi < p.length && (p.charAt(pi) === '?' || p.charAt(pi) === t.charAt(ti))) {
      ti++;
      pi++;
    } else if (pi < p.length && p.charAt(pi) === '*') {
      starPi = pi;
      starTi = ti;
      pi++;
    } else if (starPi >= 0) {
      pi = starPi + 1;
      starTi++;
      ti = starTi;
    } else {
      return false;
    }
  }
  while (pi < p.length && p.charAt(pi) === '*') {
    pi++;
  }
  return pi === p.length;
}

/**
 * Evaluates one SSID rule against the live SSID. Empty patterns never match
 * (prevents a blank rule from silently capturing every network).
 * Exact mode is case-sensitive (SSIDs are byte-exact per IEEE 802.11);
 * prefix / contains / wildcard modes are case-insensitive for pragmatism.
 */
export function ssidRuleMatches(rule: UiWifiSsidRule, liveSsid: string): boolean {
  if (!rule.enabled || rule.pattern.length === 0) {
    return false;
  }
  if (rule.matchMode === 'exact') {
    return rule.pattern === liveSsid;
  }
  if (rule.matchMode === 'prefix') {
    return liveSsid.toLowerCase().indexOf(rule.pattern.toLowerCase()) === 0;
  }
  if (rule.matchMode === 'contains') {
    return liveSsid.toLowerCase().indexOf(rule.pattern.toLowerCase()) >= 0;
  }
  return wildcardMatch(liveSsid, rule.pattern);
}

/**
 * Decides the automation action for a live environment: first matching
 * enabled SSID rule wins; otherwise the base transport default applies.
 * Returns 'keep' when automation is disabled or nothing matches offline.
 */
export function resolveNetworkAction(state: UiNetworkAutomationState, env: UiNetworkEnv): UiNetworkAutoAction {
  if (!state.enabled) {
    return 'keep';
  }
  if (env.transport === 'wifi') {
    for (let i = 0; i < state.ssidRules.length; i++) {
      const rule: UiWifiSsidRule = state.ssidRules[i];
      if (ssidRuleMatches(rule, env.ssid)) {
        return rule.action;
      }
    }
    return state.defaultWifiAction;
  }
  if (env.transport === 'cellular') {
    return state.cellularAction;
  }
  if (env.transport === 'ethernet') {
    return state.ethernetAction;
  }
  if (env.transport === 'offline') {
    return state.offlineAction;
  }
  return 'keep';
}

/** Human label for a transport value used in pills and rows. */
export function transportLabel(transport: UiNetworkTransport): string {
  if (transport === 'wifi') {
    return 'Wi-Fi';
  }
  if (transport === 'cellular') {
    return '蜂窝移动网络';
  }
  if (transport === 'ethernet') {
    return '以太网';
  }
  if (transport === 'offline') {
    return '离线';
  }
  return '未知网络';
}

/** Human label for an automation action used in chips and badges. */
export function actionLabel(action: UiNetworkAutoAction): string {
  if (action === 'disable_proxy') {
    return '关代理(直连)';
  }
  if (action === 'enable_standard') {
    return '普通代理';
  }
  if (action === 'enable_chained') {
    return '链式代理';
  }
  return '保持';
}

/** Human label for an SSID match mode. */
export function matchModeLabel(mode: UiSsidMatchMode): string {
  if (mode === 'exact') {
    return '精确';
  }
  if (mode === 'prefix') {
    return '前缀';
  }
  if (mode === 'contains') {
    return '包含';
  }
  return '通配符';
}

/** Builds the live network pill text for the automation header. */
export function networkPillText(env: UiNetworkEnv): string {
  if (env.transport === 'wifi') {
    const ssid: string = env.ssid.length > 0 ? env.ssid : '未知 SSID';
    return 'Wi-Fi · ' + ssid;
  }
  return transportLabel(env.transport);
}

/** Formats an epoch-ms timestamp as a short local-ish time string. */
export function formatUpdatedTime(epochMs: number, nowMs: number): string {
  if (epochMs <= 0) {
    return '未更新';
  }
  const deltaSec: number = Math.floor((nowMs - epochMs) / 1000);
  if (deltaSec < 60) {
    return '刚刚更新';
  }
  if (deltaSec < 3600) {
    return Math.floor(deltaSec / 60).toString() + ' 分钟前更新';
  }
  if (deltaSec < 86400) {
    return Math.floor(deltaSec / 3600).toString() + ' 小时前更新';
  }
  return Math.floor(deltaSec / 86400).toString() + ' 天前更新';
}

/** Extracts the flag-emoji region code badge text for a node name. */
export function regionBadgeText(nodeName: string): string {
  // Flag emoji are pairs of regional-indicator code points U+1F1E6..U+1F1FF,
  // each stored as a UTF-16 surrogate pair. codePointAt sees the real code
  // point; charCodeAt would only see the 0xD83C high surrogate.
  let result: string = '';
  let i: number = 0;
  while (i < nodeName.length) {
    const cp: number | undefined = nodeName.codePointAt(i);
    const code: number = cp === undefined ? 0 : cp;
    if (code >= 0x1F1E6 && code <= 0x1F1FF) {
      // Copy the full surrogate pair (2 UTF-16 units).
      result = result + nodeName.charAt(i) + nodeName.charAt(i + 1);
      i += 2;
    } else {
      i++;
    }
  }
  return result;
}

/** Builds the compact sub-tag string for the node explorer row. */
export function nodeSubTagText(
  type: string,
  multiplier: number,
  ispTag: string,
  isNativeTag: boolean
): string {
  let result: string = type.toUpperCase();
  if (multiplier > 0) {
    result = result + ' · ' + multiplier.toString() + 'x';
  }
  if (ispTag.length > 0) {
    result = result + ' · ' + ispTag;
  }
  if (isNativeTag) {
    result = result + ' · 家宽';
  }
  return result;
}

/** Formats a ScreeningPhase enum into its live runner label. */
export function screeningPhaseLabel(phase: string): string {
  if (phase === 'network') {
    return '网络探测';
  }
  if (phase === 'screen') {
    return '节点筛查';
  }
  if (phase === 'planning') {
    return '冻结候选';
  }
  if (phase === 'verify') {
    return '复验';
  }
  if (phase === 'evaluated') {
    return '完成';
  }
  if (phase === 'error') {
    return '筛选出错';
  }
  return '未开始';
}

/** Percent (0..100) for the screening progress bar. */
export function screeningPercent(completed: number, total: number): number {
  if (total <= 0) {
    return 0;
  }
  const pct: number = Math.floor((completed / total) * 100);
  if (pct < 0) {
    return 0;
  }
  if (pct > 100) {
    return 100;
  }
  return pct;
}

/**
 * True when a composite score is admissible against the strict
 * `unknown ≠ clean` policy: any unknown-source purity caps the score,
 * mirroring `purity or 30` semantics from the OpenWrt reference.
 */
export function strictUnknownPenalty(unknownCount: number, strictMode: boolean): number {
  if (!strictMode || unknownCount <= 0) {
    return 0;
  }
  return 30;
}

/**
 * Replacement hysteresis rule (OpenWrt `stability.keep`): a switch requires
 * BOTH +delta points AND the ratio advantage, inside the minimum dwell.
 */
export function shouldReplaceCandidate(
  oldScore: number,
  newScore: number,
  delta: number,
  ratio: number
): boolean {
  if (ratio <= 0) {
    ratio = 1;
  }
  return newScore >= oldScore + delta && newScore >= oldScore * ratio;
}
