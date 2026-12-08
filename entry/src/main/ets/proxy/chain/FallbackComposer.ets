/**
 * FallbackComposer.ets — OpenWrt v3.1 4-pass host-aware fallback composer.
 *
 * Ports `webshare-subscription-v3.1.rb:353-488` (analysis-openwrt.md §2.6.2):
 * - the healthy champion is pinned #1 (unless its host is degraded);
 * - Pass 1: independent single-host servers first, alternating airports;
 * - Pass 2: Trojan protocol diversity guarantee (if any Trojan exists);
 * - Pass 3: shared-host round-robin, cap 4 healthy / 2 degraded slots per
 *   shared host, distinct (port, regionCode) per shared host, at most
 *   3 near + 1 remote per shared host;
 * - Pass 4: fill remaining up to poolSize, demoting degraded hosts to tail.
 *
 * Near-only policy (OpenWrt `webshare-health-v3.1.rb` parity): the landing
 * exit is already a US static residential IP, so the 1st-hop transit must be
 * as close as possible. The 4 passes therefore run on the NEAR block
 * (`HK/TW/JP/KR/SG`) FIRST and on the FAR block SECOND: every admitted NEAR
 * node sits strictly before every FAR node, and index #0 is always a healthy
 * NEAR node whenever one exists. FAR rows only fill the tail as emergency
 * backups (never more than ~20% of the pool).
 *
 * Result guarantees (default mobile pool: up to 60 members / 60 distinct
 * (server, port) / every imported airport represented / at most 4 slots on
 * any shared host).
 */

import { DEFAULT_CANDIDATE_POOL_SIZE, DEFAULT_MAX_SLOTS_PER_HOST } from '../core/ProxyConstants';

/** One candidate row fed to the composer. */
export interface FallbackRow {
  /** Chain (landing) name — the fallback group member. */
  name: string;
  /** Transit server hostname (the shared-host key). */
  server: string;
  port: number;
  /** Region code used as the per-host country-diversity key. */
  country: string;
  /** Near-region node (HK/TW/JP/KR/SG). */
  isNear: boolean;
  /** Trojan transit (protocol diversity pass). */
  isTrojan: boolean;
  /** Chain health score (lower is better). */
  healthScore: number;
  /** Host currently degraded. */
  degraded: boolean;
  /** Airport (subscription source) for the alternation. */
  airport: string;
}

/** Default pool size (deep 60-slot multi-airport rotation). */
export const DEFAULT_POOL_SIZE = DEFAULT_CANDIDATE_POOL_SIZE;
/** Default shared-host cap (healthy). */
export const DEFAULT_MAX_SLOTS_PER_SHARED_HOST = DEFAULT_MAX_SLOTS_PER_HOST;
/** Shared-host cap when the host is degraded. */
export const DEFAULT_MAX_SLOTS_DEGRADED_HOST = 2;
/** Max near slots per shared host (then one remote slot). */
export const MAX_NEAR_PER_SHARED_HOST = 3;

interface ComposerState {
  chosen: Array<FallbackRow>;
  chosenNames: Set<string>;
  serverSlots: Map<string, number>;
  serverPorts: Map<string, Set<number>>;
  serverCountries: Map<string, Set<string>>;
  serverNear: Map<string, number>;
  serverRemote: Map<string, number>;
}

function newState(): ComposerState {
  return {
    chosen: [],
    chosenNames: new Set<string>(),
    serverSlots: new Map<string, number>(),
    serverPorts: new Map<string, Set<number>>(),
    serverCountries: new Map<string, Set<string>>(),
    serverNear: new Map<string, number>(),
    serverRemote: new Map<string, number>()
  };
}

/**
 * Admission lambda (port of `add_row`): dedup, slot cap, distinct
 * (port, country) per shared host, and the ≤3 near + 1 remote shape.
 */
function tryAdmit(state: ComposerState, row: FallbackRow, maxSlots: number): boolean {
  if (state.chosenNames.has(row.name)) {
    return false;
  }
  const slots: number = state.serverSlots.get(row.server) ?? 0;
  if (slots >= maxSlots) {
    return false;
  }
  let ports = state.serverPorts.get(row.server);
  if (ports !== undefined && ports.has(row.port)) {
    return false;
  }
  let countries = state.serverCountries.get(row.server);
  if (countries !== undefined && countries.has(row.country)) {
    return false;
  }
  // At most 3 near + 1 remote per shared host.
  const nearCount: number = state.serverNear.get(row.server) ?? 0;
  const remoteCount: number = state.serverRemote.get(row.server) ?? 0;
  if (row.isNear && nearCount >= MAX_NEAR_PER_SHARED_HOST) {
    return false;
  }
  if (!row.isNear && remoteCount >= 1) {
    return false;
  }
  state.chosen.push(row);
  state.chosenNames.add(row.name);
  state.serverSlots.set(row.server, slots + 1);
  if (ports === undefined) {
    ports = new Set<number>();
    state.serverPorts.set(row.server, ports);
  }
  ports.add(row.port);
  if (countries === undefined) {
    countries = new Set<string>();
    state.serverCountries.set(row.server, countries);
  }
  countries.add(row.country);
  if (row.isNear) {
    state.serverNear.set(row.server, nearCount + 1);
  } else {
    state.serverRemote.set(row.server, remoteCount + 1);
  }
  return true;
}

