/**
 * ProxyLifecycleQueue.ets — serialized, latest-wins proxy transition queue.
 *
 * ProxyManagerImpl has exactly one lifecycle owner: its `busy` flag refuses an
 * overlapping enable / disable / setMode / restart. Rapid user taps (proxy
 * on/off, 链式代理 toggle, 保存配置, subscription switch) used to call the
 * manager concurrently: the refused call surfaced as `内核未重启` /
 * `代理启动失败`, and a stop/start collision could leave the runtime wedged in
 * ERROR.
 *
 * This queue makes the coordinator the single caller:
 *  - at most ONE transition executes at a time (strict serialization);
 *  - transitions are coalesced per LANE with latest-wins semantics: a newer
 *    intent replaces an older PENDING intent of the same lane, and a queued
 *    intent that already has a newer same-lane successor is never executed;
 *  - every intent carries a monotonic sequence number; `isSuperseded(seq)`
 *    lets callers suppress stale failure toasts once a newer intent exists;
 *  - before executing, the queue cooperatively waits (bounded, short polls)
 *    for ProxyManager to release `busy`, and a transition the manager still
 *    refuses as BUSY is retried once after a short delay.
 *
 * Pure ArkTS: no Kit imports, no native modules — the local Hypium suite
 * exercises the exact production scheduling rules.
 */

/** Coalescing lanes. Intents in the same lane keep only the latest pending one. */
export const PROXY_LANE_TOGGLE: string = 'proxy-toggle';
export const PROXY_LANE_CHAIN: string = 'chain-config';
export const PROXY_LANE_FILTER: string = 'filter-config';
export const PROXY_LANE_SUBSCRIPTION_ACTIVE: string = 'subscription-active';
export const PROXY_LANE_SUBSCRIPTION_ENABLED: string = 'subscription-enabled:';
export const PROXY_LANE_AUTOMATION: string = 'automation';
export const PROXY_LANE_POOL: string = 'pool-reload';
export const PROXY_LANE_RECOVERY: string = 'recovery';
export const PROXY_LANE_HEAL: string = 'foreground-heal';
export const PROXY_LANE_STARTUP: string = 'startup';

/** Saves that wait after persistence must never replay a vault or disk write. */
export enum ProxyBusyPolicy {
  QUEUE_RETRY = 'queue-retry',
  EXECUTOR_WAITS = 'executor-waits'
}

/**
 * Scheduling priority for a queued intent. Lower value = less urgent.
 * Foreground user actions and network-handoff enforcement must never wait
 * behind optional background maintenance (pool reloads, kernel heals); those
 * background intents are also preemptible while they sit in a long idle wait.
 */
export enum ProxyTransitionPriority {
  /** Optional maintenance that may be deferred/dropped for higher-priority work. */
  BACKGROUND = 0,
  /** Interactive or startup transitions (default). */
  NORMAL = 1,
  /** Network-handoff / fail-closed recovery: jumps ahead and clears background. */
  URGENT = 2
}

/** How one transition settled. */
export enum ProxyTransitionOutcome {
  /** The executor ran to completion (business failure is reported in-band). */
  COMPLETED = 'completed',
  /** The executor threw / reported a concrete failure. */
  FAILED = 'failed',
  /** ProxyManager still owned the kernel after the bounded wait + retry. */
  BUSY = 'busy',
  /** A newer intent in the same lane replaced this one before it could run. */
  SUPERSEDED = 'superseded'
}

/** Executor result. The queue adds the sequence number in its completion. */
export interface ProxyTransitionResult {
  outcome: ProxyTransitionOutcome;
  /** Redacted diagnostic text (empty unless FAILED). */
  error: string;
}

/** `enqueue()` settlement: the intent's monotonic sequence + its result. */
export interface ProxyTransitionCompletion {
  seq: number;
  result: ProxyTransitionResult;
}

