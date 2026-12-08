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

/** Floating-action-button top offset in vp (UI helper, Phase 2). */
export const FAB_TOP_VP: string = 'core.fab.topVp';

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

/** Active profile id (persisted string, '' = none). */
export const ACTIVE_PROFILE_ID: string = 'prefs.activeProfileId';

/** Whether the mihomo proxy is enabled (persisted boolean). */
export const PROXY_ENABLED: string = 'prefs.proxyEnabled';

/** Proxy mode selector (persisted string; see ProxyContracts.ProxyMode). */
export const PROXY_MODE: string = 'prefs.proxyMode';

/** Chained-proxy configuration, JSON-serialized (persisted). */
export const CHAIN_CONFIG_JSON: string = 'prefs.chainConfigJson';

/** Node filter configuration, JSON-serialized (persisted). */
export const FILTER_CONFIG_JSON: string = 'prefs.filterConfigJson';

// ==================== Preferences: subscriptions & network ====================

/** Network auto-config state, JSON-serialized (persisted). */
export const NETWORK_AUTO_CONFIG_JSON: string = 'prefs.networkAutoConfigJson';

/** Subscription records, JSON-serialized (persisted). */
export const SUBSCRIPTIONS_JSON: string = 'prefs.subscriptionsJson';

/** Proxy group selections, JSON-serialized (persisted). */
export const GROUP_SELECTIONS_JSON: string = 'prefs.groupSelectionsJson';

// ==================== Preferences: locale & behavior ====================

/**
 * Whether the app forces the en-US preferred language (persisted boolean,
 * default true) so the Web HTTP `Accept-Language` aligns with the
 * mobile-US persona.
 */
export const US_LOCALE_FORCE_ENABLED: string = 'prefs.usLocaleForceEnabled';

/** Whether the safe logger should persist redacted breadcrumbs (reserved). */
export const LOG_BREADCRUMBS_ENABLED: string = 'prefs.logBreadcrumbsEnabled';
