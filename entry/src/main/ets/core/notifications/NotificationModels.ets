/**
 * NotificationModels.ets — pure notification domain models & helpers.
 *
 * Phase A of the notification architecture: one structured payload shape for
 * every event source (Web Notification shim, WebSocket observer, title
 * fallback, local tasks), one click-routing record shared between the
 * WantAgent, EntryAbility and the page, and one throttle that keeps the
 * notification shade from being spammed.
 *
 * This module deliberately imports ONLY pure app code (AppConfig) so it can
 * be exercised by the local Hypium JSVM without NotificationKit stubs.
 */

import { isAllowedMuseHost } from '../constants/AppConfig';

/** Notification category — drives the HarmonyOS SlotType in the service. */
export type NotificationKind = 'chat' | 'task' | 'approval' | 'system';

/** Where the event was observed. */
export type NotificationSource = 'web-notification' | 'websocket' | 'dom' | 'title' | 'local-task';

/** One normalized notification event, independent of its source. */
export interface NotificationPayload {
  eventId: string;
  source: NotificationSource;
  profileId: string;
  sessionId: string;
  messageId: string;
  title: string;
  body: string;
  url: string;
  kind: NotificationKind;
  silent: boolean;
  unreadCount: number;
  timestamp: number;
}

/** Click-through routing record carried by the WantAgent parameters. */
export interface NotificationRoute {
  profileId: string;
  sessionId: string;
  url: string;
  notificationId: number;
  action: string;
}

/** AppStorage key holding the serialized pending NotificationRoute. */
export const NOTIFICATION_ROUTE_KEY: string = 'muse_notification_route';

/** AppStorage key published by EntryAbility.onForeground/onBackground. */
export const APP_FOREGROUND_KEY: string = 'muse_app_foreground';

/** Per-tag title throttle window (aligned with the Android client). */
export const TAG_COOLDOWN_MS: number = 1500;

/** Per-session notification throttle window (aligned with the Android client). */
export const SESSION_COOLDOWN_MS: number = 5000;

/** Ignore document.title changes for this long after the page loads. */
export const TITLE_STARTUP_GRACE_MS: number = 1500;

/** eventId dedup ring size (last N ids). */
export const MAX_TRACKED_EVENT_IDS: number = 64;

/** Upper bound so ids stay in the positive signed 32-bit range. */
const MAX_NOTIFICATION_ID: number = 2147483647;

/**
 * Stable positive 32-bit hash for notification / WantAgent ids.
 * Empty input returns 0 (callers then fall back to a default id).
 */
export function notificationHash(value: string): number {
  if (value.length === 0) {
    return 0;
  }
  let hash: number = 7;
  for (let i = 0; i < value.length; i++) {
    hash = (hash * 31 + value.charCodeAt(i)) % MAX_NOTIFICATION_ID;
  }
  return hash === 0 ? 1 : hash;
}

/** Group name shared by every notification of one profile. */
export function notificationGroupName(profileId: string): string {
  return 'muse:' + (profileId.length > 0 ? profileId : 'default');
}

/** Stable notification id for a (profile, session-or-kind) pair. */
export function notificationIdForSession(profileId: string, sessionIdOrKind: string): number {
  return notificationHash(profileId + ':' + sessionIdOrKind);
}

/** Stable notification id for a payload (session wins over kind). */
export function notificationIdForPayload(payload: NotificationPayload): number {
  const suffix: string = payload.sessionId.length > 0 ? payload.sessionId : payload.kind;
  return notificationIdForSession(payload.profileId, suffix);
}

// ---------------------------------------------------------------------------
// Click routing
// ---------------------------------------------------------------------------

/** JSON shape written by serializeNotificationRoute (all fields present). */
interface NotificationRouteRecord {
  profileId: string;
  sessionId: string;
  url: string;
  notificationId: number;
  action: string;
}

/** Lenient parse shape: a hostile/older record may miss any field. */
interface NotificationRouteJson {
  profileId?: string;
  sessionId?: string;
  url?: string;
  notificationId?: number;
  action?: string;
}

function readOptionalString(value: string | undefined): string {
  return value === undefined ? '' : value;
}

/**
 * Canonicalizes a notification click-through URL to `https://<host><path>`.
 *
 * Query strings and fragments are REMOVED: OAuth callbacks
 * (`?code=...&state=...`), share tokens (`#access_token=...`) and other
 * sensitive parameters otherwise persist inside the WantAgent parameters and
 * AppStorage long after the notification is gone. Userinfo and port are also
 * dropped so the stored value is a clean muse origin + path.
 *
 * Returns '' for empty or non-muse URLs. Pure string parsing (no URL class),
 * so a hostile input can never throw.
 */
