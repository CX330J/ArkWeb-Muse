/**
 * WebSchemeRouter.ets — declarative URL scheme routing for the web host.
 *
 * Classifies main-frame navigations into allow / external-dispatch / dial /
 * block decisions, used from `<Web>.onLoadIntercept`. Zero coupling to any
 * specific site: the in-app host list is configurable and defaults to the
 * Muse origins only.
 *
 * Dispatch notes (verified against SDK 26 declarations):
 * - `call.makeCall(phoneNumber)` (call.d.ts:122) opens the dial screen with
 *   no permission requirement; callable only from a UIAbility context.
 * - External hand-off uses `UIAbilityContext.startAbility(want)` with the
 *   implicit-view action `ohos.want.action.viewData` + browsable entity
 *   (UIAbilityContext.d.ts:257-258 documents these exact strings for link
 *   matching). The legacy `@ohos.ability.wantConstant` enum is deprecated
 *   since API 9 and `@ohos.app.ability.wantConstant` no longer carries
 *   ACTION_VIEW_DATA, so the canonical string literals are used directly.
 * - `sms:` / `mailto:` hand off to the system resolver through the same
 *   implicit Want; the system picker owns composing (direct SMS send via
 *   `sms.sendShortMessage` needs ohos.permission.SEND_MESSAGES and a
 *   slot id, which a web host must not assume).
 */
import { common, Want } from '@kit.AbilityKit';
import { deviceInfo, SuppressWarnings, SuppressWarningsType } from '@kit.BasicServicesKit';
import { call } from '@kit.TelephonyKit';

/** Declarative action kinds the router can decide. */
export enum SchemeActionKind {
  /** Load inside the <Web> component. */
  ALLOW_IN_WEB = 'allow_in_web',
  /** Hand off to the system via startAbility (mailto:, external hosts...). */
  OPEN_EXTERNAL_WANT = 'open_external_want',
  /** Hand the number to the system dialer. */
  DIAL_PHONE = 'dial_phone',
  /** Refuse the navigation outright (javascript:, unsafe schemes...). */
  BLOCK_UNSAFE = 'block_unsafe',
  /** In-app App-Linking target: reload through the guard pipeline. */
  RELOAD_IN_APP_GUARD = 'reload_in_app_guard'
}

/** One routing decision produced by evaluateUrlNavigation. */
export interface SchemeDecision {
  action: SchemeActionKind;
  /** Normalized URL for follow-up handling (empty for blocks). */
  url: string;
  /** Extracted recipient for tel:/sms:/mailto: (empty when N/A). */
  target: string;
  /** Human-readable reason (logs + tests). */
  reason: string;
}

/** Default in-app hosts — Muse web origins only. */
export const DEFAULT_IN_APP_HOSTS: Array<string> = [
  'muse.ai',
  'www.muse.ai',
  'app.muse.ai',
  'auth.muse.ai'
];

/** Canonical implicit-view action (UIAbilityContext.d.ts:257). */
const ACTION_VIEW_DATA: string = 'ohos.want.action.viewData';
/** Canonical browsable entity (UIAbilityContext.d.ts:258). */
const ENTITY_BROWSABLE: string = 'entity.system.browsable';

/**
 * Schemes that may load inside the <Web> component. `javascript:`, `file:`
 * and `data:` are deliberately absent: top-level navigations to them are
 * refused by both routers below.
 */
const WEB_SCHEMES: Array<string> = ['http:', 'https:', 'resource:', 'about:', 'blob:'];

/** System app schemes. */
const MAILTO: string = 'mailto:';
const TEL: string = 'tel:';
const SMS: string = 'sms:';

/**
 * Known third-party app schemes that deserve a system hand-off instead of a
 * hard block. These are the only non-web schemes allowed out of the web view
 * besides mailto:/sms:/tel:.
 */
const EXTERNAL_APP_SCHEMES: Array<string> = [
  'weixin:',
  'alipays:',
  'alipay:',
  'taobao:',
  'tmall:',
  'dingtalk:',
  'mqq:',
  'qq:',
  'sinaweibo:',
  'baiduboxapp:',
  'unionpay:',
  'upwallet:'
];

