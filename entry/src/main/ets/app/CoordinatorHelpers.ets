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

import { ProxyNode } from '../contracts/ProxyContracts';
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
