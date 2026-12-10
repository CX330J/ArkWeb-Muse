/**
 * GitHubUpdateChecker.ets — privacy-safe GitHub Releases update checker.
 *
 * Fetches `repos/CX330J/ArkWeb-Muse/releases/latest`, normalizes the release
 * (tag/version/title/notes/published date/release page/.hap asset) and
 * compares it with the installed app version using a dependency-free semver
 * comparison. The network call routes through the local mihomo mixed port
 * when `proxyPort > 0`, otherwise it goes direct. Every failure mode
 * (timeout, offline, HTTP 403/429 rate limit, HTTP 404 no-release-yet,
 * malformed JSON) resolves to an `AppUpdateState` — this module NEVER throws
 * to its caller and never blocks the caller's thread.
 *
 * Security notes:
 *  - Only `https://github.com/...` and `https://objects.githubusercontent.com/...`
 *    URLs are ever surfaced as clickable/downloadable links; anything else is
 *    dropped (release page falls back to the known-good releases page).
 *  - No URL, header, token or response body is logged by this module.
 *
 * Pure helpers are exported for the local JSVM unit tests.
 */

import { connection, http } from '@kit.NetworkKit';
import {
  AppUpdateReleaseInfo,
  AppUpdateState,
  buildDefaultAppUpdateState,
  UpdateCheckStatus
} from '../../contracts/UpdateContracts';

/** GitHub repository whose Releases drive the update check. */
export const GITHUB_UPDATE_REPO: string = 'CX330J/ArkWeb-Muse';

/** GitHub REST endpoint returning the latest non-draft, non-prerelease release. */
export const GITHUB_LATEST_RELEASE_API: string =
  'https://api.github.com/repos/CX330J/ArkWeb-Muse/releases/latest';

/** Human-facing releases page used as the safe HTML URL fallback. */
export const GITHUB_RELEASES_PAGE_URL: string =
  'https://github.com/CX330J/ArkWeb-Muse/releases';

/** Silent auto-check cooldown: 6 hours. */
export const UPDATE_CHECK_COOLDOWN_MS: number = 6 * 60 * 60 * 1000;

/** Default connect/read timeout for one update check. */
export const UPDATE_CHECK_TIMEOUT_MS: number = 10000;

/** Only these HTTPS origins may reach the UI as release/download links. */
const GITHUB_WEB_PREFIX: string = 'https://github.com/';
const GITHUB_OBJECTS_PREFIX: string = 'https://objects.githubusercontent.com/';

/** Default preview length for release notes. */
const RELEASE_NOTES_PREVIEW_CHARS: number = 280;

const MSG_PARSE_FAILED: string = '更新信息解析失败';
const MSG_EMPTY_BODY: string = '更新信息为空';
const MSG_RATE_LIMITED: string = 'GitHub API 请求受限，请稍后重试';
const MSG_NETWORK_FAILED: string = '网络连接失败，请检查网络后重试';

// --------------------------------------------------------------------------
// GitHub JSON payload shape (every field optional: JSON is untrusted input)
// --------------------------------------------------------------------------

interface GitHubReleaseAssetJson {
  name?: string;
  browser_download_url?: string;
  size?: number;
}

interface GitHubReleaseJson {
  tag_name?: string;
  name?: string;
  body?: string;
  published_at?: string;
  html_url?: string;
  draft?: boolean;
  assets?: Array<GitHubReleaseAssetJson | null>;
}

/** Normalized `.hap` asset selection. */
interface HapAssetSelection {
  name: string;
  downloadUrl: string;
  sizeBytes: number;
}

/** Parsed semver parts: numeric core + prerelease identifiers. */
interface SemverParts {
  core: Array<number>;
  prerelease: Array<string>;
}

// --------------------------------------------------------------------------
// Small runtime-safe readers (JSON can violate the declared types)
// --------------------------------------------------------------------------

/** Reads a string field; absent/mistyped values degrade to ''. */
function readJsonString(value: string | undefined): string {
  return typeof value === 'string' ? value : '';
}

