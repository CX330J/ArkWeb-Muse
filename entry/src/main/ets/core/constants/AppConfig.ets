/**
 * AppConfig.ets — application-wide constants and pure URL validation.
 *
 * Pure data + pure functions only: no @ohos imports so this module is safe
 * to use (and unit test) in any environment, including the local JSVM.
 */

const MUSE_BASE_HOST: string = 'muse.ai';
const HTTPS_PREFIX: string = 'https://';

/** Primary home page loaded by the web host. */
export const MUSE_HOME_URL: string = 'https://muse.ai';
export const MUSE_SDK_TOKENS_URL: string = 'https://gadgets.muse.ai/settings/sdk-tokens';

/** This private build enrolls one phone without a public gateway. */
export const CLOUD_SERVICES_ENABLED: boolean = true;
export const PERSONAL_PUSH_MODE: boolean = true;

/** hilog service domain for the whole app ('MU' = 0x4D55). */
export const APP_LOG_DOMAIN: number = 0x4D55;

/** Web engine socket connection timeout in seconds. */
export const WEB_CONNECTION_TIMEOUT_S: number = 15;

/**
 * Web engine socket idle timeout in seconds (engine range [30, 300]).
 * 90 s keeps every active browsing session's HTTP/2 multiplexed sockets
 * warm while reclaiming idle socket + TLS session buffers 3.3× faster than
 * the old 300 s ceiling (which held stale sockets across proxy switches
 * and long chats).
 */
export const WEB_SOCKET_IDLE_TIMEOUT_S: number = 90;

/**
 * Validates a URL (typically `want.uri`) for the muse.ai deep-link surface.
 *
 * Accepts only `https:` URLs whose host is exactly `muse.ai` or any
 * `*.muse.ai` subdomain. Pure string parsing — no URL class dependency, so
 * a malformed or hostile input can never throw out of this function.
 *
 * Returns true only for https + allowed host.
 */
export function isAllowedMuseHost(url: string): boolean {
  if (url.length === 0 || url.length <= HTTPS_PREFIX.length) {
    return false;
  }
  if (!url.startsWith(HTTPS_PREFIX)) {
    return false;
  }
  const rest: string = url.substring(HTTPS_PREFIX.length);
  let host: string = rest;
  const slashIndex: number = rest.indexOf('/');
  if (slashIndex >= 0) {
    host = rest.substring(0, slashIndex);
  }
  const queryIndex: number = host.indexOf('?');
  if (queryIndex >= 0) {
    host = host.substring(0, queryIndex);
  }
  const hashIndex: number = host.indexOf('#');
  if (hashIndex >= 0) {
    host = host.substring(0, hashIndex);
  }
  // Strip userinfo (https://user:pass@host).
  const atIndex: number = host.lastIndexOf('@');
  if (atIndex >= 0) {
    host = host.substring(atIndex + 1);
  }
  // Strip port; IPv6 literals can never match the allowlist, so cutting at
  // the first colon is sufficient and always safe here.
  const colonIndex: number = host.indexOf(':');
  if (colonIndex >= 0) {
    host = host.substring(0, colonIndex);
  }
  const normalized: string = host.toLowerCase();
  if (normalized.length === 0) {
    return false;
  }
  if (normalized === MUSE_BASE_HOST) {
    return true;
  }
  // Exact subdomain match: "<label>.muse.ai". A suffix like
  // "evil-muse.ai" or "muse.ai.evil.com" must not pass.
  const suffix: string = '.' + MUSE_BASE_HOST;
  return normalized.length > suffix.length && normalized.endsWith(suffix);
}
