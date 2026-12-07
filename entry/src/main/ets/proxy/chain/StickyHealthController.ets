/**
 * StickyHealthController.ets — pure-ArkTS port of the OpenWrt v3.1
 * `webshare-health-v3.1.rb` stability-first sticky health controller.
 *
 * Policy summary (verbatim from the router source):
 *   * The active chain is kept unless it fails ACTIVE_FAIL_ROUNDS consecutive
 *     health rounds; every round itself tries two probe URLs (primary, then
 *     secondary only when the primary reports a probe failure).
 *   * A replacement must be verified with multiple probes and have a proven
 *     recent history; one lucky probe is never enough.
 *   * Proactive (latency) switching is disabled for healthy nodes. It is only
 *     considered when the active node is genuinely degraded, the candidate has
 *     a long, clean sample history, an independent front host, and the
 *     composite advantage is large.
 *   * Every switch starts a cooldown; the node we left is temporarily
 *     abandoned and, after an emergency failure switch, quarantined.
 *   * Flaky nodes accumulate an EWMA failure penalty and exponential probe
 *     backoff so they cannot win the ranking with a short lucky streak.
 *
 * Mobile adaptation notes:
 *   - No Ruby / curl / YAML / filesystem. All I/O is injected:
 *     `StickyProbeFn` probes a node through mihomo's `/proxies/<name>/delay`
 *     API and returns `> 0` (ms), `STICKY_PROBE_FAIL` (-1) or
 *     `STICKY_PROBE_OFFLINE` (-2); `StickySwitchFn` performs the actual
 *     group selection and returns whether mihomo accepted it.
 *   - `ClockFn` returns epoch seconds so the whole state machine is
 *     deterministic in unit tests.
 *   - The router updates the shared front-host EWMA only from an explicit
 *     1-hop front probe. On mobile the caller only exposes the 2-hop chain
 *     probe, so every recorded chain probe also updates the shared front-host
 *     EWMA. This keeps the host penalty (800 ms weight) meaningful without a
 *     second probe API.
 *   - AI/speed/UDP dimensions of the router daemon are intentionally out of
 *     scope; this controller owns probing, scoring, stickiness and failover.
 *
 * Scoring (lower is better, `webshare-health-v3.1.rb:470-523`):
 *   adjusted_success = (ok + 2) / (total + 4)
 *   sample_penalty   = max(MIN_SAMPLES - total, 0) * 30
 *   fail_penalty     = (1 - adjusted_success) * 1200
 *   jitter_penalty   = min(max(p90 - median, 0), 400) * 0.6
 *   ewma_penalty     = node_ewma_fail * 600
 *   host_penalty     = host_ewma_fail * 800
 *   score            = (median || 2000) + sample + fail + jitter + ewma + host
 */

/** Two-tier topology. `NEAR` = JP/HK/TW/SG/KR; `FAR` = US/EU/other. */
export enum PoolTier {
  NEAR = 'near',
  FAR = 'far'
}

/** Probe sentinel: the probe ran but the chain failed. */
export const STICKY_PROBE_FAIL = -1;
/** Probe sentinel: the local controller is unreachable (device offline). */
export const STICKY_PROBE_OFFLINE = -2;

/** Injectable probe: `> 0` = delay ms, -1 = chain failure, -2 = offline. */
export type StickyProbeFn = (nodeName: string, url: string, timeoutMs: number) => Promise<number>;

/** Injectable switch: perform the group selection, return true on success. */
export type StickySwitchFn = (nodeName: string, tier: PoolTier, reason: string) => Promise<boolean>;

/** Injectable clock: epoch seconds (deterministic tests). */
export type ClockFn = () => number;

/** Stable decision actions returned by the tick APIs (UI/log friendly). */
export const STICKY_ACTION_NO_ACTIVE = 'no-active';
export const STICKY_ACTION_KEEP = 'keep';
export const STICKY_ACTION_RECOVERED = 'keep-recovered';
export const STICKY_ACTION_ACTIVE_FAILING = 'active-failing';
export const STICKY_ACTION_OFFLINE = 'offline';
export const STICKY_ACTION_FAILOVER_SWITCHED = 'failover-switched';
export const STICKY_ACTION_FAILOVER_DEFERRED = 'failover-deferred';
export const STICKY_ACTION_FAILOVER_EXHAUSTED = 'failover-exhausted';
export const STICKY_ACTION_SWITCH_FAILED = 'switch-failed';
export const STICKY_ACTION_PROMOTED = 'promoted';
export const STICKY_ACTION_PROACTIVE_SWITCHED = 'proactive-switched';
export const STICKY_ACTION_PROACTIVE_DEFERRED = 'proactive-deferred';
export const STICKY_ACTION_PROACTIVE_UNPROVEN = 'proactive-unproven';
export const STICKY_ACTION_NO_CANDIDATE = 'no-candidate';
export const STICKY_ACTION_SKIPPED = 'skipped';

/** Persistence schema version (bump only when the JSON shape changes). */
export const STICKY_STATE_VERSION = 1;

/** Name delimiter used by `Webshare | <airport> | <label>` chains. */
const NAME_DELIMITER = ' | ';

/**
 * Configurable policy. Defaults mirror `webshare-health-v3.1.rb` exactly;
 * tests may override individual fields without touching the controller.
 */
export interface StickyHealthPolicy {
  /** Dual-URL round-robin probe endpoints. */
  primaryUrl: string;
  secondaryUrl: string;
  /** Rolling sample window (seconds) and hard history cap. */
  windowSec: number;
  historyMax: number;
  /** Anti-flap: consecutive failed rounds required to evict the active. */
  activeFailRounds: number;
  /** Proactive switch cooldown (also reported as the normal switch gap). */
  switchCooldownSec: number;
  /** Conservative promotion/proactive switch cooldown. */
  proactiveCooldownSec: number;
  /** Minimum gap between two emergency failover switches. */
  emergencyMinGapSec: number;
  /** Recently-left node deprioritisation window. */
  abandonCooldownSec: number;
  /** Failed-out node quarantine window. */
  quarantineSec: number;
  /** Exponential probe backoff for chronically failing nodes. */
  backoffScheduleSec: Array<number>;
  /** Score: minimum samples before the history is fully trusted. */
  minSamples: number;
  /** Candidate gate: minimum samples / success rate. */
  candidateMinSamples: number;
  candidateMinSuccess: number;
  /** Multi-probe candidate verification (2/3 proven, 3/3 unproven). */
  candidateVerifyProbes: number;
  candidateVerifyRequired: number;
  /** Composite score weights (all milliseconds, lower is better). */
  samplePenaltyMs: number;
  failPenaltyMs: number;
  jitterWeight: number;
  jitterCapMs: number;
  ewmaPenaltyMs: number;
  hostEwmaPenaltyMs: number;
  /** Warm-standby reserve cap per shared front host (policy parity). */
  hostReserveMax: number;
  /** Conservative proactive switching gates. */
  proactiveMinSamples: number;
  proactiveMinSpanSec: number;
  proactiveMinSuccess: number;
  proactiveMinAdvantageMs: number;
  proactiveMinAdvantageRatio: number;
  proactiveDegradedMedianMs: number;
  proactiveDegradedSuccess: number;
  /** Far -> near promotion gates. */
  promoteMinSamples: number;
  promoteMinSuccess: number;
  promoteMinSpanSec: number;
  promoteFreshnessSec: number;
  /** General viability gate (`viable?`). */
  viableMinSuccess: number;
  viableMaxEwmaFail: number;
  /** A backed-off node is blocked once its failure streak reaches this. */
  candidateBlockStreak: number;
  /** Budget defaults (dynamic probe timeout). */
  defaultMedianMs: number;
  defaultScoreMedianMs: number;
  probeMinBudgetMs: number;
  probeMaxBudgetMs: number;
  verifyProbeBudgetMs: number;
  promoteProbeBudgetMs: number;
  /** Cold-start screening. */
  initialProbeBudgetMs: number;
  initialConcurrency: number;
}

