/**
 * StorageKeys.ets — centralized AppStorage & Preferences key names.
 *
 * Single source of truth for every cross-module key. Phase 1+ modules must
 * reference these constants instead of inlining string literals, so renames
 * or collisions are caught at compile time.
 *
 * Naming convention:
 * - `KEY_APPSTORAGE_*`  → volatile/reactive UI state (AppStorage).
 * - `KEY_PREFS_*`       → persisted key-value pairs (PreferencesStore).
 */

// ==================== AppStorage: window & safe-area (vp units) ====================

/** Top safe-area inset (status bar) in vp. */
export const INSET_TOP_VP: string = 'core.inset.topVp';

/** Bottom safe-area inset (navigation indicator) in vp. */
export const INSET_BOTTOM_VP: string = 'core.inset.bottomVp';

/** Current window width in vp. */
export const SCREEN_WIDTH_VP: string = 'core.screen.widthVp';

/** Current window height in vp. */
export const SCREEN_HEIGHT_VP: string = 'core.screen.heightVp';

/**
 * Current soft keyboard (IME) height in vp; 0 while the keyboard is closed.
 * Written by EntryAbility from `window.on('keyboardHeightChange')` and read
 * by the shell so the floating edge pill can glide above the open keyboard.
 */
export const IME_HEIGHT_VP: string = 'muse_ime_height_vp';

/** A notification is opening a conversation over any visible shell panel. */
export const NOTIFICATION_OPEN_TICK: string = 'muse_notification_open_tick';

/**
 * AppStorage: profileId bound to this device's background-push notifier
 * ('' when unbound). Only that account card renders the 「推送」 badge.
 */
export const CLOUD_PUSH_NOTIFY_PROFILE_ID: string = 'muse_cloud_notify_paired_profile_id';

// ==================== Preferences: edge pill docking ====================
//
// Persisted through PreferencesStore (NOT AppStorage) by AppCoordinator, so
// they live in the `ui.edge_pill.*` namespace rather than `core.*`.

/** Edge pill docked side (`left` | `right`, persisted string, default right). */
export const EDGE_PILL_SIDE: string = 'ui.edge_pill.side';

/** Edge pill vertical ratio (0.10..0.84, persisted number, default 0.24). */
export const EDGE_PILL_Y_RATIO: string = 'ui.edge_pill.y_ratio';

// ==================== AppStorage: theme & deep link ====================

/** Whether the system/app is in dark mode. */
export const IS_DARK_MODE: string = 'core.isDarkMode';

/** Validated muse.ai deep-link URL pending navigation (empty = none). */
export const DEEP_LINK_URL: string = 'core.deepLinkUrl';

// ==================== Preferences: proxy runtime ====================
//
// NOTE: `proxy.*` and `subs.*` keys are owned by their stores
// (ProxySettings owns `proxy.*`, Subscriptions owns `subs.*`). They are
// declared there, not here, so there is exactly one writer per key.

/**
 * Node filter configuration, JSON-serialized (persisted).
 * The ONLY filter-config key; read/written by AppCoordinator.
 */
export const FILTER_CONFIG_JSON: string = 'prefs.filterConfigJson';

// ==================== Preferences: last-exit memory (Iter 51) ====================

/**
 * Last EXPLICIT proxy mode the user exited in: `'direct' | 'standard' |
 * 'chained'`. Read on cold start so the app restores exactly the mode the
 * user left, instead of letting a stale saved landing server flip STANDARD
 * back to CHAINED. Missing / unknown = legacy install → old behavior.
 */
export const LAST_PROXY_MODE: string = 'prefs.lastProxyMode';

/**
 * Network key (`wifi:<ssid>` / `cellular` / …) the LAST_PROXY_MODE was chosen
 * on. A cold start on the SAME network always honors the last mode; moving to
 * a DIFFERENT network lets only an explicit matching Wi-Fi SSID automation
 * rule override it.
 */
export const LAST_PROXY_NETWORK_KEY: string = 'prefs.lastProxyNetworkKey';

/**
 * `'1'` when the user's last session was an incognito one, `'0'` for a normal
 * account. A cold start with `'1'` restores directly into a CLEAN ephemeral
 * incognito profile (stale shared-jar cookies/storage wiped on boot, saved
 * normal-account vaults untouched).
 */
export const LAST_SESSION_INCOGNITO: string = 'prefs.lastSessionIncognito';

// ==================== Preferences: GitHub app update ====================

/**
 * Tag of the GitHub release the user dismissed (`v1.0.1`; persisted string,
 * '' = none). Suppresses the badge for that exact tag only — checks keep
 * running, so a later release still surfaces normally.
 */
export const UPDATE_DISMISSED_TAG: string = 'prefs.update.dismissedTag';

/**
 * Epoch ms of the last SUCCESSFUL GitHub update check (persisted number,
 * 0 = never). Drives the 24-hour silent auto-check cooldown; a failed check
 * never advances it, so a transient network error does not suppress retries.
 */
export const UPDATE_LAST_CHECKED_AT: string = 'prefs.update.lastCheckedAt';

// ==================== Preferences: locale & behavior ====================

/**
 * Whether the app forces the en-US preferred language (persisted boolean,
 * default true) so the Web HTTP `Accept-Language` aligns with the
 * mobile-US persona.
 */
export const US_LOCALE_FORCE_ENABLED: string = 'prefs.usLocaleForceEnabled';

// ==================== Preferences: atomic clean-jar cookie marker (Iter 39) ====================

/**
 * JSON-serialized `CookieJarStateMarker` (ownerProfileId / clean / jarEpoch /
 * updatedAtMs). Written `clean:false` BEFORE any cookie mutation and
 * `clean:true` only after a full vault restore + save completed, so a cold
 * start can skip the redundant HUKS restore only for a clean same-profile jar.
 */
export const COOKIE_JAR_MARKER_JSON: string = 'prefs.cookieJar.markerJson';

/**
 * Monotonic positive cookie-jar epoch (persisted number, 0 = never cleanly
 * persisted). Initialized to 1 on the first clean restore and incremented on
 * every account switch / incognito entry / logout / session wipe / delete.
 */
export const COOKIE_JAR_EPOCH: string = 'prefs.cookieJar.epoch';

// ==================== Preferences: Blankless session epoch (Iter 39) ====================

/**
 * Per-profile Blankless session epoch (persisted number, base key). The full
 * key is `BLANKLESS_SESSION_EPOCH + '.' + profileId` (see
 * `blanklessSessionEpochKey`). 0 means "first-ever session" and is
 * ineligible; it becomes >= 1 after the first clean Muse page end and is
 * incremented on every privacy/visual transition.
 */
export const BLANKLESS_SESSION_EPOCH: string = 'prefs.blankless.sessionEpoch';

/** Builds the per-profile Blankless epoch key (never a raw URL or secret). */
export function blanklessSessionEpochKey(profileId: string): string {
  return BLANKLESS_SESSION_EPOCH + '.' + profileId;
}

// ==================== AppStorage: startup timeline anchor (Iter 39) ====================

/**
 * `Date.now()` captured at `MyAbilityStage.onCreate()` (AppStorage). The
 * coordinator seeds its monotonic `StartupTimelineTracker` with this anchor so
 * `stageTo*` deltas measure from real AbilityStage entry, not module load.
 */
export const STAGE_STARTED_AT_MS: string = 'muse_stage_started_at_ms';