/** Reads a non-negative asset size in whole bytes; invalid -> 0. */
function readJsonSize(value: number | undefined): number {
  if (typeof value !== 'number' || !Number.isFinite(value) || value <= 0) {
    return 0;
  }
  return Math.floor(value);
}

/** True for a non-empty all-digit identifier (semver prerelease numeric). */
function isNumericIdentifier(value: string): boolean {
  if (value.length === 0) {
    return false;
  }
  for (let i = 0; i < value.length; i++) {
    const code: number = value.charCodeAt(i);
    if (code < 48 || code > 57) {
      return false;
    }
  }
  return true;
}

/**
 * Numeric value of a version token's leading digits, or 0 when the token has
 * no numeric prefix. Huge values clamp to MAX_SAFE_INTEGER so comparisons stay
 * deterministic instead of collapsing to Infinity.
 */
function parseLeadingNumeric(token: string): number {
  const text: string = token.trim();
  let digits: number = 0;
  while (digits < text.length) {
    const code: number = text.charCodeAt(digits);
    if (code < 48 || code > 57) {
      break;
    }
    digits++;
  }
  if (digits === 0) {
    return 0;
  }
  const value: number = Number(text.substring(0, digits));
  if (!Number.isFinite(value) || value > Number.MAX_SAFE_INTEGER) {
    return Number.MAX_SAFE_INTEGER;
  }
  return value;
}

// --------------------------------------------------------------------------
// Pure version helpers
// --------------------------------------------------------------------------

/**
 * Strips surrounding whitespace and ONE leading `v`/`V` from a release tag:
 * `" v1.0.1 "` -> `"1.0.1"`, `"1.2.0"` -> `"1.2.0"`, `""` -> `""`.
 */
export function normalizeVersionTag(raw: string): string {
  const trimmed: string = raw.trim();
  if (trimmed.length === 0) {
    return '';
  }
  const first: string = trimmed.charAt(0);
  if (first === 'v' || first === 'V') {
    return trimmed.substring(1).trim();
  }
  return trimmed;
}

/** Splits a version string into numeric core + prerelease identifiers. */
function parseSemverParts(raw: string): SemverParts {
  let text: string = normalizeVersionTag(raw);
  // Build metadata never participates in precedence.
  const buildIndex: number = text.indexOf('+');
  if (buildIndex >= 0) {
    text = text.substring(0, buildIndex);
  }
  // The FIRST '-' starts the prerelease; later '-' belong to identifiers.
  let prereleaseText: string = '';
  const dashIndex: number = text.indexOf('-');
  if (dashIndex >= 0) {
    prereleaseText = text.substring(dashIndex + 1);
    text = text.substring(0, dashIndex);
  }
  const coreTokens: Array<string> = text.split('.');
  const core: Array<number> = [];
  for (let i = 0; i < coreTokens.length; i++) {
    core.push(parseLeadingNumeric(coreTokens[i]));
  }
  const prerelease: Array<string> = prereleaseText.length > 0
    ? prereleaseText.split('.') : [];
  const parts: SemverParts = {
    core: core,
    prerelease: prerelease
  };
  return parts;
}

/**
 * Semver prerelease identifier precedence: numeric identifiers compare
 * numerically and rank BELOW alphanumeric identifiers; alphanumerics compare
 * by ASCII order. Garbage identifiers are compared as opaque strings.
 */
function comparePrereleaseIdentifier(a: string, b: string): number {
  const aNumeric: boolean = isNumericIdentifier(a);
  const bNumeric: boolean = isNumericIdentifier(b);
  if (aNumeric && bNumeric) {
    const aValue: number = parseLeadingNumeric(a);
    const bValue: number = parseLeadingNumeric(b);
    if (aValue > bValue) {
      return 1;
    }
    if (aValue < bValue) {
      return -1;
    }
    return 0;
  }
  if (aNumeric) {
    return -1;
  }
  if (bNumeric) {
    return 1;
  }
  if (a < b) {
    return -1;
  }
  if (a > b) {
    return 1;
  }
  return 0;
}