/** Strip whitespace; return lowercase scheme prefix including ':'. */
function extractScheme(rawUrl: string): string {
  const trimmed: string = rawUrl.trim();
  const colon: number = trimmed.indexOf(':');
  if (colon <= 0) {
    return '';
  }
  return trimmed.substring(0, colon + 1).toLowerCase();
}

/** Strict HTTP(S) authority parser shared by routing and OAuth origin display. */
export function extractWebUrlHost(rawUrl: string): string {
  if (/[\x00-\x1f\x7f]/.test(rawUrl)) { return ''; }
  const trimmed: string = rawUrl.trim();
  // Reject browser normalization ambiguities before parsing the authority.
  if (/[\\\x00-\x20\x7f]/.test(trimmed) || /%0[0-9a-f]|%1[0-9a-f]|%7f|%5c/i.test(trimmed)) {
    return '';
  }
  const match: RegExpExecArray | null = /^https?:\/\/([^/?#]+)(?:[/?#]|$)/i.exec(trimmed);
  if (match === null) { return ''; }
  const authority: string = match[1];
  if (authority.indexOf('@') >= 0 || authority.indexOf('%') >= 0) { return ''; }
  const parts: Array<string> = authority.split(':');
  if (parts.length > 2) { return ''; }
  if (parts.length === 2 && (!/^[0-9]{1,5}$/.test(parts[1]) ||
    Number(parts[1]) < 1 || Number(parts[1]) > 65535)) { return ''; }
  const host: string = parts[0].toLowerCase();
  if (host.length === 0 || host.length > 253) { return ''; }
  const labels: Array<string> = host.split('.');
  for (let i: number = 0; i < labels.length; i++) {
    if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(labels[i])) { return ''; }
  }
  return host;
}

/** Whether `host` equals `pattern` or is a subdomain of it. */
function hostMatches(host: string, pattern: string): boolean {
  const p: string = pattern.toLowerCase();
  if (host === p) {
    return true;
  }
  return host.endsWith('.' + p);
}

/** Remove query/hash junk from a tel/sms/mailto target. */
function cleanTarget(raw: string): string {
  let t: string = raw.trim();
  const q: number = t.indexOf('?');
  if (q >= 0) {
    t = t.substring(0, q);
  }
  const h: number = t.indexOf('#');
  if (h >= 0) {
    t = t.substring(0, h);
  }
  return t;
}

/**
 * Evaluate one navigation request. Pure function — no side effects, no
 * context needed — so it is directly unit-testable.
 *
 * Rules:
 * - http/https on an in-app host (or subdomain) → ALLOW_IN_WEB
 * - http/https elsewhere → OPEN_EXTERNAL_WANT (system browser handles it)
 * - resource:/about:blank/blob: → ALLOW_IN_WEB
 * - javascript:, file:, data: (and any other unknown scheme) → BLOCK_UNSAFE
 * - mailto: → OPEN_EXTERNAL_WANT, tel: → DIAL_PHONE, sms: → OPEN_EXTERNAL_WANT
 */
export function evaluateUrlNavigation(rawUrl: string, inAppHosts: Array<string>): SchemeDecision {
  const hosts: Array<string> = (inAppHosts.length > 0) ? inAppHosts : DEFAULT_IN_APP_HOSTS;
  const trimmed: string = rawUrl.trim();

  if (trimmed.length === 0) {
    const allowEmpty: SchemeDecision = {
      action: SchemeActionKind.ALLOW_IN_WEB, url: trimmed, target: '', reason: 'empty-url'
    };
    return allowEmpty;
  }

  const scheme: string = extractScheme(trimmed);
  if ((scheme === 'http:' || scheme === 'https:') && extractWebUrlHost(rawUrl).length === 0) {
    const invalid: SchemeDecision = {
      action: SchemeActionKind.BLOCK_UNSAFE, url: '', target: '', reason: 'invalid-web-url'
    };
    return invalid;
  }

  // System app schemes first — clean dispatch to chooser / dialer / messaging.
  if (scheme === MAILTO) {
    const mailtoDecision: SchemeDecision = {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT,
      url: trimmed,
      target: cleanTarget(trimmed.substring(MAILTO.length)),
      reason: 'mailto-dispatch'
    };
    return mailtoDecision;
  }
  if (scheme === TEL) {
    const telDecision: SchemeDecision = {
      action: SchemeActionKind.DIAL_PHONE,
      url: trimmed,
      target: cleanTarget(trimmed.substring(TEL.length)),
      reason: 'tel-dialer'
    };
    return telDecision;
  }
  if (scheme === SMS) {
    const smsDecision: SchemeDecision = {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT,
      url: trimmed,
      target: cleanTarget(trimmed.substring(SMS.length)),
      reason: 'sms-messaging'
    };
    return smsDecision;
  }

  // Unsafe / unknown schemes are blocked outright (javascript:, file:, data:,
  // vbscript:, ...).
  if (scheme.length === 0 || WEB_SCHEMES.indexOf(scheme) < 0) {
    const blocked: SchemeDecision = {
      action: SchemeActionKind.BLOCK_UNSAFE, url: trimmed, target: '', reason: 'scheme-blocked'
    };
    return blocked;
  }

  // about: / blob: / resource: stay in the web view.
  if (scheme !== 'http:' && scheme !== 'https:') {
    const internalDecision: SchemeDecision = {
      action: SchemeActionKind.ALLOW_IN_WEB, url: trimmed, target: '', reason: 'internal-scheme'
    };
    return internalDecision;
  }

  // http(s): route by host.
  const host: string = extractWebUrlHost(trimmed);
  for (let i = 0; i < hosts.length; i++) {
    if (hostMatches(host, hosts[i])) {
      // App-Linking recursion guard: hosts listed here always resolve
      // in-app; the host layer may upgrade this to RELOAD_IN_APP_GUARD
      // when the navigation arrived through an external link chain.
      const inAppDecision: SchemeDecision = {
        action: SchemeActionKind.ALLOW_IN_WEB, url: trimmed, target: '', reason: 'in-app-host'
      };
      return inAppDecision;
    }
  }
  const externalDecision: SchemeDecision = {
    action: SchemeActionKind.OPEN_EXTERNAL_WANT,
    url: trimmed,
    target: '',
    reason: 'external-host'
  };
  return externalDecision;
}

/**
 * Evaluate one `<Web>.onLoadIntercept` URL. Pure function, no side effects.
 *
 * This is deliberately MORE permissive than evaluateUrlNavigation: inside a
 * live WebView every http(s) navigation — including server 302 redirects to
 * auth/SSO hosts (auth.muse.ai → www.meta.com / accounts.google.com /
 * appleid.apple.com), Cloudflare challenges and CDN hops — MUST render in
 * place. Aborting them (returning `true` from onLoadIntercept) produces the
 * observed blank screen with `ERR_ABORTED (-3)`.
 *
 * Rules:
 * - http/https/resource/about/blob → ALLOW_IN_WEB (never abort)
 * - mailto/sms → OPEN_EXTERNAL_WANT, tel → DIAL_PHONE
 * - known third-party app schemes (weixin:, alipays:, ...) → OPEN_EXTERNAL_WANT
 * - javascript:/file:/data:/vbscript:/anything else → BLOCK_UNSAFE
 */
export function evaluateWebViewLoadIntercept(rawUrl: string): SchemeDecision {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0) {
    const allowEmpty: SchemeDecision = {
      action: SchemeActionKind.ALLOW_IN_WEB, url: trimmed, target: '', reason: 'empty-url'
    };
    return allowEmpty;
  }

  const scheme: string = extractScheme(trimmed);
  if ((scheme === 'http:' || scheme === 'https:') && extractWebUrlHost(rawUrl).length === 0) {
    const invalid: SchemeDecision = {
      action: SchemeActionKind.BLOCK_UNSAFE, url: '', target: '', reason: 'invalid-web-url'
    };
    return invalid;
  }

  if (scheme === MAILTO) {
    const mailtoDecision: SchemeDecision = {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT,
      url: trimmed,
      target: cleanTarget(trimmed.substring(MAILTO.length)),
      reason: 'mailto-dispatch'
    };
    return mailtoDecision;
  }
  if (scheme === SMS) {
    const smsDecision: SchemeDecision = {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT,
      url: trimmed,
      target: cleanTarget(trimmed.substring(SMS.length)),
      reason: 'sms-messaging'
    };
    return smsDecision;
  }
  if (scheme === TEL) {
    const telDecision: SchemeDecision = {
      action: SchemeActionKind.DIAL_PHONE,
      url: trimmed,
      target: cleanTarget(trimmed.substring(TEL.length)),
      reason: 'tel-dialer'
    };
    return telDecision;
  }

  // Every renderable web scheme stays in the <Web> component. This branch
  // intentionally ignores the in-app host allowlist: a redirect chain may
  // legitimately leave muse.ai for an SSO / payment / CDN origin.
  if (WEB_SCHEMES.indexOf(scheme) >= 0) {
    const allowInWeb: SchemeDecision = {
      action: SchemeActionKind.ALLOW_IN_WEB, url: trimmed, target: '', reason: 'webview-load-allow'
    };
    return allowInWeb;
  }

  // Known external app schemes hand off to the system resolver.
  if (EXTERNAL_APP_SCHEMES.indexOf(scheme) >= 0) {
    const externalApp: SchemeDecision = {
      action: SchemeActionKind.OPEN_EXTERNAL_WANT, url: trimmed, target: '', reason: 'external-app-scheme'
    };
    return externalApp;
  }

  // javascript:, vbscript: and every unknown scheme are refused outright.
  const blocked: SchemeDecision = {
    action: SchemeActionKind.BLOCK_UNSAFE, url: trimmed, target: '', reason: 'scheme-blocked'
  };
  return blocked;
}