export function sanitizeNotificationUrl(rawUrl: string): string {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0 || !isAllowedMuseHost(trimmed)) {
    return '';
  }
  const rest: string = trimmed.substring('https://'.length);
  let cut: number = rest.length;
  const queryIndex: number = rest.indexOf('?');
  if (queryIndex >= 0 && queryIndex < cut) {
    cut = queryIndex;
  }
  const hashIndex: number = rest.indexOf('#');
  if (hashIndex >= 0 && hashIndex < cut) {
    cut = hashIndex;
  }
  const withoutSensitiveTail: string = rest.substring(0, cut);
  const slashIndex: number = withoutSensitiveTail.indexOf('/');
  let authority: string = slashIndex >= 0
    ? withoutSensitiveTail.substring(0, slashIndex)
    : withoutSensitiveTail;
  const path: string = slashIndex >= 0 ? withoutSensitiveTail.substring(slashIndex) : '/';
  const atIndex: number = authority.lastIndexOf('@');
  if (atIndex >= 0) {
    authority = authority.substring(atIndex + 1);
  }
  const colonIndex: number = authority.indexOf(':');
  if (colonIndex >= 0) {
    authority = authority.substring(0, colonIndex);
  }
  const host: string = authority.toLowerCase();
  if (host.length === 0) {
    return '';
  }
  return 'https://' + host + path;
}

function readOptionalId(value: number | undefined): number {
  return value !== undefined && value > 0 ? value : 0;
}

/**
 * Serializes a route for AppStorage. An unsafe URL is dropped (never
 * forwarded to the Web host); the rest of the route is still usable.
 */
export function serializeNotificationRoute(route: NotificationRoute): string {
  // Query/fragment stripped: WantAgent/AppStorage must never carry tokens.
  const safeUrl: string = sanitizeNotificationUrl(route.url);
  const record: NotificationRouteRecord = {
    profileId: route.profileId,
    sessionId: route.sessionId,
    url: safeUrl,
    notificationId: route.notificationId,
    action: route.action
  };
  return JSON.stringify(record);
}

/**
 * Parses a serialized route. Returns null for malformed JSON, for routes
 * with no usable fields, and for a non-empty URL that is not a safe
 * `https://muse.ai` / `https://*.muse.ai` URL.
 */
export function parseNotificationRoute(raw: string): NotificationRoute | null {
  const text: string = raw.trim();
  if (text.length === 0) {
    return null;
  }
  let parsed: NotificationRouteJson | null = null;
  try {
    parsed = JSON.parse(text) as NotificationRouteJson;
  } catch (err) {
    return null;
  }
  if (parsed === null) {
    return null;
  }
  const profileId: string = readOptionalString(parsed.profileId);
  const sessionId: string = readOptionalString(parsed.sessionId);
  const decodedUrl: string = readOptionalString(parsed.url);
  // A non-empty but unsafe URL poisons the route: never navigate off-muse.
  if (decodedUrl.length > 0 && !isAllowedMuseHost(decodedUrl)) {
    return null;
  }
  const rawUrl: string = sanitizeNotificationUrl(decodedUrl);
  if (profileId.length === 0 && sessionId.length === 0 && rawUrl.length === 0) {
    return null;
  }
  const route: NotificationRoute = {
    profileId: profileId,
    sessionId: sessionId,
    url: rawUrl,
    notificationId: readOptionalId(parsed.notificationId),
    action: readOptionalString(parsed.action)
  };
  return route;
}

// ---------------------------------------------------------------------------
// Bridge payload parsing (structured JSON + legacy title/body/tag)
// ---------------------------------------------------------------------------

/** Shape the upgraded JS shim sends through `notifyPayload(JSON)`. */
interface BridgePayloadJson {
  eventId?: string;
  source?: string;
  profileId?: string;
  sessionId?: string;
  messageId?: string;
  title?: string;
  body?: string;
  url?: string;
  kind?: string;
  silent?: boolean;
  unreadCount?: number;
  timestamp?: number;
}

function normalizeKind(raw: string): NotificationKind {
  if (raw === 'task') {
    return 'task';
  }
  if (raw === 'approval') {
    return 'approval';
  }
  if (raw === 'system') {
    return 'system';
  }
  return 'chat';
}

function normalizeSource(raw: string): NotificationSource {
  if (raw === 'websocket') {
    return 'websocket';
  }
  if (raw === 'dom') {
    return 'dom';
  }
  if (raw === 'title') {
    return 'title';
  }
  if (raw === 'local-task') {
    return 'local-task';
  }
  return 'web-notification';
}