/**
 * Compares two version strings semver-style.
 *
 * Returns `> 0` when `a` is newer, `0` when equal, `< 0` when `a` is older.
 * Handles `1.0.0`, `v1.0.1`, `1.2`, `1.2.0-beta.1`, `1.2.0+build`, missing
 * components (treated as 0) and non-numeric garbage (treated as 0.0.0).
 * Never throws.
 */
export function compareSemver(a: string, b: string): number {
  const partsA: SemverParts = parseSemverParts(a);
  const partsB: SemverParts = parseSemverParts(b);
  const coreLength: number = Math.max(partsA.core.length, partsB.core.length);
  for (let i = 0; i < coreLength; i++) {
    const valueA: number = i < partsA.core.length ? partsA.core[i] : 0;
    const valueB: number = i < partsB.core.length ? partsB.core[i] : 0;
    if (valueA > valueB) {
      return 1;
    }
    if (valueA < valueB) {
      return -1;
    }
  }
  // Equal numeric cores: a release outranks its prereleases.
  const preA: Array<string> = partsA.prerelease;
  const preB: Array<string> = partsB.prerelease;
  if (preA.length === 0 && preB.length === 0) {
    return 0;
  }
  if (preA.length === 0) {
    return 1;
  }
  if (preB.length === 0) {
    return -1;
  }
  const shared: number = Math.min(preA.length, preB.length);
  for (let i = 0; i < shared; i++) {
    const cmp: number = comparePrereleaseIdentifier(preA[i], preB[i]);
    if (cmp !== 0) {
      return cmp;
    }
  }
  if (preA.length === preB.length) {
    return 0;
  }
  return preA.length > preB.length ? 1 : -1;
}

// --------------------------------------------------------------------------
// Pure policy helpers
// --------------------------------------------------------------------------

/**
 * Whether a silent auto-check may run now.
 *
 * - Never checked (`lastCheckedAt <= 0`) or an invalid persisted value -> true.
 * - `elapsed >= cooldownMs` -> true.
 * - A backwards clock (`nowMs < lastCheckedAt`) -> true so a corrected clock
 *   cannot suppress updates indefinitely.
 * - Invalid `nowMs` -> false (never act on a broken clock).
 * - Invalid/negative cooldown -> the 6-hour default.
 */
export function shouldAutoCheckUpdate(lastCheckedAt: number, nowMs: number,
  cooldownMs: number = UPDATE_CHECK_COOLDOWN_MS): boolean {
  if (!Number.isFinite(nowMs)) {
    return false;
  }
  if (!Number.isFinite(lastCheckedAt) || lastCheckedAt <= 0) {
    return true;
  }
  let cooldown: number = cooldownMs;
  if (!Number.isFinite(cooldown) || cooldown < 0) {
    cooldown = UPDATE_CHECK_COOLDOWN_MS;
  }
  const elapsed: number = nowMs - lastCheckedAt;
  if (elapsed < 0) {
    return true;
  }
  return elapsed >= cooldown;
}

/**
 * Whether the update badge should be visible: an actionable update exists,
 * release details are present, and the user has not dismissed that exact tag.
 */
export function shouldShowUpdateBadge(state: AppUpdateState): boolean {
  return state.hasUpdate && state.release !== null &&
    state.release.tagName !== state.dismissedTag;
}

/**
 * Single-paragraph-safe preview of GitHub release notes.
 *
 * Normalizes CRLF/CR to LF, collapses runs of 3+ newlines to one blank line,
 * trims surrounding whitespace, and caps the result at `maxChars` characters
 * (default 280) including the trailing ellipsis. Never splits a surrogate
 * pair. Invalid/`< 1` limits fall back to the default.
 */
export function formatReleaseNotesPreview(rawNotes: string,
  maxChars: number = RELEASE_NOTES_PREVIEW_CHARS): string {
  let limit: number = RELEASE_NOTES_PREVIEW_CHARS;
  if (Number.isFinite(maxChars) && maxChars >= 1) {
    limit = Math.floor(maxChars);
  }
  let text: string = rawNotes.split('\r\n').join('\n').split('\r').join('\n');
  // At most one blank line between paragraphs.
  text = text.replace(/\n{3,}/g, '\n\n');
  text = text.trim();
  if (text.length <= limit) {
    return text;
  }
  if (limit <= 1) {
    return '…';
  }
  // Reserve one character for the ellipsis.
  let cut: number = limit - 1;
  if (cut > 0) {
    const lastCode: number = text.charCodeAt(cut - 1);
    // Do not leave a lone high surrogate at the cut point.
    if (lastCode >= 0xD800 && lastCode <= 0xDBFF) {
      cut--;
    }
  }
  const head: string = text.substring(0, cut).trim();
  if (head.length === 0) {
    return '…';
  }
  return head + '…';
}

