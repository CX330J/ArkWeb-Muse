/**
 * CoordinatorHelpers.ets — pure, Kit-free helpers for AppCoordinator.
 *
 * This module deliberately imports ONLY the shared contracts (which have no
 * @kit dependencies), so every function here is exercisable by the local
 * Hypium JSVM without ArkWeb / AbilityKit / NotificationKit stubs.
 *
 * Owns:
 *   - runBoundedBatch: a worker-pool executor with a shared cursor and
 *     per-item error isolation (one failed item never aborts its siblings);
 *   - DelayBatchCollector: accumulates probe results and reports when a
 *     batch flush is due (every N completions);
 *   - applyDelaysToNodes: one-pass immutable merge of probe delays into the
 *     node array (only changed nodes are cloned);
 *   - resolveNotificationTargetProfile: pure click-through resolution
 *     (active match / valid switch target / deleted-profile fallback).
 */

import { ChainAdvancedConfig, ProxyMode, ProxyNode } from '../contracts/ProxyContracts';
import { MuseAccountProfile } from '../contracts/ProfileContracts';

/** Worker-pool width for batch ping (6 concurrent probes). */
export const BATCH_PING_CONCURRENCY: number = 6;

/** Shared cursor for the bounded worker pool (ArkTS-safe mutable state). */
class BatchCursor {
  cursor: number = 0;
}

/**
 * One worker of the bounded pool: pulls the next index, runs the worker, and
 * swallows per-item failures so the remaining items still execute.
 */
async function runBatchWorker<T>(items: Array<T>,
  worker: (item: T, index: number) => Promise<void>,
  state: BatchCursor): Promise<void> {
  while (true) {
    const index: number = state.cursor;
    if (index >= items.length) {
      return;
    }
    state.cursor = index + 1;
    try {
      await worker(items[index], index);
    } catch (err) {
      // Per-item isolation: a failed probe never aborts sibling probes.
    }
  }
}

/**
 * Executes `worker` over `items` with at most `concurrency` tasks in flight.
 * Wall time is ~ceil(n / concurrency) rounds instead of n sequential awaits.
 * The worker owns result accumulation; a throw is treated as a failed item.
 */
export async function runBoundedBatch<T>(items: Array<T>, concurrency: number,
  worker: (item: T, index: number) => Promise<void>): Promise<void> {
  const total: number = items.length;
  if (total === 0) {
    return;
  }
  const limit: number = concurrency > 0 ? Math.min(concurrency, total) : 1;
  const state: BatchCursor = new BatchCursor();
  const workers: Array<Promise<void>> = [];
  for (let i = 0; i < limit; i++) {
    workers.push(runBatchWorker(items, worker, state));
  }
  await Promise.all(workers);
}

/**
 * Accumulates probe results and signals when a flush is due.
 * `record()` returns true on every `flushSize`-th completion so the
 * coordinator publishes ONE snapshot per batch instead of one per ping.
 */
export class DelayBatchCollector {
  private readonly pending: Map<string, number> = new Map<string, number>();
  private readonly flushSize: number;
  private completed: number = 0;

  constructor(flushSize: number) {
    this.flushSize = flushSize > 0 ? flushSize : 1;
  }

  /** Records one finished probe; true when a batch flush is due. */
  record(nodeName: string, delayMs: number): boolean {
    this.pending.set(nodeName, delayMs);
    this.completed++;
    return this.completed % this.flushSize === 0;
  }

  /** Copies and clears the pending delays for one applyDelaysToNodes pass. */
  take(): Map<string, number> {
    const out: Map<string, number> = new Map<string, number>();
    this.pending.forEach((delayMs: number, nodeName: string): void => {
      out.set(nodeName, delayMs);
    });
    this.pending.clear();
    return out;
  }

  hasPending(): boolean {
    return this.pending.size > 0;
  }

  completedCount(): number {
    return this.completed;
  }
}

/** Defensive copy of one node (optional fields preserved only when present). */
export function copyProxyNode(source: ProxyNode): ProxyNode {
  const copy: ProxyNode = {
    name: source.name,
    type: source.type,
    server: source.server,
    port: source.port,
    lines: source.lines,
    airport: source.airport,
    regionCode: source.regionCode,
    regionLabel: source.regionLabel,
    regionTier: source.regionTier,
    isNativeTag: source.isNativeTag,
    delayMs: source.delayMs,
    alive: source.alive
  };
  if (source.multiplier !== undefined) {
    copy.multiplier = source.multiplier;
  }
  if (source.ispTag !== undefined) {
    copy.ispTag = source.ispTag;
  }
  return copy;
}

