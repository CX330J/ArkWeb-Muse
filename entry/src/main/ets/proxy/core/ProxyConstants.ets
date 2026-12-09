/**
 * ProxyConstants.ets — Phase 1C shared constants for the proxy base runtime.
 *
 * All ports / URLs / timeouts live here so no module hardcodes them.
 */

/**
 * Primary connectivity probe: a REAL request to `muse.ai`'s Meta edge.
 *
 * `favicon.ico` is a tiny static asset that answers HEAD 200 without a
 * redirect, so probing it through mihomo's `/proxies/<name>/delay?url=...`
 * (called WITHOUT `expected=`; any HTTP response then counts as alive)
 * measures the exact TCP + TLS + HTTP TTFB of the path the app actually
 * browses. `iter30c_muse_l2_l3_latency_profile.md` proved this TTFB is the
 * #1 controllable variable in muse.ai Level-2/3 menu latency (350-770 ms
 * normal, 3.6-5.8 s on badly-peered transit routes), so ranking candidates on
 * the real Meta edge avoids the slow-peering nodes that Google/Cloudflare
 * probes cannot see.
 */
export const PRIMARY_PROBE_URL: string = 'https://muse.ai/favicon.ico';

/**
 * Fast neutral fallback probe (`generate_204`, no body, globally CDN-fronted).
 *
 * Used whenever the muse.ai primary probe fails (edge hiccup, rate limit,
 * blocked route). Keeps auto-select and sticky health ranking fail-closed on
 * an independent endpoint instead of treating a Meta-edge wobble as a dead
 * transit node.
 */
export const FALLBACK_PROBE_URL: string = 'https://www.gstatic.com/generate_204';

/**
 * Per-probe timeout in milliseconds.
 *
 * iter31 cold-start profiling measured concurrent 2-hop chained `/delay`
 * probes against the Meta edge: a 4000 ms budget reported 0/48 chains alive
 * (residential dial + TLS + Meta TTFB routinely exceeds 4 s under a burst)
 * while 6000 ms recovered 38/48. The wider budget is required for accurate
 * batch speed tests; dead chains still fail closed at the same value.
 */
export const PROBE_TIMEOUT_MS: number = 6000;

/** Default local mixed (HTTP + SOCKS5) inbound port of the mihomo core. */
export const DEFAULT_MIXED_PORT: number = 17890;

/** Default external-controller (REST API) port bound to 127.0.0.1. */
export const DEFAULT_CONTROLLER_PORT: number = 19090;

/**
 * Default chained-mode candidate pool size. 60 slots spread across every
 * imported airport gives the sticky controller a deep, multi-provider
 * near-first rotation instead of a tiny 5-node hot spot.
 */
export const DEFAULT_CANDIDATE_POOL_SIZE: number = 60;

/**
 * Default cap of chained candidates admitted per shared transit host. Four
 * slots per host keeps one airport from monopolising the 60-slot pool while
 * still allowing its distinct ports/regions to participate.
 */
export const DEFAULT_MAX_SLOTS_PER_HOST: number = 4;

/** Legacy tiny pool size persisted by earlier builds (migrated to 60). */
export const LEGACY_CANDIDATE_POOL_SIZE: number = 5;

/** Legacy per-host cap persisted by earlier builds (migrated to 4). */
export const LEGACY_MAX_SLOTS_PER_HOST: number = 2;
