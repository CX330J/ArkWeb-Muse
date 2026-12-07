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

/** Origins to preconnect during engine warm-up (Phase 2 may extend usage). */
export const MUSE_PRECONNECT_ORIGINS: string[] = ['https://muse.ai', 'https://auth.muse.ai'];

/**
 * Explicit deep-link host allowlist (kept for callers that want an exact
 * list; `isAllowedMuseHost` additionally accepts any subdomain of muse.ai).
 */
export const ALLOWED_DEEP_LINK_HOSTS: string[] = ['muse.ai', 'www.muse.ai', 'app.muse.ai', 'auth.muse.ai'];

/** hilog service domain for the whole app ('MU' = 0x4D55). */
export const APP_LOG_DOMAIN: number = 0x4D55;

/** Default mihomo mixed (HTTP+SOCKS) proxy port. */
export const DEFAULT_MIXED_PORT: number = 17890;

/** Default mihomo external controller port. */
export const DEFAULT_CONTROLLER_PORT: number = 19090;

/** BackForwardCache: maximum cached pages (instance option, Phase 2). */
export const BFCACHE_SIZE: number = 5;

/** BackForwardCache: entry lifetime in seconds (instance option, Phase 2). */
export const BFCACHE_TTL_SECONDS: number = 600;

/** Web engine socket connection timeout in seconds. */
export const WEB_CONNECTION_TIMEOUT_S: number = 15;

/** Web engine socket idle timeout in seconds (min 30, max 300). */
export const WEB_SOCKET_IDLE_TIMEOUT_S: number = 300;

/** App version, mirrored from AppScope/app.json5. */
export const APP_VERSION: string = '1.0.0';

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