function slotsOf(state: ComposerState, server: string): number {
  return state.serverSlots.get(server) ?? 0;
}

/**
 * Shared-host set in O(N): count occurrences once, then mark every server
 * seen more than once. (The previous per-row scan made composition O(N²).)
 */
function computeSharedHosts(rows: Array<FallbackRow>): Set<string> {
  const counts: Map<string, number> = new Map<string, number>();
  for (const r of rows) {
    const held: number = counts.get(r.server) ?? 0;
    counts.set(r.server, held + 1);
  }
  const shared: Set<string> = new Set<string>();
  counts.forEach((count: number, server: string): void => {
    if (count > 1) {
      shared.add(server);
    }
  });
  return shared;
}

/** Host slot cap: 4 healthy / 2 degraded (v3.1 semantics). */
function maxSlotsFor(row: FallbackRow): number {
  return row.degraded ? DEFAULT_MAX_SLOTS_DEGRADED_HOST : DEFAULT_MAX_SLOTS_PER_SHARED_HOST;
}

/**
 * Run the OpenWrt v3.1 4-pass composer over one tier block (`nearRows` or
 * `farRows`), admitting up to `limit` total members.
 *
 * `sharedHosts` is computed over the FULL row set so a host shared between a
 * near and a far row still obeys the per-host caps.
 */
function runComposerPasses(state: ComposerState, subset: Array<FallbackRow>,
  sharedHosts: Set<string>, limit: number, maxSlotsPerSharedHost?: number): void {
  const configuredCap: number =
    maxSlotsPerSharedHost !== undefined && maxSlotsPerSharedHost > 0
      ? maxSlotsPerSharedHost : DEFAULT_MAX_SLOTS_PER_SHARED_HOST;
  // ---- Pass 1: independent single-host servers first, alternating airports.
  const independent = subset.filter((r: FallbackRow): boolean => !sharedHosts.has(r.server));
  // Alternate airports: bucket by airport, round-robin.
  const byAirport: Map<string, Array<FallbackRow>> = new Map<string, Array<FallbackRow>>();
  for (const r of independent) {
    let bucket = byAirport.get(r.airport);
    if (bucket === undefined) {
      bucket = [];
      byAirport.set(r.airport, bucket);
    }
    bucket.push(r);
  }
  const airportNames: Array<string> = [];
  byAirport.forEach((bucket: Array<FallbackRow>, airport: string): void => {
    airportNames.push(airport);
  });
  // Health-order within each airport bucket.
  for (const airport of airportNames) {
    const bucket = byAirport.get(airport);
    if (bucket !== undefined) {
      bucket.sort((a: FallbackRow, b: FallbackRow): number => a.healthScore - b.healthScore);
    }
  }
  // Alternate airports by healthScore: the healthiest airport's best node
  // leads, so index #0 is the fastest healthy independent candidate.
  airportNames.sort((a: string, b: string): number => {
    const bucketA = byAirport.get(a);
    const bucketB = byAirport.get(b);
    const ha: number = bucketA !== undefined && bucketA.length > 0
      ? bucketA[0].healthScore : Number.MAX_SAFE_INTEGER;
    const hb: number = bucketB !== undefined && bucketB.length > 0
      ? bucketB[0].healthScore : Number.MAX_SAFE_INTEGER;
    if (ha !== hb) {
      return ha < hb ? -1 : 1;
    }
    return a < b ? -1 : (a > b ? 1 : 0);
  });
  let airportCursor = 0;
  let progress = true;
  while (state.chosen.length < limit && progress) {
    progress = false;
    for (let attempt = 0; attempt < airportNames.length && state.chosen.length < limit; attempt++) {
      const airport = airportNames[(airportCursor + attempt) % airportNames.length];
      const bucket = byAirport.get(airport);
      if (bucket !== undefined) {
        for (const r of bucket) {
          if (tryAdmit(state, r, maxSlotsFor(r))) {
            progress = true;
            break;
          }
        }
      }
    }
    airportCursor++;
  }

  // ---- Pass 2: Trojan protocol diversity guarantee (inside this block).
  const hasTrojan = subset.some((r: FallbackRow): boolean => r.isTrojan);
  if (hasTrojan) {
    const trojans = subset.filter((r: FallbackRow): boolean => r.isTrojan)
      .sort((a: FallbackRow, b: FallbackRow): number => a.healthScore - b.healthScore);
    for (const r of trojans) {
      if (state.chosen.length >= limit) {
        break;
      }
      tryAdmit(state, r, maxSlotsFor(r));
    }
  }

  // ---- Pass 3: shared-host round-robin (cap 4 healthy / 2 degraded,
  // distinct (port, country), ≤3 near + 1 remote per host).
  const sharedServers: Array<string> = [];
  sharedHosts.forEach((server: string): void => {
    let inSubset = false;
    for (const r of subset) {
      if (r.server === server) {
        inSubset = true;
        break;
      }
    }
    if (inSubset) {
      sharedServers.push(server);
    }
  });
  sharedServers.sort();
  let sharedProgress = true;
  while (state.chosen.length < limit && sharedProgress) {
    sharedProgress = false;
    for (const server of sharedServers) {
      if (state.chosen.length >= limit) {
        break;
      }
      const hostRows = subset.filter((r: FallbackRow): boolean => r.server === server);
      if (hostRows.length === 0) {
        continue;
      }
      // First healthy slots (nearest-first by near flag), then degraded.
      const healthy = hostRows.filter((r: FallbackRow): boolean => !r.degraded)
        .sort((a: FallbackRow, b: FallbackRow): number => a.healthScore - b.healthScore);
      const degraded = hostRows.filter((r: FallbackRow): boolean => r.degraded)
        .sort((a: FallbackRow, b: FallbackRow): number => a.healthScore - b.healthScore);
      // Per-row cap: the configured cap AND the row's own healthy/degraded
      // cap (P2-PROXY-2 / P2-APP-23). A degraded row therefore respects the
      // tighter of the two instead of the first row's cap.
      // Near slots first (≤3), then remote (≤1).
      for (const r of healthy) {
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        if (r.isNear && tryAdmit(state, r, rowCap)) {
          sharedProgress = true;
        }
      }
      for (const r of healthy) {
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        if (!r.isNear && tryAdmit(state, r, rowCap)) {
          sharedProgress = true;
        }
      }
      for (const r of degraded) {
        const rowCap = Math.min(configuredCap, maxSlotsFor(r));
        if (slotsOf(state, server) >= rowCap) {
          break;
        }
        if (tryAdmit(state, r, rowCap)) {
          sharedProgress = true;
        }
      }
    }
  }

  // ---- Pass 4: fill remaining up to the block limit, degraded to the tail.
  const remaining = subset.slice()
    .sort((a: FallbackRow, b: FallbackRow): number => {
      if (a.degraded !== b.degraded) {
        return a.degraded ? 1 : -1;
      }
      return a.healthScore - b.healthScore;
    });
  for (const r of remaining) {
    if (state.chosen.length >= limit) {
      break;
    }
    tryAdmit(state, r, Math.min(configuredCap, maxSlotsFor(r)));
  }
}