/** Transition body. `seq` is the intent's monotonic sequence number. */
export type ProxyTransitionExecutor =
  (seq: number) => Promise<ProxyTransitionResult>;

/** Queue timing policy (injectable so tests run with millisecond budgets). */
export interface ProxyLifecycleQueueOptions {
  /** Poll cadence while waiting for ProxyManager to release `busy`. */
  idlePollMs: number;
  /** Total cooperative wait before a transition proceeds anyway. */
  idleBudgetMs: number;
  /** Delay before retrying a transition the manager refused as BUSY. */
  busyRetryDelayMs: number;
  /** Extra attempts after a BUSY refusal (1 = retry once). */
  maxBusyRetries: number;
}

/** Production timing: short polls, bounded wait, exactly one BUSY retry. */
export function defaultProxyLifecycleQueueOptions(): ProxyLifecycleQueueOptions {
  const options: ProxyLifecycleQueueOptions = {
    idlePollMs: 120,
    idleBudgetMs: 4000,
    busyRetryDelayMs: 220,
    maxBusyRetries: 1
  };
  return options;
}

/** Successful transition result. */
export function proxyTransitionDone(): ProxyTransitionResult {
  const result: ProxyTransitionResult = {
    outcome: ProxyTransitionOutcome.COMPLETED,
    error: ''
  };
  return result;
}

/** The manager still owned the kernel; the queue may retry once. */
export function proxyTransitionBusy(): ProxyTransitionResult {
  const result: ProxyTransitionResult = {
    outcome: ProxyTransitionOutcome.BUSY,
    error: ''
  };
  return result;
}

/** Concrete transition failure (error text must already be redacted). */
export function proxyTransitionFailed(error: string): ProxyTransitionResult {
  const result: ProxyTransitionResult = {
    outcome: ProxyTransitionOutcome.FAILED,
    error: error
  };
  return result;
}

function proxyTransitionSuperseded(): ProxyTransitionResult {
  const result: ProxyTransitionResult = {
    outcome: ProxyTransitionOutcome.SUPERSEDED,
    error: ''
  };
  return result;
}

function transitionErrorText(err: Object | null | undefined): string {
  if (err instanceof Error) {
    return err.message;
  }
  if (err === null || err === undefined) {
    return 'unknown transition error';
  }
  // A native/Kit callback may throw a cyclic object. Error formatting is on
  // the queue's settlement path, so it must never throw and strand callers.
  try {
    const serialized: string = JSON.stringify(err);
    return serialized !== undefined && serialized.length > 0
      ? serialized : 'unknown transition error';
  } catch (serializeErr) {
    return 'unserializable transition error';
  }
}

function alwaysIdle(): boolean {
  return false;
}

/** One queued intent. */
class QueuedProxyTransition {
  readonly seq: number;
  readonly lane: string;
  readonly label: string;
  readonly executor: ProxyTransitionExecutor;
  readonly busyPolicy: ProxyBusyPolicy;
  readonly priority: ProxyTransitionPriority;
  readonly resolve: (completion: ProxyTransitionCompletion) => void;
  /** Set when a background intent yields its idle wait to a higher-priority one. */
  deferred: boolean = false;

  constructor(seq: number, lane: string, label: string,
    executor: ProxyTransitionExecutor, busyPolicy: ProxyBusyPolicy,
    priority: ProxyTransitionPriority,
    resolve: (completion: ProxyTransitionCompletion) => void) {
    this.seq = seq;
    this.lane = lane;
    this.label = label;
    this.executor = executor;
    this.busyPolicy = busyPolicy;
    this.priority = priority;
    this.resolve = resolve;
  }
}

/** Internal: one execution attempt's settlement plus whether it was deferred. */
interface ProxyExecutionOutcome {
  result: ProxyTransitionResult;
  requeued: boolean;
}

/**
 * Serialized latest-wins transition scheduler. One instance per coordinator.
 */