// --------------------------------------------------------------------------
// Pure payload parsing
// --------------------------------------------------------------------------

/** True only for HTTPS GitHub release/download URLs. */
function isAllowedGitHubUrl(url: string): boolean {
  return url.startsWith(GITHUB_WEB_PREFIX) || url.startsWith(GITHUB_OBJECTS_PREFIX);
}

/** Picks the first `.hap` asset with a safe download URL. */
function selectHapAsset(assets: Array<GitHubReleaseAssetJson | null> | undefined):
  HapAssetSelection {
  const selection: HapAssetSelection = {
    name: '',
    downloadUrl: '',
    sizeBytes: 0
  };
  if (assets === undefined || !Array.isArray(assets)) {
    return selection;
  }
  for (let i = 0; i < assets.length; i++) {
    const asset: GitHubReleaseAssetJson | null = assets[i];
    if (asset === null || typeof asset !== 'object') {
      continue;
    }
    const name: string = readJsonString(asset.name).trim();
    if (!name.toLowerCase().endsWith('.hap')) {
      continue;
    }
    const downloadUrl: string = readJsonString(asset.browser_download_url).trim();
    if (!isAllowedGitHubUrl(downloadUrl)) {
      continue;
    }
    selection.name = name;
    selection.downloadUrl = downloadUrl;
    selection.sizeBytes = readJsonSize(asset.size);
    break;
  }
  return selection;
}

/**
 * Parses one GitHub `/releases/latest` response body into an AppUpdateState.
 *
 * - Malformed/empty JSON -> ERROR (never throws).
 * - `draft: true` or a missing tag -> UP_TO_DATE with no release (fail safe:
 *   a draft or shapeless payload must never offer a download).
 * - Otherwise the release is populated (safe URL fallbacks applied) and
 *   `hasUpdate = compareSemver(version, currentVersion) > 0`.
 *
 * Pure: `lastCheckedAt` is left at 0; the network fetcher stamps it after a
 * successful response.
 */
export function parseGitHubReleasePayload(rawJson: string,
  currentVersion: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  const text: string = rawJson.trim();
  if (text.length === 0) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_EMPTY_BODY;
    return state;
  }
  let parsed: GitHubReleaseJson | null = null;
  try {
    parsed = JSON.parse(text) as GitHubReleaseJson;
  } catch (err) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  if (parsed === null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    state.status = UpdateCheckStatus.ERROR;
    state.errorMessage = MSG_PARSE_FAILED;
    return state;
  }
  // Draft releases are not published; they must never surface as updates.
  if (parsed.draft === true) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const tagName: string = readJsonString(parsed.tag_name).trim();
  if (tagName.length === 0) {
    state.status = UpdateCheckStatus.UP_TO_DATE;
    return state;
  }
  const version: string = normalizeVersionTag(tagName);
  const title: string = readJsonString(parsed.name).trim();
  const htmlUrlRaw: string = readJsonString(parsed.html_url).trim();
  const publishedAt: string = readJsonString(parsed.published_at).trim();
  const notes: string = readJsonString(parsed.body);
  const hap: HapAssetSelection = selectHapAsset(parsed.assets);
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: version,
    title: title.length > 0 ? title : tagName,
    notes: notes,
    publishedAt: publishedAt,
    htmlUrl: isAllowedGitHubUrl(htmlUrlRaw) ? htmlUrlRaw : GITHUB_RELEASES_PAGE_URL,
    hapAssetName: hap.name,
    hapDownloadUrl: hap.downloadUrl,
    hapSizeBytes: hap.sizeBytes
  };
  state.release = release;
  state.hasUpdate = compareSemver(version, currentVersion) > 0;
  state.status = state.hasUpdate
    ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  return state;
}

