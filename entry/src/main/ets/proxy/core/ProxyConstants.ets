/**
 * ProxyConstants.ets — Phase 1C shared constants for the proxy base runtime.
 *
 * All ports / URLs / timeouts live here so no module hardcodes them.
 */

/** Primary connectivity probe (status 204, no body, CDN-fronted globally). */
export const PRIMARY_PROBE_URL: string = 'https://cp.cloudflare.com/generate_204';

/** Secondary probe used when the primary is blocked by the selected route. */
export const SECONDARY_PROBE_URL: string = 'https://www.gstatic.com/generate_204';

/** Muse origin reachability check (target site of the whole app). */
export const MUSE_PROBE_URL: string = 'https://muse.ai';

/** Per-probe timeout in milliseconds. */
export const PROBE_TIMEOUT_MS: number = 4000;

/** Max parallel probes issued by batch testing. */
export const PROBE_CONCURRENCY: number = 8;

/** Default local mixed (HTTP + SOCKS5) inbound port of the mihomo core. */
export const DEFAULT_MIXED_PORT: number = 17890;

/** Default external-controller (REST API) port bound to 127.0.0.1. */
export const DEFAULT_CONTROLLER_PORT: number = 19090;