/**
 * Defensive allowlist for URLs handed to `startAbility`: only web links,
 * mailto/sms and the known third-party app schemes may leave the app. Any
 * `javascript:`, `file:`, `data:` or unknown scheme is refused even if a
 * caller hands dispatchExternalScheme a hand-built decision.
 */
export function isAllowedExternalDispatchUrl(rawUrl: string): boolean {
  const scheme: string = extractScheme(rawUrl);
  if (scheme === 'http:' || scheme === 'https:') {
    return extractWebUrlHost(rawUrl).length > 0;
  }
  if (/[\\\x00-\x1f\x7f]/.test(rawUrl)) { return false; }
  if (scheme === MAILTO || scheme === SMS) {
    return true;
  }
  return EXTERNAL_APP_SCHEMES.indexOf(scheme) >= 0;
}

/**
 * Dispatch a non-web decision to the system (`call.makeCall` for tel:,
 * implicit-view startAbility for external URLs / mailto / sms). Returns
 * true when the hand-off was accepted. Never throws — dispatch failures
 * resolve false.
 */
export async function dispatchExternalScheme(
  context: common.UIAbilityContext,
  decision: SchemeDecision
): Promise<boolean> {
  if (decision.action === SchemeActionKind.DIAL_PHONE) {
    return await dialPhoneNumber(context, decision);
  }
  if (decision.action === SchemeActionKind.OPEN_EXTERNAL_WANT) {
    if (!isAllowedExternalDispatchUrl(decision.url)) {
      return false;
    }
    try {
      const want: Want = new Want();
      want.action = ACTION_VIEW_DATA;
      want.entities = [ENTITY_BROWSABLE];
      want.uri = decision.url;
      await context.startAbility(want);
      return true;
    } catch (err) {
      return false;
    }
  }
  return false;
}

/**
 * Places a phone call via the system dial screen.
 *
 * Telephony is NOT available on 2in1 (2in1.json omits
 * SystemCapability.Telephony.CallManager), so the call is device-gated. The
 * static analyzer cannot prove the guard on `deviceInfo.deviceType`, hence
 * the documented SYSCAP suppression — the runtime guard inside is the
 * actual protection.
 */
@SuppressWarnings({ rules: [SuppressWarningsType.SYSCAP] })
async function dialPhoneNumber(
  context: common.UIAbilityContext,
  decision: SchemeDecision
): Promise<boolean> {
  if (decision.target.length === 0) {
    return false;
  }
  if (deviceInfo.deviceType === '2in1') {
    return false;
  }
  try {
    // The MakeCallOptions overload (since API 24, FaAndStageModel) opens
    // the dial screen; isHideDialScreen:false keeps the number visible for
    // the user to confirm.
    const options: call.MakeCallOptions = { isHideDialScreen: false };
    await call.makeCall(decision.target, options);
    return true;
  } catch (err) {
    return false;
  }
}