/**
 * Compose the ordered fallback member list.
 *
 * NEAR rows are composed first (strict OpenWrt v3.1 `near-only` parity) and
 * FAR rows only fill the remaining tail slots as emergency backups.
 *
 * @param rows all admissible chain candidates (one per minted chain)
 * @param poolSize final member cap (default 60)
 * @param maxSlotsPerSharedHost configured shared-host cap (default 4)
 * @param championName chain to pin first (only when healthy AND near, or when
 *   no healthy near node exists at all)
 */
export function composeFallbackOrder(rows: Array<FallbackRow>, poolSize?: number,
  maxSlotsPerSharedHost?: number, championName?: string): Array<FallbackRow> {
  const size = poolSize !== undefined && poolSize > 0 ? poolSize : DEFAULT_POOL_SIZE;
  const state = newState();

  const hasAnyHealthyNear: boolean =
    rows.some((r: FallbackRow): boolean => r.isNear && !r.degraded);

  // Champion pinning: a healthy NEAR champion always leads. A FAR champion is
  // only pinned when NO healthy NEAR node exists (total near outage), so a
  // stale US champion can never sit ahead of a healthy HK/JP/SG node.
  if (championName !== undefined && championName.length > 0) {
    for (const r of rows) {
      if (r.name === championName) {
        if (!r.degraded && (r.isNear || !hasAnyHealthyNear)) {
          tryAdmit(state, r, maxSlotsFor(r));
        }
        break;
      }
    }
  }

  // Classify shared vs independent hosts over the FULL row set (O(N)).
  const sharedHosts: Set<string> = computeSharedHosts(rows);

  const nearRows: Array<FallbackRow> = rows.filter((r: FallbackRow): boolean => r.isNear);
  const farRows: Array<FallbackRow> = rows.filter((r: FallbackRow): boolean => !r.isNear);

  // NEAR budget: keep the front 80% of the pool (at least size - 12) for
  // diverse NEAR nodes while still reserving tail room for FAR emergency
  // backups. With 60 slots that is 48-55 NEAR + 5-12 FAR.
  const nearBudget: number = farRows.length > 0 && size >= 12
    ? Math.max(size - Math.min(12, Math.floor(size * 0.2)), size - farRows.length)
    : size;

  runComposerPasses(state, nearRows, sharedHosts, nearBudget, maxSlotsPerSharedHost);
  runComposerPasses(state, farRows, sharedHosts, size, maxSlotsPerSharedHost);

  return state.chosen;
}