export class ProxyLifecycleQueue {
  private readonly isManagerBusy: () => boolean;
  private readonly idlePollMs: number;
  private readonly idleBudgetMs: number;
  private readonly busyRetryDelayMs: number;
  private readonly maxBusyRetries: number;

  /** Monotonic intent counter (never reset). */
  private seqCounter: number = 0;
  /** Highest sequence enqueued so far; `seq < latestSeq` means superseded. */
  private latestSeq: number = 0;
  /** Highest sequence enqueued per lane (toast suppression precision). */
  private readonly latestSeqByLane: Map<string, number> = new Map<string, number>();

  private readonly pending: Array<QueuedProxyTransition> = [];
  private active: QueuedProxyTransition | null = null;
  private draining: boolean = false;
  private disposed: boolean = false;

  constructor(isManagerBusy: () => boolean = alwaysIdle,
    options: ProxyLifecycleQueueOptions = defaultProxyLifecycleQueueOptions()) {
    this.isManagerBusy = isManagerBusy;
    this.idlePollMs = options.idlePollMs > 0 ? options.idlePollMs : 1;
    this.idleBudgetMs = options.idleBudgetMs > 0 ? options.idleBudgetMs : 0;
    this.busyRetryDelayMs = options.busyRetryDelayMs > 0 ? options.busyRetryDelayMs : 0;
    this.maxBusyRetries = options.maxBusyRetries > 0 ? options.maxBusyRetries : 0;
  }

  /**
   * Queue one intent. Resolves when it executes, is replaced by a newer
   * same-lane intent, or the queue is disposed. Never rejects.
   */
  enqueue(lane: string, label: string,
    executor: ProxyTransitionExecutor,
    busyPolicy: ProxyBusyPolicy = ProxyBusyPolicy.QUEUE_RETRY,
    priority: ProxyTransitionPriority = ProxyTransitionPriority.NORMAL): Promise<ProxyTransitionCompletion> {
    const seq: number = ++this.seqCounter;
    this.latestSeq = seq;
    this.latestSeqByLane.set(lane, seq);
    let resolveFn: (completion: ProxyTransitionCompletion) => void =
      (completion: ProxyTransitionCompletion): void => {
      };
    const promise: Promise<ProxyTransitionCompletion> =
      new Promise<ProxyTransitionCompletion>(
        (resolve: (value: ProxyTransitionCompletion) => void): void => {
          resolveFn = resolve;
        });
    if (this.disposed) {
      resolveFn(this.completionOf(seq, proxyTransitionSuperseded()));
      return promise;
    }
    const entry: QueuedProxyTransition =
      new QueuedProxyTransition(seq, lane, label, executor, busyPolicy, priority, resolveFn);
    // Latest-wins inside the lane: drop the older PENDING intent(s) and let
    // their callers settle immediately as superseded.
    for (let i = this.pending.length - 1; i >= 0; i--) {
      if (this.pending[i].lane === lane) {
        const dropped: QueuedProxyTransition = this.pending[i];
        this.pending.splice(i, 1);
        dropped.resolve(this.completionOf(dropped.seq, proxyTransitionSuperseded()));
      }
    }
    if (priority === ProxyTransitionPriority.URGENT) {
      // A network-handoff/fail-closed recovery clears optional background
      // maintenance that is still waiting: it must not queue behind it.
      for (let i = this.pending.length - 1; i >= 0; i--) {
        if (this.pending[i].priority === ProxyTransitionPriority.BACKGROUND) {
          const dropped: QueuedProxyTransition = this.pending[i];
          this.pending.splice(i, 1);
          dropped.resolve(this.completionOf(dropped.seq, proxyTransitionSuperseded()));
        }
      }
    }
    this.insertPending(entry);
    this.kickDrain();
    return promise;
  }