/**
 * Merges probe delays into the node array in ONE pass.
 * Only nodes present in `delays` are cloned/updated (`delayMs` + `alive`);
 * every other node keeps its identity. The input array is never mutated.
 */
export function applyDelaysToNodes(nodes: Array<ProxyNode>,
  delays: Map<string, number>): Array<ProxyNode> {
  const next: Array<ProxyNode> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    const delayMs: number | undefined = delays.get(node.name);
    if (delayMs === undefined) {
      next.push(node);
      continue;
    }
    const copy: ProxyNode = copyProxyNode(node);
    copy.delayMs = delayMs;
    copy.alive = delayMs > 0;
    next.push(copy);
  }
  return next;
}

/** Outcome of resolving a notification route against the profile list. */
export interface NotificationProfileResolution {
  /** Profile the route should land on (the active one when it cannot). */
  targetProfileId: string;
  /** True only when a real profile switch is required. */
  shouldSwitch: boolean;
  /** True when a non-empty requested id no longer exists (deleted account). */
  missingTarget: boolean;
}

/**
 * Resolves a notification route's profile id:
 *  - empty request (or already active) keeps the active profile;
 *  - a known, different profile is a valid switch target;
 *  - a non-empty id that is absent from a LOADED profile list is reported
 *    as `missingTarget` so the caller can toast and stay put;
 *  - an empty profile list means profile data has not loaded yet, so an
 *    unknown id is never reported as deleted (conservative no-toast).
 */
export function resolveNotificationTargetProfile(profiles: Array<MuseAccountProfile>,
  activeId: string, requestedId: string): NotificationProfileResolution {
  const requested: string = requestedId.trim();
  if (requested.length === 0 || requested === activeId) {
    const keep: NotificationProfileResolution = {
      targetProfileId: activeId,
      shouldSwitch: false,
      missingTarget: false
    };
    return keep;
  }
  if (profiles.length === 0) {
    const unresolved: NotificationProfileResolution = {
      targetProfileId: activeId,
      shouldSwitch: false,
      missingTarget: false
    };
    return unresolved;
  }
  for (let i = 0; i < profiles.length; i++) {
    if (profiles[i].id === requested) {
      const found: NotificationProfileResolution = {
        targetProfileId: requested,
        shouldSwitch: true,
        missingTarget: false
      };
      return found;
    }
  }
  const missing: NotificationProfileResolution = {
    targetProfileId: activeId,
    shouldSwitch: false,
    missingTarget: true
  };
  return missing;
}

// --------------------------------------------------------------------------
// fail-closed requirement projection (pure)
// --------------------------------------------------------------------------

/** Saved-manual-setting projection consumed by AppCoordinator. */
export interface ManualProxyRequirement {
  required: boolean;
  targetMode: ProxyMode;
}

/**
 * Resolve the fall-through (automation KEEP / disabled) saved-setting policy.
 *
 * STRICT WEBSHARE CHAIN healing: an enabled proxy whose persisted mode is a
 * legacy DIRECT but whose chain is enabled is STILL required and boots
 * CHAINED — the old disableInternal bug must never downgrade the chain to a
 * plain 1-hop airport exit (or to direct).
 */
export function resolveManualProxyRequirement(enabled: boolean, mode: ProxyMode,
  chainEnabled: boolean): ManualProxyRequirement {
  if (!enabled) {
    const off: ManualProxyRequirement = {
      required: false,
      targetMode: ProxyMode.DIRECT
    };
    return off;
  }
  const required: boolean = chainEnabled || mode !== ProxyMode.DIRECT;
  let target: ProxyMode = mode;
  if (chainEnabled) {
    target = ProxyMode.CHAINED;
  } else if (mode === ProxyMode.DIRECT) {
    // An enabled proxy with a stale DIRECT mode boots STANDARD (healing).
    target = ProxyMode.STANDARD;
  }
  const out: ManualProxyRequirement = {
    required: required,
    targetMode: target
  };
  return out;
}

/**
 * P0-APP-1: STARTING / STOPPING / ERROR must never leave the gate open on a
 * stale `proxyRequired === false`. Any non-DIRECT mode in a transitional
 * state keeps the requirement armed unless the user explicitly chose DIRECT.
 */
export function transitionKeepsProxyRequired(mode: ProxyMode,
  manualDirectIntent: boolean): boolean {
  return mode !== ProxyMode.DIRECT && !manualDirectIntent;
}

/**
 * P1-APP-2: a plain NodeExplorer row may only be single-probed while it is a
 * member of the LIVE chained pool. Unknown pool state (no live names yet) is
 * permissive so a just-booted kernel is never blocked; once the pool is known,
 * nodes outside it are refused instead of recording a meaningless -1.
 */