/** Default policy = OpenWrt v3.1 mobile adaptation. */
export const DEFAULT_MOBILE_STICKY_POLICY: StickyHealthPolicy = {
  primaryUrl: 'https://cp.cloudflare.com/generate_204',
  secondaryUrl: 'https://www.google.com/generate_204',
  windowSec: 1800,
  historyMax: 40,
  activeFailRounds: 3,
  switchCooldownSec: 1800,
  proactiveCooldownSec: 1800,
  emergencyMinGapSec: 60,
  abandonCooldownSec: 600,
  quarantineSec: 1800,
  backoffScheduleSec: [30, 60, 120, 240, 600, 1200, 1800, 3600],
  minSamples: 6,
  candidateMinSamples: 4,
  candidateMinSuccess: 0.75,
  candidateVerifyProbes: 3,
  candidateVerifyRequired: 2,
  samplePenaltyMs: 30,
  failPenaltyMs: 1200,
  jitterWeight: 0.6,
  jitterCapMs: 400,
  ewmaPenaltyMs: 600,
  hostEwmaPenaltyMs: 800,
  hostReserveMax: 2,
  proactiveMinSamples: 10,
  proactiveMinSpanSec: 900,
  proactiveMinSuccess: 0.90,
  proactiveMinAdvantageMs: 150,
  proactiveMinAdvantageRatio: 0.30,
  proactiveDegradedMedianMs: 450,
  proactiveDegradedSuccess: 0.85,
  promoteMinSamples: 6,
  promoteMinSuccess: 0.90,
  promoteMinSpanSec: 300,
  promoteFreshnessSec: 240,
  viableMinSuccess: 0.65,
  viableMaxEwmaFail: 0.35,
  candidateBlockStreak: 3,
  defaultMedianMs: 250,
  defaultScoreMedianMs: 2000,
  probeMinBudgetMs: 4000,
  probeMaxBudgetMs: 6000,
  verifyProbeBudgetMs: 5000,
  promoteProbeBudgetMs: 4000,
  initialProbeBudgetMs: 4000,
  initialConcurrency: 4
};

/** Topology metadata for one chain node. */
export interface NodeTopologyMeta {
  /** Chain (landing) proxy name. */
  name: string;
  /** 1-hop front proxy name (diagnostics). */
  frontName: string;
  /** Shared front server host (the host-diversity key). */
  frontHost: string;
  /** Subscription provider / airport (the provider-diversity key). */
  provider: string;
  /** Pool tier. */
  tier: PoolTier;
}

/** Composite health statistics for one node (lower score is better). */
export interface NodeHealthStats {
  name: string;
  /** Samples inside the rolling window (successes + failures). */
  samples: number;
  /** Successful samples inside the window. */
  ok: number;
  /** Raw success rate `ok / samples`. */
  successRate: number;
  /** Laplace-smoothed success `(ok + 2) / (samples + 4)`. */
  adjustedSuccess: number;
  /** P50 delay (ms), null when every sample failed. */
  median: number | null;
  /** P90 delay (ms), null when every sample failed. */
  p90: number | null;
  /** Largest successful delay (ms), null when every sample failed. */
  maxDelay: number | null;
  /** `max(p90 - median, 0)`, null when unmeasurable. */
  jitter: number | null;
  firstAt: number;
  lastAt: number;
  /** `lastAt - firstAt` (seconds). */
  spanSec: number;
  /** Last recorded sample delay, null when the last sample failed. */
  lastDelay: number | null;
  ewmaFail: number;
  failStreak: number;
  samplePenalty: number;
  failPenalty: number;
  jitterPenalty: number;
  ewmaPenalty: number;
  host: string;
  provider: string;
  hostEwmaFail: number;
  hostPenalty: number;
  /** Composite score (lower is better). */
  score: number;
}

/** Result of the multi-probe candidate verification. */
export interface CandidateVerifyResult {
  nodeName: string;
  /** Enough probes succeeded (`required`). */
  ok: boolean;
  /** Candidate was already proven before verification (2/3 vs 3/3). */
  proven: boolean;
  /** Successes required by this verification. */
  required: number;
  /** Probes actually executed (early exit may stop before 3). */
  probes: number;
  successes: number;
  failures: number;
  /** Raw probe values in execution order. */
  results: Array<number>;
}

/** Structured result of one active-health / proactive tick. */
export interface StickyTickDecision {
  action: string;
  active: string;
  tier: PoolTier | null;
  /** Probe delay that produced this decision (-1/-2 on failure/offline). */
  delayMs: number;
  /** Failed rounds at decision time (the trigger count after a switch). */
  failRounds: number;
  failThreshold: number;
  switched: boolean;
  switchedTo: string;
  switchedTier: PoolTier | null;
  reason: string;
  candidatesTried: number;
  candidateScore: number;
  advantageMs: number;
  /** Human-readable detail for logs / status surfaces. */
  detail: string;
}

/** One node screened during cold-start selection. */
export interface InitialProbeRow {
  name: string;
  tier: PoolTier;
  delayMs: number;
  ok: boolean;
  score: number;
}

/** Result of `selectInitialBest`. */
export interface InitialPickResult {
  selected: string | null;
  tier: PoolTier | null;
  score: number;
  probed: number;
  succeeded: number;
  rows: Array<InitialProbeRow>;
}

/** Persisted node reputation (survives app restarts). */
export interface StickyPersistedNodeState {
  name?: string;
  ewmaFail?: number;
  failStreak?: number;
  lastFailureAt?: number;
}

/** Persisted shared front-host reputation. */
export interface StickyPersistedHostState {
  host?: string;
  ewmaFail?: number;
  failStreak?: number;
  lastFailureAt?: number;
  lastProbeAt?: number;
  lastOkAt?: number;
}

/** Persisted timestamp entry (abandoned / quarantine). */
export interface StickyPersistedTimestamp {
  name?: string;
  at?: number;
}

/** JSON persistence envelope (lightweight sticky reputation only). */
export interface StickyPersistedState {
  version?: number;
  savedAt?: number;
  lastSwitchAt?: number;
  nodeState?: Array<StickyPersistedNodeState>;
  hostState?: Array<StickyPersistedHostState>;
  abandoned?: Array<StickyPersistedTimestamp>;
  quarantine?: Array<StickyPersistedTimestamp>;
}

/** Internal rolling sample. `delayMs === null` means a recorded failure. */
interface StickySample {
  at: number;
  delayMs: number | null;
}

/** Mutable node failure reputation. */
export interface StickyNodeState {
  ewmaFail: number;
  failStreak: number;
  lastFailureAt: number;
}

/** Mutable shared front-host failure reputation. */
export interface StickyHostState {
  ewmaFail: number;
  failStreak: number;
  lastFailureAt: number;
  lastProbeAt: number;
  lastOkAt: number;
}

/** Shared cursor for the bounded-concurrency cold-start screen. */
interface ScreeningCursor {
  nextIndex: number;
}

/** One raw screening outcome before stats are attached. */
interface ScreeningResult {
  name: string;
  tier: PoolTier;
  delayMs: number;
}

/**
 * Stability-first sticky controller.
 *
 * Call order for a normal mobile session:
 * 1. `setTopology(near, far)` after a profile/chain build.
 * 2. `selectInitialBest(probeFn)` on a cold start (or `observeActive` when
 *    mihomo already has a selection).
 * 3. every heartbeat: `tickActiveHealth(probeFn, switchFn)`.
 * 4. periodically: `evaluateProactiveOrPromote(probeFn, switchFn)`.
 * 5. persist/restore with `exportStateJson()` / `importStateJson()`.
 */
export class StickyHealthController {
  private readonly policy: StickyHealthPolicy;
  private readonly clockFn: ClockFn;