  /** Convenience wrapper: enqueue a network-handoff / fail-closed recovery. */
  enqueueUrgent(lane: string, label: string,
    executor: ProxyTransitionExecutor,
    busyPolicy: ProxyBusyPolicy = ProxyBusyPolicy.QUEUE_RETRY): Promise<ProxyTransitionCompletion> {
    return this.enqueue(lane, label, executor, busyPolicy, ProxyTransitionPriority.URGENT);
  }

  /**
   * Insert keeping higher priority first and FIFO within a priority band, so a
   * recovery intent jumps ahead of queued maintenance without reordering peers.
   */
  private insertPending(entry: QueuedProxyTransition): void {
    let index: number = this.pending.length;
    for (let i = 0; i < this.pending.length; i++) {
      if (this.pending[i].priority < entry.priority) {
        index = i;
        break;
      }
    }
    this.pending.splice(index, 0, entry);
  }

  /** True when a strictly higher-priority intent is waiting behind `entry`. */
  private hasHigherPriorityPending(entry: QueuedProxyTransition): boolean {
    for (let i = 0; i < this.pending.length; i++) {
      if (this.pending[i].priority > entry.priority) {
        return true;
      }
    }
    return false;
  }

  /**
   * True once a newer intent (any lane) was enqueued after `seq`. Callers use
   * this at toast time so a superseded transition never reports a misleading
   * `内核未重启` / `代理启动失败` while the newest intent is queued behind it.
   */
  isSuperseded(seq: number): boolean {
    return seq < this.latestSeq;
  }

  /**
   * True once a newer intent in the SAME lane was enqueued after `seq`.
   * This is the precise toast gate: a background pool reload or foreground
   * heal in another lane must never silence a real user-action failure.
   */
  isSupersededInLane(lane: string, seq: number): boolean {
    const latest: number | undefined = this.latestSeqByLane.get(lane);
    if (latest === undefined) {
      return false;
    }
    return seq < latest;
  }

  /** True while a newer pending intent exists for the given lane. */
  hasPendingForLane(lane: string): boolean {
    for (let i = 0; i < this.pending.length; i++) {
      if (this.pending[i].lane === lane) {
        return true;
      }
    }
    return false;
  }

  /** Highest sequence enqueued so far (0 before the first enqueue). */
  latestTransitionSeq(): number {
    return this.latestSeq;
  }

  /** Sequence currently executing (0 when idle). */
  currentTransitionSeq(): number {
    return this.active !== null ? this.active.seq : 0;
  }

  pendingCount(): number {
    return this.pending.length;
  }

  /** True when nothing is running and nothing is pending. */
  isIdle(): boolean {
    return this.active === null && this.pending.length === 0;
  }

  isDisposed(): boolean {
    return this.disposed;
  }

  /**
   * Reject every pending intent (resolved as SUPERSEDED) and refuse new work.
   * A transition already executing is allowed to settle; executors that check
   * `AppCoordinator.disposed` exit without touching a torn-down manager.
   */
  dispose(): void {
    if (this.disposed) {
      return;
    }
    this.disposed = true;
    const dropped: Array<QueuedProxyTransition> = this.pending.slice();
    this.pending.splice(0, this.pending.length);
    for (let i = 0; i < dropped.length; i++) {
      dropped[i].resolve(this.completionOf(dropped[i].seq, proxyTransitionSuperseded()));
    }
  }

  private completionOf(seq: number,
    result: ProxyTransitionResult): ProxyTransitionCompletion {
    const completion: ProxyTransitionCompletion = {
      seq: seq,
      result: result
    };
    return completion;
  }

  private kickDrain(): void {
    if (this.draining || this.disposed) {
      return;
    }
    this.draining = true;
    this.drain().catch((): void => {
      // drain() never rejects by design; this is purely defensive.
    });
  }