export function isChainedProbeEligible(mode: ProxyMode, eligibleNames: Array<string>,
  nodeName: string): boolean {
  if (mode !== ProxyMode.CHAINED || eligibleNames.length === 0) {
    return true;
  }
  return eligibleNames.indexOf(nodeName) >= 0;
}

/**
 * P2-APP-3: a chained config is only persistable when its landing endpoint is
 * complete. The same gate is enforced again by buildChainInjection() (fail
 * closed), so a saved config can never silently boot an unusable chain.
 */
export function chainLandingComplete(config: ChainAdvancedConfig): boolean {
  if (!config.enabled) {
    return true;
  }
  const landing = config.landing;
  return landing.enabled && landing.server.trim().length > 0 &&
    landing.port >= 1 && landing.port <= 65535;
}

/** P2-APP-3: structural config equality (skip a pointless kernel restart). */
export function chainConfigsEqual(a: ChainAdvancedConfig, b: ChainAdvancedConfig): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

// --------------------------------------------------------------------------
// OAuth popup classification (pure)
// --------------------------------------------------------------------------

/**
 * Host markers that identify a genuine OAuth/SSO popup. Matching is EXACT or
 * DOT-BOUNDARY SUFFIX only (`host === marker || host.endsWith('.' + marker)`),
 * so `accounts.google.com.evil.com` can never keep an opener bound.
 */
const OAUTH_POPUP_HOST_MARKERS: Array<string> = [
  'accounts.google.com',
  'appleid.apple.com',
  'facebook.com',
  'meta.com',
  'github.com',
  'login.microsoftonline.com',
  'auth.muse.ai'
];

/** Muse-owned hosts: a path segment `oauth` marks their SSO flows. */
const MUSE_HOST_SUFFIX: string = 'muse.ai';

/** Lowercased host + path of an http(s) URL (userinfo/port/query dropped). */
interface PopupTarget {
  host: string;
  path: string;
}

function parsePopupTarget(lowerUrl: string): PopupTarget {
  const schemeEnd: number = lowerUrl.indexOf('://');
  if (schemeEnd < 0) {
    const invalid: PopupTarget = { host: '', path: '' };
    return invalid;
  }
  let rest: string = lowerUrl.substring(schemeEnd + 3);
  const hash: number = rest.indexOf('#');
  if (hash >= 0) {
    rest = rest.substring(0, hash);
  }
  const question: number = rest.indexOf('?');
  if (question >= 0) {
    rest = rest.substring(0, question);
  }
  const slash: number = rest.indexOf('/');
  let authority: string = slash >= 0 ? rest.substring(0, slash) : rest;
  const path: string = slash >= 0 ? rest.substring(slash) : '';
  const at: number = authority.lastIndexOf('@');
  if (at >= 0) {
    authority = authority.substring(at + 1);
  }
  // Drop the port. DNS host markers only, so the simple colon split is safe.
  const colon: number = authority.indexOf(':');
  if (colon >= 0) {
    authority = authority.substring(0, colon);
  }
  const target: PopupTarget = { host: authority, path: path };
  return target;
}

function hostMatchesMarker(host: string, marker: string): boolean {
  return host === marker || host.endsWith('.' + marker);
}

/**
 * P2-APP-11: true only for windows that genuinely need their opener bound:
 * empty/about:blank windows (the opener script writes the document) and
 * known OAuth/SSO hosts. The `oauth` substring check is restricted to the
 * PATH of Muse-owned hosts, so `https://evil.com/oauth` is a plain link and
 * `https://accounts.google.com.evil.com` is never treated as Google.
 */
export function isOAuthPopupTarget(rawUrl: string): boolean {
  const trimmed: string = rawUrl.trim();
  if (trimmed.length === 0) {
    return true;
  }
  const lower: string = trimmed.toLowerCase();
  if (lower.startsWith('about:')) {
    return true;
  }
  const target: PopupTarget = parsePopupTarget(lower);
  if (target.host.length === 0) {
    return false;
  }
  for (let i = 0; i < OAUTH_POPUP_HOST_MARKERS.length; i++) {
    if (hostMatchesMarker(target.host, OAUTH_POPUP_HOST_MARKERS[i])) {
      return true;
    }
  }
  const museHost: boolean = target.host === MUSE_HOST_SUFFIX ||
    target.host.endsWith('.' + MUSE_HOST_SUFFIX);
  return museHost && target.path.indexOf('oauth') >= 0;
}