  private topology: Map<string, NodeTopologyMeta> = new Map<string, NodeTopologyMeta>();
  private nearPool: Array<string> = [];
  private farPool: Array<string> = [];

  private history: Map<string, Array<StickySample>> = new Map<string, Array<StickySample>>();
  private nodeState: Map<string, StickyNodeState> = new Map<string, StickyNodeState>();
  private hostState: Map<string, StickyHostState> = new Map<string, StickyHostState>();
  private abandoned: Map<string, number> = new Map<string, number>();
  private quarantine: Map<string, number> = new Map<string, number>();
  private backoffUntil: Map<string, number> = new Map<string, number>();

  private active: string | null = null;
  private activeTier: PoolTier | null = null;
  private activeFailRounds: number = 0;
  private lastSwitchAt: number = 0;
  private probePhase: number = 0;

  constructor(clockFn?: ClockFn, policy?: StickyHealthPolicy) {
    this.clockFn = clockFn !== undefined ? clockFn : (): number => Math.floor(Date.now() / 1000);
    this.policy = policy !== undefined ? policy : DEFAULT_MOBILE_STICKY_POLICY;
    this.lastSwitchAt = this.now();
  }

  // --------------------------------------------------------------------------
  // topology / active observation
  // --------------------------------------------------------------------------

  /**
   * Register the two-tier topology. Re-registering the same nodes keeps their
   * sticky reputation; entries that disappeared from the pool are pruned.
   */
  setTopology(nearNodes: Array<NodeTopologyMeta>, farNodes: Array<NodeTopologyMeta>): void {
    this.topology = new Map<string, NodeTopologyMeta>();
    this.nearPool = [];
    this.farPool = [];
    this.registerPool(nearNodes, PoolTier.NEAR, this.nearPool);
    this.registerPool(farNodes, PoolTier.FAR, this.farPool);

    const known: Set<string> = new Set<string>();
    for (const name of this.nearPool) {
      known.add(name);
    }
    for (const name of this.farPool) {
      known.add(name);
    }
    this.pruneMapToKnown(this.history, known);
    this.pruneMapToKnown(this.nodeState, known);
    this.pruneMapToKnown(this.abandoned, known);
    this.pruneMapToKnown(this.quarantine, known);
    this.pruneMapToKnown(this.backoffUntil, known);
  }

  private registerPool(nodes: Array<NodeTopologyMeta>, tier: PoolTier, target: Array<string>): void {
    for (const node of nodes) {
      if (node.name.length === 0 || this.topology.has(node.name)) {
        continue;
      }
      const frontHost: string = node.frontHost.length > 0 ? node.frontHost : 'unknown';
      const meta: NodeTopologyMeta = {
        name: node.name,
        frontName: node.frontName,
        frontHost: frontHost,
        provider: node.provider,
        tier: tier
      };
      this.topology.set(node.name, meta);
      target.push(node.name);
    }
  }

  private pruneMapToKnown<T>(map: Map<string, T>, known: Set<string>): void {
    const stale: Array<string> = [];
    map.forEach((value: T, key: string): void => {
      if (!known.has(key)) {
        stale.push(key);
      }
    });
    for (const key of stale) {
      map.delete(key);
    }
  }

  /**
   * Observe the externally selected route. A genuine route change resets the
   * failure counter and starts the switch cooldown (port of `observe_route`).
   */
  observeActive(nodeName: string, tier: PoolTier): void {
    if (nodeName.length === 0) {
      this.active = null;
      this.activeTier = null;
      this.activeFailRounds = 0;
      return;
    }
    const changed: boolean = this.active !== nodeName || this.activeTier !== tier;
    this.active = nodeName;
    this.activeTier = tier;
    if (changed) {
      this.lastSwitchAt = this.now();
      this.activeFailRounds = 0;
    }
  }

  getActiveNode(): string {
    return this.active !== null ? this.active : '';
  }

  getActiveTier(): PoolTier | null {
    return this.activeTier;
  }

  getActiveFailRounds(): number {
    return this.activeFailRounds;
  }

  // --------------------------------------------------------------------------
  // scoring
  // --------------------------------------------------------------------------

  /** Exact composite stats / score for one node, or null with no samples. */
  computeStats(nodeName: string): NodeHealthStats | null {
    const rows: Array<StickySample> = this.recent(nodeName);
    if (rows.length === 0) {
      return null;
    }
    const delays: Array<number> = [];
    for (const row of rows) {
      if (row.delayMs !== null) {
        delays.push(row.delayMs);
      }
    }
    delays.sort((a: number, b: number): number => a - b);

    const total: number = rows.length;
    const ok: number = delays.length;
    const median: number | null = this.percentile(delays, 0.5);
    const p90: number | null = this.percentile(delays, 0.90);
    let jitter: number | null = null;
    if (median !== null && p90 !== null) {
      jitter = Math.max(p90 - median, 0);
    }
    const adjustedSuccess: number = (ok + 2.0) / (total + 4.0);
    const successRate: number = ok / total;

    const node: StickyNodeState | undefined = this.nodeState.get(nodeName);
    const ewma: number = node !== undefined ? node.ewmaFail : 0;
    const failStreak: number = node !== undefined ? node.failStreak : 0;

    const host: string = this.hostFor(nodeName);
    const hostRep: StickyHostState | undefined = this.hostState.get(host);
    const hostEwma: number = hostRep !== undefined ? hostRep.ewmaFail : 0;

    const samplePenalty: number = Math.max(this.policy.minSamples - total, 0) * this.policy.samplePenaltyMs;
    const failPenalty: number = (1.0 - adjustedSuccess) * this.policy.failPenaltyMs;
    const jitterPenalty: number = Math.min(jitter !== null ? jitter : 0, this.policy.jitterCapMs) *
      this.policy.jitterWeight;
    const ewmaPenalty: number = ewma * this.policy.ewmaPenaltyMs;
    const hostPenalty: number = hostEwma * this.policy.hostEwmaPenaltyMs;

    const lastRow: StickySample = rows[rows.length - 1];
    const score: number = (median !== null ? median : this.policy.defaultScoreMedianMs) +
      jitterPenalty + failPenalty + samplePenalty + ewmaPenalty + hostPenalty;

    const stats: NodeHealthStats = {
      name: nodeName,
      samples: total,
      ok: ok,
      successRate: successRate,
      adjustedSuccess: adjustedSuccess,
      median: median,
      p90: p90,
      maxDelay: ok > 0 ? delays[ok - 1] : null,
      jitter: jitter,
      firstAt: rows[0].at,
      lastAt: lastRow.at,
      spanSec: lastRow.at - rows[0].at,
      lastDelay: lastRow.delayMs,
      ewmaFail: ewma,
      failStreak: failStreak,
      samplePenalty: samplePenalty,
      failPenalty: failPenalty,
      jitterPenalty: jitterPenalty,
      ewmaPenalty: ewmaPenalty,
      host: host,
      provider: this.providerFor(nodeName),
      hostEwmaFail: hostEwma,
      hostPenalty: hostPenalty,
      score: score
    };
    return stats;
  }

  /**
   * Record one probe result. `-2` (controller offline) is not a node failure
   * and is ignored, exactly like `record()` in the router daemon.
   */
  recordProbe(nodeName: string, delayMs: number): void {
    if (delayMs === STICKY_PROBE_OFFLINE) {
      return;
    }
    const atSec: number = this.now();
    const success: boolean = this.isSuccess(delayMs);
    const rows: Array<StickySample> = this.recent(nodeName);
    const sample: StickySample = {
      at: atSec,
      delayMs: success ? delayMs : null
    };
    rows.push(sample);
    const start: number = Math.max(rows.length - this.policy.historyMax, 0);
    this.history.set(nodeName, rows.slice(start));

    this.updateNodeReputation(nodeName, success, atSec);
    this.updateHostReputation(this.hostFor(nodeName), success, atSec);
  }

