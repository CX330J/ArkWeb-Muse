/**
 * ProxyConstants.ets — Phase 1C shared constants for the proxy base runtime.
 *
 * All ports / URLs / timeouts live here so no module hardcodes them.
 */

/**
 * Latency probes use Cloudflare's trace endpoint over HTTPS.
 * The reported latency remains a network measurement, separate from page load.
 */
export const PRIMARY_PROBE_URL: string = 'https://1.1.1.1/cdn-cgi/trace';

/**
 * Cloudflare's independent empty 204 endpoint is tried after a failed probe.
 * Both endpoints are operated by Cloudflare and answer without a page body.
 */
export const FALLBACK_PROBE_URL: string = 'http://cp.cloudflare.com/generate_204';

/** Fresh Cloudflare HTTPS trace response proves a selected proxy egress route. */
export const WEB_ROUTE_PROOF_URL: string = PRIMARY_PROBE_URL;

/** Secondary Cloudflare 204 endpoint for web-route proof fallback. */
export const SECONDARY_WEB_ROUTE_PROOF_URL: string = 'https://cp.cloudflare.com/generate_204';

/** Timeout used by manual catalogue screening before the fallback URL. */
export const BATCH_PROBE_TIMEOUT_MS: number = 5000;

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
 * Default chained-mode candidate pool size. A lean 12-slot active pool gives
 * the sticky controller airport/region-diverse near-first rotation while
 * keeping boot and cellular handoff races bounded. The Node Explorer still
 * uses the full loaded subscription catalogue, and ChainBuilder keeps the
 * remaining eligible two-hop paths in the passive probe-only group.
 */
export const DEFAULT_CANDIDATE_POOL_SIZE: number = 12;

/**
 * Default cap of chained candidates admitted per shared transit host. Four
 * slots per host keeps one airport from monopolising the active pool while
 * still allowing its distinct ports/regions to participate.
 */
export const DEFAULT_MAX_SLOTS_PER_HOST: number = 4;

/** Legacy tiny pool size persisted by earlier builds (migrated to current default). */
export const LEGACY_CANDIDATE_POOL_SIZE: number = 5;

/** Legacy 60-slot default persisted by earlier builds (migrated to lean default). */
export const LEGACY_DEFAULT_CANDIDATE_POOL_SIZE: number = 60;

/** Legacy per-host cap persisted by earlier builds (migrated to 4). */
export const LEGACY_MAX_SLOTS_PER_HOST: number = 2;

/** Upper bound for a live chained candidate pool admitted from the catalogue. */
export const LIVE_POOL_MAX_CANDIDATES: number = 60;

/** Short proof budget once a nearby reserve candidate has a fresh delay sample. */
export const HANDOFF_RESERVE_FAIL_FAST_MS: number = 1500;

/** Per-probe timeout for user-triggered chained catalogue screening. */
export const MANUAL_CHAINED_PROBE_TIMEOUT_MS: number = 5000;

/** Per-probe timeout for silent background chained screening. */
export const SILENT_CHAINED_PROBE_TIMEOUT_MS: number = 4000;