function readStringOr(value: string | undefined, fallback: string): string {
  return value === undefined ? fallback : value;
}

function readUnreadCount(value: number | undefined): number {
  if (value === undefined || value <= 0) {
    return 0;
  }
  return Math.floor(value);
}

/**
 * Normalizes both event formats into one NotificationPayload:
 *  - a structured JSON string produced by the upgraded JS shim /
 *    WebSocket observer (`notifyPayload`);
 *  - the legacy `notify(title, body, tag)` triple still emitted by
 *    MuseWebHost until its sibling worker lands.
 *
 * Never throws: malformed JSON degrades to the legacy interpretation.
 */
export function parseBridgePayload(rawOrTitle: string, fallbackBody: string,
  fallbackTag: string, profileId: string): NotificationPayload {
  const raw: string = rawOrTitle.trim();
  if (raw.startsWith('{')) {
    try {
      const parsed: BridgePayloadJson | null = JSON.parse(raw) as BridgePayloadJson;
      if (parsed !== null) {
        const urlRaw: string = readStringOr(parsed.url, '');
        // Unsafe URLs drop to ''; safe ones lose query/fragment (token leak).
        const url: string = sanitizeNotificationUrl(urlRaw);
        const parsedProfile: string = readStringOr(parsed.profileId, '');
        const parsedTitle: string = readStringOr(parsed.title, '').trim();
        const payload: NotificationPayload = {
          eventId: readStringOr(parsed.eventId, ''),
          source: normalizeSource(readStringOr(parsed.source, '')),
          profileId: parsedProfile.length > 0 ? parsedProfile : profileId,
          sessionId: readStringOr(parsed.sessionId, ''),
          messageId: readStringOr(parsed.messageId, ''),
          title: parsedTitle.length > 0 ? parsedTitle : 'Muse',
          body: readStringOr(parsed.body, ''),
          url: url,
          kind: normalizeKind(readStringOr(parsed.kind, '')),
          silent: parsed.silent === true,
          unreadCount: readUnreadCount(parsed.unreadCount),
          timestamp: parsed.timestamp !== undefined && parsed.timestamp > 0
            ? parsed.timestamp : Date.now()
        };
        if (payload.eventId.length > 0) {
          return payload;
        }
        // Structured object without an id: synthesize one from its content.
        payload.eventId = 'bridge:' + payload.sessionId + ':' + payload.messageId + ':'
          + payload.timestamp.toString();
        return payload;
      }
    } catch (err) {
      // Fall through to the legacy (title, body, tag) interpretation.
    }
  }
  const now: number = Date.now();
  const legacyTitle: string = raw.length > 0 ? raw : 'Muse';
  const payload: NotificationPayload = {
    eventId: 'legacy:' + fallbackTag + ':' + now.toString(),
    source: 'web-notification',
    profileId: profileId,
    sessionId: fallbackTag,
    messageId: fallbackTag,
    title: legacyTitle,
    body: fallbackBody,
    url: '',
    kind: 'chat',
    silent: false,
    unreadCount: 0,
    timestamp: now
  };
  return payload;
}

// ---------------------------------------------------------------------------
// Throttle / dedup / title filtering
// ---------------------------------------------------------------------------

/** Leading count marker: "(3) Muse" → "(3)", "[3] Muse" → "[3]", "3 Muse" → "3". */
function leadingCountMarker(title: string): string {
  let index: number = 0;
  let open: string = '';
  if (title.charAt(0) === '(') {
    open = '(';
    index = 1;
  } else if (title.charAt(0) === '[') {
    open = '[';
    index = 1;
  }
  let digits: string = '';
  while (index < title.length) {
    const ch: string = title.charAt(index);
    if (ch < '0' || ch > '9') {
      break;
    }
    digits += ch;
    index++;
  }
  if (digits.length === 0) {
    return '';
  }
  if (open.length > 0) {
    const close: string = open === '(' ? ')' : ']';
    if (index < title.length && title.charAt(index) === close) {
      return open + digits + close;
    }
    return '';
  }
  if (index < title.length) {
    const separator: string = title.charAt(index);
    if (separator === ' ' || separator === '·' || separator === '-' || separator === '|') {
      return digits;
    }
  }
  return '';
}