  private updateNodeReputation(nodeName: string, success: boolean, atSec: number): void {
    let state: StickyNodeState | undefined = this.nodeState.get(nodeName);
    if (state === undefined) {
      state = { ewmaFail: 0, failStreak: 0, lastFailureAt: 0 };
    }
    if (success) {
      state.failStreak = 0;
      state.ewmaFail = state.ewmaFail * 0.90;
      if (state.ewmaFail < 0.01) {
        state.ewmaFail = 0;
      }
      this.backoffUntil.delete(nodeName);
    } else {
      state.failStreak = state.failStreak + 1;
      state.ewmaFail = Math.min(state.ewmaFail * 0.82 + 0.18, 1.0);
      state.lastFailureAt = atSec;
      this.backoffUntil.set(nodeName, atSec + this.backoffSecondsFor(state.failStreak));
    }
    this.nodeState.set(nodeName, state);
  }

  private updateHostReputation(host: string, success: boolean, atSec: number): void {
    if (host === 'unknown') {
      return;
    }
    let state: StickyHostState | undefined = this.hostState.get(host);
    if (state === undefined) {
      state = { ewmaFail: 0, failStreak: 0, lastFailureAt: 0, lastProbeAt: 0, lastOkAt: 0 };
    }
    state.lastProbeAt = atSec;
    if (success) {
      state.failStreak = 0;
      state.ewmaFail = state.ewmaFail * 0.85;
      if (state.ewmaFail < 0.01) {
        state.ewmaFail = 0;
      }
      state.lastOkAt = atSec;
    } else {
      state.failStreak = state.failStreak + 1;
      state.ewmaFail = Math.min(state.ewmaFail * 0.75 + 0.25, 1.0);
      state.lastFailureAt = atSec;
    }
    this.hostState.set(host, state);
  }

  // --------------------------------------------------------------------------
  // probing
  // --------------------------------------------------------------------------

  /**
   * One dual-URL round. The probe phase alternates PRIMARY/SECONDARY every
   * call. A primary `-1` immediately retries the other URL; a primary `-2`
   * (controller offline) is returned as-is. Offline is never synthesised.
   */
  async checkRouteDualUrl(nodeName: string, probeFn: StickyProbeFn): Promise<number> {
    const stats: NodeHealthStats | null = this.computeStats(nodeName);
    const good: number = stats !== null && stats.median !== null ? stats.median : this.policy.defaultMedianMs;
    let budget: number = Math.round(good * 3 + 1000);
    budget = Math.max(budget, this.policy.probeMinBudgetMs);
    budget = Math.min(budget, this.policy.probeMaxBudgetMs);

    const firstIsPrimary: boolean = (this.probePhase % 2) === 0;
    const first: string = firstIsPrimary ? this.policy.primaryUrl : this.policy.secondaryUrl;
    const second: string = firstIsPrimary ? this.policy.secondaryUrl : this.policy.primaryUrl;

    let result: number;
    const firstResult: number = await probeFn(nodeName, first, budget);
    if (firstResult === STICKY_PROBE_OFFLINE) {
      result = STICKY_PROBE_OFFLINE;
    } else if (!this.isSuccess(firstResult)) {
      result = await probeFn(nodeName, second, budget);
    } else {
      result = firstResult;
    }
    this.probePhase = this.probePhase === 0 ? 1 : 0;
    return result;
  }

  /**
   * Multi-probe candidate verification: proven candidates need 2/3,
   * unproven candidates need 3/3. Probes alternate URLs and exit early as
   * soon as the outcome is mathematically settled (`verify_candidate`).
   */
  async verifyCandidate(nodeName: string, probeFn: StickyProbeFn): Promise<CandidateVerifyResult> {
    const stats: NodeHealthStats | null = this.computeStats(nodeName);
    const proven: boolean = stats !== null && stats.samples >= this.policy.candidateMinSamples &&
      stats.successRate >= this.policy.candidateMinSuccess;
    const required: number = proven ? this.policy.candidateVerifyRequired : this.policy.candidateVerifyProbes;
    const results: Array<number> = [];
    let successes: number = 0;
    let failures: number = 0;

    for (let index = 0; index < this.policy.candidateVerifyProbes; index++) {
      const url: string = (index % 2) === 0 ? this.policy.primaryUrl : this.policy.secondaryUrl;
      const value: number = await probeFn(nodeName, url, this.policy.verifyProbeBudgetMs);
      this.recordProbe(nodeName, value);
      results.push(value);
      if (this.isSuccess(value)) {
        successes++;
      } else {
        failures++;
      }
      if (successes >= required) {
        break;
      }
      if (failures > this.policy.candidateVerifyProbes - required) {
        break;
      }
    }

    const verify: CandidateVerifyResult = {
      nodeName: nodeName,
      ok: successes >= required,
      proven: proven,
      required: required,
      probes: results.length,
      successes: successes,
      failures: failures,
      results: results
    };
    return verify;
  }

  // --------------------------------------------------------------------------
  // ranking / ordering
  // --------------------------------------------------------------------------