// --------------------------------------------------------------------------
// Network fetcher
// --------------------------------------------------------------------------

/** Invalid/non-positive timeouts fall back to the 10 s default. */
function sanitizeTimeoutMs(timeoutMs: number): number {
  if (!Number.isFinite(timeoutMs) || timeoutMs <= 0) {
    return UPDATE_CHECK_TIMEOUT_MS;
  }
  return Math.max(1, Math.floor(timeoutMs));
}

/** ERROR state with a friendly, user-facing Chinese message. */
function buildErrorState(currentVersion: string, message: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  state.status = UpdateCheckStatus.ERROR;
  state.errorMessage = message;
  return state;
}

/** Successful "nothing published / nothing newer" state. */
function buildUpToDateState(currentVersion: string, nowMs: number): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState(currentVersion);
  state.status = UpdateCheckStatus.UP_TO_DATE;
  state.lastCheckedAt = nowMs;
  return state;
}

/** Response body as text; non-string payloads are re-serialized safely. */
function readResponseBody(result: string | Object | ArrayBuffer): string {
  if (typeof result === 'string') {
    return result;
  }
  if (typeof result !== 'object' || result === null) {
    return '';
  }
  return JSON.stringify(result);
}

/**
 * Fetches the latest GitHub release and resolves to the resulting state.
 *
 * Uses `127.0.0.1:<proxyPort>` (mihomo mixed port) when `proxyPort > 0`,
 * otherwise `usingProxy: false` (direct). Never rejects:
 *  - HTTP 404 -> UP_TO_DATE (no release published yet);
 *  - HTTP 403/429 -> ERROR 'GitHub API 请求受限，请稍后重试';
 *  - timeout/offline/transport failure -> ERROR '网络连接失败，请检查网络后重试';
 *  - malformed body -> ERROR from the parser.
 *
 * `lastCheckedAt` is stamped ONLY on a successful exchange (200/404), so a
 * failed check does not suppress the next silent retry for 6 hours.
 */
export async function fetchLatestGitHubRelease(currentVersion: string,
  proxyPort: number = 0,
  timeoutMs: number = UPDATE_CHECK_TIMEOUT_MS): Promise<AppUpdateState> {
  const timeout: number = sanitizeTimeoutMs(timeoutMs);
  let proxySetting: boolean | connection.HttpProxy = false;
  if (Number.isFinite(proxyPort) && proxyPort > 0 && proxyPort <= 65535) {
    const localProxy: connection.HttpProxy = {
      host: '127.0.0.1',
      port: Math.floor(proxyPort),
      exclusionList: []
    };
    proxySetting = localProxy;
  }
  let client: http.HttpRequest | null = null;
  try {
    client = http.createHttp();
    const response = await client.request(GITHUB_LATEST_RELEASE_API, {
      method: http.RequestMethod.GET,
      header: {
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'ArkWeb-Muse'
      },
      connectTimeout: timeout,
      readTimeout: timeout,
      expectDataType: http.HttpDataType.STRING,
      usingCache: false,
      usingProxy: proxySetting
    });
    const statusCode: number = response.responseCode;
    if (statusCode === 200) {
      const body: string = readResponseBody(response.result);
      const state: AppUpdateState = parseGitHubReleasePayload(body, currentVersion);
      if (state.status !== UpdateCheckStatus.ERROR) {
        state.lastCheckedAt = Date.now();
      }
      return state;
    }
    if (statusCode === 404) {
      return buildUpToDateState(currentVersion, Date.now());
    }
    if (statusCode === 403 || statusCode === 429) {
      return buildErrorState(currentVersion, MSG_RATE_LIMITED);
    }
    return buildErrorState(currentVersion,
      '检查更新失败，请稍后重试（HTTP ' + statusCode.toString() + '）');
  } catch (err) {
    return buildErrorState(currentVersion, MSG_NETWORK_FAILED);
  } finally {
    if (client !== null) {
      try {
        client.destroy();
      } catch (err) {
        // destroy() must never mask the state already computed above.
      }
    }
  }
}