/** Trailing count marker: "Muse (2)" → "(2)", "Muse [2]" → "[2]". */
function trailingCountMarker(title: string): string {
  const close: string = title.charAt(title.length - 1);
  if (close !== ')' && close !== ']') {
    return '';
  }
  const open: string = close === ')' ? '(' : '[';
  let index: number = title.length - 2;
  let digits: string = '';
  while (index >= 0) {
    const ch: string = title.charAt(index);
    if (ch < '0' || ch > '9') {
      break;
    }
    digits = ch + digits;
    index--;
  }
  if (digits.length === 0) {
    return '';
  }
  if (index >= 0 && title.charAt(index) === open) {
    return open + digits + close;
  }
  return '';
}

/**
 * Returns the unread marker carried by a document title:
 *   "(3) Muse" → "(3)", "[3] Muse" → "[3]", "3 Muse" → "3",
 *   "Muse (2)" → "(2)", "• 新消息" → "•", "Muse 新消息" → "新消息", else ''.
 * Pure string scanning (no regex) so it behaves identically in every VM.
 */
export function titleUnreadMarker(title: string): string {
  const trimmed: string = title.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const leading: string = leadingCountMarker(trimmed);
  if (leading.length > 0) {
    return leading;
  }
  // Count changes beat a static bullet prefix ("• Muse (1)" → "• Muse (2)").
  const trailing: string = trailingCountMarker(trimmed);
  if (trailing.length > 0) {
    return trailing;
  }
  // A leading bullet is itself the marker ("• 新消息" → "•"); keyword
  // markers only apply when the title has no bullet/count marker.
  const first: string = trimmed.charAt(0);
  if (first === '•' || first === '●' || first === '·' || first === '*') {
    return first;
  }
  const lower: string = trimmed.toLowerCase();
  if (lower.indexOf('unread') >= 0) {
    return 'unread';
  }
  if (trimmed.indexOf('新消息') >= 0) {
    return '新消息';
  }
  if (lower.indexOf('new message') >= 0) {
    return 'new message';
  }
  return '';
}

/**
 * Stateful notification gate:
 *  - eventId dedup over the last 64 ids (replays are dropped);
 *  - per-tag 1500 ms cooldown;
 *  - per-session 5000 ms cooldown.
 * Timestamps are supplied by the caller so tests are deterministic.
 */
export class NotificationThrottle {
  private readonly tagLastAt: Map<string, number> = new Map<string, number>();
  private readonly sessionLastAt: Map<string, number> = new Map<string, number>();
  private readonly eventIds: Array<string> = [];

  /** True when the event may be published; records it for dedup. */
  allow(tag: string, sessionId: string, eventId: string, nowMs: number): boolean {
    const id: string = eventId.trim();
    if (id.length > 0) {
      if (this.eventIds.indexOf(id) >= 0) {
        return false;
      }
      this.eventIds.push(id);
      if (this.eventIds.length > MAX_TRACKED_EVENT_IDS) {
        this.eventIds.shift();
      }
    }
    const tagKey: string = tag.trim();
    if (tagKey.length > 0) {
      const last: number | undefined = this.tagLastAt.get(tagKey);
      if (last !== undefined && nowMs - last < TAG_COOLDOWN_MS) {
        return false;
      }
    }
    const sessionKey: string = sessionId.trim();
    if (sessionKey.length > 0) {
      const last: number | undefined = this.sessionLastAt.get(sessionKey);
      if (last !== undefined && nowMs - last < SESSION_COOLDOWN_MS) {
        return false;
      }
    }
    if (tagKey.length > 0) {
      this.tagLastAt.set(tagKey, nowMs);
    }
    if (sessionKey.length > 0) {
      this.sessionLastAt.set(sessionKey, nowMs);
    }
    return true;
  }

  /** Clears every cooldown / dedup record (profile switch, page remount). */
  reset(): void {
    this.tagLastAt.clear();
    this.sessionLastAt.clear();
    this.eventIds.splice(0, this.eventIds.length);
  }

  /**
   * Title fallback filter:
   *  - ignore changes inside the 1500 ms startup grace;
   *  - ignore empty / identical titles;
   *  - only report changes to an unread marker ("(1) Muse", "• 新消息",
   *    count changes, marker cleared). Plain page-to-page navigation
   *    ("Muse" → "Chats") is ignored as noise.
   */
  isMeaningfulTitleChange(prev: string, next: string, sincePageLoadMs: number): boolean {
    if (sincePageLoadMs < TITLE_STARTUP_GRACE_MS) {
      return false;
    }
    const before: string = prev.trim();
    const after: string = next.trim();
    if (after.length === 0 || before === after) {
      return false;
    }
    return titleUnreadMarker(before) !== titleUnreadMarker(after);
  }
}