  /**
   * Failover order for a tier: strict candidates first, then relaxed ones.
   * Within each bucket the router sorts by
   * `[proven, same_host, same_provider, score, -last_probe_at, name]`, so a
   * proven node wins, then an independent front host, then an independent
   * provider, then the lowest composite score and the freshest sample.
   */
  orderedCandidates(tier: PoolTier, excludeNode: string): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const all: Array<string> = [];
    for (const name of pool) {
      if (name !== excludeNode) {
        all.push(name);
      }
    }
    const strict: Array<string> = [];
    const relaxed: Array<string> = [];
    for (const name of all) {
      if (this.candidateOk(name)) {
        strict.push(name);
      } else {
        relaxed.push(name);
      }
    }
    const currentHost: string = this.hostFor(excludeNode);
    const currentProvider: string = this.providerFor(excludeNode);
    strict.sort((a: string, b: string): number => this.compareCandidates(a, b, currentHost, currentProvider));
    relaxed.sort((a: string, b: string): number => this.compareCandidates(a, b, currentHost, currentProvider));
    const ordered: Array<string> = [];
    for (const name of strict) {
      ordered.push(name);
    }
    for (const name of relaxed) {
      ordered.push(name);
    }
    return ordered;
  }

  private compareCandidates(a: string, b: string, currentHost: string, currentProvider: string): number {
    const sa: NodeHealthStats | null = this.computeStats(a);
    const sb: NodeHealthStats | null = this.computeStats(b);
    const provenA: number = sa !== null && sa.samples >= this.policy.candidateMinSamples &&
      sa.successRate >= this.policy.candidateMinSuccess ? 0 : 1;
    const provenB: number = sb !== null && sb.samples >= this.policy.candidateMinSamples &&
      sb.successRate >= this.policy.candidateMinSuccess ? 0 : 1;
    if (provenA !== provenB) {
      return provenA - provenB;
    }
    const sameHostA: number = currentHost !== 'unknown' && this.hostFor(a) === currentHost ? 1 : 0;
    const sameHostB: number = currentHost !== 'unknown' && this.hostFor(b) === currentHost ? 1 : 0;
    if (sameHostA !== sameHostB) {
      return sameHostA - sameHostB;
    }
    const sameProviderA: number = currentProvider !== 'unknown' && this.providerFor(a) === currentProvider ? 1 : 0;
    const sameProviderB: number = currentProvider !== 'unknown' && this.providerFor(b) === currentProvider ? 1 : 0;
    if (sameProviderA !== sameProviderB) {
      return sameProviderA - sameProviderB;
    }
    const scoreA: number = sa !== null ? sa.score : Number.MAX_SAFE_INTEGER;
    const scoreB: number = sb !== null ? sb.score : Number.MAX_SAFE_INTEGER;
    if (scoreA !== scoreB) {
      return scoreA < scoreB ? -1 : 1;
    }
    const lastA: number = this.lastProbeAt(a);
    const lastB: number = this.lastProbeAt(b);
    if (lastA !== lastB) {
      return lastA > lastB ? -1 : 1;
    }
    if (a === b) {
      return 0;
    }
    return a < b ? -1 : 1;
  }

  private ranked(tier: PoolTier, minimum: number): Array<string> {
    const out: Array<string> = [];
    for (const name of this.poolFor(tier)) {
      if (this.viable(name, minimum)) {
        out.push(name);
      }
    }
    out.sort((a: string, b: string): number => {
      const sa: NodeHealthStats | null = this.computeStats(a);
      const sb: NodeHealthStats | null = this.computeStats(b);
      const scoreA: number = sa !== null ? sa.score : Number.MAX_SAFE_INTEGER;
      const scoreB: number = sb !== null ? sb.score : Number.MAX_SAFE_INTEGER;
      if (scoreA !== scoreB) {
        return scoreA < scoreB ? -1 : 1;
      }
      if (a === b) {
        return 0;
      }
      return a < b ? -1 : 1;
    });
    return out;
  }

  private viable(name: string, minimum: number): boolean {
    const stats: NodeHealthStats | null = this.computeStats(name);
    if (stats === null) {
      return false;
    }
    if (stats.samples < minimum) {
      return false;
    }
    if (stats.lastDelay === null) {
      return false;
    }
    if (stats.successRate < this.policy.viableMinSuccess) {
      return false;
    }
    if (stats.ewmaFail > this.policy.viableMaxEwmaFail) {
      return false;
    }
    return true;
  }

  private candidateOk(name: string): boolean {
    if (!this.topology.has(name)) {
      return false;
    }
    if (this.candidateBlocked(name)) {
      return false;
    }
    const stats: NodeHealthStats | null = this.computeStats(name);
    if (stats === null) {
      return true;
    }
    if (stats.samples >= this.policy.candidateMinSamples && stats.successRate < this.policy.candidateMinSuccess) {
      return false;
    }
    if (stats.samples >= this.policy.candidateMinSamples && stats.lastDelay === null) {
      return false;
    }
    if (stats.samples >= 2 && stats.successRate === 0) {
      return false;
    }
    return true;
  }

  private candidateBlocked(name: string): boolean {
    if (this.quarantined(name)) {
      return true;
    }
    if (this.abandonedNow(name)) {
      return true;
    }
    const state: StickyNodeState | undefined = this.nodeState.get(name);
    const ewma: number = state !== undefined ? state.ewmaFail : 0;
    if (ewma > this.policy.viableMaxEwmaFail) {
      return true;
    }
    const streak: number = state !== undefined ? state.failStreak : 0;
    if (this.isBackedOff(name) && streak >= this.policy.candidateBlockStreak) {
      return true;
    }
    return false;
  }

  // --------------------------------------------------------------------------
  // cold start
  // --------------------------------------------------------------------------

  /**
   * Fast cold-start screening. The near pool is screened first (ordered so
   * independent front hosts and providers are probed early) with bounded
   * concurrency; the far pool is only touched when every near probe failed.
   * All outcomes seed the rolling history, then the best successful node
   * becomes the observed active route.
   */
  async selectInitialBest(probeFn: StickyProbeFn, concurrency?: number): Promise<InitialPickResult> {
    const requested: number = concurrency !== undefined ? concurrency : this.policy.initialConcurrency;
    const rows: Array<InitialProbeRow> = [];

    const nearResults: Array<ScreeningResult> = await this.screenPool(PoolTier.NEAR, probeFn, requested);
    for (const result of nearResults) {
      rows.push(this.toInitialRow(result));
    }
    if (!this.hasScreenSuccess(nearResults) && this.farPool.length > 0) {
      const farResults: Array<ScreeningResult> = await this.screenPool(PoolTier.FAR, probeFn, requested);
      for (const result of farResults) {
        rows.push(this.toInitialRow(result));
      }
    }

    let best: InitialProbeRow | null = null;
    let succeeded: number = 0;
    for (const row of rows) {
      if (!row.ok) {
        continue;
      }
      succeeded++;
      if (best === null || row.score < best.score || (row.score === best.score && row.name < best.name)) {
        best = row;
      }
    }

    if (best !== null) {
      this.observeActive(best.name, best.tier);
      const picked: InitialPickResult = {
        selected: best.name,
        tier: best.tier,
        score: best.score,
        probed: rows.length,
        succeeded: succeeded,
        rows: rows
      };
      return picked;
    }
    const none: InitialPickResult = {
      selected: null,
      tier: null,
      score: 0,
      probed: rows.length,
      succeeded: 0,
      rows: rows
    };
    return none;
  }

  private async screenPool(tier: PoolTier, probeFn: StickyProbeFn,
    concurrency: number): Promise<Array<ScreeningResult>> {
    const order: Array<string> = this.screeningOrder(tier);
    const total: number = order.length;
    const results: Array<ScreeningResult> = [];
    if (total === 0) {
      return results;
    }
    const delays: Array<number> = [];
    for (let index = 0; index < total; index++) {
      delays.push(STICKY_PROBE_FAIL);
    }
    const limit: number = Math.max(1, Math.min(concurrency, total));
    const cursor: ScreeningCursor = { nextIndex: 0 };
    const workers: Array<Promise<void>> = [];
    for (let worker = 0; worker < limit; worker++) {
      workers.push(this.screenWorker(order, delays, cursor, probeFn));
    }
    await Promise.all(workers);

    // Record in screening order so history/EWMA updates are deterministic
    // even when probe promises resolve out of order.
    for (let index = 0; index < total; index++) {
      this.recordProbe(order[index], delays[index]);
      const result: ScreeningResult = {
        name: order[index],
        tier: tier,
        delayMs: delays[index]
      };
      results.push(result);
    }
    return results;
  }

  private async screenWorker(order: Array<string>, delays: Array<number>, cursor: ScreeningCursor,
    probeFn: StickyProbeFn): Promise<void> {
    while (true) {
      const index: number = cursor.nextIndex;
      cursor.nextIndex = index + 1;
      if (index >= order.length) {
        return;
      }
      const name: string = order[index];
      const first: number = await probeFn(name, this.policy.primaryUrl, this.policy.initialProbeBudgetMs);
      if (first === STICKY_PROBE_OFFLINE) {
        delays[index] = STICKY_PROBE_OFFLINE;
        continue;
      }
      if (this.isSuccess(first)) {
        delays[index] = first;
        continue;
      }
      delays[index] = await probeFn(name, this.policy.secondaryUrl, this.policy.initialProbeBudgetMs);
    }
  }

  /** Host diversity first, then provider diversity, then registration order. */
  private screeningOrder(tier: PoolTier): Array<string> {
    const pool: Array<string> = this.poolFor(tier);
    const out: Array<string> = [];
    const taken: Set<string> = new Set<string>();
    const hosts: Set<string> = new Set<string>();
    for (const name of pool) {
      const host: string = this.hostFor(name);
      if (!hosts.has(host)) {
        hosts.add(host);
        out.push(name);
        taken.add(name);
      }
    }
    const providers: Set<string> = new Set<string>();
    for (const name of out) {
      providers.add(this.providerFor(name));
    }
    for (const name of pool) {
      if (taken.has(name)) {
        continue;
      }
      const provider: string = this.providerFor(name);
      if (!providers.has(provider)) {
        providers.add(provider);
        out.push(name);
        taken.add(name);
      }
    }
    for (const name of pool) {
      if (!taken.has(name)) {
        out.push(name);
      }
    }
    return out;
  }

  private toInitialRow(result: ScreeningResult): InitialProbeRow {
    const stats: NodeHealthStats | null = this.computeStats(result.name);
    const row: InitialProbeRow = {
      name: result.name,
      tier: result.tier,
      delayMs: result.delayMs,
      ok: this.isSuccess(result.delayMs),
      score: stats !== null ? stats.score : Number.MAX_SAFE_INTEGER
    };
    return row;
  }

  private hasScreenSuccess(results: Array<ScreeningResult>): boolean {
    for (const result of results) {
      if (this.isSuccess(result.delayMs)) {
        return true;
      }
    }
    return false;
  }

  // --------------------------------------------------------------------------
  // active heartbeat / failover
  // --------------------------------------------------------------------------

  /**
   * One active heartbeat. A dual-URL failure increments the consecutive
   * counter; only the 3rd consecutive failure starts a verified near-first
   * failover. The emergency gap (60 s) gates the actual switch.
   */
  async tickActiveHealth(probeFn: StickyProbeFn, switchFn: StickySwitchFn): Promise<StickyTickDecision> {
    if (this.active === null || this.active.length === 0) {
      const noActive: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_ACTIVE, STICKY_PROBE_FAIL);
      noActive.detail = 'no observed active node';
      return noActive;
    }
    const activeName: string = this.active;
    const delay: number = await this.checkRouteDualUrl(activeName, probeFn);

    if (delay === STICKY_PROBE_OFFLINE) {
      const offline: StickyTickDecision = this.baseDecision(STICKY_ACTION_OFFLINE, delay);
      offline.detail = 'controller offline; active node not penalised';
      return offline;
    }

    this.recordProbe(activeName, delay);

    if (!this.isSuccess(delay)) {
      this.activeFailRounds = this.activeFailRounds + 1;
      if (this.activeFailRounds >= this.policy.activeFailRounds) {
        return await this.performFailover(probeFn, switchFn, delay, this.activeFailRounds);
      }
      const failing: StickyTickDecision = this.baseDecision(STICKY_ACTION_ACTIVE_FAILING, delay);
      failing.detail = 'active probe failed round=' + this.activeFailRounds.toString() + '/' +
        this.policy.activeFailRounds.toString() + ' node=' + activeName;
      return failing;
    }

    const recovered: boolean = this.activeFailRounds > 0;
    this.activeFailRounds = 0;
    const keep: StickyTickDecision = this.baseDecision(recovered ? STICKY_ACTION_RECOVERED : STICKY_ACTION_KEEP, delay);
    keep.detail = 'active healthy delay=' + delay.toString() + 'ms' +
      (recovered ? ' (recovered)' : '');
    return keep;
  }

  private async performFailover(probeFn: StickyProbeFn, switchFn: StickySwitchFn,
    delayMs: number, triggerRounds: number): Promise<StickyTickDecision> {
    const failedActive: string = this.active !== null ? this.active : '';
    const tried: Array<string> = [];
    let verified: string = '';
    let verifiedTier: PoolTier | null = null;

    const nearCandidates: Array<string> = this.orderedCandidates(PoolTier.NEAR, failedActive);
    for (const name of nearCandidates) {
      if (!this.switchAllowed(true)) {
        return this.failoverDeferred(delayMs, triggerRounds, tried.length);
      }
      const result: CandidateVerifyResult = await this.verifyCandidate(name, probeFn);
      tried.push(name);
      if (result.ok) {
        verified = name;
        verifiedTier = PoolTier.NEAR;
        break;
      }
    }

    if (verified.length === 0) {
      const farCandidates: Array<string> = this.orderedCandidates(PoolTier.FAR, failedActive);
      for (const name of farCandidates) {
        if (!this.switchAllowed(true)) {
          return this.failoverDeferred(delayMs, triggerRounds, tried.length);
        }
        const result: CandidateVerifyResult = await this.verifyCandidate(name, probeFn);
        tried.push(name);
        if (result.ok) {
          verified = name;
          verifiedTier = PoolTier.FAR;
          break;
        }
      }
    }

    if (verified.length === 0 || verifiedTier === null) {
      const exhausted: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_EXHAUSTED, delayMs);
      exhausted.failRounds = triggerRounds;
      exhausted.candidatesTried = tried.length;
      exhausted.detail = 'failover exhausted: no verified candidate, staying on ' + failedActive;
      return exhausted;
    }

    const reason: string = verifiedTier === PoolTier.NEAR
      ? 'active failed 3 consecutive rounds; verified nearby replacement'
      : 'nearby checks failed; verified remote replacement';
    const switched: boolean = await switchFn(verified, verifiedTier, reason);
    if (!switched) {
      const failed: StickyTickDecision = this.baseDecision(STICKY_ACTION_SWITCH_FAILED, delayMs);
      failed.failRounds = triggerRounds;
      failed.candidatesTried = tried.length;
      failed.reason = reason;
      failed.detail = 'switch callback rejected candidate=' + verified;
      return failed;
    }

    const candidateStats: NodeHealthStats | null = this.computeStats(verified);
    this.applySwitch(verified, verifiedTier, true);
    const decision: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_SWITCHED, delayMs);
    decision.failRounds = triggerRounds;
    decision.switched = true;
    decision.switchedTo = verified;
    decision.switchedTier = verifiedTier;
    decision.reason = reason;
    decision.candidatesTried = tried.length;
    decision.candidateScore = candidateStats !== null ? candidateStats.score : 0;
    decision.detail = 'SWITCH ' + failedActive + ' -> ' + verified + ' tier=' + verifiedTier +
      ' reason=' + reason;
    return decision;
  }

  private failoverDeferred(delayMs: number, triggerRounds: number, tried: number): StickyTickDecision {
    const deferred: StickyTickDecision = this.baseDecision(STICKY_ACTION_FAILOVER_DEFERRED, delayMs);
    deferred.failRounds = triggerRounds;
    deferred.candidatesTried = tried;
    const elapsed: number = this.now() - this.lastSwitchAt;
    deferred.detail = 'switch deferred: emergency gap remaining=' +
      Math.max(this.policy.emergencyMinGapSec - elapsed, 0).toString() + 's';
    return deferred;
  }

  // --------------------------------------------------------------------------
  // promotion / conservative proactive switching
  // --------------------------------------------------------------------------

  /**
   * Far -> near promotion and conservative proactive switching. Healthy
   * actives are never switched; a degraded active only moves to a long-proven,
   * independent-host candidate with a >= 150 ms and >= 30% score advantage.
   */
  async evaluateProactiveOrPromote(probeFn: StickyProbeFn,
    switchFn: StickySwitchFn): Promise<StickyTickDecision> {
    if (this.active === null || this.active.length === 0) {
      const noActive: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_ACTIVE, STICKY_PROBE_FAIL);
      noActive.detail = 'no observed active node';
      return noActive;
    }
    if (this.activeFailRounds > 0) {
      const skipped: StickyTickDecision = this.baseDecision(STICKY_ACTION_SKIPPED, STICKY_PROBE_FAIL);
      skipped.detail = 'active is failing; proactive switching suppressed';
      return skipped;
    }

    const activeName: string = this.active;
    let candidate: string = '';
    let candidateTier: PoolTier | null = null;
    let reason: string = '';
    let promotion: boolean = false;

    if (this.activeTier === PoolTier.FAR) {
      candidate = this.findPromotionCandidate();
      if (candidate.length > 0) {
        candidateTier = PoolTier.NEAR;
        reason = 'stable nearby connection recovered';
        promotion = true;
      }
    }
    if (candidate.length === 0) {
      candidate = this.findProactiveCandidate();
      if (candidate.length > 0) {
        candidateTier = this.activeTier;
        reason = 'sustained composite score advantage';
      }
    }

    if (candidate.length === 0 || candidateTier === null) {
      const none: StickyTickDecision = this.baseDecision(STICKY_ACTION_NO_CANDIDATE, STICKY_PROBE_FAIL);
      none.detail = 'no candidate satisfies the conservative promotion/proactive gates';
      return none;
    }

    if (!this.switchAllowed(false)) {
      const deferred: StickyTickDecision = this.baseDecision(STICKY_ACTION_PROACTIVE_DEFERRED, STICKY_PROBE_FAIL);
      const elapsed: number = this.now() - this.lastSwitchAt;
      deferred.reason = reason;
      deferred.detail = 'switch deferred: cooldown remaining=' +
        Math.max(this.policy.proactiveCooldownSec - elapsed, 0).toString() + 's';
      return deferred;
    }

    const probe: number = await probeFn(candidate, this.policy.primaryUrl, this.policy.promoteProbeBudgetMs);
    this.recordProbe(candidate, probe);
    if (!this.isSuccess(probe)) {
      const unproven: StickyTickDecision = this.baseDecision(STICKY_ACTION_PROACTIVE_UNPROVEN, probe);
      unproven.candidatesTried = 1;
      unproven.reason = reason;
      unproven.detail = 'candidate failed the pre-switch probe candidate=' + candidate;
      return unproven;
    }

    const currentStats: NodeHealthStats | null = this.computeStats(activeName);
    const candidateStats: NodeHealthStats | null = this.computeStats(candidate);
    const switched: boolean = await switchFn(candidate, candidateTier, reason);
    if (!switched) {
      const failed: StickyTickDecision = this.baseDecision(STICKY_ACTION_SWITCH_FAILED, probe);
      failed.candidatesTried = 1;
      failed.reason = reason;
      failed.detail = 'switch callback rejected candidate=' + candidate;
      return failed;
    }

    this.applySwitch(candidate, candidateTier, false);
    const decision: StickyTickDecision = this.baseDecision(
      promotion ? STICKY_ACTION_PROMOTED : STICKY_ACTION_PROACTIVE_SWITCHED, probe);
    decision.switched = true;
    decision.switchedTo = candidate;
    decision.switchedTier = candidateTier;
    decision.reason = reason;
    decision.candidatesTried = 1;
    decision.candidateScore = candidateStats !== null ? candidateStats.score : 0;
    decision.advantageMs = currentStats !== null && candidateStats !== null
      ? currentStats.score - candidateStats.score : 0;
    decision.detail = (decision.action === STICKY_ACTION_PROMOTED ? 'PROMOTE ' : 'PROACTIVE SWITCH ') +
      activeName + ' -> ' + candidate + ' tier=' + candidateTier + ' advantage=' +
      decision.advantageMs.toString() + 'ms';
    return decision;
  }

  /** Stable, fresh, proven near node while the active sits in the far pool. */
  private findPromotionCandidate(): string {
    const near: Array<string> = this.ranked(PoolTier.NEAR, this.policy.promoteMinSamples);
    const nowSec: number = this.now();
    for (const name of near) {
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats === null) {
        continue;
      }
      if (stats.successRate < this.policy.promoteMinSuccess) {
        continue;
      }
      if (stats.lastDelay === null) {
        continue;
      }
      if (nowSec - stats.lastAt > this.policy.promoteFreshnessSec) {
        continue;
      }
      if (stats.spanSec < this.policy.promoteMinSpanSec) {
        continue;
      }
      if (this.candidateBlocked(name)) {
        continue;
      }
      return name;
    }
    return '';
  }

  /** Long-proven, independent-host candidate with a large score advantage. */
  private findProactiveCandidate(): string {
    if (this.activeTier === null) {
      return '';
    }
    const current: NodeHealthStats | null = this.computeStats(this.active !== null ? this.active : '');
    if (current === null || current.median === null) {
      return '';
    }
    const degraded: boolean = current.median >= this.policy.proactiveDegradedMedianMs ||
      current.successRate < this.policy.proactiveDegradedSuccess;
    if (!degraded) {
      return '';
    }
    const currentHost: string = this.hostFor(this.active !== null ? this.active : '');
    const candidates: Array<string> = this.ranked(this.activeTier, this.policy.proactiveMinSamples);
    for (const name of candidates) {
      if (name === this.active) {
        continue;
      }
      if (this.candidateBlocked(name)) {
        continue;
      }
      if (currentHost !== 'unknown' && this.hostFor(name) === currentHost) {
        continue;
      }
      const stats: NodeHealthStats | null = this.computeStats(name);
      if (stats === null) {
        continue;
      }
      if (stats.samples < this.policy.proactiveMinSamples) {
        continue;
      }
      if (stats.spanSec < this.policy.proactiveMinSpanSec) {
        continue;
      }
      if (stats.successRate < this.policy.proactiveMinSuccess) {
        continue;
      }
      if (stats.lastDelay === null) {
        continue;
      }
      const advantage: number = current.score - stats.score;
      const required: number = Math.max(this.policy.proactiveMinAdvantageMs,
        current.score * this.policy.proactiveMinAdvantageRatio);
      if (advantage < required) {
        continue;
      }
      return name;
    }
    return '';
  }

  // --------------------------------------------------------------------------
  // switch gates / application
  // --------------------------------------------------------------------------

  private switchAllowed(emergency: boolean): boolean {
    const elapsed: number = this.now() - this.lastSwitchAt;
    if (emergency) {
      return elapsed >= this.policy.emergencyMinGapSec;
    }
    return elapsed >= this.policy.proactiveCooldownSec;
  }

  private applySwitch(nodeName: string, tier: PoolTier, emergency: boolean): void {
    const atSec: number = this.now();
    const previous: string | null = this.active;
    this.active = nodeName;
    this.activeTier = tier;
    this.lastSwitchAt = atSec;
    this.activeFailRounds = 0;
    if (previous !== null && previous.length > 0 && previous !== nodeName) {
      this.abandoned.set(previous, atSec);
      if (emergency) {
        this.quarantine.set(previous, atSec);
      }
    }
  }

  // --------------------------------------------------------------------------
  // persistence
  // --------------------------------------------------------------------------

  /**
   * Lightweight sticky-reputation export: node EWMA/streak, shared host
   * EWMA/streak, unexpired abandon/quarantine timestamps and the last switch
   * time. Rolling probe history is deliberately not persisted.
   */
  exportStateJson(): string {
    const nowSec: number = this.now();
    const nodes: Array<StickyPersistedNodeState> = [];
    // Only nodes with a non-trivial failure reputation are persisted. The
    // filter is independent of `active`, so export -> import -> export is
    // byte-identical (a clean active node carries no sticky information).
    const names: Array<string> = [];
    this.nodeState.forEach((state: StickyNodeState, name: string): void => {
      if (state.failStreak > 0 || state.ewmaFail >= 0.05) {
        names.push(name);
      }
    });
    names.sort();
    for (const name of names) {
      const state: StickyNodeState | undefined = this.nodeState.get(name);
      if (state === undefined) {
        continue;
      }
      const entry: StickyPersistedNodeState = {
        name: name,
        ewmaFail: state.ewmaFail,
        failStreak: state.failStreak,
        lastFailureAt: state.lastFailureAt
      };
      nodes.push(entry);
    }

    const hostNames: Array<string> = [];
    this.hostState.forEach((state: StickyHostState, host: string): void => {
      hostNames.push(host);
    });
    hostNames.sort();
    const hosts: Array<StickyPersistedHostState> = [];
    for (const host of hostNames) {
      const state: StickyHostState | undefined = this.hostState.get(host);
      if (state === undefined) {
        continue;
      }
      const entry: StickyPersistedHostState = {
        host: host,
        ewmaFail: state.ewmaFail,
        failStreak: state.failStreak,
        lastFailureAt: state.lastFailureAt,
        lastProbeAt: state.lastProbeAt,
        lastOkAt: state.lastOkAt
      };
      hosts.push(entry);
    }

    const abandonedEntries: Array<StickyPersistedTimestamp> = this.timestampEntries(this.abandoned, nowSec,
      this.policy.abandonCooldownSec);
    const quarantineEntries: Array<StickyPersistedTimestamp> = this.timestampEntries(this.quarantine, nowSec,
      this.policy.quarantineSec);

    const persisted: StickyPersistedState = {
      version: STICKY_STATE_VERSION,
      savedAt: nowSec,
      lastSwitchAt: this.lastSwitchAt,
      nodeState: nodes,
      hostState: hosts,
      abandoned: abandonedEntries,
      quarantine: quarantineEntries
    };
    return JSON.stringify(persisted);
  }

  private timestampEntries(map: Map<string, number>, nowSec: number,
    windowSec: number): Array<StickyPersistedTimestamp> {
    const names: Array<string> = [];
    map.forEach((stamp: number, name: string): void => {
      if (nowSec - stamp < windowSec) {
        names.push(name);
      }
    });
    names.sort();
    const entries: Array<StickyPersistedTimestamp> = [];
    for (const name of names) {
      const stamp: number | undefined = map.get(name);
      if (stamp === undefined) {
        continue;
      }
      const entry: StickyPersistedTimestamp = { name: name, at: stamp };
      entries.push(entry);
    }
    return entries;
  }

  /** Restore sticky reputation. Malformed input is ignored, never thrown. */
  importStateJson(json: string): void {
    let parsed: StickyPersistedState | null = null;
    try {
      parsed = JSON.parse(json) as StickyPersistedState | null;
    } catch (err) {
      return;
    }
    if (parsed === null || parsed === undefined) {
      return;
    }

    this.nodeState.clear();
    this.hostState.clear();
    this.abandoned.clear();
    this.quarantine.clear();

    const nodeEntries: Array<StickyPersistedNodeState> = parsed.nodeState !== undefined &&
      Array.isArray(parsed.nodeState) ? parsed.nodeState : [];
    for (const entry of nodeEntries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const name: string | undefined = entry.name;
      if (name === undefined || typeof name !== 'string' || name.length === 0) {
        continue;
      }
      const state: StickyNodeState = {
        ewmaFail: this.safeEwma(entry.ewmaFail),
        failStreak: this.safeCount(entry.failStreak),
        lastFailureAt: this.safeTimestamp(entry.lastFailureAt)
      };
      this.nodeState.set(name, state);
    }

    const hostEntries: Array<StickyPersistedHostState> = parsed.hostState !== undefined &&
      Array.isArray(parsed.hostState) ? parsed.hostState : [];
    for (const entry of hostEntries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const host: string | undefined = entry.host;
      if (host === undefined || typeof host !== 'string' || host.length === 0) {
        continue;
      }
      const state: StickyHostState = {
        ewmaFail: this.safeEwma(entry.ewmaFail),
        failStreak: this.safeCount(entry.failStreak),
        lastFailureAt: this.safeTimestamp(entry.lastFailureAt),
        lastProbeAt: this.safeTimestamp(entry.lastProbeAt),
        lastOkAt: this.safeTimestamp(entry.lastOkAt)
      };
      this.hostState.set(host, state);
    }

    this.importTimestamps(parsed.abandoned, this.abandoned);
    this.importTimestamps(parsed.quarantine, this.quarantine);

    const nowSec: number = this.now();
    const savedSwitch: number = this.safeTimestamp(parsed.lastSwitchAt);
    this.lastSwitchAt = savedSwitch >= 1 && savedSwitch <= nowSec ? savedSwitch : nowSec;
  }

  private importTimestamps(entries: Array<StickyPersistedTimestamp> | undefined,
    target: Map<string, number>): void {
    if (entries === undefined || !Array.isArray(entries)) {
      return;
    }
    for (const entry of entries) {
      if (entry === null || entry === undefined) {
        continue;
      }
      const name: string | undefined = entry.name;
      if (name === undefined || typeof name !== 'string' || name.length === 0) {
        continue;
      }
      const at: number = this.safeTimestamp(entry.at);
      if (at > 0) {
        target.set(name, at);
      }
    }
  }

  private safeEwma(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    if (value > 1) {
      return 1;
    }
    return value;
  }

  private safeCount(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    return Math.floor(value);
  }

  private safeTimestamp(value?: number): number {
    if (value === undefined || typeof value !== 'number' || !isFinite(value)) {
      return 0;
    }
    if (value < 0) {
      return 0;
    }
    return Math.floor(value);
  }

  // --------------------------------------------------------------------------
  // diagnostics
  // --------------------------------------------------------------------------

  /** Router `backoff_seconds`: streak 1..N maps onto the schedule, clamped. */
  backoffSecondsFor(streak: number): number {
    const schedule: Array<number> = this.policy.backoffScheduleSec;
    if (schedule.length === 0) {
      return 0;
    }
    const index: number = Math.min(Math.max(Math.floor(streak) - 1, 0), schedule.length - 1);
    return schedule[index];
  }

  isBackedOff(nodeName: string): boolean {
    const until: number | undefined = this.backoffUntil.get(nodeName);
    return until !== undefined && until > this.now();
  }

  isQuarantined(nodeName: string): boolean {
    const stamp: number | undefined = this.quarantine.get(nodeName);
    return stamp !== undefined && this.now() - stamp < this.policy.quarantineSec;
  }

  isAbandoned(nodeName: string): boolean {
    return this.abandonedNow(nodeName);
  }

  // --------------------------------------------------------------------------
  // internals
  // --------------------------------------------------------------------------

  private now(): number {
    return this.clockFn();
  }

  private isSuccess(delayMs: number): boolean {
    return isFinite(delayMs) && delayMs > 0;
  }

  private recent(nodeName: string): Array<StickySample> {
    const rows: Array<StickySample> | undefined = this.history.get(nodeName);
    const out: Array<StickySample> = [];
    if (rows === undefined) {
      return out;
    }
    const cutoff: number = this.now() - this.policy.windowSec;
    for (const row of rows) {
      if (row.at >= cutoff) {
        out.push(row);
      }
    }
    return out;
  }

  private lastProbeAt(nodeName: string): number {
    const rows: Array<StickySample> | undefined = this.history.get(nodeName);
    if (rows === undefined || rows.length === 0) {
      return 0;
    }
    return rows[rows.length - 1].at;
  }

  private percentile(sorted: Array<number>, quantile: number): number | null {
    if (sorted.length === 0) {
      return null;
    }
    if (sorted.length === 1) {
      return sorted[0];
    }
    const position: number = (sorted.length - 1) * quantile;
    const low: number = Math.floor(position);
    const high: number = Math.ceil(position);
    if (low === high) {
      return sorted[low];
    }
    return sorted[low] + (sorted[high] - sorted[low]) * (position - low);
  }

  private poolFor(tier: PoolTier): Array<string> {
    return tier === PoolTier.NEAR ? this.nearPool : this.farPool;
  }

  private hostFor(nodeName: string): string {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    if (meta !== undefined && meta.frontHost.length > 0) {
      return meta.frontHost;
    }
    return 'unknown';
  }

  private providerFor(nodeName: string): string {
    const meta: NodeTopologyMeta | undefined = this.topology.get(nodeName);
    if (meta !== undefined && meta.provider.length > 0) {
      return meta.provider;
    }
    const parts: Array<string> = nodeName.split(NAME_DELIMITER);
    if (parts.length >= 2 && parts[1].length > 0) {
      return parts[1];
    }
    return 'unknown';
  }

  private quarantined(nodeName: string): boolean {
    const stamp: number | undefined = this.quarantine.get(nodeName);
    return stamp !== undefined && this.now() - stamp < this.policy.quarantineSec;
  }

  private abandonedNow(nodeName: string): boolean {
    const stamp: number | undefined = this.abandoned.get(nodeName);
    return stamp !== undefined && this.now() - stamp < this.policy.abandonCooldownSec;
  }

  private baseDecision(action: string, delayMs: number): StickyTickDecision {
    const decision: StickyTickDecision = {
      action: action,
      active: this.active !== null ? this.active : '',
      tier: this.activeTier,
      delayMs: delayMs,
      failRounds: this.activeFailRounds,
      failThreshold: this.policy.activeFailRounds,
      switched: false,
      switchedTo: '',
      switchedTier: null,
      reason: '',
      candidatesTried: 0,
      candidateScore: 0,
      advantageMs: 0,
      detail: ''
    };
    return decision;
  }
}