  private async drain(): Promise<void> {
    try {
      while (!this.disposed && this.pending.length > 0) {
        const nextEntry: QueuedProxyTransition | undefined = this.pending.shift();
        if (nextEntry === undefined) {
          break;
        }
        const entry: QueuedProxyTransition = nextEntry;
        this.active = entry;
        let outcome: ProxyExecutionOutcome;
        try {
          outcome = await this.executeWithCooperativeRetry(entry);
        } catch (err) {
          // Every enqueue MUST settle: an unexpected wait/delay failure is a
          // failed transition, never a hung caller.
          outcome = { result: proxyTransitionFailed(transitionErrorText(err)), requeued: false };
        }
        this.active = null;
        if (outcome.requeued) {
          // A background intent yielded its idle wait to a higher-priority
          // intent; re-insert (still bounded, still settles) and keep draining.
          this.insertPending(entry);
          continue;
        }
        entry.resolve(this.completionOf(entry.seq, outcome.result));
      }
    } finally {
      this.active = null;
      this.draining = false;
      if (!this.disposed && this.pending.length > 0) {
        this.kickDrain();
      }
    }
  }

  /**
   * Run one intent after a bounded cooperative wait for ProxyManager idle.
   * A BUSY refusal is retried once (never immediately surfaced as a failure).
   */
  private async executeWithCooperativeRetry(
    entry: QueuedProxyTransition): Promise<ProxyExecutionOutcome> {
    let retries: number = 0;
    while (true) {
      if (entry.busyPolicy === ProxyBusyPolicy.EXECUTOR_WAITS) {
        // Preserve same-tick coalescing without adding a second idle budget.
        await Promise.resolve();
      } else {
        await this.waitForManagerIdle(entry);
      }
      if (this.disposed) {
        return { result: proxyTransitionSuperseded(), requeued: false };
      }
      if (entry.deferred) {
        entry.deferred = false;
        return { result: proxyTransitionSuperseded(), requeued: true };
      }
      // Re-check AFTER the idle wait: a newer same-lane intent may have
      // arrived while this one was waiting. Skipping here is what makes a
      // rapid ON→OFF→ON burst collapse to ONE kernel call (latest-wins).
      if (this.isSupersededInLane(entry.lane, entry.seq) &&
        this.hasPendingForLane(entry.lane)) {
        return { result: proxyTransitionSuperseded(), requeued: false };
      }
      let result: ProxyTransitionResult;
      try {
        result = await entry.executor(entry.seq);
      } catch (err) {
        result = proxyTransitionFailed(transitionErrorText(err));
      }
      if (result.outcome !== ProxyTransitionOutcome.BUSY || entry.busyPolicy === ProxyBusyPolicy.EXECUTOR_WAITS) {
        return { result: result, requeued: false };
      }
      if (retries >= this.maxBusyRetries || this.disposed ||
        this.isSupersededInLane(entry.lane, entry.seq)) {
        return { result: result, requeued: false };
      }
      retries++;
      await this.delay(this.busyRetryDelayMs);
    }
  }

  /**
   * Short-poll until the manager reports idle or the budget expires. A
   * background intent abandons the wait as soon as a higher-priority intent is
   * queued, so a network-handoff recovery never starves behind a slow idle
   * wait; the background intent is then deferred (not lost).
   */
  private async waitForManagerIdle(entry: QueuedProxyTransition): Promise<void> {
    if (!this.isManagerBusy()) {
      return;
    }
    const deadline: number = Date.now() + this.idleBudgetMs;
    while (!this.disposed && this.isManagerBusy() && Date.now() < deadline) {
      if (entry.priority === ProxyTransitionPriority.BACKGROUND &&
        this.hasHigherPriorityPending(entry)) {
        entry.deferred = true;
        return;
      }
      await this.delay(this.idlePollMs);
    }
  }

  private delay(ms: number): Promise<void> {
    if (ms <= 0) {
      return Promise.resolve();
    }
    return new Promise<void>((resolve: () => void): void => {
      setTimeout((): void => {
        resolve();
      }, ms);
    });
  }
}
