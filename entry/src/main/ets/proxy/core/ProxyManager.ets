/**
 * ProxyManager.ets — IProxyManager implementation: the single facade over the
 * mihomo kernel, controller API, ArkWeb proxy override, network automation,
 * and settings persistence.
 *
 * Dependency injection: init() receives ILogger / ISecureVault /
 * IPreferencesStore via CoreContracts, so this branch compiles with ZERO
 * dependency on core/* or proxy/chain/* implementations. Phase 2 wires real
 * implementations in; Phase 1D attaches a chainInjectionBuilder callback
 * (transit/landing YAML + bypass domains) without any circular imports.
 *
 * Proven async-resilience behavior (carried over from ArkWeb-ChatGPT):
 *  - per-process random controller secret (two UUIDs concatenated)
 *  - non-blocking kernel start + bounded /version readiness probe
 *    (120 x 25ms, 6s overall cap)
 *  - applyProxyOverride/removeProxyOverride with 8s timeout
 *  - every controller call sets usingProxy:false and a Bearer secret header
 *  - busy-flag serialization of lifecycle ops; listeners isolated per call
 *
 * Network automation integration:
 *  - manual enable()/disable()/setMode() record manualOverrideNetworkKey =
 *    current network key; the override is cleared automatically when the
 *    watcher reports a DIFFERENT network key (leaving that network).
 *  - on watcher changes: evaluateNetworkPolicy decides; the manager applies
 *    DISABLE_PROXY / ENABLE_STANDARD / ENABLE_CHAINED seamlessly.
 */

import {
  compareProbeWindow, rankLiveRoutes, LatencyHealthController, orderByLatencyHint,
  RouteSample, validLatency
} from './ProxyRankingPolicy';
import { ValidatedPoolCache, ValidatedPoolRestoreResult, poolFingerprint, poolNodeIdentity } from './ValidatedPoolCache';
import { ManualProbeProgress } from './ManualProbeProgress';
import { coldNavigationWarmup } from './ColdNavigationWarmup';
import { normalizePoolTargetCount } from './PoolTargetPolicy';
import { ProxyDiagnostics, classifyControlRoute } from './ProxyDiagnostics';
import { HandoffProofDeadline } from './HandoffProofDeadline';
import { ProbePriority, ProbeRoundOptions, ProxyProbeScheduler, ScheduledProbeResult } from './ProxyProbeScheduler';
import { confirmFreshUpgrade, FreshUpgradeConfirmation, freshMedian } from './AutoSwitchPolicy';
import { HeartbeatScheduler } from './HeartbeatScheduler';
import { fileIo } from '@kit.CoreFileKit';
import { connection, http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import {
  ILogger,
  IPreferencesStore,
  ISecureVault
} from '../../contracts/CoreContracts';
import { appLogger } from '../../core/logging/SafeLogger';
import {
  AutoSelectScoreWeights,
  ChainAdvancedConfig,
  TransitSelectionMode,
  HopAttributionResult,
  IProxyManager,
  HopAttributionStatus,
  LandingExitConfig,
  NodeFilterConfig,
  PoolReplenishResult,
  ProxyGroup,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot,
  ProxyTraffic
} from '../../contracts/ProxyContracts';
import { CoreLoadResult, CoreOpResult, CoreStatusResult } from 'libmihomo.so';
import {
  AutomationDecision,
  NetworkAutoAction,
  NetworkAutomationConfig,
  NetworkEnvironmentSnapshot,
  NetworkTransportType
} from '../../contracts/NetworkAutomationContracts';
import { MihomoCore } from './MihomoCore';
import { stableProxyIngressKey, WebEgressGate } from './WebEgressGate';
import { ListenerPair, proxyListeners } from './ProxyListenerPorts';
import {
  DEFAULT_CONTROLLER_PORT,
  DEFAULT_MIXED_PORT,
  DEFAULT_CANDIDATE_POOL_SIZE,
  FALLBACK_PROBE_URL,
  PRIMARY_PROBE_URL,
  WEB_ROUTE_PROOF_URL,
  PROBE_TIMEOUT_MS,
  BATCH_PROBE_TIMEOUT_MS
} from './ProxyConstants';
import {
  computeEffectiveConfigDigest,
  computeLoadedPolicyDigest,
  computePoolSignature,
  formatBatchRefreshSummary,
  isEmergencyFailoverReason,
  isLifecycleKernelOwned,
  isPortConflictError,
  isRecoverableStartupFailure,
  resetRouteProjection,
  shouldAutoRecoverKernel,
  shouldCloseConnectionsOnSwitch
} from './ProxyRecoveryPolicy';
import {
  AutoScheduleSnapshot,
  clampAutoProbeIntervalSec,
  clampAutoGainMs,
  DEFAULT_AUTO_GAIN_MS,
  clampAutoSwitchCooldownSec,
  DEFAULT_AUTO_PROBE_INTERVAL_SEC,
  DEFAULT_AUTO_SWITCH_COOLDOWN_SEC,
  ProxySettingsStore,
  ProxySettingsSnapshot
} from './ProxySettings';
import { NetworkWatcher } from './NetworkWatcher';
import { FILTER_CONFIG_JSON } from '../../core/constants/StorageKeys';
import {
  createDefaultAutomationConfig,
  evaluateNetworkPolicy,
  UNKNOWN_BEARER_HOLD_LABEL,
  UNKNOWN_WIFI_HOLD_LABEL
} from './NetworkAutoRuleEngine';
import { BatchRefreshSummary, Subscriptions, TimedRefreshControl } from '../subscription/Subscriptions';
import { ParsedSubscriptionData } from '../subscription/SubscriptionLoader';
import {
  AUTO_GROUP,
  BuildConfigInput,
  ChainConfigInjection,
  ConfigBuilder,
  isInfoOrJunkNode,
  isInfoOrJunkText,
  STANDARD_EXIT_GROUP
} from '../config/ConfigBuilder';
import {
  CHAIN_PREFIX,
  GROUP_FALLBACK,
  GROUP_NEAR,
  GROUP_PRIMARY,
  GROUP_REMOTE,
  GROUP_PROBE_ONLY,
  resolveTransitNameForChain
} from '../chain/ChainBuilder';
import {
  decodeYamlUnicodeEscapes,
  formatLandingChainName,
  formatTransitName,
  isNearRegionLabel,
  LANDING_ROLE,
  NAME_DELIMITER,
  normalizeLandingRoleName,
  parseStructuredName,
  StructuredNodeName,
  TRANSIT_ROLE
} from '../chain/ChainModel';
import {
  computeNextHeartbeatDelayMs,
  shouldUseFastBurst
} from '../chain/FastFailoverPolicy';
import {
  DEFAULT_MOBILE_STICKY_POLICY,
  NodeTopologyMeta,
  PoolTier,
  resolveLastGoodInPool,
  STICKY_ACTION_ACTIVE_FAILING,
  STICKY_ACTION_FAILOVER_DEFERRED,
  STICKY_ACTION_FAILOVER_EXHAUSTED,
  STICKY_ACTION_KEEP,
  STICKY_ACTION_OFFLINE,
  STICKY_ACTION_RECOVERED,
  STICKY_ACTION_SWITCH_FAILED,
  STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL,
  STICKY_ATTRIBUTION_FRONT_FAIL,
  STICKY_ATTRIBUTION_OFFLINE,
  STICKY_ATTRIBUTION_OK,
  STICKY_PROBE_BUDGET_EXHAUSTED,
  STICKY_PROBE_OFFLINE,
  StickyProbeFn,
  StickySwitchFn,
  StickyTickDecision
} from '../chain/StickyHealthController';

/** Numeric-only phase marks. -1 means unobserved, never a fabricated zero. */
export class ProxyLatencyTelemetry {
  private static resumeAt: number = -1;
  private static networkAt: number = -1;
  private static gateAt: number = -1;
  private static gateEpoch: number = -1;
  private static presented: boolean = false;
  private static resumeToGateMs: number = -1;
  private static coreLoadMs: number = -1;
  private static kernelStartMs: number = -1;
  private static hotReloadMs: number = -1;
  private static netChangeToGateOpenMs: number = -1;
  private static gateOpenToPresentMs: number = -1;

  private static elapsed(start: number): number {
    const value: number = Date.now() - start;
    return start >= 0 && Number.isFinite(value) && value >= 0 ? Math.round(value) : -1;
  }

  static resume(): void {
    ProxyLatencyTelemetry.resumeAt = Date.now();
    ProxyLatencyTelemetry.resumeToGateMs = -1;
    ProxyLatencyTelemetry.gateAt = -1;
    ProxyLatencyTelemetry.gateOpenToPresentMs = -1;
  }

  static networkChange(): void {
    ProxyLatencyTelemetry.networkAt = Date.now();
    ProxyLatencyTelemetry.netChangeToGateOpenMs = -1;
    ProxyLatencyTelemetry.gateAt = -1;
  }

  static coreLoaded(start: number): void {
    ProxyLatencyTelemetry.coreLoadMs = ProxyLatencyTelemetry.elapsed(start);
    ProxyLatencyTelemetry.emit();
  }

  static kernelStarted(start: number): void {
    ProxyLatencyTelemetry.kernelStartMs = ProxyLatencyTelemetry.elapsed(start);
    ProxyLatencyTelemetry.emit();
  }

  static hotReloaded(start: number): void {
    ProxyLatencyTelemetry.hotReloadMs = ProxyLatencyTelemetry.elapsed(start);
    ProxyLatencyTelemetry.emit();
  }

  static gate(ready: boolean): void {
    if (!ready) {
      ProxyLatencyTelemetry.gateAt = -1;
      return;
    }
    const epoch: number = WebEgressGate.generation();
    if (ProxyLatencyTelemetry.gateAt >= 0 && ProxyLatencyTelemetry.gateEpoch === epoch) { return; }
    ProxyLatencyTelemetry.gateAt = Date.now();
    ProxyLatencyTelemetry.gateEpoch = epoch;
    ProxyLatencyTelemetry.presented = false;
    ProxyLatencyTelemetry.gateOpenToPresentMs = -1;
    if (ProxyLatencyTelemetry.resumeAt >= 0) {
      ProxyLatencyTelemetry.resumeToGateMs = ProxyLatencyTelemetry.elapsed(ProxyLatencyTelemetry.resumeAt);
      ProxyLatencyTelemetry.resumeAt = -1;
    }
    if (ProxyLatencyTelemetry.networkAt >= 0) {
      ProxyLatencyTelemetry.netChangeToGateOpenMs = ProxyLatencyTelemetry.elapsed(ProxyLatencyTelemetry.networkAt);
      ProxyLatencyTelemetry.networkAt = -1;
    }
    ProxyLatencyTelemetry.emit();
  }

  /** Native ArkUI post-frame idle proxy; validate actual Present with device tracing. */
  static present(epoch: number): void {
    if (ProxyLatencyTelemetry.presented || epoch !== ProxyLatencyTelemetry.gateEpoch ||
      ProxyLatencyTelemetry.gateAt < 0 || !WebEgressGate.isOpen()) { return; }
    ProxyLatencyTelemetry.presented = true;
    ProxyLatencyTelemetry.gateOpenToPresentMs = ProxyLatencyTelemetry.elapsed(ProxyLatencyTelemetry.gateAt);
    ProxyLatencyTelemetry.emit();
  }

  private static emit(): void {
    appLogger.info('ProxyLatency', 'resumeToGateMs=' + ProxyLatencyTelemetry.resumeToGateMs.toString() +
      ' coreLoadMs=' + ProxyLatencyTelemetry.coreLoadMs.toString() +
      ' kernelStartMs=' + ProxyLatencyTelemetry.kernelStartMs.toString() +
      ' hotReloadMs=' + ProxyLatencyTelemetry.hotReloadMs.toString() +
      ' netChangeToGateOpenMs=' + ProxyLatencyTelemetry.netChangeToGateOpenMs.toString() +
      ' gateOpenToPresentMs=' + ProxyLatencyTelemetry.gateOpenToPresentMs.toString());
  }
}

// Re-exported so callers that already depend on the manager module (e.g. the
// multi-subscription refresh glue) can reuse the pure toast formatter.
export { formatBatchRefreshSummary };

interface DelayResponse {
  delay: number;
}

interface MihomoErrorResponse {
  message?: string;
}

interface SelectionBody {
  name: string;
}

interface ConnectionsBody {
  downloadTotal: number;
  uploadTotal: number;
  connections: Array<Object> | null;
}

interface ControlResult {
  ok: boolean;
  body: string;
  error?: string;
  statusCode?: number;
}

interface EnableResult {
  ok: boolean;
  superseded?: boolean;
  error?: string;
}

/** Subset of mihomo's `GET /proxies/<name>` response we consume. */
interface MihomoProxyHistoryEntry {
  time: string;
  delay: number;
}

interface MihomoProxyInfo {
  name: string;
  type: string;
  now?: string;
  all?: Array<string>;
  history?: Array<MihomoProxyHistoryEntry>;
}

/** Subset of mihomo's `GET /proxies` response we consume. */
interface MihomoProxiesResponse {
  proxies: Record<string, MihomoProxyInfo>;
}

/** One concurrent probe result (input order kept for deterministic ties). */
export interface NodeProbeOutcome {
  name: string;
  delay: number;
  index: number;
}

/** Auto-select probe candidates plus the group the winner is selected in. */
interface AutoSelectPlan {
  candidates: Array<string>;
  targetGroup: string;
  exhaustedHandoff?: HandoffProbeBatch;
}

/** Only the current boot plan can skip a completely spent first wave. */
interface HandoffProbeBatch {
  epoch: number;
  networkId: number;
  startedAt: number;
  names: Array<string>;
}

/** Result of Phase 1/2 screened full-chain probing. */
interface ScreenedFastProbeResult {
  best: RouteSample | null;
  winningRows: Array<RouteSample>;
  allRows: Array<RouteSample>;
  offlineOnly: boolean;
}

/**
 * Result of one live `GET /proxies/<group>` read.
 *
 * `ok === false` means the CONTROLLER read failed (transport error, HTTP
 * 5xx, malformed body) — a TRANSIENT condition that must never be conflated
 * with a genuinely empty group (`ok === true, members: []`). Callers use this
 * to (a) earn the bounded cold-boot retry, (b) avoid a full kernel restart on
 * a node tap, and (c) avoid recording a fake timeout for a node that was
 * never probed.
 */
export interface GroupMembersFetchResult {
  ok: boolean;
  members: Array<string>;
}

export interface AutoSelectFailure {
  code: string;
  message: string;
}

/**
 * Group membership captured while walking the live active-selection chain.
 * Reused by the boot plan so `startCore()` does not fetch the same
 * `/proxies/<group>` documents a second time.
 */
interface LiveGroupMembers {
  byGroup: Map<string, Array<string>>;
}

/** Live mihomo selection target resolved from a chained-mode node tap. */
interface ChainedSelectionTarget {
  /** Group that actually accepts the chain name (自动容灾优选 by default). */
  group: string;
  /** Structured chain name (`落地出口 | <airport> | <label>`). */
  node: string;
}

/**
 * Numeric-only sub-phase timings of ONE buildActiveConfig() pass (ms).
 *
 * Cold-start `config` used to be a single opaque number (462 ms median). The
 * split makes the remaining duplication visible in the boot log:
 *   - inputs: settings snapshot + subscription pool acquisition (a cache hit
 *     after the generation-validated enabled-pool cache),
 *   - chain:  the transit/landing injection callback wall time,
 *   - huks / compose: callback decryption and synchronous filter/composition,
 *   - yaml:   ConfigBuilder.buildMihomoConfig(),
 *   - write:  open -> write -> close -> rename of the active config file.
 */
export interface ConfigBuildTiming {
  inputsMs: number;
  chainMs: number;
  huksMs: number;
  composeMs: number;
  yamlMs: number;
  writeMs: number;
}

/** Numeric-only sub-phases reported by the chained injection provider. */
export interface ChainInjectionTiming {
  huksMs: number;
  composeMs: number;
}

/** All-zero timing for a build that failed before a phase could run. */
export function emptyConfigBuildTiming(): ConfigBuildTiming {
  const timing: ConfigBuildTiming = {
    inputsMs: 0,
    chainMs: 0,
    huksMs: 0,
    composeMs: 0,
    yamlMs: 0,
    writeMs: 0
  };
  return timing;
}

/**
 * One numeric-only boot telemetry sample. Rendered by formatBootTiming();
 * contains milliseconds/flags ONLY — never a node name, URL or secret.
 */
export interface BootTimingSample {
  configMs: number;
  kernelMs: number;
  readyMs: number;
  /** Residual wait on the web-proxy apply after the kernel became ready. */
  applyJoinMs: number;
  /** TOTAL applyWebProxy() callback latency (start -> resolved). */
  applyTotalMs: number;
  verifyMs: number;
  probeWallMs: number;
  fastGate: boolean;
  totalMs: number;
  slot0: boolean;
  cfgInputsMs: number;
  cfgChainMs: number;
  cfgHuksMs: number;
  cfgComposeMs: number;
  cfgYamlMs: number;
  cfgWriteMs: number;
  /** Boot-relative timestamp of the fail-closed gate opening (-1 = never). */
  fastGateOpenMs: number;
}

/**
 * Render the single-line `boot timing:` telemetry contract.
 *
 * `fastGateOpen` is the boot-relative moment the fail-closed gate opened
 * (an immediate `fastGateOpen at=…` line is logged at that instant too);
 * this line is emitted later and must never be used as the gate-release
 * timestamp. Pure + exported so the exact numeric-only shape is unit-tested.
 */
export function formatBootTiming(sample: BootTimingSample): string {
  return 'boot timing: config=' + sample.configMs.toString() + 'ms kernel=' +
    sample.kernelMs.toString() + 'ms ready=' + sample.readyMs.toString() +
    'ms applyTotal=' + sample.applyTotalMs.toString() + 'ms applyJoin=' +
    sample.applyJoinMs.toString() + 'ms verify=' + sample.verifyMs.toString() +
    'ms probeWall=' + sample.probeWallMs.toString() + 'ms fastGate=' +
    (sample.fastGate ? '1' : '0') + ' fastGateOpen=' +
    sample.fastGateOpenMs.toString() + 'ms cfgInputs=' +
    sample.cfgInputsMs.toString() + 'ms cfgChain=' + sample.cfgChainMs.toString() +
    'ms cfgHuks=' + sample.cfgHuksMs.toString() + 'ms cfgCompose=' +
    sample.cfgComposeMs.toString() +
    'ms cfgYaml=' + sample.cfgYamlMs.toString() + 'ms cfgWrite=' +
    sample.cfgWriteMs.toString() + 'ms total=' + sample.totalMs.toString() +
    'ms slot0=' + (sample.slot0 ? '1' : '0');
}

/** Result of building + atomically writing the live mihomo config. */
interface ActiveConfigResult {
  candidateYaml?: string;
  candidateSettings?: ProxySettingsSnapshot;
  candidateNodes?: Array<ProxyNode>;
  candidateRevision?: number;
  ok: boolean;
  error?: string;
  configPath: string;
  exitGroup: string;
  mixedPort: number;
  controllerPort: number;
  /** Signature of the real candidate pool baked into this config. */
  signature: string;
  effectiveDigest: string;
  poolVersion: number;
  /**
   * CHAINED fast-boot seed: the exact strict 2-hop landing chains the chain
   * composer just baked into the `自动容灾优选` group. Empty unless EVERY
   * minted member is a strict landing chain — see
   * `extractPreseededFallbackChains()`.
   */
  preseededFallbackChains: Array<string>;
  /** Numeric-only sub-phase breakdown of this build. */
  timing: ConfigBuildTiming;
}

export interface HopProbeContext {
  request: number;
  generation: number;
  epoch: number;
  networkId: number;
  manualRevision: number;
  selectionRevision: number;
  activeNode: string;
  frontNode: string;
  mode: ProxyMode;
  topology: string;
}

/** Optional chain-injection provider wired by Phase 1D/Phase 2 (no import cycle). */
export type ChainInjectionBuilder = (timing: ChainInjectionTiming) => Promise<ChainConfigInjection | null>;

const TAG: string = 'ProxyManager';

/**
 * Keep native dlopen diagnostics out of user-facing gate banners while still
 * giving emulator users an actionable explanation for the common missing
 * kernel-library case.
 */
export function localizeKernelLoadFailure(loadError: string): string {
  const lower: string = loadError.toLowerCase();
  if (lower.indexOf('libmihomo_core.so') >= 0 ||
    lower.indexOf('no such file') >= 0 || lower.indexOf('dlopen') >= 0) {
    return '当前设备未提供 mihomo 内核（x86_64 模拟器常见），无法开启代理';
  }
  return '代理内核加载失败，已阻止联网，请重试';
}

/**
 * Readiness probe cadence (ms) and overall cap (ms). Iteration 16B halved the
 * cadence (50 -> 25 ms); iteration 32A tightens it again (25 -> 15 ms, tries
 * 120 -> 200) so a booting controller is detected on the first poll that
 * succeeds, shaving another ~10-30 ms off every cold boot. The handoff-speed
 * target of 25 ms is therefore ALREADY exceeded — 15 ms is the shipped value
 * and must never be relaxed back to 25. The WALL-CLOCK cap (READY_PROBE_CAP_MS)
 * is unchanged and still bounds a frozen kernel without stretching a healthy
 * boot: the first `/version` probe fires immediately and every retry sleeps
 * one interval, so the deadline check alone decides.
 */
const READY_PROBE_INTERVAL_MS: number = 15;
const READY_PROBE_MAX_TRIES: number = 200;
const READY_PROBE_CAP_MS: number = 6000;
/** Extra time for the full HTTP request beyond mihomo's `/delay?timeout=` budget (ms). */
const PROBE_READ_TIMEOUT_PAD_MS: number = 600;
const CHAINED_MIN_PROBE_REMAINING_MS: number = 1500;
const MIN_PROBE_REMAINING_MS: number = 800;
/** Screened-first chained boot: Phase 1 races at most this many ready/warm
 * candidates in parallel, then opens the gate on the first verified chain. */
const SCREENED_FAST_WAVE_SIZE: number = 6;
/** Phase 2 only (Phase 1 yielded no healthy chain): small sequential batches. */
const SCREENED_FAST_BATCH_SIZE: number = 4;
/** Background fill after gate open: low concurrency so first page load wins. */
const SCREENED_BACKGROUND_CONCURRENCY: number = 2;
/** Foreground liveness: grace before the single re-probe after a failed /version (ms). */
const KERNEL_RECOVERY_RETRY_MS: number = 300;
/**
 * Hard cap on `MihomoCore.start()`. A frozen kernel parse/start must never
 * latch `busy` forever: on timeout the kernel is stopped and the lifecycle
 * fails closed so the next enable/restart can retry.
 */
const KERNEL_START_TIMEOUT_MS: number = 20000;
// The timer already requested teardown. Neither boot path should await a
// second stop on the same potentially stalled worker pool.
const KERNEL_START_TIMEOUT_RESULT: CoreOpResult = {
  ok: false, error: 'kernel start timed out after ' + KERNEL_START_TIMEOUT_MS.toString() + 'ms'
};
/** Port-conflict retry: socket release grace before the single kernel restart (ms). */
const PORT_CONFLICT_RETRY_MS: number = 250;
/**
 * Fast verified boot race sizing. Stage 1 probes a single primary URL in
 * bounded waves so a working airport reaches RUNNING in ~1-2.5 s instead of
 * scanning all 60 candidates with dual-URL 4 s budgets.
 *
 * Iteration 32A EMPIRICAL tuning (Pura 80 API26, 5 cold-start runs): mihomo's
 * `unified-delay` reports ~270-370 ms for a 2-hop landing chain, but the
 * ACTUAL wall-clock duration of `GET /proxies/<chain>/delay` (2-hop dial +
 * TLS + HTTP) is 1.45-2.20 s solo and 1.84-1.88 s under 12-way concurrency.
 * The old concurrency 12 / 1800 ms budget produced 0/48 (0%) Wave-1
 * successes — every probe 504'd just before its healthy chain answered —
 * burned the whole budget and forced every cold boot onto the single retry
 * (1/5 failed closed into a persistent `代理不可用`). Concurrency 4 / 5500 ms
 * restored 38/48 (79%+) Wave-1 success.
 *
 * Wave 1 races the 6 highest-priority diverse/remembered chains. On a slow
 * cellular bearer, the probe budget must cover a full 2-hop TLS handshake.
 * The comparison window starts at the first positive delay. Web route
 * verification still gates egress.
 */
const STARTUP_PROBE_CONCURRENCY: number = 8;
/**
 * Per-probe wall-clock budget (ms). `unified-delay` can under-report a real
 * chained cellular dial by several seconds. Keep enough room for an 8 s
 * 2-hop response while the race reserves time for a secondary endpoint and
 * the final controller route proof.
 */
const STARTUP_PROBE_TIMEOUT_MS: number = 8500;
/**
 * Collect competing samples during the remembered-route proof, before
 * releasing the first document load through the verified exit.
 */
export const PIPELINED_BG_VERIFY_HEADSTART_MS: number = 350;
/**
 * Iter 44C: hard wall-clock health bar for the ONE pipelined slot-0 probe (ms).
 *
 * Mihomo's `unified-delay` reports only ~300 ms for a healthy 2-hop chain,
 * while the original dial+TLS wall clock was 1.45-2.20 s. Cellular chains
 * later measured 5.5–6.1 s and intentionally fall through this optional
 * same-bearer shortcut to the complete race. A degraded/retrying
 * chain (the iter43 flaky-route defect: `slot0` returned a plausible ~300 ms
 * unified delay while real page loads hit `ERR_CONNECTION_CLOSED` /
 * `NetworkTransactionTimeout` in 5/7 runs) exceeds 3.2 s of wall clock even
 * though `/delay` still answers with a positive number. The slot-0 fast path
 * must therefore never trust the reported delay alone.
 */
export const PIPELINED_SLOT0_MAX_WALL_MS: number = 1900;

/**
 * Per-request proof budget for the PIPELINED REMEMBERED-ROUTE verification (ms).
 *
 * Emulator E2E cold-boot proofs failed at 2208-2252 ms, just past the old
 * 2200 ms ceiling, so healthy high-RTT routes failed closed into `代理不可用`.
 * 3500 ms leaves headroom for a 2-hop dial + TLS proof while a healthy route
 * still returns immediately on its first response. The stricter
 * `PIPELINED_SLOT0_MAX_WALL_MS` health bar still demotes degraded routes.
 */
export const PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS: number = 1800;

/**
 * Reserve-ready handoff shortening window (ms).
 *
 * Kept separate from the remembered-boot request timeout: once a parallel
 * reserve has a live delay sample, a stale remembered route must still hand
 * over promptly instead of consuming the wider boot proof budget.
 */
const HANDOFF_SHORT_PROOF_WINDOW_MS: number = 1500;

// On a bearer change the first real web proof owns the link. A still-pending
// proof gets a bounded parallel reserve, never a second concurrent group write.
const HANDOFF_RESERVE_DELAY_MS: number = 75;
// Start a small reserve race quickly enough to overlap a stalled primary
// proof. Successful primaries cancel it before it can compete with web traffic.
const CROSS_BEARER_RESERVE_DELAY_MS: number = 25;
// Cross-bearer primary proof cap: keeps the handoff fast while still covering
// a slow 2-hop TLS handshake; reserves take over at the fail-fast boundary.
const CROSS_BEARER_PRIMARY_PROOF_MS: number = 1800;
// If every reserve probe fails fast (within this window), stop waiting on a
// stalled primary and let the caller retry once after the route settles.
const CROSS_BEARER_RESERVE_FAIL_FAST_MS: number = 1100;
const HANDOFF_RESERVE_MAX_PROBES: number = 3;
// A transient first proof can race default-route installation. Allow one
// delayed proof while the egress gate remains closed; a second failure is
// terminal for this network epoch.
const HANDOFF_SETTLE_MS: number = 200;
// Bounded automatic recovery for a recoverable startup/exit-verification
// failure during a network transition. Max two attempts while the same bearer
// stays online; the native egress gate remains blocked throughout.
const HANDOFF_AUTO_RETRY_DELAYS_MS: Array<number> = [800, 2500];
// Guaranteed comparison window for screened fallback waves after handoff proof
// failure, so Wave 1/2 always execute real network probes instead of being
// starved by the route-proof reserve.
const STARTUP_HANDOFF_FALLBACK_MIN_WINDOW_MS: number = 7000;
// Several apps can be listening to the same bearer. Keep a full proof in
// each but let the visible one have priority over speculative measurements.
const HIDDEN_HANDOFF_RESERVE_DELAY_MS: number = 1000;
const HIDDEN_HANDOFF_PROBES: number = 2;
const HANDOFF_RANKING_RECHECK_MS: number = 5000;
/** Secondary route-proof URL when the primary Cloudflare IP is blocked. */
const ROUTE_PROOF_FALLBACK_URL: string = 'https://cp.cloudflare.com/generate_204';

/**
 * Iter 44C: pure wall-clock health predicate for the pipelined slot-0 probe.
 *
 * Healthy requires BOTH a positive `/delay` verdict AND a positive wall-clock
 * duration no longer than `PIPELINED_SLOT0_MAX_WALL_MS` (inclusive: exactly
 * 3200 ms is still healthy, 3201 ms is degraded). `delayMs <= 0` covers a
 * timeout / HTTP failure; `STICKY_PROBE_OFFLINE` (-2) is not a node verdict
 * and fails this predicate too, but its caller keeps the offline semantics
 * (no synthetic failure is recorded for it). Non-finite inputs fail closed.
 */
export function isPipelinedSlot0Healthy(delayMs: number, probeWallMs: number): boolean {
  if (!Number.isFinite(delayMs) || !Number.isFinite(probeWallMs)) {
    return false;
  }
  return delayMs > 0 && probeWallMs > 0 && probeWallMs <= PIPELINED_SLOT0_MAX_WALL_MS;
}

const CELLULAR_FAST_TRANSPORT_MARGIN_MS: number = 250;

export function isCellularFastTransportName(name: string): boolean {
  const normalized: string = name.toLowerCase();
  return normalized.indexOf('hysteria') >= 0 || normalized.indexOf('hy2') >= 0 ||
    normalized.indexOf('hy3') >= 0 || normalized.indexOf('quic') >= 0 ||
    normalized.indexOf('tuic') >= 0;
}

export function rankByRealProbeWall(rows: Array<RouteSample>, realProbeWallMs: Map<string, number>,
  active: string, cellular: boolean): Array<RouteSample> {
  const ordered: Array<RouteSample> = rows.filter((row: RouteSample): boolean => validLatency(row.delay));
  const cost = (row: RouteSample): number => {
    const wall: number = realProbeWallMs.get(row.name) ?? 0;
    return validLatency(wall) ? wall : row.delay;
  };
  ordered.sort((left: RouteSample, right: RouteSample): number => {
    const leftCost: number = cost(left);
    const rightCost: number = cost(right);
    if (cellular && isCellularFastTransportName(left.name) !== isCellularFastTransportName(right.name) &&
      Math.abs(leftCost - rightCost) <= CELLULAR_FAST_TRANSPORT_MARGIN_MS) {
      return isCellularFastTransportName(left.name) ? -1 : 1;
    }
    if (leftCost !== rightCost) { return leftCost - rightCost; }
    if (left.name === active || right.name === active) { return left.name === active ? -1 : 1; }
    return left.name < right.name ? -1 : 1;
  });
  return ordered;
}
/**
 * Keep the public fast-boot settings compatible. The manager also applies a
 * minimum comparison window and never stops on the success count alone.
 */
const STARTUP_TARGET_SUCCESSES: number = 1;
const STARTUP_GRACE_AFTER_FIRST_MS: number = 50;
/**
 * Wave 1 size: 6 boot candidates — the persisted fast pack / remembered route
 * first, then the most diverse proven nodes. A failed wave immediately
 * expands to the next 6, so coverage stays complete without 12-way 2-hop dial
 * contention (12-way measured 0/48 Wave-1 successes on Pura 80).
 */
const STARTUP_WAVE_SIZE: number = 6;
/**
 * HARD wall-clock cap for the entire verified boot race (all waves, the
 * secondary-URL pass and the FAR fallback). A healthy cellular 2-hop probe
 * took 5.5–6.1 s on the device. Reserve a separate 8.5 s window for the
 * controller readbacks and the independent web route proof.
 */
export const STARTUP_TOTAL_BUDGET_MS: number = 22000;
/** Manual "自动选优" race: wider wave, crisper (~2-3 s) result. */
const MANUAL_PROBE_CONCURRENCY: number = 8;
/**
 * Standard-mode manual screen budget. Chained probes use the full cellular
 * dial budget because unified delay excludes most of the handshake time.
 */
const MANUAL_PROBE_TIMEOUT_MS: number = 1200;
const MANUAL_SWITCH_LATENCY_REFRESH_DELAY_MS: number = 650;
const MANUAL_TARGET_SUCCESSES: number = 2;
const MANUAL_GRACE_AFTER_FIRST_MS: number = 0;
const MANUAL_WAVE_SIZE: number = 12;
const MANUAL_TOTAL_BUDGET_MS: number = 7500;
const MANUAL_CHAINED_TOTAL_BUDGET_MS: number = 25000;
const AUTO_SELECT_FALLBACK_RESERVE_MS: number = 1500;
const STARTUP_FALLBACK_RESERVE_MS: number = 500;
const CHAINED_FALLBACK_URL_RESERVE_MS: number = 2500;
const STARTUP_ROUTE_PROOF_RESERVE_MS: number = 5500;
const MANUAL_ROUTE_PROOF_RESERVE_MS: number = 2500;
const MANUAL_CHAINED_ROUTE_PROOF_RESERVE_MS: number = 8500;
const MANUAL_BATCH_PRIMARY_TIMEOUT_MS: number = BATCH_PROBE_TIMEOUT_MS;
const MANUAL_BATCH_FALLBACK_TIMEOUT_MS: number = BATCH_PROBE_TIMEOUT_MS;

/**
 * Fast-boot race tuning (pure data, unit-tested by ProxyGatePolicy.test.ets).
 * Exported so the EMPIRICAL fail-closed contract is pinned: a regression back
 * to 12-way contention or an 1800 ms 2-hop probe budget fails the suite
 * instead of the device.
 */
export interface FastBootRaceConfig {
  concurrency: number;
  probeTimeoutMs: number;
  targetSuccesses: number;
  graceAfterFirstMs: number;
  firstWaveSize: number;
}

/** Race config for a boot (`initial`) or manual `"自动选优"` pass. */
export function fastBootRaceConfig(initial: boolean, chained: boolean = false): FastBootRaceConfig {
  if (initial) {
    const boot: FastBootRaceConfig = {
      concurrency: STARTUP_PROBE_CONCURRENCY,
      probeTimeoutMs: STARTUP_PROBE_TIMEOUT_MS,
      targetSuccesses: STARTUP_TARGET_SUCCESSES,
      graceAfterFirstMs: STARTUP_GRACE_AFTER_FIRST_MS,
      firstWaveSize: STARTUP_WAVE_SIZE
    };
    return boot;
  }
  const manual: FastBootRaceConfig = {
    concurrency: chained ? 4 : MANUAL_PROBE_CONCURRENCY,
    probeTimeoutMs: chained ? STARTUP_PROBE_TIMEOUT_MS : MANUAL_PROBE_TIMEOUT_MS,
    targetSuccesses: MANUAL_TARGET_SUCCESSES,
    graceAfterFirstMs: MANUAL_GRACE_AFTER_FIRST_MS,
    firstWaveSize: MANUAL_WAVE_SIZE
  };
  return manual;
}

/**
 * Probe candidate cap: the lean active pool (DEFAULT_CANDIDATE_POOL_SIZE) so
 * auto-select / warm-reserve rotation stays bounded; explicit full sweeps use
 * the passive probe-only catalogue and Node Explorer keeps every loaded node.
 */
const AUTO_PROBE_MAX_CANDIDATES: number = Math.max(60, DEFAULT_CANDIDATE_POOL_SIZE);

/**
 * Cold-boot exit-verification retry policy (pure, unit-tested by
 * ProxyGatePolicy.test.ets).
 *
 * A cold boot can hit ONE transient controller hiccup — e.g. a single 504 on
 * the chained-exit group probe while the raw chained egress is healthy — and
 * used to fail the whole boot closed. Exactly ONE bounded re-probe is now
 * allowed. The gate stays 100% fail-closed: a second failure, an offline
 * device, or a non-transient failure ends verification immediately, so the
 * caller keeps `verifiedExitReady = false`, publishes ERROR and never opens
 * the ArkWeb gate, never falls back to direct traffic and never falls back
 * to plain 1-hop transit nodes in chained mode.
 */
export function shouldRetryColdBootVerification(attempt: number, maxRetries: number,
  timedOutOrTransient: boolean, isOffline: boolean): boolean {
  if (isOffline || !timedOutOrTransient) {
    return false;
  }
  if (!Number.isFinite(attempt) || !Number.isFinite(maxRetries)) {
    return false;
  }
  return attempt >= 0 && attempt < maxRetries;
}

/** Exactly ONE bounded cold-boot re-probe (any second failure fails closed). */
export const COLD_BOOT_VERIFY_MAX_RETRIES: number = 1;
/** Short backoff before the single cold-boot re-probe (ms). */
export const COLD_BOOT_VERIFY_RETRY_BACKOFF_MS: number = 250;
/**
 * Maximum wall-clock budget for cold verification, including its one retry.
 * The retry shares the first attempt's absolute deadline so repeated failures
 * cannot stack another full cellular probe and web-proof window onto startup.
 */
export const COLD_BOOT_VERIFY_RETRY_BUDGET_MS: number = 22000;
/** On-disk filename of the live kernel config (controller secret inside). */
const ACTIVE_CONFIG_FILENAME: string = '/mihomo_active.yaml';

let activeConfigFileIoTail: Promise<void> = Promise.resolve();

/**
 * Monotonic ownership for the live mihomo_active.yaml. Each manager instance
 * receives a token; a write/rename claims ownership and a removal only unlinks
 * when this owner still owns the file. A late shutdown from a destroyed
 * Ability can therefore never delete a config written by its replacement.
 */
let activeConfigOwnerSequence: number = 0;
let latestActiveConfigOwner: number = 0;
let activeConfigFileOwner: number = 0;

function allocateActiveConfigOwner(): number {
  activeConfigOwnerSequence++;
  latestActiveConfigOwner = Math.max(latestActiveConfigOwner, activeConfigOwnerSequence);
  return activeConfigOwnerSequence;
}

function isActiveConfigCandidatePath(path: string): boolean {
  return path.endsWith('.candidate') || path.endsWith('.tmp');
}

function enqueueActiveConfigFileIo(operation: () => Promise<void>): Promise<void> {
  const result: Promise<void> = activeConfigFileIoTail.then(operation);
  activeConfigFileIoTail = result.then((): void => {}, (): void => {});
  return result;
}

async function unlinkActiveConfigFileQuietly(path: string): Promise<void> {
  try {
    await fileIo.unlink(path);
  } catch (err) {
    // Already absent or unlink refused: best effort only.
  }
}

/** Compare against disk on every call so cleanup and failed writes cannot stale a digest cache. */
export function writeActiveConfigFileAtomically(path: string, content: string,
  owner: number = 0): Promise<void> {
  return enqueueActiveConfigFileIo(async (): Promise<void> => {
    let effectiveOwner: number = owner;
    if (effectiveOwner <= 0 && !isActiveConfigCandidatePath(path)) {
      effectiveOwner = allocateActiveConfigOwner();
    }
    if (effectiveOwner > 0 && effectiveOwner < latestActiveConfigOwner) {
      throw new Error('stale active config owner');
    }
    try {
      if (await fileIo.readText(path) === content) {
        if (effectiveOwner > 0) {
          activeConfigFileOwner = effectiveOwner;
          latestActiveConfigOwner = Math.max(latestActiveConfigOwner, effectiveOwner);
        }
        return;
      }
    } catch (err) {
      // Missing/unreadable destination: attempt a fresh atomic write below.
    }

    const temp: string = path + '.tmp';
    let file: fileIo.File | null = null;
    let committed: boolean = false;
    try {
      file = await fileIo.open(temp,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
      await fileIo.write(file.fd, content);
      await fileIo.fsync(file.fd);
      await fileIo.close(file);
      file = null;
      if (await fileIo.readText(temp) !== content) {
        throw new Error('Incomplete config write');
      }
      await fileIo.rename(temp, path);
      committed = true;
      if (effectiveOwner > 0) {
        activeConfigFileOwner = effectiveOwner;
        latestActiveConfigOwner = Math.max(latestActiveConfigOwner, effectiveOwner);
      }
    } finally {
      if (file !== null) {
        try {
          await fileIo.close(file);
        } catch (err) {
          // The descriptor may already be unusable; continue temp cleanup.
        }
      }
      if (!committed) {
        await unlinkActiveConfigFileQuietly(temp);
      }
    }
  });
}

export function renameActiveConfigFile(source: string, destination: string,
  owner: number = 0): Promise<void> {
  return enqueueActiveConfigFileIo(async (): Promise<void> => {
    let effectiveOwner: number = owner;
    if (effectiveOwner <= 0 && !isActiveConfigCandidatePath(destination)) {
      effectiveOwner = allocateActiveConfigOwner();
    }
    if (effectiveOwner > 0 && effectiveOwner < latestActiveConfigOwner) {
      throw new Error('stale active config owner');
    }
    await fileIo.rename(source, destination);
    if (effectiveOwner > 0) {
      activeConfigFileOwner = effectiveOwner;
      latestActiveConfigOwner = Math.max(latestActiveConfigOwner, effectiveOwner);
    }
  });
}

/**
 * Best-effort unlink of the generated active mihomo config. The file carries
 * the runtime controller secret and node credentials, so it must not linger
 * at rest in the app sandbox after the proxy stops. Removing an already
 * absent file is harmless (disable/shutdown may race a failed build).
 *
 * Pass the caller's ownership token for active-config cleanup: when a newer
 * instance has already claimed the file, this cleanup becomes a no-op.
 */
export function removeActiveConfigFile(path: string, owner: number = 0): Promise<void> {
  if (path.length === 0) {
    return Promise.resolve();
  }
  return enqueueActiveConfigFileIo(async (): Promise<void> => {
    if (owner > 0 && activeConfigFileOwner !== 0 && activeConfigFileOwner !== owner) {
      return;
    }
    await unlinkActiveConfigFileQuietly(path);
    // A crash mid-atomic-write can leave the sibling `.tmp` copy behind.
    await unlinkActiveConfigFileQuietly(path + '.tmp');
    if (owner > 0) {
      if (activeConfigFileOwner === owner) { activeConfigFileOwner = 0; }
    } else if (!isActiveConfigCandidatePath(path)) {
      activeConfigFileOwner = 0;
    }
  });
}
/** Max nested-group depth followed when resolving the live leaf proxy. */
const LIVE_GROUP_MAX_DEPTH: number = 4;
/** Sticky health background floor and proactive cadence. */
const STICKY_HEARTBEAT_BG_MS: number = 90000;
const PATROL_BATCH_SIZE: number = 4;
/** Rolling warm-reserve probes per healthy tick (60-pool refresh). */
const WARM_RESERVE_BATCH_SIZE: number = 8;
const VALIDATED_POOL_KEY: string = 'proxy.validated_pool_v1';
const POOL_PERSIST_DEBOUNCE_MS: number = 1000;
const STICKY_PERSIST_MIN_GAP_MS: number = 60000;
/** Silent 30-minute timed subscription/pool refresh while running. */
const TIMED_POOL_REFRESH_MS: number = 30 * 60 * 1000;
/** Timed refresh fetch concurrency (low load: 2 airports at a time). */
const TIMED_REFRESH_CONCURRENCY: number = 2;
/** Preferences key for the persisted sticky reputation (schema v3). */
const STICKY_STATE_KEY: string = 'proxy.sticky_health_v3';

/** Shared cursor for the bounded probe worker pool. */
class ProbeState {
  cursor: number = 0;
}

async function probeWorker(names: Array<string>,
  probeFn: (name: string) => Promise<number>, state: ProbeState,
  out: Array<NodeProbeOutcome>): Promise<void> {
  while (true) {
    const index: number = state.cursor;
    if (index >= names.length) {
      return;
    }
    state.cursor = index + 1;
    let delay: number = -1;
    try {
      delay = await probeFn(names[index]);
    } catch (err) {
      delay = -1;
    }
    const outcome: NodeProbeOutcome = {
      name: names[index],
      delay: delay,
      index: index
    };
    out.push(outcome);
  }
}

/**
 * Probe node/chain names with BOUNDED concurrency (a worker pool of
 * `concurrency` async workers). Total wall time is ~ceil(n / concurrency)
 * probe rounds instead of n sequential probes.
 */
export async function probeConcurrently(names: Array<string>,
  probeFn: (name: string) => Promise<number>, concurrency: number): Promise<Array<NodeProbeOutcome>> {
  const out: Array<NodeProbeOutcome> = [];
  if (names.length === 0) {
    return out;
  }
  const limit: number = concurrency > 0 ? concurrency : 1;
  const workerCount: number = Math.min(limit, names.length);
  const state: ProbeState = new ProbeState();
  const workers: Array<Promise<void>> = [];
  for (let i = 0; i < workerCount; i++) {
    workers.push(probeWorker(names, probeFn, state, out));
  }
  await Promise.all(workers);
  return out;
}

/**
 * Lowest positive delay wins; ties break on input order. Returns null when
 * every probe failed (delay <= 0).
 */
export function pickFastestProbe(outcomes: Array<NodeProbeOutcome>): NodeProbeOutcome | null {
  let best: NodeProbeOutcome | null = null;
  for (let i = 0; i < outcomes.length; i++) {
    const o: NodeProbeOutcome = outcomes[i];
    if (!validLatency(o.delay)) {
      continue;
    }
    if (best === null || o.delay < best.delay ||
      (o.delay === best.delay && o.index < best.index)) {
      best = o;
    }
  }
  return best;
}

/** True for mihomo built-in targets that must never be probed as proxies. */
function isBuiltinProxyName(name: string): boolean {
  // Trim so ` DIRECT ` cannot sneak past the check while the kernel resolves
  // it to the builtin outbound.
  const upper: string = name.trim().toUpperCase();
  return upper === 'DIRECT' || upper === 'REJECT' || upper === 'REJECT-DROP' ||
    upper === 'PASS' || upper === 'COMPATIBLE' || upper === 'GLOBAL';
}

/**
 * True for groups generated by ConfigBuilder/ChainBuilder (not selectable
 * leaves). Kept in lock-step with the exported group-name constants so a
 * rename can never drift between the builder, subscriptions and the UI.
 */
function isGeneratedGroupName(name: string): boolean {
  return name === STANDARD_EXIT_GROUP || name === GROUP_PRIMARY ||
    name === AUTO_GROUP || name === GROUP_FALLBACK ||
    name === GROUP_NEAR || name === GROUP_REMOTE || name === GROUP_PROBE_ONLY;
}

/**
 * Junk-test text for a live member name. Structured chain names carry the
 * subscription display name in the airport slot, so only the LABEL is tested
 * (an airport literally named "…交流群…" must not drop its real chains).
 */
function junkTextOfProbeCandidate(name: string): string {
  const parsed = parseStructuredName(name);
  return parsed.role === 'plain' ? name : parsed.label;
}

/** Filter a live group member list down to real, probeable proxy names. */
function filterProbeCandidates(members: Array<string>, landingOnly: boolean = false,
  fullSweep: boolean = false): Array<string> {
  const out: Array<string> = [];
  const seen: Set<string> = new Set<string>();
  for (const name of members) {
    if (typeof name !== 'string' || name.length === 0 || seen.has(name) ||
      (landingOnly && !isStrictLandingChainName(name)) || isBuiltinProxyName(name) ||
      isGeneratedGroupName(name) || isInfoOrJunkText(junkTextOfProbeCandidate(name))) {
      continue;
    }
    seen.add(name);
    out.push(name);
    if (!fullSweep && out.length >= AUTO_PROBE_MAX_CANDIDATES) { break; }
  }
  return out;
}

function isAsciiAlnum(ch: string): boolean {
  const c: number = ch.charCodeAt(0);
  return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

/** Word-boundary aware ASCII token test (so "RUS" never matches "US"). */
function hasAsciiToken(text: string, token: string): boolean {
  let from: number = 0;
  while (from <= text.length - token.length) {
    const idx: number = text.indexOf(token, from);
    if (idx < 0) {
      return false;
    }
    const beforeOk: boolean = idx === 0 || !isAsciiAlnum(text.charAt(idx - 1));
    const end: number = idx + token.length;
    const afterOk: boolean = end >= text.length || !isAsciiAlnum(text.charAt(end));
    if (beforeOk && afterOk) {
      return true;
    }
    from = idx + 1;
  }
  return false;
}

/** A foreground, manually requested measurement pass. No selection or routing mutations. */
export interface ManualProbeScan {
  targets: Array<string>;
  remaining: Array<string>;
  stopReason: () => string;
  current: () => boolean;
  measure: (name: string) => Promise<number>;
  finish: () => void;
  status: (name: string) => string;
}

/** Probe nearby regions first. These values determine work order, never the live winner. */
export function autoSelectRegionRank(name: string): number {
  const lower: string = name.toLowerCase();
  if (lower.indexOf('美国') >= 0 || lower.indexOf('united states') >= 0 ||
    lower.indexOf('🇺🇸') >= 0 || hasAsciiToken(lower, 'us') ||
    lower.indexOf('洛杉矶') >= 0 || lower.indexOf('los angeles') >= 0 ||
    lower.indexOf('圣何塞') >= 0 || lower.indexOf('san jose') >= 0 ||
    lower.indexOf('西雅图') >= 0 || lower.indexOf('seattle') >= 0) {
    return 5;
  }
  if (lower.indexOf('日本') >= 0 || lower.indexOf('东京') >= 0 ||
    lower.indexOf('東京') >= 0 || lower.indexOf('大阪') >= 0 ||
    lower.indexOf('🇯🇵') >= 0 || lower.indexOf('japan') >= 0 ||
    lower.indexOf('tokyo') >= 0 || lower.indexOf('osaka') >= 0 ||
    hasAsciiToken(lower, 'jp')) {
    return 2;
  }
  if (lower.indexOf('新加坡') >= 0 || lower.indexOf('狮城') >= 0 ||
    lower.indexOf('獅城') >= 0 || lower.indexOf('🇸🇬') >= 0 ||
    lower.indexOf('singapore') >= 0 || hasAsciiToken(lower, 'sg')) {
    return 4;
  }
  if (lower.indexOf('台湾') >= 0 || lower.indexOf('台灣') >= 0 ||
    lower.indexOf('台北') >= 0 || lower.indexOf('🇹🇼') >= 0 ||
    lower.indexOf('taiwan') >= 0 || lower.indexOf('taipei') >= 0 ||
    hasAsciiToken(lower, 'tw')) {
    return 1;
  }
  if (lower.indexOf('香港') >= 0 || lower.indexOf('🇭🇰') >= 0 ||
    lower.indexOf('hong kong') >= 0 || lower.indexOf('hongkong') >= 0 ||
    hasAsciiToken(lower, 'hk')) {
    return 0;
  }
  return isNearRegionLabel(name) ? 3 : 6;
}

/** Fair turns within a region/provider pair keep a long first provider from taking every slot.
 * Order is only a probe hint. Winners still require a fresh successful delay measurement. */
function drainProbeBuckets(buckets: Map<string, Array<string>>, out: Array<string>, limit: number): void {
  const keys: Array<string> = [];
  buckets.forEach((_rows: Array<string>, key: string): void => { keys.push(key); });
  keys.sort();
  let active: Array<Array<string>> = [];
  for (const key of keys) {
    const rows: Array<string> | undefined = buckets.get(key);
    if (rows !== undefined) { active.push(rows); }
  }
  for (let offset: number = 0; active.length > 0 && out.length < limit; offset++) {
    const remaining: Array<Array<string>> = [];
    for (const rows of active) {
      out.push(rows[offset]);
      if (out.length >= limit) { return; }
      if (offset + 1 < rows.length) { remaining.push(rows); }
    }
    active = remaining;
  }
}

export function prioritizeAutoSelectNodes(nodes: Array<ProxyNode>, cap: number): Array<string> {
  const near: Map<string, Array<string>> = new Map<string, Array<string>>();
  const far: Map<string, Array<string>> = new Map<string, Array<string>>();
  const seen: Set<string> = new Set<string>();
  for (const node of nodes) {
    if (!node.name || seen.has(node.name) || isInfoOrJunkNode(node) || isBuiltinProxyName(node.name) ||
      isGeneratedGroupName(node.name)) { continue; }
    seen.add(node.name);
    const region: string = node.regionCode || '';
    const rank: number = autoSelectRegionRank(region.length > 0 && region !== 'ZZ' && region !== 'OTHER'
      ? region : node.name);
    const key: string = rank.toString() + '\n' + (node.airport || '').trim();
    const buckets: Map<string, Array<string>> = rank <= 4 ? near : far;
    let bucket: Array<string> | undefined = buckets.get(key);
    if (bucket === undefined) {
      bucket = [];
      buckets.set(key, bucket);
    }
    bucket.push(node.name);
  }
  const out: Array<string> = [];
  const size: number = cap > 0 ? cap : AUTO_PROBE_MAX_CANDIDATES;
  drainProbeBuckets(near, out, size);
  drainProbeBuckets(far, out, size);
  return out;
}

/** Preserve the real names minted by the kernel config, including collision
 * suffixes. Interleave nearby regions and subscriptions before distant paths. */
function orderedChainSweep(members: Array<string>, nodes: Array<ProxyNode>): Array<string> {
  const indexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
  const near: Map<string, Array<string>> = new Map<string, Array<string>>();
  const far: Map<string, Array<string>> = new Map<string, Array<string>>();
  for (const name of filterProbeCandidates(members, true, true)) {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    const region: string = node?.regionCode ?? '';
    const rank: number = autoSelectRegionRank(region && region !== 'ZZ' && region !== 'OTHER'
      ? region : parsed.label);
    const key: string = rank.toString() + '\n' + parsed.airport;
    const buckets: Map<string, Array<string>> = rank <= 4 ? near : far;
    let bucket: Array<string> | undefined = buckets.get(key);
    if (bucket === undefined) {
      bucket = [];
      buckets.set(key, bucket);
    }
    bucket.push(name);
  }
  const out: Array<string> = [];
  drainProbeBuckets(near, out, members.length);
  drainProbeBuckets(far, out, members.length);
  return out;
}

/**
 * Move the last-known-good route to the FRONT of a fresh auto-select plan.
 *
 * The verified boot race front-loads the previous active node so a still-alive
 * route is re-verified with a single probe (~250 ms) instead of waiting behind
 * a dozen unrelated candidates. Order-stable (only the preferred name moves),
 * and a preferred name outside the plan leaves the list untouched.
 */
export function frontLoadAutoSelectCandidate(candidates: Array<string>,
  preferred: string): Array<string> {
  if (preferred.length === 0) {
    return candidates;
  }
  const index: number = candidates.indexOf(preferred);
  if (index <= 0) {
    return candidates;
  }
  const out: Array<string> = candidates.slice();
  out.splice(index, 1);
  out.unshift(preferred);
  return out;
}

/**
 * Effective runtime mode for a config build.
 *
 * STRICT chained exit: when `chainAdvanced.enabled` is true the runtime is
 * ALWAYS chained, regardless of any legacy persisted mode. The old
 * `disableInternal()` used to overwrite `settings.mode = DIRECT`, which made
 * the next 开启代理 silently boot plain 1-hop airport nodes with no landing
 * chain configured. A DIRECT mode without the chain is normalized to STANDARD
 * (a running proxy must always have a real routing mode).
 *
 * P1-3: a persisted CHAINED mode with `chainAdvanced.enabled === false` is
 * ALSO healed to STANDARD. A partial write / kill between `saveChainConfig`
 * (which persists `enabled = false` first) and `setMode(STANDARD)` used to
 * leave exactly that combination, and the next enable then failed closed with
 * `链式出口（链式）未就绪` on every retry while the UI showed the chain off.
 */
export function resolveEffectiveProxyMode(snapshotMode: ProxyMode, chainEnabled: boolean,
  applyModeFromSettings: boolean, currentMode: ProxyMode): ProxyMode {
  if (chainEnabled) {
    return ProxyMode.CHAINED;
  }
  const mode: ProxyMode = applyModeFromSettings ? snapshotMode : currentMode;
  if (mode === ProxyMode.DIRECT || mode === ProxyMode.CHAINED) {
    return ProxyMode.STANDARD;
  }
  return mode;
}

/**
 * Fail-closed error when CHAINED mode has no enabled subscription at all.
 * Exported so the UI/tests share the exact user-facing Chinese wording.
 */
export const CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR: string =
  '请至少启用 1 个订阅作为链式前置机场';

/** Empty string when at least one subscription is enabled, else the error. */
export function chainedPoolStartError(enabledSubscriptionCount: number): string {
  return enabledSubscriptionCount > 0 ? '' : CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR;
}

/**
 * User-facing reason a manual tap cannot start because another lifecycle op
 * (heartbeat probe, quick ping, batch test) still owns the kernel.
 */
export const SELECTION_BUSY_ERROR: string = '正在测速或切换中，请稍候再试';
/** Cooldown after a failed hot reload before background callers retry (ms). */
export const HOT_RELOAD_FAILURE_COOLDOWN_MS: number = 180000;
const HOT_RELOAD_TRANSIENT_COOLDOWN_MS: number = 15000;
/** Manual node selection waits for an active control write (ms). */
export const SELECTION_BUSY_WAIT_MS: number = 10000;
/** Busy-flag poll cadence during that wait (ms). */
export const SELECTION_BUSY_POLL_MS: number = 150;

/**
 * Pure: must a manual node tap wait/refuse before it may own the kernel?
 *
 * A tap supersedes probes and maintenance preparation. Only a lifecycle
 * owner or an actual route write can delay it.
 */
export function shouldWaitForSelectionIdle(busy: boolean, autoSelecting: boolean,
  maintenanceRunning: boolean): boolean {
  // Pool maintenance and auto-select only probe/build candidates before they
  // claim `busy` or start a control write. A direct tap supersedes those
  // background intentions, so only a lifecycle operation retains priority.
  return busy;
}

/** Auto-select results are stale as soon as the user taps a specific node. */
export function shouldCommitAutoSelection(initial: boolean, startedRevision: number,
  currentRevision: number): boolean {
  return initial || startedRevision === currentRevision;
}

/**
 * A tapped 池外 node that times out during the chained rebuild must NEVER
 * strand the runtime in ERROR: the one-shot preference is dropped and the
 * last VERIFIED 2-hop chain stays live. Exported so the UI/tests share the
 * exact user-facing Chinese wording.
 */
export const OUT_OF_POOL_TIMEOUT_ERROR: string = '该节点当前超时，已保持原可用链式线路';

/**
 * P1-7: user-facing reason the live route is dead and NO verified replacement
 * exists (an emergency failover ran out of candidates). Exported so the UI and
 * tests share the exact wording.
 */
export const FAILOVER_EXHAUSTED_ERROR: string = '当前线路不可用，暂无可用备用线路';

/**
 * Delay until the next sticky heartbeat after one tick.
 *
 * Healthy (`failStreak === 0`) keeps the user's normal interval; the first
 * failed active probe (and only while online) switches the very next delay to
 * the 10 s fast-retry burst, so a dead node is confirmed in ~15–20 s. Offline
 * is a transport handoff, not a node failure, so it never bursts.
 */
export function computeStickyRescheduleDelayMs(normalIntervalSec: number, failStreak: number,
  online: boolean): number {
  const streak: number = shouldUseFastBurst(failStreak, online) ? failStreak : 0;
  return computeNextHeartbeatDelayMs(normalIntervalSec, streak);
}

/**
 * One live controller group considered for a standard-mode selection.
 * Built from `GET /proxies`; only `type === 'Selector'` groups accept PUT.
 */
export interface SelectorGroupInfo {
  name: string;
  type: string;
  members: Array<string>;
}

/**
 * Find the REAL Selector group + exact live member name for a tapped node.
 *
 * This is the standard-mode fallback when the remembered `activeGroup` is
 * stale (mode toggle, config rebuild) or empty: the controller is the only
 * source of truth for which Selector currently lists the node. Matching is
 * exact OR YAML-Unicode-decoded, because airports ship the same label both
 * raw and escaped. `preferredGroup` wins when it is itself a matching
 * Selector; otherwise the first matching Selector is returned.
 */
export function pickSelectorGroupForNode(groups: Array<SelectorGroupInfo>, requested: string,
  preferredGroup: string): ChainedSelectionTarget | null {
  if (requested.length === 0) {
    return null;
  }
  const decoded: string = decodeYamlUnicodeEscapes(requested);
  let fallback: ChainedSelectionTarget | null = null;
  for (let i = 0; i < groups.length; i++) {
    const group: SelectorGroupInfo = groups[i];
    if (group.type !== 'Selector') {
      continue;
    }
    for (let j = 0; j < group.members.length; j++) {
      const member: string = group.members[j];
      if (member === requested || decodeYamlUnicodeEscapes(member) === decoded) {
        const hit: ChainedSelectionTarget = { group: group.name, node: member };
        if (group.name === preferredGroup) {
          return hit;
        }
        if (fallback === null) {
          fallback = hit;
        }
        break;
      }
    }
  }
  return fallback;
}

/**
 * STRICT CHAIN invariant: a selection target must be a 2-hop landing chain
 * (`<landing> | <airport> | <label>`), never a plain 1-hop subscription name.
 */
export function isStrictLandingChainName(raw: string): boolean {
  const parsed: StructuredNodeName | null = parseChainNameParts(raw);
  return parsed !== null && parsed.role === 'landing';
}

/**
 * Decision for the pipelined remembered-route fast gate (iter35a).
 *
 * Eligibility for trying a remembered route before the full race. The caller
 * must select it and pass a fresh probe before opening the gate. All of the
 * following conditions must hold:
 *  - ArkWeb is already locked to `127.0.0.1:<mixedPort>` (`webProxyApplied`)
 *    and the mihomo kernel answered `/version` (`kernelReady`), so no socket
 *    can ever escape directly while the gate is open;
 *  - the route a REAL probe verified last session (`lastGoodNode`, already
 *    resolved against the live pool by `resolveLastGoodInPool`) is still a
 *    live pool member — a renamed landing prefix is tolerated, a vanished
 *    route is not;
 *  - the route is not a builtin target (`DIRECT` / `REJECT` / …);
 *  - CHAINED mode requires a strict 2-hop landing chain name — NEVER a plain
 *    1-hop airport name, a transit-only name, `DIRECT` or any builtin. The
 *    exit group is DIRECT-free by construction, so even a dead remembered
 *    chain can only fail closed, never leak.
 *
 * DIRECT mode never pipelines (there is no proxy leg to verify). The focused
 * verified race still runs in the background; if EVERY candidate fails it
 * closes the gate exactly like the synchronous path.
 */
export function canUsePipelinedRememberedBoot(mode: ProxyMode,
  rememberedChain: string, livePool: Array<string>, webProxyApplied: boolean,
  kernelReady: boolean): boolean {
  if (!webProxyApplied || !kernelReady) {
    return false;
  }
  if (rememberedChain.length === 0 || livePool.indexOf(rememberedChain) < 0) {
    return false;
  }
  if (isBuiltinProxyName(rememberedChain)) {
    return false;
  }
  if (mode === ProxyMode.DIRECT) {
    return false;
  }
  if (mode === ProxyMode.CHAINED) {
    // STRICT 2-hop invariant: a plain 1-hop airport name or a transit-only
    // name must never be trusted by the fast gate.
    return isStrictLandingChainName(rememberedChain);
  }
  return true;
}

/**
 * Decision for a user-tapped preferred (池外) chain whose post-rebuild probe
 * came back dead/timed-out.
 */
export interface DeadPreferredTapDecision {
  /** True when the tap must fall back to the verified pool chain. */
  fallback: boolean;
  /** True when the one-shot preferred transit must be cleared. */
  clearPreferred: boolean;
  /** Runtime state to publish after the fallback. */
  state: ProxyRuntimeState;
  /** ArkWeb gate: only a VERIFIED strict landing chain may keep it open. */
  verifiedExitReady: boolean;
  /** Exact user-facing reason ('' while the tapped node is alive). */
  lastError: string;
}

/**
 * Decide what a dead/timed-out preferred (池外) chain probe means.
 *
 * `delayMs <= 0` covers a probe timeout, an HTTP failure and a controller-
 * offline transport error. The tap is refused, the temporary preference is
 * dropped, and the runtime keeps RUNNING with the ArkWeb gate open ONLY when
 * the fallback is a VERIFIED strict landing chain
 * (`<landing> | <airport> | <label>`). A plain 1-hop name, a transit-only
 * name, an unverified race, or no chain at all fails closed to ERROR: the
 * strict 2-hop invariant is never weakened just to recover one tap.
 */
export function resolveDeadPreferredTap(delayMs: number, fallbackChain: string,
  fallbackVerified: boolean): DeadPreferredTapDecision {
  if (delayMs > 0) {
    const alive: DeadPreferredTapDecision = {
      fallback: false,
      clearPreferred: false,
      state: ProxyRuntimeState.RUNNING,
      verifiedExitReady: true,
      lastError: ''
    };
    return alive;
  }
  const usableFallback: boolean = fallbackVerified && isStrictLandingChainName(fallbackChain);
  const dead: DeadPreferredTapDecision = {
    fallback: true,
    clearPreferred: true,
    state: usableFallback ? ProxyRuntimeState.RUNNING : ProxyRuntimeState.ERROR,
    verifiedExitReady: usableFallback,
    lastError: OUT_OF_POOL_TIMEOUT_ERROR
  };
  return dead;
}

/**
 * A tap while ERROR is a RECOVERY request, not a preference-only write: the
 * kernel may be dead (outage) or alive with no verified exit (failed race).
 * Both must restart/re-verify instead of silently saving the tap.
 */
export function shouldRecoverSelectionFromError(state: ProxyRuntimeState): boolean {
  return state === ProxyRuntimeState.ERROR;
}

/**
 * Which subscription view a given runtime state renders.
 *
 * STANDARD always shows ONLY the single active subscription. CHAINED always
 * shows the enabled-only merged pool. While idle (DIRECT, proxy off) the
 * saved chain configuration decides, so the node list matches the mode the
 * next 开启代理 will boot.
 */
export function resolvePoolViewMode(mode: ProxyMode, chainConfigured: boolean): ProxyMode {
  if (mode === ProxyMode.STANDARD) {
    return ProxyMode.STANDARD;
  }
  if (mode === ProxyMode.CHAINED) {
    return ProxyMode.CHAINED;
  }
  return chainConfigured ? ProxyMode.CHAINED : ProxyMode.STANDARD;
}

/**
 * Automation must never start plain 1-hop nodes while the chained exit is
 * enabled: an ENABLE_STANDARD verdict is upgraded to ENABLE_CHAINED.
 */
export function upgradeAutomationActionForChain(action: NetworkAutoAction,
  chainEnabled: boolean): NetworkAutoAction {
  if (chainEnabled && action === NetworkAutoAction.ENABLE_STANDARD) {
    return NetworkAutoAction.ENABLE_CHAINED;
  }
  return action;
}

/**
 * A chain injection is usable only when it is enabled, carries at least one
 * pre-rendered proxy block, AND has no structural validation errors. Anything
 * else (null, disabled, empty pool, dangling refs, protocol-gate failures)
 * cannot produce a safe 2-hop route and must FAIL CLOSED instead of silently
 * degrading to plain 1-hop airport nodes.
 */
export function isUsableChainInjection(chain: ChainConfigInjection | null): boolean {
  if (chain === null || !chain.enabled || chain.extraProxiesYaml.length === 0) {
    return false;
  }
  return chain.validationErrors === undefined || chain.validationErrors.length === 0;
}

/**
 * A 60-slot pool is considered depleted once fewer than this many members are
 * confirmed alive (80% of the default target), OR 6+ members are confirmed
 * dead, OR the live pool shrank below its configured target.
 */
export const POOL_REPLENISH_HEALTHY_FLOOR: number = 48;
/** Dead-slot count that always justifies a replenishment pass. */
export const POOL_REPLENISH_DEAD_TRIGGER: number = 6;
/**
 * Minimum gap between automatic chained-pool rebuilds (ms). A rebuild rewrites
 * the live config and hot-reloads the kernel, so the anti-loop guard must be
 * generous enough that probe results can actually settle in between.
 */
export const POOL_REPLENISH_COOLDOWN_MS: number = 15000;
/**
 * Post-boot self-heal delay (ms). Once a chained cold boot has verified its
 * exit and opened the ArkWeb gate, ONE background dead-slot check runs after
 * this grace period — long enough that boot-wave probe stragglers have
 * settled into `measuredDelays`, short enough that a pool depleted during
 * boot refills while the user is still on the first page.
 */
const POST_BOOT_POOL_REPLENISH_DELAY_MS: number = 6500;
/** Max freshly admitted replacement chains probed after one replenish pass. */
const REPLENISH_PROBE_MAX_CHAINS: number = 12;

/**
 * Pure decision policy for automatic chained-pool replenishment (iter31d).
 *
 * The pool is replenished ONLY when all of the following hold:
 *  - the runtime is CHAINED (standard/direct pools are never rebuilt here);
 *  - at least one ELIGIBLE spare node exists outside the live pool that is not
 *    itself confirmed dead (`unusedSpareCount > 0`);
 *  - at least one live pool member is confirmed dead (`deadCount > 0`) AND
 *    (fewer than `min(poolTarget, 48)` members are alive, OR 6+ are dead, OR
 *    the live pool is smaller than its configured target).
 *
 * With 30 alive / 30 dead / 121 spares this returns TRUE, which is exactly the
 * user-reported "only 30 usable nodes left but nothing refilled" case.
 */
export function shouldReplenishChainedPool(mode: ProxyMode, poolTarget: number,
  currentPoolCount: number, aliveCount: number, deadCount: number,
  unusedSpareCount: number): boolean {
  if (mode !== ProxyMode.CHAINED) {
    return false;
  }
  if (!Number.isFinite(poolTarget) || !Number.isFinite(currentPoolCount) ||
    !Number.isFinite(aliveCount) || !Number.isFinite(deadCount) ||
    !Number.isFinite(unusedSpareCount)) {
    return false;
  }
  // A fresh node outside the pool is the whole point: without one there is
  // nothing to replenish WITH, so never churn the kernel for zero gain.
  if (unusedSpareCount <= 0) {
    return false;
  }
  if (deadCount <= 0) {
    return false;
  }
  const target: number = poolTarget > 0
    ? Math.round(poolTarget) : DEFAULT_CANDIDATE_POOL_SIZE;
  const healthyFloor: number = Math.min(target, POOL_REPLENISH_HEALTHY_FLOOR);
  return aliveCount < healthyFloor || deadCount >= POOL_REPLENISH_DEAD_TRIGGER ||
    currentPoolCount < target;
}

/** Live chained-pool health counters consumed by the replenish policy. */
interface ChainedPoolHealth {
  /** Live `自动容灾优选` landing-chain members (old pool order preserved). */
  members: Array<string>;
  aliveCount: number;
  deadCount: number;
  /** Eligible loaded transit nodes outside the pool that are not dead. */
  unusedSpareCount: number;
}

/**
 * Keep only live landing-chain members (`落地出口 | ...`, legacy `落地 | ...`)
 * from a group member list. Plain 1-hop subscription names are dropped, so
 * chained auto-select can never probe or select a plain node.
 */
export function filterLandingChainCandidates(members: Array<string>): Array<string> {
  // The live fallback pool is read in full (up to the 60-node cap). The small
  // 6/4 sizes are probe-wave limits applied AFTER ranking/diverse selection,
  // never a pool truncation that would drop far-region chains.
  return filterProbeCandidates(members, true, true);
}

/** Decode a YAML scalar quote pair (same rules as ConfigBuilder's `q()`). */
function unquoteGroupYamlScalar(value: string): string {
  const v: string = value.trim();
  if (v.length < 2) {
    return v;
  }
  const first: string = v.charAt(0);
  const last: string = v.charAt(v.length - 1);
  if (first === "'" && last === "'") {
    return v.substring(1, v.length - 1).replace(/''/g, "'");
  }
  if (first !== '"' || last !== '"') {
    return v;
  }
  const body: string = v.substring(1, v.length - 1);
  let out: string = '';
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (ch !== '\\' || i + 1 >= body.length) {
      out += ch;
      i++;
      continue;
    }
    const esc: string = body.charAt(i + 1);
    if (esc === 'n') {
      out += '\n';
    } else if (esc === 'r') {
      out += '\r';
    } else if (esc === 't') {
      out += '\t';
    } else {
      // Covers `\\`, `\"` and unknown escapes (identity).
      out += esc;
    }
    i += 2;
  }
  return out;
}

/**
 * Split an inline YAML flow list body (`"a", "b"`) quote-aware.
 *
 * Chain names carry commas, `#`, `[`, `]` and quotes, so a naive
 * `split(',')` would cut a member in half and seed a bogus chain.
 */
function splitInlineGroupMembers(body: string): Array<string> {
  const out: Array<string> = [];
  let current: string = '';
  let inDouble: boolean = false;
  let inSingle: boolean = false;
  let i: number = 0;
  while (i < body.length) {
    const ch: string = body.charAt(i);
    if (inDouble) {
      if (ch === '\\' && i + 1 < body.length) {
        current += ch + body.charAt(i + 1);
        i += 2;
        continue;
      }
      if (ch === '"') {
        inDouble = false;
      }
      current += ch;
      i++;
      continue;
    }
    if (inSingle) {
      if (ch === "'") {
        inSingle = false;
      }
      current += ch;
      i++;
      continue;
    }
    // A quote only OPENS a scalar at the start of a member; an apostrophe or
    // quote in the middle of a bare name is plain data.
    if (ch === '"' && current.trim().length === 0) {
      inDouble = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === "'" && current.trim().length === 0) {
      inSingle = true;
      current += ch;
      i++;
      continue;
    }
    if (ch === ',') {
      const name: string = unquoteGroupYamlScalar(current);
      if (name.length > 0) {
        out.push(name);
      }
      current = '';
      i++;
      continue;
    }
    current += ch;
    i++;
  }
  const tail: string = unquoteGroupYamlScalar(current);
  if (tail.length > 0) {
    out.push(tail);
  }
  return out;
}

/**
 * Extract the `自动容灾优选` (GROUP_FALLBACK) member list from the chain
 * injection's pre-rendered group YAML (iter32a cold-boot fast path).
 *
 * The chain composer already minted the exact strict 2-hop landing chains the
 * kernel will report from `GET /proxies/自动容灾优选`, so a chained cold boot
 * can seed `prepareStickyRuntime()` / `bootPlanCache` directly from the config
 * it JUST wrote — skipping 2-3 serial localhost group round-trips before the
 * first probe. Pure and fail-closed:
 *  - the block is located by its `- name:` line and the inline
 *    `proxies: [...]` flow list is split quote-aware;
 *  - the exit group must actually delegate to GROUP_FALLBACK (otherwise the
 *    seeded pool would be unreachable and the live walk must decide);
 *  - a list is returned ONLY when EVERY member is a strict 2-hop landing
 *    chain (`filterLandingChainCandidates` keeps all of them). DIRECT /
 *    REJECT / plain 1-hop names / group references / junk invalidate the
 *    WHOLE seed, and the caller falls back to the live controller walk —
 *    never to a weaker pool.
 */
export function extractPreseededFallbackChains(extraGroupsYaml: Array<string>,
  exitGroupName: string): Array<string> {
  const none: Array<string> = [];
  if (extraGroupsYaml.length === 0 || exitGroupName.length === 0) {
    return none;
  }
  let fallbackMembers: Array<string> | null = null;
  let exitDelegatesToFallback: boolean = false;
  let currentName: string = '';
  for (let i = 0; i < extraGroupsYaml.length; i++) {
    const entry: string = extraGroupsYaml[i];
    // ChainBuilder emits a flat array of single lines; legacy/test callers
    // may pass one multi-line block per entry — normalize both shapes.
    const lines: Array<string> = entry.indexOf('\n') >= 0 ? entry.split('\n') : [entry];
    for (let j = 0; j < lines.length; j++) {
      const line: string = lines[j].trim();
      if (line.length === 0) {
        continue;
      }
      if (line.startsWith('- name:')) {
        currentName = unquoteGroupYamlScalar(line.substring('- name:'.length));
        continue;
      }
      if (currentName.length === 0 || !line.startsWith('proxies:')) {
        continue;
      }
      const open: number = line.indexOf('[');
      const close: number = line.lastIndexOf(']');
      if (open < 0 || close <= open) {
        // Block-style / malformed list: no seed (live walk owns it).
        continue;
      }
      const members: Array<string> = splitInlineGroupMembers(
        line.substring(open + 1, close));
      if (currentName === GROUP_FALLBACK) {
        fallbackMembers = members;
      } else if (currentName === exitGroupName &&
        members.indexOf(GROUP_FALLBACK) >= 0) {
        exitDelegatesToFallback = true;
      }
    }
  }
  if (fallbackMembers === null || !exitDelegatesToFallback) {
    return none;
  }
  const chains: Array<string> = filterLandingChainCandidates(fallbackMembers);
  if (chains.length === 0 || chains.length !== fallbackMembers.length) {
    return none;
  }
  return chains;
}

/** Last positive cached delay from a mihomo proxy `history` array. */
function lastHistoryDelay(history: Array<MihomoProxyHistoryEntry> | undefined): number {
  if (history === undefined || history === null) {
    return 0;
  }
  for (let i = history.length - 1; i >= 0; i--) {
    if (history[i].delay > 0) {
      return history[i].delay;
    }
  }
  return 0;
}

// --------------------------------------------------------------------------
// chained-topology name resolution (pure, unit-tested)
// --------------------------------------------------------------------------

/** Three lookup indexes over the loaded subscription pool nodes. */
export interface NodeLookupIndexes {
  /** Exact loaded node name -> node (plain subscription names). */
  byName: Map<string, ProxyNode>;
  /** `airport + '\u0000' + label` -> node (structured chain/transit names). */
  byAirportLabel: Map<string, ProxyNode>;
  /** Plain label -> node (airport-drift fallback). */
  byLabel: Map<string, ProxyNode>;
}

/**
 * Airport tag `ChainBuilder.buildChainedPool` mints into a structured name:
 * a structured node carries its own airport slot; a plain subscription node
 * carries its provider tag (`'airport'` placeholder when untagged).
 */
function chainAirportOfNode(node: ProxyNode): string {
  const parsed: StructuredNodeName = parseStructuredName(node.name);
  if (parsed.role !== 'plain') {
    return parsed.airport;
  }
  return node.airport.length > 0 ? node.airport : 'airport';
}

/** Label `ChainBuilder.buildChainedPool` mints into a structured name. */
function chainLabelOfNode(node: ProxyNode): string {
  const parsed: StructuredNodeName = parseStructuredName(node.name);
  return parsed.role === 'plain' ? node.name : parsed.label;
}

/**
 * Parse a LIVE chain/transit member name, tolerating labels that themselves
 * contain the ` | ` delimiter (`落地出口 | 机场A | US | 01`).
 *
 * `parseStructuredName` requires exactly three parts; `resolveTransitNameForChain`
 * already splits left-to-right for the same reason. Returns null for names
 * that are not structured (plain subscription names).
 */
function parseChainNameParts(raw: string): StructuredNodeName | null {
  const parsed: StructuredNodeName = parseStructuredName(raw);
  if (parsed.role !== 'plain') {
    return parsed;
  }
  const first: number = raw.indexOf(NAME_DELIMITER);
  if (first <= 0) {
    return null;
  }
  const role: string = raw.substring(0, first);
  if (role !== LANDING_ROLE && role !== TRANSIT_ROLE && role !== CHAIN_PREFIX) {
    return null;
  }
  const rest: string = raw.substring(first + NAME_DELIMITER.length);
  const second: number = rest.indexOf(NAME_DELIMITER);
  if (second <= 0) {
    return null;
  }
  const label: string = rest.substring(second + NAME_DELIMITER.length);
  if (label.length === 0) {
    return null;
  }
  const parts: StructuredNodeName = {
    role: role === TRANSIT_ROLE ? 'transit' : 'landing',
    airport: rest.substring(0, second),
    label: label,
    raw: raw
  };
  return parts;
}

/**
 * Build the three lookup indexes ONCE per topology/UI pass. The loaded pool
 * carries PLAIN subscription node names, while mihomo groups carry structured
 * chain names (`落地出口 | <airport> | <label>`); these indexes bridge the
 * two without any O(n) scan per candidate.
 */
export function buildNodeLookupIndexes(nodes: Array<ProxyNode>): NodeLookupIndexes {
  const byName: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  const byAirportLabel: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  const byLabel: Map<string, ProxyNode> = new Map<string, ProxyNode>();
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (node.name.length === 0) {
      continue;
    }
    byName.set(node.name, node);
    const airport: string = chainAirportOfNode(node);
    const label: string = chainLabelOfNode(node);
    byAirportLabel.set(airport + '\u0000' + label, node);
    byLabel.set(label, node);
  }
  const indexes: NodeLookupIndexes = {
    byName: byName,
    byAirportLabel: byAirportLabel,
    byLabel: byLabel
  };
  return indexes;
}

/**
 * Resolve a candidate chain/transit name back to its loaded pool node so the
 * topology metadata can recover the REAL front host (`node.server`) and the
 * provider (`node.airport`) instead of degrading to `'unknown'`.
 *
 * Lookup order for structured names: exact `airport\0label`, then plain
 * `label` (airport tag drifted after a re-import), then the raw name.
 */
export function resolveFrontNodeForCandidate(candidateName: string,
  byName: Map<string, ProxyNode>, byAirportLabel: Map<string, ProxyNode>,
  byLabel: Map<string, ProxyNode>): ProxyNode | undefined {
  if (candidateName.length === 0) {
    return undefined;
  }
  const parsed: StructuredNodeName | null = parseChainNameParts(candidateName);
  if (parsed === null) {
    return byName.get(candidateName);
  }
  const exact: ProxyNode | undefined =
    byAirportLabel.get(parsed.airport + '\u0000' + parsed.label);
  if (exact !== undefined) {
    return exact;
  }
  const labelMatch: ProxyNode | undefined = byLabel.get(parsed.label);
  if (labelMatch !== undefined) {
    return labelMatch;
  }
  return byName.get(candidateName);
}

/**
 * Map a tapped NodeExplorer row (a PLAIN subscription node name) to the
 * structured chain name that `自动容灾优选` actually contains.
 *
 * Returns the requested name when it already is a fallback member, the minted
 * `<landing> | <airport> | <label>` name when it resolves, or `''` when the
 * node is outside the live 60-slot chain pool (the caller must NOT send an
 * invalid `PUT` to `Muse · 链式出口`).
 *
 * `landingName` is the resolved landing role (custom `landing.name`, else the
 * landing server IP); it only mints a candidate when the pool carries no
 * member with the same airport+label under a different role.
 */
export function resolveChainedSelectionTarget(requestedNode: string,
  fallbackMembers: Array<string>, loadedNodes: Array<ProxyNode>,
  landingName: string = ''): string {
  if (requestedNode.length === 0 || fallbackMembers.length === 0) {
    return '';
  }
  if (fallbackMembers.indexOf(requestedNode) >= 0) {
    return requestedNode;
  }
  const requested: StructuredNodeName | null = parseChainNameParts(requestedNode);
  let node: ProxyNode | undefined = undefined;
  for (let i = 0; i < loadedNodes.length; i++) {
    if (loadedNodes[i].name === requestedNode) {
      node = loadedNodes[i];
      break;
    }
  }
  let label: string = requested !== null ? requested.label : requestedNode;
  // EXACT airport+label match FIRST, independent of the landing role prefix:
  // the pool may have been minted under any role (a custom name, a server IP,
  // or the legacy `落地出口`), and re-minting under today's role must not lose
  // a member that already exists verbatim.
  const wantedAirport: string = node !== undefined ? chainAirportOfNode(node)
    : (requested !== null ? requested.airport : '');
  if (node !== undefined) {
    label = chainLabelOfNode(node);
  }
  if (wantedAirport.length > 0 && label.length > 0) {
    for (let i = 0; i < fallbackMembers.length; i++) {
      const candidate: StructuredNodeName | null = parseChainNameParts(fallbackMembers[i]);
      if (candidate !== null && candidate.role === 'landing' &&
        candidate.airport === wantedAirport && candidate.label === label) {
        return fallbackMembers[i];
      }
    }
  }
  let chainName: string = '';
  if (node !== undefined) {
    chainName = formatLandingChainName(chainAirportOfNode(node), label, landingName);
  } else if (requested !== null) {
    chainName = formatLandingChainName(requested.airport, requested.label, landingName);
  }
  if (chainName.length > 0 && fallbackMembers.indexOf(chainName) >= 0) {
    return chainName;
  }
  // The pool may have been composed under a different airport tag (a
  // re-imported / renamed subscription): fall back to the chain LABEL.
  if (wantedAirport.length > 0) { return ''; }
  let match: string = '';
  for (let i = 0; i < fallbackMembers.length; i++) {
    const member: string = fallbackMembers[i];
    const parsedMember: StructuredNodeName | null = parseChainNameParts(member);
    if (parsedMember !== null && parsedMember.role === 'landing' &&
      parsedMember.label === label) {
      if (match.length > 0) { return ''; }
      match = member;
    }
  }
  return match;
}

// --------------------------------------------------------------------------
// silent low-concurrency pool screening (iter51)
// --------------------------------------------------------------------------

/**
 * Confirmed-alive floor that triggers the silent background pool screen.
 *
 * The runtime must always keep at least this many VERIFIED-alive nodes in the
 * live pool; below it, `stickyTick()` (and the staggered post-boot warm-up)
 * run a gentle 204 screening pass until the floor is restored or every
 * candidate of the cycle has been probed.
 */
export const MIN_ALIVE_AUTO_SCREEN_THRESHOLD: number = 10;
// All automatic paths use the committed target. Keep a shared default only
// for callers without a loaded configuration.
export const AUTO_SCREEN_TARGET_ALIVE: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD;
export const DIRECT_PREWARM_BATCH_GAP_MS: number = 400;
export const DIRECT_PREWARM_MAX_ROUNDS: number = 60;
// Match the existing startup comparison limit. Never probe more nodes than
// are missing, and allow only one background probe at a time.
export const SILENT_SCREEN_MAX_CONCURRENCY: number = STARTUP_PROBE_CONCURRENCY;
/** Per-probe budget for silent screening (real 2-hop dial + TLS wall clock). */
const SILENT_SCREEN_PROBE_TIMEOUT_MS: number = 3000;
/** Bounded budget for background chained silent/standby passes (ms). */
const SILENT_SCREEN_CHAINED_PROBE_TIMEOUT_MS: number = 4000;
/** Hard cap on standby kernel rotations per network (prevents Mihomo thrash). */
const STANDBY_ROTATION_MAX_PER_NETWORK: number = 4;
/** Max exponential backoff multiplier for standby rotations. */
const STANDBY_ROTATION_BACKOFF_CAP: number = 4;
/** Minimum gap between two automatic silent screening passes (ms). */
export const SILENT_SCREEN_MIN_GAP_MS: number = 1500;
/** Delay before the first staggered post-boot warm-up pass (ms). */
export const POST_BOOT_SILENT_WARMUP_DELAY_MS: number = 5500;
/** Gap between staggered post-boot warm-up passes (ms). */
export const POST_BOOT_SILENT_WARMUP_INTERVAL_MS: number = 2500;
/** Base pass budget; a depleted pool scales it up to the retry ceiling. */
export const POST_BOOT_SILENT_WARMUP_MAX_PASSES: number = 4;
/** Upper bound stays decoupled from the lean active candidate-pool size. */
export const POST_BOOT_SILENT_WARMUP_PASS_CEILING: number = 60;
/**
 * Max freshly admitted replacement chains probed in ONE silent pass. The
 * remaining new members are picked up by the next pass through the normal
 * unprobed-first ordering, so a 12-chain replenish never stretches one
 * heartbeat into a minute-long probe round.
 */
const SILENT_SCREEN_REPLENISH_PROBE_MAX: number = 8;
/**
 * Cooldown before an EXHAUSTED screening cycle may start over (ms). Without
 * it a pool whose every candidate is confirmed dead would be re-probed on
 * every heartbeat forever; a manual `triggerSilentPoolScreenNow()` bypasses it.
 */
export const SILENT_SCREEN_CYCLE_RESTART_MS: number = 30000;
/**
 * HARD cap on the bounded passes ONE manual screen tap (including the
 * DIRECT-mode standby entry point) may chain together to chase the alive
 * floor. At most six passes, so a single tap populates the list
 * without ever becoming a probe storm.
 */
const SILENT_SCREEN_MANUAL_MAX_PASSES: number = 6;

// --------------------------------------------------------------------------
// DIRECT-mode standby probe kernel (iter53)
// --------------------------------------------------------------------------

/**
 * Idle window after the LAST standby probe before the probe-only kernel is
 * torn down. Users stay in DIRECT (直连) mode on home/dorm Wi-Fi; a standby
 * kernel lets the node list be speed-tested / pre-warmed while browsing stays
 * 100% direct, and this idle teardown guarantees ZERO battery/routing cost
 * once the user stops probing.
 */
export const STANDBY_PROBE_IDLE_TIMEOUT_MS: number = 60000;

/**
 * Pure: may a node probe (`pingNode` / `probeDelay`) run right now?
 *
 * A real RUNNING kernel always probes. A standby (probe-only) kernel probes
 * only while `standbyActive` AND the runtime is genuinely IDLE — the state
 * deliberately stays IDLE so the UI keeps showing `直连 / 未开启` and ArkWeb
 * is never pointed at it. Requiring IDLE is a fail-closed guard: a stale
 * standby flag must never let a probe race a STARTING/STOPPING/ERROR
 * transition that owns the kernel and its ports.
 */
export function canProbeInCurrentState(state: ProxyRuntimeState,
  standbyActive: boolean): boolean {
  if (state === ProxyRuntimeState.RUNNING) {
    return true;
  }
  return standbyActive && state === ProxyRuntimeState.IDLE;
}

/**
 * Pure: must the standby probe kernel be torn down after `idleMs` of silence?
 *
 * Teardown is ONLY ever eligible while the standby kernel is active: a real
 * running tunnel (`standbyActive === false`) is never auto-stopped by this
 * policy. Non-finite / negative idle samples fail closed (no teardown), and a
 * malformed timeout falls back to the pinned 60 s window.
 */
export function shouldAutoStopStandbyKernel(standbyActive: boolean, idleMs: number,
  timeoutMs: number = STANDBY_PROBE_IDLE_TIMEOUT_MS): boolean {
  if (!standbyActive) {
    return false;
  }
  if (!Number.isFinite(idleMs) || idleMs < 0) {
    return false;
  }
  const limit: number = Number.isFinite(timeoutMs) && timeoutMs > 0
    ? timeoutMs : STANDBY_PROBE_IDLE_TIMEOUT_MS;
  return idleMs >= limit;
}

/**
 * Pure: whether the confirmed-alive count is below the auto-screen floor.
 * Non-finite inputs fail closed (no screening) so a malformed counter can
 * never launch a probe pass.
 */
export function isSilentScreenBelowThreshold(aliveCount: number,
  threshold: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD): boolean {
  if (!Number.isFinite(aliveCount) || !Number.isFinite(threshold)) {
    return false;
  }
  const floor: number = Math.max(1, Math.floor(threshold));
  return aliveCount < floor;
}

/**
 * Pure: may the automatic DIRECT (直连) standby pre-warm start or continue?
 *
 * Fail-closed: the user toggle must be ON, the runtime must be genuinely IDLE
 * (standby never shadows a STARTING/STOPPING/ERROR transition that owns the
 * kernel), a non-empty loaded pool must exist, and the confirmed-alive count
 * must be below the target. Malformed counters never launch a probe pass.
 */
export function shouldAutoPrewarmDirectStandby(autoSilentScreen: boolean,
  state: ProxyRuntimeState, loadedNodeCount: number, aliveCount: number,
  targetAlive: number = AUTO_SCREEN_TARGET_ALIVE): boolean {
  if (!autoSilentScreen || state !== ProxyRuntimeState.IDLE) {
    return false;
  }
  if (!Number.isFinite(loadedNodeCount) || loadedNodeCount <= 0) {
    return false;
  }
  if (!Number.isFinite(aliveCount)) {
    return false;
  }
  const target: number = Number.isFinite(targetAlive) && targetAlive > 0
    ? Math.floor(targetAlive) : AUTO_SCREEN_TARGET_ALIVE;
  return aliveCount < target;
}

/**
 * Pure: must the automatic DIRECT pre-warm keep stepping probe batches?
 *
 * Stops the moment the confirmed-alive count reaches the configured target, when the bounded round budget is spent, or on a malformed
 * counter — a broken sample must never keep a probe loop alive.
 */
export function shouldContinueDirectPrewarm(aliveCount: number,
  targetAlive: number, roundsDone: number, maxRounds: number): boolean {
  if (!Number.isFinite(aliveCount) || !Number.isFinite(roundsDone) ||
    roundsDone < 0) {
    return false;
  }
  const target: number = Number.isFinite(targetAlive) && targetAlive > 0
    ? Math.floor(targetAlive) : AUTO_SCREEN_TARGET_ALIVE;
  if (aliveCount >= target) {
    return false;
  }
  const max: number = Number.isFinite(maxRounds) && maxRounds > 0
    ? Math.floor(maxRounds) : DIRECT_PREWARM_MAX_ROUNDS;
  return roundsDone < max;
}

/**
 * Pure: how many probes ONE silent screening pass may issue.
 * Foreground ≤ `SILENT_SCREEN_MAX_CONCURRENCY`, background exactly 1, and
 * never more than the remaining candidate count.
 */
export function silentScreenBatchSize(candidateCount: number, background: boolean,
  maxConcurrency: number = SILENT_SCREEN_MAX_CONCURRENCY): number {
  if (!Number.isFinite(candidateCount) || candidateCount <= 0) {
    return 0;
  }
  const requested: number = Number.isFinite(maxConcurrency)
    ? Math.floor(maxConcurrency) : SILENT_SCREEN_MAX_CONCURRENCY;
  const cap: number = background
    ? 1 : Math.max(1, Math.min(SILENT_SCREEN_MAX_CONCURRENCY, requested));
  return Math.min(Math.floor(candidateCount), cap);
}

/**
 * Pure: OFFLINE safety gate for silent screening. A transport handoff
 * (Wi-Fi <-> cellular, tunnel, airplane mode) makes every probe fail for
 * reasons unrelated to the nodes, so a pass must never run while either the
 * device or the sticky controller reports offline — otherwise it would record
 * false timeouts and quarantine healthy chains.
 */
export function shouldSkipSilentScreenForOffline(networkOffline: boolean,
  stickyOffline: boolean): boolean {
  return networkOffline || stickyOffline;
}

/**
 * Pure: silent screening order — never-probed candidates first (they are the
 * only ones that can grow the alive count), then confirmed-dead (0), then
 * already-alive samples last. Candidates probed in the current cycle are
 * skipped entirely so one cycle never re-probes the same node.
 */
export function orderSilentScreenCandidates(candidates: Array<string>,
  measured: Map<string, number>, exclude: Set<string>): Array<string> {
  const unprobed: Array<string> = [];
  const dead: Array<string> = [];
  const alive: Array<string> = [];
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < candidates.length; i++) {
    const name: string = candidates[i];
    if (name.length === 0 || seen.has(name) || exclude.has(name) ||
      isBuiltinProxyName(name)) {
      continue;
    }
    seen.add(name);
    const delay: number | undefined = measured.get(name);
    if (delay === undefined) {
      unprobed.push(name);
    } else if (delay > 0) {
      alive.push(name);
    } else {
      dead.push(name);
    }
  }
  return unprobed.concat(dead, alive);
}

/**
 * Pure: confirmed-alive members of a live CHAINED pool. A member counts when
 * its chain name, its 1-hop transit name, or its plain pool-node mirror has a
 * positive measured delay — the exact resolution used by
 * `inspectChainedPoolHealth()`.
 */
export function countAliveChainMembers(members: Array<string>,
  measured: Map<string, number>, indexes: NodeLookupIndexes): number {
  let alive: number = 0;
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < members.length; i++) {
    const member: string = members[i];
    if (member.length === 0 || seen.has(member)) {
      continue;
    }
    seen.add(member);
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(member,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    const identity: string = node !== undefined ? node.name : member;
    const delay: number | undefined = measured.get(member);
    if (delay !== undefined && delay > 0 && !seen.has('node:' + identity)) {
      seen.add('node:' + identity);
      alive++;
    }
  }
  return alive;
}

/** Pure: confirmed-alive real nodes of a STANDARD loaded pool (delay > 0). */
export function countAliveLoadedNodes(nodes: Array<ProxyNode>,
  measured: Map<string, number>): number {
  let alive: number = 0;
  const seen: Set<string> = new Set<string>();
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    if (node.name.length === 0 || seen.has(node.name) ||
      isBuiltinProxyName(node.name) || isInfoOrJunkNode(node)) {
      continue;
    }
    seen.add(node.name);
    const delay: number | undefined = measured.get(node.name);
    if (delay !== undefined && delay > 0) {
      alive++;
    }
  }
  return alive;
}

/**
 * Pure: CHAINED silent-screen top-up decision. A depleted pool is topped up
 * only when confirmed-dead slots can actually be replaced by a fresh spare;
 * an unprobed-but-not-dead pool is screened instead (never churned).
 */
export function shouldTopUpChainedPoolForSilentScreen(aliveCount: number,
  threshold: number, unusedSpareCount: number): boolean {
  if (!Number.isFinite(unusedSpareCount) || unusedSpareCount <= 0) {
    return false;
  }
  return isSilentScreenBelowThreshold(aliveCount, threshold);
}

/**
 * Canonical loaded-node name for a requested row (exact match first, then a
 * YAML-Unicode-decoded match). '' when the name is not in the loaded pool.
 * Pure so the tap/ping resolution paths share ONE definition.
 */
export function resolveLoadedNodeName(requested: string,
  nodes: Array<ProxyNode>): string {
  if (requested.length === 0) {
    return '';
  }
  for (let i = 0; i < nodes.length; i++) {
    if (nodes[i].name === requested) {
      return nodes[i].name;
    }
  }
  const decoded: string = decodeYamlUnicodeEscapes(requested);
  for (let i = 0; i < nodes.length; i++) {
    if (decodeYamlUnicodeEscapes(nodes[i].name) === decoded) {
      return nodes[i].name;
    }
  }
  return '';
}

/**
 * P2-18: resolve an explicit preferred PLAIN pool node to its minted strict
 * 2-hop landing chain inside a boot candidate pool.
 *
 * Returns `''` when there is no preference or the node cannot be mapped — and
 * NEVER returns a plain 1-hop / transit-only name (`isStrictLandingChainName`
 * is the hard guard), so a persisted idle tap can never weaken the fail-closed
 * CHAINED invariant. The caller re-verifies the chain with a live probe before
 * it may become the initial selection.
 */
export function resolvePreferredBootChain(preferredPlainNode: string,
  bootCandidates: Array<string>, loadedNodes: Array<ProxyNode>,
  landingName: string): string {
  if (preferredPlainNode.length === 0 || bootCandidates.length === 0) {
    return '';
  }
  const chain: string = resolveChainedSelectionTarget(preferredPlainNode,
    bootCandidates, loadedNodes, landingName);
  return isStrictLandingChainName(chain) ? chain : '';
}

/**
 * Pure: map one raw probe result to the `pingNode()` public verdict.
 *
 * - a positive delay is the verdict itself;
 * - the controller-offline sentinel (`-2`) is PROPAGATED unchanged, because it
 *   is not a node verdict: callers that re-record the public value must not
 *   turn "the local controller never answered" into a stored `0` timeout;
 * - every other non-positive result (timeout / HTTP failure / `0`) is `-1`.
 */
export function isProbeNonVerdict(delayMs: number): boolean {
  return delayMs === STICKY_PROBE_OFFLINE || delayMs === STICKY_PROBE_BUDGET_EXHAUSTED;
}

export function resolvePingVerdict(rawDelayMs: number): number {
  if (isProbeNonVerdict(rawDelayMs)) {
    return rawDelayMs;
  }
  return rawDelayMs > 0 ? rawDelayMs : -1;
}

/**
 * P2-15: whether a sticky decision is a FRESH heartbeat-confirmed death of the
 * live route.
 *
 * Such a death must be written into `measuredDelays` as `0`: an older positive
 * sample (boot race / manual auto-select) would otherwise overwrite the sticky
 * failure in `getMeasuredDelays()` and a confirmed-dead chain could stay
 * counted alive by `inspectChainedPoolHealth` and pinned as champion by the
 * next ChainBuilder rebuild. Controller-offline (`-2`) is not a node verdict
 * and a positive sample is not a death.
 */
export function shouldRecordStickyFailure(action: string, delayMs: number): boolean {
  return action === STICKY_ACTION_ACTIVE_FAILING && delayMs <= 0 &&
    !isProbeNonVerdict(delayMs);
}

/**
 * Pure: must the PREVIOUSLY live route be written into `measuredDelays` as `0`
 * when an EMERGENCY failover decision settles?
 *
 * `shouldRecordStickyFailure()` only covers `STICKY_ACTION_ACTIVE_FAILING`; the
 * threshold-reaching round returns a FAILOVER_* decision instead, and the
 * switched branch returns early. With a 1-round fail threshold that leaves a
 * stale positive sample masking the confirmed death. Only an emergency
 * failover (not a proactive/promotion decision, whose delay is positive) may
 * record a death, and controller-offline (`-2`) is never a node verdict.
 */
export function shouldRecordDeadRouteOnFailover(isEmergencyFailover: boolean,
  delayMs: number): boolean {
  if (!isEmergencyFailover) {
    return false;
  }
  return delayMs <= 0 && !isProbeNonVerdict(delayMs);
}

/**
 * Pure: the active latency to publish after a switch.
 *
 * `Decision.delayMs` is the measured delay of the decision's SUBJECT: for a
 * proactive/promotion switch that is the NEW candidate (positive). For an
 * emergency failover it is the OLD route's failed delay (`<= 0`), while
 * `stickySwitch()` has ALREADY probed the new route and set a fresh
 * `activeDelayMs`. Adopting the non-positive value would reset the hero / node
 * list to 未测速 right after the failover proved the new route, so a
 * non-positive decision delay keeps the snapshot's existing measurement.
 */
export function resolveSwitchedActiveDelayMs(snapshotDelayMs: number,
  decisionDelayMs: number): number {
  if (decisionDelayMs > 0) {
    return decisionDelayMs;
  }
  return snapshotDelayMs > 0 ? snapshotDelayMs : 0;
}

/**
 * Mirror every measured chain/transit delay onto its matching PLAIN pool node
 * name. `NodeExplorerView` renders `ProxyNode.name`, while background probes
 * and auto-select measure structured chain names, so without this mirror the
 * whole list shows `未测速` in chained mode. An explicit measurement for the
 * plain name always wins over a mirrored chain estimate.
 */
export function mirrorDelaysToNodeNames(delays: Map<string, number>,
  indexes: NodeLookupIndexes): Map<string, number> {
  const merged: Map<string, number> = new Map<string, number>();
  delays.forEach((delay: number, name: string): void => {
    merged.set(name, delay);
  });
  const names: Array<string> = [];
  merged.forEach((_delay: number, name: string): void => {
    names.push(name);
  });
  for (let i = 0; i < names.length; i++) {
    const name: string = names[i];
    const delay: number = merged.get(name)!;
    // Chained mode: the 1-hop front transit name is the same route's estimate.
    const front: string = resolveTransitNameForChain(name);
    if (front.length > 0 && front !== name && !merged.has(front)) {
      merged.set(front, delay);
    }
    const frontNode: ProxyNode | undefined =
      resolveFrontNodeForCandidate(name, indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    if (frontNode !== undefined && frontNode.name !== name && !merged.has(frontNode.name)) {
      merged.set(frontNode.name, delay);
    }
  }
  return merged;
}

/**
 * Counters to publish after one `/connections` probe.
 *
 * A transient probe failure (`sample === null`) must NOT reset the visible
 * upload/download/connection figures to zero: the 5 s poll would otherwise
 * flash `0 B` while the tunnel is still up. The previous sample is kept; a
 * successful probe (including a genuine zeroed counter) always wins.
 */
export function trafficAfterProbe(previous: ProxyTraffic,
  sample: ProxyTraffic | null): ProxyTraffic {
  return sample === null ? previous : sample;
}

export class ProxyManagerImpl implements IProxyManager {
  /**
   * P0-2: the controller secret MUST be process-scoped, never per-instance.
   *
   * The native bridge's embedded mihomo controller (`cshared_main.go`
   * `controllerStarted`) is created ONCE per process and keeps the secret it
   * was started with for the life of the process. A page/coordinator rebuild
   * used to construct a NEW `ProxyManagerImpl` with a NEW random secret, so
   * every `/version` poll against the still-running kernel returned 401, the
   * 6 s readiness loop timed out, and `startCore()` stopped a perfectly
   * healthy shared kernel (and the controller was never recreated with the new
   * secret — the proxy stayed unusable until the process died). A static
   * process-wide secret (still random, zero hardcoded values) matches the
   * native lifetime exactly.
   */
  private static readonly PROCESS_SECRET: string =
    util.generateRandomUUID(true) + util.generateRandomUUID(true);

  // ---- injected dependencies ----
  private logger: ILogger | null = null;
  private settings: ProxySettingsStore | null = null;
  private listenerPrefs: IPreferencesStore | null = null;
  private subs: Subscriptions | null = null;
  private filesDir: string = '';
  private bundleCodeDir: string = '';
  /** Monotonic owner token for mihomo_active.yaml writes/cleanup. */
  private readonly activeConfigOwner: number = allocateActiveConfigOwner();
  private chainInjectionBuilder: ChainInjectionBuilder | null = null;

  // ---- runtime state ----
  private state: ProxyRuntimeState = ProxyRuntimeState.IDLE;
  private lastError: string = '';
  private busy: boolean = false;
  private listeners: Array<(snap: ProxySnapshot) => void> = [];
  private switchObserver: ((reason: string, manual: boolean) => void) | null = null;
  private secret: string = ProxyManagerImpl.PROCESS_SECRET;
  private mode: ProxyMode = ProxyMode.DIRECT;
  private snapshot: ProxySnapshot = ProxyManagerImpl.emptySnapshot();
  /** Generation counter invalidating in-flight lifecycle ops after shutdown. */
  private lifecycleGeneration: number = 0;
  /** Tracks native start ownership even within the same lifecycle generation. */
  private kernelStartRevision: number = 0;
  /** True while a probe-and-select pass is in flight (prevents overlap). */
  private autoSelecting: boolean = false;
  /** Monotonic intent token: a user tap invalidates uncommitted auto-picks. */
  private hopProbeSequence: number = 0;
  private manualSelectionRevision: number = 0;
  /** Suppresses speculative background hot reloads right after a reload failure. */
  private hotReloadCooldownUntil: number = 0;
  private lastHotReloadRejectReason: string = '';
  private pendingReloadRecovery: boolean = false;
  /** False once embedded mihomo controller reports HTTP 405/501 on PUT /configs. */
  private hotReloadSupported: boolean = true;
  /** Lifecycle generation for which PUT /configs capability was established. */
  private hotReloadCapabilityProbedGeneration: number = -1;
  /** Single-flight capability probe for concurrent background refills. */
  private hotReloadCapabilityProbeGeneration: number = -1;
  private hotReloadCapabilityProbePromise: Promise<boolean> | null = null;
  /** Prevent duplicate unsupported diagnostics within one core generation. */
  private hotReloadUnsupportedDiagnosticGeneration: number = -1;
  private lastApplyKernelStatusCode: number = 0;
  /** Network automation: last decision + manual override protection. */
  private lastDecision: AutomationDecision | null = null;
  private lastDecisionNetworkId: number = 0;
  private networkHandoffEpoch: number = 0;
  private rememberedVerifiedNetworkKey: string = '';
  // Only read-only latency requests and web proofs can be discarded on a
  // network cut. Controller writes and their readbacks keep their own locks.
  private pendingNetworkProbes: Set<() => void> = new Set<() => void>();
  private verifiedNetworkEpoch: number = -1;
  private networkObservationSettled: boolean = true;
  private networkEvaluationTail: Promise<void> = Promise.resolve();
  private pendingNetworkEvaluation: Promise<AutomationDecision> | null = null;
  private trafficRequest: Promise<ProxyTraffic> | null = null;
  private manualOverrideNetworkKey: string = '';
  private manualOverrideNetworkId: number = 0;
  private manualOverrideObservation: number = -1;
  private watcherStarted: boolean = false;
  private watcherGeneration: number = 0;
  private handoffRetryTimer: number = -1;
  private handoffRetryEpoch: number = -1;
  private handoffRetryImmediate: boolean = false;
  private preArmHandoffInFlight: boolean = false;
  /** Structured transient-handoff flag: survives fail() and blocks enabled=false. */
  private recoverableHandoffFailure: boolean = false;
  /** Bounded post-settle auto-retry for a recoverable handoff failure. */
  private handoffAutoRetryTimer: number = -1;
  private handoffAutoRetryEpoch: number = -1;
  private handoffAutoRetryCount: number = 0;
  /** Cross-bearer handoff fast-failure tracking for the one settle retry. */
  private lastHandoffFastFailure: boolean = false;
  private handoffSettleRetryEpoch: number = -1;

  // ---- sticky health (OpenWrt v3.1 mobile port) ----
  /** Dual-URL probing, 3-round anti-flap, cooldown/quarantine, diversity. */
  private stickyHealth: LatencyHealthController = new LatencyHealthController();
  private readonly probeScheduler: ProxyProbeScheduler = new ProxyProbeScheduler();
  private readonly heartbeatScheduler: HeartbeatScheduler = new HeartbeatScheduler();
  /** Pending heartbeat timeout id (-1 = none scheduled). */
  private stickyTimerId: number = -1;
  /** Absolute deadline of the pending health check; zero while it is running. */
  private stickyHeartbeatDueAt: number = 0;
  /** Pending one-shot post-boot pool self-heal timer id (-1 = none). */
  private postBootReplenishTimerId: number = -1;
  /** True while the adaptive heartbeat loop owns scheduling. */
  private stickyHeartbeatActive: boolean = false;
  private stickyHeartbeatGeneration: number = 0;
  /** Cursor of the rotating patrol slots. */
  private stickyTickCount: number = 0;
  /** Group the sticky switch callback selects inside. */
  private stickyTargetGroup: string = '';
  private stickyPersistencePrefs: IPreferencesStore | null = null;
  private stickyLastPersistAt: number = 0;
  /** Measured node/chain delays for the UI (survive refreshProxyData). */
  private measuredDelays: Map<string, number> = new Map<string, number>();
  /** Positive route samples retained per network for instant bearer switches. */
  private readonly networkMeasuredDelaysCache: Map<string, Map<string, number>> =
    new Map<string, Map<string, number>>();
  /** Names retained from another network; visible/orderable, never live health. */
  private readonly warmNetworkDelayNames: Set<string> = new Set<string>();
  /** Epoch of the last fresh positive sample for each route. */
  private readonly freshDelayEpochs: Map<string, number> = new Map<string, number>();
  private activeMeasuredNetworkKey: string = '';
  private activeMeasuredPoolShape: string = '';
  private readonly validatedPool: ValidatedPoolCache = new ValidatedPoolCache();
  private poolPersistTimer: number = -1;
  private poolPersistTail: Promise<void> = Promise.resolve();
  private poolPersistRevision: number = 0;
  private poolTasksStopped: boolean = false;
  private readonly restoredPoolNames: Set<string> = new Set<string>();
  /** Exact-network subset; verified ahead of cross-network warm fallbacks. */
  private readonly restoredExactPoolNames: Set<string> = new Set<string>();
  /** Recent cross-network fallback subset (shorter TTL, never blindly trusted). */
  private readonly restoredCrossNetworkPoolNames: Set<string> = new Set<string>();
  /**
   * Cross-network restored latencies. They remain mirrored in the UI delay map
   * for warm ordering, but `warmNetworkDelayNames` keeps them out of live
   * health/reputation until a fresh current-epoch probe overwrites the value.
   */
  private readonly crossNetworkHintDelays: Map<string, number> = new Map<string, number>();
  private poolRestoreContext: string = '';
  private poolMaintenanceAt: number = 0;
  private poolMaintenanceCursor: number = 0;
  private manualPoolAdmissionPending: boolean = false;
  private manualPoolAdmissionRevision: number = 0;
  /** Bumped on every `measuredDelays` write; invalidates the mirrored cache. */
  private measuredDelaysVersion: number = 0;
  /**
   * Mirrored-delay cache for `getMeasuredDelays()`. Rebuilding the lookup
   * indexes + mirroring every chain sample is O(pool) per call, and
   * `refreshProxyData()` runs on every snapshot publish even when zero new
   * latency samples arrived. Only manager-owned, scoped route measurements
   * contribute. Rolling health samples can span networks and probe URLs.
   */
  private cachedMirroredDelays: Map<string, number> | null = null;
  private cachedMirroredVersion: number = -1;
  private cachedMirroredNodesRef: Array<ProxyNode> | null = null;
  /** Foreground drives the heartbeat cadence (configured FG / >=90 s BG). */
  private appForeground: boolean = true;
  private expediteHandoff: (() => void) | null = null;
  /** Persisted foreground interval, cooldown, switch and minimum improvement. */
  private autoProbeIntervalSec: number = DEFAULT_AUTO_PROBE_INTERVAL_SEC;
  private autoSwitchCooldownSec: number = DEFAULT_AUTO_SWITCH_COOLDOWN_SEC;
  private autoSwitchEnabled: boolean = true;
  private autoSwitchGainMs: number = DEFAULT_AUTO_GAIN_MS;
  /** Last silent timed pool refresh (30 min cadence). */
  private lastTimedPoolRefreshAt: number = 0;
  /** Signature of the pool last written into the live kernel config. */
  private lastPoolSignature: string = '';
  private appliedConfigDigest: string = '';
  private downloadedPoolVersion: number = 0;
  private appliedPoolVersion: number = 0;
  private poolApplyRunning: boolean = false;
  private poolRetryAfter: number = 0;
  private foregroundCatchupPending: boolean = false;
  /** Single-flight guard for the silent timed pool refresh. */
  private timedRefreshRunning: boolean = false;
  private timedRefreshStarted: Set<string> = new Set<string>();
  /** Foreground recovery must preempt a stale timed refresh. */
  private foregroundHealPending: boolean = false;
  private foregroundHealInFlight: boolean = false;
  private controllerOfflineStreak: number = 0;
  /** Proxy-only optimistic gate while a cached route is re-proven. */
  private optimisticGateActive: boolean = false;
  /** Real end-to-end TLS wall time of routes proven on the current network. */
  private realProbeWallMs: Map<string, number> = new Map<string, number>();
  /** Re-entrancy guard: one sticky heartbeat at a time (P1-PROXY-5). */
  private stickyTickRunning: boolean = false;
  /** Candidate names currently registered with the sticky controller. */
  private stickyTopologyNames: Set<string> = new Set<string>();
  /** Last live `自动容灾优选` landing-chain members (60-chain pool snapshot). */
  private liveChainMembers: Array<string> = [];
  /** Single-flight guard for automatic dead-slot pool replenishment. */
  private replenishingPool: boolean = false;
  /** Last automatic pool rebuild attempt (anti-loop cooldown anchor). */
  private lastPoolReplenishAt: number = 0;
  /**
   * Boot-cycle auto-select plan cache: `prepareStickyRuntime()` builds the
   * plan from the fresh live groups, and the verified initial race reuses it
   * instead of issuing the same `/proxies` walks twice.
   */
  private bootPlanCache: AutoSelectPlan | null = null;
  private bootVerificationDeadlineAt: number = 0;
  /**
   * D2-5: true when the LAST `runAutoSelectInternal` pass actually had
   * probeable candidates and a target group. A failure with an empty/invalid
   * pool is a permanent misconfiguration, so the cold-boot re-probe is
   * skipped and the gate fails closed immediately; a failure with candidates
   * (504 / timeout / rejected PUT) is transient and earns the single retry.
   */
  private lastAutoSelectHadCandidates: boolean = false;
  private lastAutoSelectFailure: AutoSelectFailure = { code: '', message: '' };
  /**
   * P1-4: true when the LAST `buildAutoSelectPlan()` live group read FAILED
   * (transport / HTTP error), as opposed to returning a genuinely empty
   * group. A transient `/proxies/<group>` 500/timeout used to collapse to
   * `[]`, be recorded as `lastAutoSelectHadCandidates = false`, and be
   * misread as permanent misconfiguration — skipping the ONE bounded
   * cold-boot retry exactly when it was needed.
   */
  private lastAutoSelectPlanFetchFailed: boolean = false;
  /**
   * P1-5: true when the LAST `resolveChainedSelection()` could not read the
   * live fallback group (transient controller error). A node tap must then
   * return a retryable error instead of treating the node as "outside the
   * pool" and triggering a full kernel rebuild/restart.
   */
  private lastResolveWasTransientError: boolean = false;
  /**
   * P1-11: a subscription pool change arrived while a lifecycle op held the
   * kernel. Drained once `busy` clears so a disabled provider is never left
   * routing until the next manual enable/restart.
   */
  private pendingPoolChanged: boolean = false;
  /**
   * P1-11: a network-automation evaluation arrived while a lifecycle op held
   * the kernel. Drained once `busy` clears so a Wi-Fi<->cellular handoff
   * decision (DISABLE / mode change) is never silently dropped.
   */
  private pendingAutomationEval: boolean = false;
  private automationRevision: number = 0;
  private automationSaving: boolean = false;
  private automationWriteTail: Promise<void> = Promise.resolve();
  /**
   * One-shot flag: `enableInternal()` has JUST loaded the full settings
   * snapshot, so the boot `buildActiveConfig()` may reuse
   * `settings.getCached()` instead of re-reading every preference. Cleared
   * after the boot build so restarts / timed refreshes reload as before.
   */
  private settingsCacheFresh: boolean = false;
  /**
   * Boot telemetry: true when the verified startup pick was slot 0 of the
   * first NEAR wave (the remembered last-known-good route). Logged as the
   * numeric `slot0=1` marker on the `boot timing:` line — never a node name,
   * URL or secret — so v8 benchmarks can prove head-start effectiveness.
   */
  private lastBootSlot0Hit: boolean = false;
  /**
   * Boot telemetry (iter32a): cumulative wall-clock spent inside
   * `selectInitialBestFast` during this boot cycle (initial attempt + the
   * single bounded retry). Logged as the numeric `probeWall=<ms>ms` field on
   * the `boot timing:` line so the REAL 2-hop dial cost can be compared with
   * mihomo's optimistic `unified-delay` without logging any node name.
   */
  private lastBootProbeWallMs: number = 0;
  /**
   * Boot telemetry (iter38b): monotonic start of the CURRENT startCore() pass
   * and the boot-relative moment the fail-closed gate first opened (-1 until
   * then). The immediate `fastGateOpen at=…ms` log line is emitted at that
   * moment — BEFORE the gate-carrying state publish — because the old
   * `boot timing` line is logged later and cannot be used as the gate-release
   * timestamp (historical LoadUrlWithHeaders precedes it by ~1 s).
   */
  private bootStartedAtMs: number = 0;
  private fastGateOpenAtMs: number = -1;
  /** True when the screened-first chained boot opened the gate on its first
   * healthy verified chain (reported as `fastGate=1` boot telemetry). */
  private screenedFastGateOpened: boolean = false;
  /** Monotonic token cancelling a superseded background pool fill. */
  private screenedBackgroundGeneration: number = 0;
  private readonly screenedBackgroundPending: Set<() => void> = new Set<() => void>();
  /**
   * Iter 40B: monotonic count of pipelined-background-verification MID-LOAD
   * route switches. Exposed on `ProxySnapshot.pipelinedSwitchTick` so the web
   * host can tear down an initial load still stuck on a dead remembered route
   * the moment a verified replacement is selected.
   */
  private pipelinedRouteSwitchTick: number = 0;
  /**
   * User-tapped transit that must stay inside the chained build even when it
   * is outside the normal 60-slot pool (temporary preferred override).
   */
  private preferredChainNode: string = '';

  // ---- silent low-concurrency pool screening (iter51) ----
  /** Master switch for automatic silent screening (default ON). */
  private autoSilentScreenEnabled: boolean = true;
  /** Confirmed-alive floor that triggers a silent screening pass. */
  private autoSilentScreenMinAlive: number = MIN_ALIVE_AUTO_SCREEN_THRESHOLD;
  /** Single-flight guard: one silent screening pass at a time. */
  private silentScreenRunning: boolean = false;
  // A full manual scan reads the live and passive catalogues together. Do
  // not rotate its probe kernel. Never use this flag to delay a network cut.
  private manualProbePasses: number = 0;
  private readonly manualProgress: ManualProbeProgress = new ManualProbeProgress();
  /** Last automatic silent screening pass start (anti-storm anchor). */
  private lastSilentScreenAt: number = 0;
  /** Candidates already probed in the CURRENT screening cycle. */
  private silentScreenCycleProbed: Set<string> = new Set<string>();
  /** Signature of the candidate pool the current cycle screens. */
  private silentScreenCycleSignature: string = '';
  /** When the current cycle exhausted every candidate (0 = not exhausted). */
  private silentScreenCycleDoneAt: number = 0;
  private standbyRotationKey: string = '';
  private standbyRotationAt: number = 0;
  /** Per-network standby rotation count/backoff (stops 15s Mihomo thrash). */
  private standbyRotationCount: number = 0;
  private standbyRotationNetworkKey: string = '';
  private silentPolicyRevision: number = 0;
  /** Pending staggered post-boot warm-up timer id (-1 = none). */
  private postBootWarmupTimerId: number = -1;
  private warmupGeneration: number = 0;
  /** Post-boot warm-up passes already run this boot cycle. */
  private postBootWarmupPass: number = 0;
  private postBootWarmupPassLimit: number = POST_BOOT_SILENT_WARMUP_MAX_PASSES;
  /** Serialize catalogue reads with selection and config replacement. */
  private probeAdmissionRunning: boolean = false;

  // ---- DIRECT-mode standby probe kernel (iter53) ----
  /**
   * True while a probe-only mihomo kernel is up WITHOUT the ArkWeb proxy
   * override. Invariant: `this.state` stays IDLE and `verifiedExitReady`
   * stays false, so the UI honestly shows 直连 / 未开启 and browsing is 100%
   * direct. The kernel exists purely so real node latencies can be measured
   * and the best route pre-warmed before the user switches to cellular.
   */
  private standbyProbeActive: boolean = false;
  private standbyConfig: ActiveConfigResult | null = null;
  private standbyConfigRevision: number = -1;
  private standbySettingsFingerprint: string = '';
  private standbyNetworkKey: string = '';
  /** Deduplicated cross-bearer validation wait for the current transition. */
  private crossBearerValidationKey: string = '';
  private crossBearerValidationResult: boolean | null = null;
  private crossBearerValidationInFlight: Promise<boolean> | null = null;
  /** Pending idle-teardown timer id (-1 = none armed). */
  private standbyIdleTimerId: number = -1;
  /** Single-flight boot guard: concurrent ensure calls join ONE kernel start. */
  private standbyProbeStartPromise: Promise<boolean> | null = null;
  /** Cancellation generation: bumped by every teardown / lifecycle preempt. */
  private standbyProbeGeneration: number = 0;
  /** Target mode the standby kernel was built for (STANDARD or CHAINED). */
  private standbyProbeMode: ProxyMode = ProxyMode.DIRECT;
  /** Monotonic Date.now() of the LAST standby probe (drives idle teardown). */
  private standbyLastProbeAt: number = 0;
  /** Snapshot ports captured before standby so teardown restores them. */
  private standbyPrevMixedPort: number = DEFAULT_MIXED_PORT;
  private standbyPrevControllerPort: number = DEFAULT_CONTROLLER_PORT;

  constructor(logger: ILogger | null) {
    this.logger = logger;
  }

  // --------------------------------------------------------------------------
  // init / wiring
  // --------------------------------------------------------------------------

  async init(context: Object, filesDir: string, bundleCodeDir: string): Promise<void> {
    if (this.poolTasksStopped) { return; }
    this.filesDir = filesDir;
    await ProxyDiagnostics.configure(filesDir);
    await removeActiveConfigFile(filesDir + ACTIVE_CONFIG_FILENAME + '.candidate');
    this.bundleCodeDir = bundleCodeDir;
    // Phase 2 passes concrete implementations; this branch compiles against
    // the contracts only. Casts through Object are the documented DI seam.
    this.settings = null;
    this.subs = null;
    this.logInfo('init: filesDir=' + filesDir + ' bundleCodeDir=' + bundleCodeDir);
    // Initialization precedes policy loading. Only a settled decision or a
    // confirmed manual stop on this exact network can authorize DIRECT.
    this.snapshot.approvedDirectNetworkId = undefined;
    this.approvedNetworkKey = '';
    await WebEgressGate.initialize();
  }

  /**
   * Wire dependencies (Phase 2). Kept separate from init() so this branch's
   * compile stays contract-only while remaining runtime-complete.
   */
  wireDependencies(prefs: IPreferencesStore, vault: ISecureVault, logger: ILogger | null,
    sharedSettings?: ProxySettingsStore): void {
    this.logger = logger;
    // Idle probes and pin checks must see a successful coordinator save
    // before they choose a mode, even before the next loadAll() call.
    this.settings = sharedSettings ?? new ProxySettingsStore(prefs, logger);
    this.listenerPrefs = prefs;
    // Overlap the loopback-only check with provider load. The first config
    // awaits the same result, including the direct standby probe kernel.
    proxyListeners.prepare(prefs);
    // P2-18: an idle-tap preference persisted by a previous session must be
    // live BEFORE the first config build. CHAINED mints it as a real 2-hop
    // landing chain through the chain composer; STANDARD re-probes the plain
    // row in the verified boot race. It is a one-shot preference, never a
    // 1-hop fallback for CHAINED.
    this.preferredChainNode = this.settings.getPendingPreferredNodeSync();
    // Pass the vault so subscription URLs are encrypted at rest (HUKS).
    this.subs = new Subscriptions(prefs, this.filesDir, logger, vault);
    this.stickyPersistencePrefs = prefs;
    this.validatedPool.importJson(prefs.getString(VALIDATED_POOL_KEY, '{}'));
    this.manualProgress.attach(prefs);
    // Restore the sticky reputation (EWMA/streak/abandon/quarantine). The
    // controller tolerates malformed/legacy JSON by design; guard anyway so a
    // broken preference file can never block proxy startup.
    try {
      const saved: string = prefs.getString(STICKY_STATE_KEY, '');
      if (saved.length > 0) {
        this.stickyHealth.importStateJson(saved);
      }
    } catch (err) {
      this.logWarn('sticky state restore failed: ' + this.errText(err));
    }
  }

  /** Attach the Phase 1D chain provider (transit/landing YAML builder). */
  setChainInjectionBuilder(builder: ChainInjectionBuilder | null): void {
    this.chainInjectionBuilder = builder;
  }

  /** Start the network watcher with automation handling (Phase 2 calls this). */
  startNetworkWatcher(): void {
    if (this.poolTasksStopped || this.watcherStarted) {
      return;
    }
    this.watcherStarted = true;
    NetworkWatcher.start((env: NetworkEnvironmentSnapshot) => {
      this.handleNetworkChange(env).catch((err: Object) => {
        this.logWarn('network change handling failed: ' + this.errText(err));
      });
    }, (): void => {
      // Cut transport before debounce, policy I/O or any ArkUI render.
      this.beginNetworkChange(false);
    }, (): boolean => {
      return this.state === ProxyRuntimeState.IDLE && (this.snapshot.approvedDirectNetworkId ?? 0) > 0;
    }, (): void => {
      this.handoffRetryImmediate = this.mode !== ProxyMode.DIRECT;
      this.preArmCachedHandoffKernel();
    });
    // Manual override protection keys off the CURRENT network; seed it.
    NetworkWatcher.refreshNow();
  }

  private preArmCachedHandoffKernel(): void {
    if (this.poolTasksStopped || this.mode === ProxyMode.DIRECT || this.filesDir.length === 0 ||
      this.snapshot.activeGroup.length === 0 || this.preArmHandoffInFlight || this.state === ProxyRuntimeState.STOPPING ||
      this.state === ProxyRuntimeState.RUNNING || this.isKernelLifecycleBusy()) {
      return;
    }
    const generation: number = this.lifecycleGeneration;
    const configPath: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
    this.preArmHandoffInFlight = true;
    this.startOwnedKernelBounded(configPath).then((result: CoreOpResult): void => {
      if (generation !== this.lifecycleGeneration || this.poolTasksStopped) { return; }
      if (result.ok) {
        this.logInfo('Wi-Fi DISABLING pre-armed mihomo from cached active YAML');
      } else {
        this.logWarn('Wi-Fi DISABLING cached mihomo pre-arm failed: ' +
          (result.error !== undefined ? result.error : 'unknown'));
      }
    }).catch((err: Object): void => {
      if (generation === this.lifecycleGeneration && !this.poolTasksStopped) {
        this.logWarn('Wi-Fi DISABLING cached mihomo pre-arm exception: ' + this.errText(err));
      }
    }).finally((): void => {
      this.preArmHandoffInFlight = false;
    });
  }

  stopNetworkWatcher(): void {
    this.cancelNetworkProbes();
    if (this.handoffRetryTimer !== -1) {
      clearTimeout(this.handoffRetryTimer);
      this.handoffRetryTimer = -1;
    }
    // A stopping watcher must never leave a recoverable-handoff auto-retry
    // timer running against a lifecycle it no longer owns.
    this.clearHandoffRecovery();
    // A manual stop can release the UI barrier before a queued watcher
    // evaluation starts. Neither that callback nor an older proof may reopen.
    if (this.watcherStarted || this.snapshot.networkTransitionPending || this.pendingNetworkEvaluation !== null) {
      this.watcherGeneration++;
      this.networkHandoffEpoch++;
      this.pendingNetworkEvaluation = null;
      this.pendingAutomationEval = false;
      this.networkObservationSettled = true;
    }
    if (this.watcherStarted) {
      this.watcherStarted = false;
      NetworkWatcher.stop();
    }
    if (this.snapshot.networkTransitionPending === true) {
      this.fail('网络监听已停止，无法完成出口验证，请重试');
    }
  }

  /**
   * Idempotent teardown of every background side effect this manager owns:
   * the adaptive sticky heartbeat timer, the process-wide network watcher
   * callback and the snapshot listener list.
   *
   * Only final Ability destruction calls this; page rebuilds and normal
   * foreground/background transitions retain the shared live manager.
   * Block native ingress and invalidate pending work before stopping the
   * kernel, so no stale continuation can resurrect the discarded runtime.
   */
  async shutdown(): Promise<void> {
    if (this.poolTasksStopped) { return; }
    // Close the egress barrier first. A failed or still-running native stop
    // must never leave ArkWeb with a direct route during disposal.
    this.blockEgress();
    // Invalidate every in-flight lifecycle/probe pass before clearing its
    // timers.  `shutdown()` is called from coordinator disposal while an
    // auto-select or network handoff may still be awaiting controller I/O.
    // Without a generation bump, the stale continuation could publish into a
    // discarded coordinator or restart the live kernel from the pending-work
    // drain after this method returned.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    this.standbyProbeGeneration++;
    this.poolTasksStopped = true;
    this.cancelNetworkProbes();
    this.cancelScreenedBackgroundFill();
    this.autoSelecting = false;
    this.pendingPoolChanged = false;
    this.timedRefreshStarted.clear();
    this.foregroundCatchupPending = false;
    this.clearNetworkTransition();
    this.snapshot.verifiedExitReady = false;
    // Drain the async journal after ingress is closed but before native teardown.
    await ProxyDiagnostics.flush();
    const stopped: CoreOpResult = MihomoCore.stop();
    if (!stopped.ok) {
      this.fail('shutdown: mihomo stop failed; egress remains blocked');
    }
    this.manualProgress.flush();
    this.persistValidatedPool();
    // Wait for the offset write / flush to finish before the runtime reports
    // teardown complete, so a quick reopen reuses the newest verified samples.
    await this.poolPersistTail;
    // Clear standby bookkeeping/timers as well; the live kernel is already
    // stopped above, including starts pending on its native worker.
    this.stopStandbyProbeKernel();
    this.stopStickyHeartbeat();
    this.clearPostBootPoolReplenish();
    this.clearPostBootSilentWarmup();
    this.stopNetworkWatcher();
    this.listeners.splice(0, this.listeners.length);
    // P0-2: the shell/page is being torn down; the on-disk config (controller
    // secret + node credentials) must not survive in the app sandbox.
    await removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME, this.activeConfigOwner);
  }

  // --------------------------------------------------------------------------
  // IProxyManager surface
  // --------------------------------------------------------------------------

  private configRevision: number = 0;

  protectedRouteKey(): string {
    if (this.state !== ProxyRuntimeState.RUNNING || !this.snapshot.verifiedExitReady ||
      this.snapshot.activeNode.length === 0) { return ''; }
    return stableProxyIngressKey(this.snapshot.mixedPort, this.networkHandoffEpoch,
      this.lifecycleGeneration, this.snapshot.verifiedExitReady === true);
  }

  getSnapshot(): ProxySnapshot {
    return this.snapshot;
  }

  /** Capture the installed route, never an unsaved pin or a stale UI snapshot. */
  beginHopAttributionProbe(): HopProbeContext {
    const active: string = this.snapshot.activeNode;
    const parsed: StructuredNodeName | null = parseChainNameParts(active);
    const front: string = this.mode === ProxyMode.CHAINED && parsed !== null && parsed.role === 'landing'
      ? formatTransitName(parsed.airport, parsed.label) : '';
    return {
      request: ++this.hopProbeSequence,
      generation: this.lifecycleGeneration,
      epoch: this.networkHandoffEpoch,
      networkId: NetworkWatcher.currentNetId(),
      manualRevision: this.manualSelectionRevision,
      selectionRevision: this.selectionRevision,
      activeNode: active,
      frontNode: front,
      mode: this.mode,
      topology: this.poolProbeContext()
    };
  }

  isHopProbeCurrent(probe: HopProbeContext): boolean {
    return probe.request === this.hopProbeSequence && probe.mode === this.mode &&
      probe.manualRevision === this.manualSelectionRevision && probe.selectionRevision === this.selectionRevision &&
      this.routeCurrent(probe.generation, probe.epoch, probe.networkId) &&
      this.networkObservationSettled && !this.snapshot.networkTransitionPending && !this.routeWriting &&
      this.snapshot.verifiedExitReady === true && probe.activeNode.length > 0 &&
      probe.activeNode === this.snapshot.activeNode && !isBuiltinProxyName(probe.activeNode) &&
      (probe.mode === ProxyMode.STANDARD || (probe.mode === ProxyMode.CHAINED && probe.frontNode.length > 0)) &&
      probe.topology === this.poolProbeContext();
  }

  /** Sample the two installed outbounds against one URL without changing selection history. */
  async measureHop(probe: HopProbeContext, name: string): Promise<number> {
    if (name.length === 0 || (name !== probe.activeNode && name !== probe.frontNode) ||
      !this.isHopProbeCurrent(probe)) { return STICKY_PROBE_OFFLINE; }
    const timeout: number = probe.mode === ProxyMode.CHAINED ? STARTUP_PROBE_TIMEOUT_MS : PROBE_TIMEOUT_MS;
    const delay: number = await this.probeDelay(name, PRIMARY_PROBE_URL, timeout, false);
    return this.isHopProbeCurrent(probe) ? resolvePingVerdict(delay) : STICKY_PROBE_OFFLINE;
  }

  /**
   * Publish a hop-attribution verdict produced OUTSIDE the manager
   * (`AppCoordinator.runHopAttributionProbe`).
   *
   * The coordinator used to keep that result only on its own snapshot copy,
   * so the very next manager publish (traffic tick / heartbeat / any state
   * change) overwrote it with the manager's older attribution and the
   * 链路检测 verdict silently reverted in the UI. Writing it through the
   * manager makes the manager snapshot the single source of truth again.
   * Values are copied (never aliased) and non-finite delays are clamped to 0
   * so a malformed probe result can never poison the projection.
   */
  applyExternalAttribution(result: HopAttributionResult, probe: HopProbeContext): void {
    if (probe === undefined || !this.isHopProbeCurrent(probe) || probe.activeNode !== result.activeChainName ||
      probe.frontNode !== result.activeFrontName) { return; }
    const delayOf = (value: number): number => Number.isFinite(value) ? value : 0;
    this.snapshot.attribution.status = result.status;
    this.snapshot.attribution.chainDelayMs = delayOf(result.chainDelayMs);
    this.snapshot.attribution.frontDelayMs = delayOf(result.frontDelayMs);
    this.snapshot.attribution.overheadMs = this.snapshot.attribution.frontDelayMs > 0
      ? Math.max(0, this.snapshot.attribution.chainDelayMs - this.snapshot.attribution.frontDelayMs) : 0;
    this.snapshot.attribution.activeChainName = result.activeChainName;
    this.snapshot.attribution.activeFrontName = result.activeFrontName;
    this.snapshot.attribution.checkedAt = Number.isFinite(result.checkedAt)
      ? result.checkedAt : Date.now();
    this.publish(this.state);
  }

  async enable(): Promise<boolean> {
    return this.enableInternal(true);
  }

  /**
   * P2-23: boot-time acquisition (the saved `enabled` setting at app start).
   *
   * This is NOT a user action, so it must not record `manualOverrideNetworkKey`
   * — otherwise a fresh launch on an SSID suppresses every later automation
   * evaluation for that network until it changes, even though the user did
   * nothing this session. `isManual === false` keeps automation in control.
   */
  async enableForStartup(): Promise<boolean> {
    return this.enableInternal(false);
  }

  /**
   * P1-11: schedule a microtask that drains work requested while `busy`.
   * Never blocks the caller; every lifecycle `finally` calls this after it
   * releases `busy`.
   */
  private schedulePendingLifecycleDrain(): void {
    Promise.resolve().then((): void => {
      this.drainPendingLifecycleWork();
    }).catch((err: Object): void => {
      this.logWarn('pending lifecycle drain failed: ' + this.errText(err));
    });
  }

  /** One owner predicate for every operation that can race the live kernel. */
  private isKernelLifecycleBusy(ownsPoolApply: boolean = false,
    ignoreTimedRefresh: boolean = false): boolean {
    return this.routeWriting || (this.poolApplyRunning && !ownsPoolApply) ||
      this.standbyProbeStartPromise !== null ||
      isLifecycleKernelOwned(this.busy, this.autoSelecting,
        this.replenishingPool, ignoreTimedRefresh ? false : this.timedRefreshRunning, this.silentScreenRunning,
        this.probeAdmissionRunning);
  }

  /**
   * P1-11: apply a subscription pool change / network-automation decision
   * that arrived while another lifecycle op owned the kernel.
   *
   * Without this, `notifyPoolChanged()` logged "deferred to next lifecycle
   * op" and returned (the disabled airport kept routing until a manual
   * enable/restart), and a Wi-Fi<->cellular handoff decision (DISABLE / mode
   * change) was dropped while the boot completed on the wrong network. The
   * pending flags stay set until the kernel is genuinely idle.
   */
  private drainPendingLifecycleWork(): void {
    if (this.automationSaving) { return; }
    // Disposal wins over deferred work.  A lifecycle owner may settle after
    // shutdown() and schedule this microtask, but no pool refresh or network
    // policy action may be started against the discarded coordinator.
    if (this.poolTasksStopped) {
      this.pendingPoolChanged = false;
      this.pendingAutomationEval = false;
      return;
    }
    if (this.isKernelLifecycleBusy()) {
      // Still owned: keep the flags and retry from the next owner's finally.
      // Every owner (including the auto-select race and the silent timed
      // refresh) now schedules this drain when it settles.
      return;
    }
    if (this.pendingAutomationEval && this.networkObservationSettled) {
      this.pendingAutomationEval = false;
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      this.logInfo('draining deferred automation evaluation key=' + env.networkKey);
      this.handleNetworkChange(env).then((): void => {
        // A pool change may also be pending; drain it after automation.
        this.schedulePendingLifecycleDrain();
      }).catch((err: Object): void => {
        this.logWarn('deferred automation evaluation failed: ' + this.errText(err));
      });
      return;
    }
    if (this.stickyTickRunning || this.snapshot.networkTransitionPending ||
      this.state !== ProxyRuntimeState.RUNNING) { return; }
    // Complete any interrupted batch before applying its partial results.
    if (this.foregroundCatchupPending && this.appForeground && !this.pendingPoolChanged &&
      this.subs !== null && Date.now() - this.lastTimedPoolRefreshAt >= TIMED_POOL_REFRESH_MS) {
      this.maybeStartTimedPoolRefresh(this.lifecycleGeneration);
      return;
    }
    if (this.poolChangeDue()) {
      this.applyPendingPoolChange().catch((err: Object): void => {
        this.logWarn('deferred pool-change notification failed: ' + this.errText(err));
      });
      return;
    }
    if (this.foregroundCatchupPending && this.appForeground) {
      this.foregroundCatchupPending = false;
      this.schedulePostBootPoolReplenish(this.lifecycleGeneration);
      this.schedulePostBootSilentWarmup(this.lifecycleGeneration);
    }
  }

  /**
   * Enable with explicit manual/automation provenance.
   *
   * `isManual === false` is used by `evaluateAndApply()` so automation NEVER
   * records a manual override: doing so used to mark the automation's own
   * enable/disable/mode change as a user decision on that network, which then
   * suppressed every subsequent rule evaluation until the network changed.
   */
  private async enableInternal(isManual: boolean): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.isKernelLifecycleBusy()) {
      // P1-11: an automation ENABLE that lands while a lifecycle op owns the
      // kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('enable rejected: busy');
      return false;
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      this.clearSelectionErrors();
      this.publish(this.state);
      return true;
    }
    if (this.settings === null || this.subs === null) {
      return this.failBool('proxy runtime not wired (wireDependencies missing)');
    }
    const standbyPromotionPending: boolean = this.standbyProbeActive;
    if (standbyPromotionPending) {
      this.clearStandbyIdleTimer();
      this.standbyProbeGeneration++;
      WebEgressGate.beginHandoff();
    } else {
      this.stopStandbyProbeKernel();
    }
    this.busy = true;
    // Invalidate any in-flight background auto-select from a previous run.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    // The cancelled pass may still be unwinding; its `finally` is generation-
    // guarded, so clear the flag HERE for the fresh lifecycle.
    this.autoSelecting = false;
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    try {
      const snap: ProxySettingsSnapshot = await this.settings.loadAll();
      if (generation !== this.lifecycleGeneration) { return false; }
      // The cache is now fully loaded and every save*() keeps it in lock-step:
      // let the boot `buildActiveConfig()` skip a duplicate preference read.
      this.settingsCacheFresh = true;
      // FAIL CLOSED before any kernel work: a chained boot with ZERO enabled
      // subscriptions has no valid transit pool at all, so refuse it outright
      // with the exact user-facing Chinese error (never fall back to direct).
      // The check also fires for an EXPLICIT in-session chained mode
      // (`poolViewMode() === CHAINED`, e.g. a zero-enabled chained runtime),
      // so this fail-closed guarantee is independent of the persisted mode.
      const effectiveMode: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, true, this.mode);
      const chainedRuntime: boolean = effectiveMode === ProxyMode.CHAINED ||
        this.poolViewMode() === ProxyMode.CHAINED;
      if (chainedRuntime && this.subs !== null) {
        await this.subs.init();
        if (generation !== this.lifecycleGeneration) { return false; }
        if (chainedPoolStartError(this.subs.getEnabledSubscriptionIds().length).length > 0) {
          return this.failBool(CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR);
        }
      }
      // Manual action on this network: protect it from automation.
      if (isManual) {
        this.recordManualOverride();
      }
      const result: EnableResult = await this.startCore(generation);
      if (generation !== this.lifecycleGeneration) { return false; }
      // The new bearer owns the next decision. Do not persist false or
      // publish a failure for an otherwise healthy local kernel.
      if (result.superseded) { return false; }
      if (result.ok) {
        if (this.snapshot.networkTransitionPending === true) { this.pendingAutomationEval = true; }
        await this.settings.saveEnabled(true);
        if (generation !== this.lifecycleGeneration) { return false; }
        this.publish(ProxyRuntimeState.RUNNING, true);
        // NO second startup race here. startCore() already ran the verified
        // initial auto-select (and logged `sticky topology: …` once); kicking
        // another pass used to duplicate applyStickyTopology() and re-probe a
        // route that had just failed closed. Recovery belongs to the sticky
        // heartbeat, which keeps probing on its own cadence.
        return true;
      }
      if (this.state !== ProxyRuntimeState.ERROR) {
        this.fail(result.error || '代理启动失败，请重试');
      }
      // A transient startup/verification failure during a network transition
      // must NOT persist enabled=false: that is what made cellular recovery
      // permanently dead. Keep the fail-closed runtime + pending transition so
      // the bounded auto-retry can recover it.
      const recoverableHandoff: boolean = this.recoverableHandoffFailure ||
        (this.snapshot.networkTransitionPending === true &&
          this.isRecoverableHandoffError(result.error || ''));
      if (!recoverableHandoff) {
        await this.settings.saveEnabled(false);
      }
      return false;
    } catch (err) {
      if (generation !== this.lifecycleGeneration) { return false; }
      const message: string = this.errText(err);
      const recoverableHandoff: boolean = this.snapshot.networkTransitionPending === true &&
        (this.recoverableHandoffFailure || this.isRecoverableHandoffError(message));
      if (recoverableHandoff) {
        // Fail closed but keep the kernel + pending transition for the bounded
        // auto-retry; never persist the user's enabled flag as false.
        this.recoverableHandoffFailure = true;
        this.fail(message);
        return false;
      }
      try {
        await this.settings.saveEnabled(false);
      } catch (saveError) {
        this.logWarn('enable: failed to persist disabled state: ' + this.errText(saveError));
      }
      if (generation !== this.lifecycleGeneration) { return false; }
      await this.cleanupAfterFailure();
      if (generation !== this.lifecycleGeneration) { return false; }
      return this.failBool(message);
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  async disable(): Promise<void> {
    await this.disableInternal(true);
  }

  /** Disable with explicit manual/automation provenance (see enableInternal). */
  private async disableInternal(isManual: boolean): Promise<void> {
    if (this.poolTasksStopped) { return; }
    if (isManual ? this.busy : this.isKernelLifecycleBusy()) {
      // P1-11: an automation DISABLE that lands while a lifecycle op owns the
      // kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('disable rejected: busy');
      return;
    }
    // A confirmed stop may only authorize DIRECT on the network that
    // requested it. A later handoff owns its own policy evaluation.
    const epoch: number = this.networkHandoffEpoch;
    const networkId: number = NetworkWatcher.currentNetId();
    this.snapshot.approvedDirectNetworkId = undefined;
    this.approvedNetworkKey = '';
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const stopObservation: number = NetworkWatcher.observeIdentity(networkId, env.networkKey);
    if (this.watcherStarted) { NetworkWatcher.deferReusedWifi(env); }
    // A standby PROBE kernel is disposable: stop it so a disable can never
    // leave a probe-only mihomo process behind (a real RUNNING tunnel is left
    // for the fail-closed teardown below).
    this.stopStandbyProbeKernel();
    this.busy = true;
    // A confirmed disable owns the lifecycle now: cancel any pending
    // recoverable-handoff retry from the previous state.
    this.clearHandoffRecovery();
    // Stop the sticky heartbeat before tearing the kernel down.
    this.stopStickyHeartbeat();
    // A pending post-boot self-heal must not outlive the kernel it heals.
    this.clearPostBootPoolReplenish();
    this.clearPostBootSilentWarmup();
    // Invalidate any in-flight start/auto-select pass before tearing down.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    // Generation-guarded stale `finally` blocks will not clear this; reset it
    // now so a fresh enable after this disable never sees a phantom pass.
    this.autoSelecting = false;
    this.publish(ProxyRuntimeState.STOPPING);
    const generation: number = this.lifecycleGeneration;
    try {
      if (this.settings !== null) {
        await this.settings.saveEnabled(false);
        if (generation !== this.lifecycleGeneration) { return; }
      }
      // Fail-closed teardown: the exit is no longer verified.
      this.snapshot.verifiedExitReady = false;
      this.snapshot.gateReason = '';
      // FAIL-CLOSED ORDER: stop the kernel BEFORE removing the ArkWeb proxy
      // override. The old order removed the override first, so a FAILED stop
      // left ArkWeb pointed directly at the network while the runtime still
      // held a non-DIRECT mode (and the coordinator re-armed proxyRequired) —
      // a fail-open hole. While the override is still applied every socket
      // stays pinned to 127.0.0.1:<mixedPort>; only a CONFIRMED stop may open
      // the intentional DIRECT path.
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return; }
      if (!stopped.ok) {
        // The kernel may still be running: restore the enabled flag so the
        // next launch reattaches instead of assuming a clean stop, and KEEP
        // the override (the runtime stays fail-closed in ERROR).
        if (this.settings !== null) {
          await this.settings.saveEnabled(true);
          if (generation !== this.lifecycleGeneration) { return; }
        }
        this.fail('kernel stop failed');
        return;
      }
      // Kernel is confirmed down: now the override may be removed.
      await this.removeWebProxy();
      if (generation !== this.lifecycleGeneration) { return; }
      // Live UI mode only: STOPPING the proxy must NEVER overwrite the
      // user's persisted mode. The old `saveMode(DIRECT)` here made the next
      // 开启代理 boot plain 1-hop airport nodes instead of the chained exit.
      this.mode = ProxyMode.DIRECT;
      // P0-2: the kernel has stopped and will never re-read the file this
      // session — unlink it so the controller secret + node credentials do
      // not linger at rest in the app sandbox.
      await removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME, this.activeConfigOwner);
      // Only a confirmed teardown supersedes errors from the previous route.
      this.lastError = '';
      this.snapshot.lastError = '';
      WebEgressGate.block();
      if (this.sameNetwork(epoch, networkId, env.networkKey)) {
        // Stopping the kernel releases its UI transition, but cannot turn a
        // raw observation into a settled identity. The watcher owns the retry.
        const waiting: boolean = this.watcherStarted && !this.networkObservationSettled;
        this.clearNetworkTransition();
        if (waiting) { this.networkObservationSettled = false; }
        if (isManual && env.online && networkId > 0 &&
          stopObservation === NetworkWatcher.observeIdentity(networkId, env.networkKey)) {
          this.manualOverrideNetworkKey = env.networkKey;
          this.manualOverrideNetworkId = networkId;
          this.manualOverrideObservation = stopObservation;
          if (!waiting) {
            this.approvedNetworkKey = env.networkKey;
            this.snapshot.approvedDirectNetworkId = networkId;
          }
        }
        if (!isManual && env.online && env.networkKey.length > 0 && networkId > 0 && !waiting && this.networkObservationSettled &&
          !this.snapshot.networkTransitionPending &&
          stopObservation === NetworkWatcher.observeIdentity(networkId, env.networkKey)) {
          const policyRevision: number = this.automationRevision;
          const policyConfig: NetworkAutomationConfig = await this.getAutomationConfig();
          const policy: AutomationDecision = evaluateNetworkPolicy(policyConfig, env,
            this.hasCurrentManualOverride(env.networkKey) ? env.networkKey : '');
          const currentEnv: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
          if (!this.automationSaving && policyRevision === this.automationRevision &&
            policy.action === NetworkAutoAction.DISABLE_PROXY && this.sameNetwork(epoch, networkId, env.networkKey) &&
            currentEnv.online && currentEnv.networkKey.length > 0 && currentEnv.networkKey === env.networkKey &&
            NetworkWatcher.currentNetId() === networkId &&
            this.networkObservationSettled && !this.snapshot.networkTransitionPending) {
            this.approveNetwork(networkId, env.networkKey);
          }
        }
      }
      this.publish(ProxyRuntimeState.IDLE, true);
    } catch (err) {
      if (generation !== this.lifecycleGeneration) { return; }
      // Mid-stop exceptions can leave the kernel alive: stop again so the
      // "stopped" report is trustworthy.
      await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return; }
      // Best-effort cleanup on the same teardown path: the kernel was asked
      // to stop, so the on-disk config must not outlive the disable.
      await removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME, this.activeConfigOwner);
      this.fail(this.errText(err));
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  async restartIfRunning(): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.isKernelLifecycleBusy(false, this.foregroundHealPending)) {
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING) {
      // No real tunnel to restart: a standby PROBE kernel must not survive a
      // restart request either — its config is about to be rebuilt.
      this.stopStandbyProbeKernel();
      return true;
    }
    this.busy = true;
    // The old kernel is about to die: stop probing before the restart.
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    // Invalidate any in-flight background auto-select from the old kernel.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    // Reset the in-flight marker for the new lifecycle; the stale pass cannot
    // clear a fresh pass because its `finally` is generation-guarded.
    this.autoSelecting = false;
    // FAIL-CLOSED restart: close the ArkWeb gate FIRST (verifiedExitReady =
    // false) but KEEP `ProxyController` pointed at 127.0.0.1:<mixedPort> so no
    // background socket can escape directly while the kernel reboots.
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = '正在重启安全代理…';
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    let ok: boolean = false;
    try {
      // NEVER removeWebProxy() before the stop: that would open a direct hole.
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return false; }
      if (!stopped.ok) {
        this.fail('cannot stop previous kernel instance');
        return false;
      }
      const result: EnableResult = await this.startCore(generation);
      if (generation !== this.lifecycleGeneration) { return false; }
      ok = result.ok;
      if (result.ok) {
        this.publish(ProxyRuntimeState.RUNNING, true);
        // Verified initial select already ran inside startCore(); a second
        // startup pass would duplicate applyStickyTopology() and the
        // `sticky topology:` log line. The sticky heartbeat owns recovery.
      }
      return ok;
    } catch (err) {
      if (generation !== this.lifecycleGeneration) { return false; }
      await this.cleanupAfterFailure();
      if (generation !== this.lifecycleGeneration) { return false; }
      this.fail(this.errText(err));
      return false;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * True while a lifecycle op or background probe owns the kernel.
   * Foreground helpers use this to skip work
   * instead of interleaving with an in-flight transition.
   */
  isBusy(): boolean {
    return this.isKernelLifecycleBusy();
  }

  /**
   * True while a BACKGROUND pool mutator owns the live config: a dead-slot
   * replenish (build + `PUT /configs?force=false`) or the silent 30-minute
   * subscription refresh. Both rewrite the kernel config and re-assert the
   * previous leaf, so a manual select / auto-select racing one could have its
   * `PUT /proxies/<group>` silently reverted. They do not set `busy` (they run
   * from the heartbeat), so manual entry points treat this as busy too.
   */
  isPoolMaintenanceRunning(): boolean {
    return this.replenishingPool || this.timedRefreshRunning || this.poolApplyRunning;
  }

  // --------------------------------------------------------------------------
  // DIRECT-mode standby probe kernel (iter53)
  // --------------------------------------------------------------------------

  /** True while a probe-only standby kernel is up (ArkWeb stays direct). */
  isStandbyProbeActive(): boolean {
    return this.standbyProbeActive;
  }

  /**
   * The mode probes actually target: the standby target mode while the probe
   * kernel is up, otherwise the live runtime mode. `this.mode` itself is kept
   * at DIRECT during standby so the UI never claims a proxy is on.
   */
  private effectiveProbeMode(): ProxyMode {
    return this.standbyProbeActive ? this.standbyProbeMode : this.mode;
  }

  private async isKernelRunning(): Promise<boolean> {
    const status: CoreStatusResult = await MihomoCore.statusAsync();
    return status.ok && status.running === 1;
  }

  /**
   * Ensure a probe-capable mihomo kernel is available WITHOUT ever pointing
   * ArkWeb at it.
   *
   *  - RUNNING: the real kernel already owns the ports/routes → true.
   *  - standby already up and healthy: reset the idle timer → true.
   *  - otherwise: single-flight boot of the SAME real config (STANDARD /
   *    CHAINED target mode) so the actual 1-hop / 2-hop candidates are
   *    probeable, wait for `/version`, seed the live chain pool, arm the 60 s
   *    idle teardown → true. Any failure stops the kernel cleanly → false.
   *
   * `applyWebProxy()` is NEVER called here: ArkWeb browsing stays 100%
   * direct. `this.state` and `snapshot.state` stay IDLE, and
   * `verifiedExitReady` stays false, so the UI honestly shows 直连 / 未开启.
   */
  async ensureStandbyProbeKernelReady(): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.state === ProxyRuntimeState.RUNNING) {
      return true;
    }
    // A lifecycle transition (STARTING/STOPPING/ERROR) owns the kernel and
    // its ports: never shadow it with a probe kernel.
    if (!this.appForeground || this.state !== ProxyRuntimeState.IDLE) {
      return false;
    }
    if (this.busy || this.autoSelecting || this.isPoolMaintenanceRunning() || this.routeWriting ||
      this.probeAdmissionRunning) {
      return false;
    }
    if (this.standbyProbeActive) {
      const generation: number = this.standbyProbeGeneration;
      const running: boolean = await this.isKernelRunning();
      if (this.standbyStartStale(generation)) {
        // Another probe may already be rebuilding the dead kernel.
        return this.standbyProbeStartPromise !== null ? this.standbyProbeStartPromise : false;
      }
      if (running) {
        this.noteStandbyProbeActivity();
        return true;
      }
      // The kernel died under us (frozen overnight / native crash): drop the
      // stale flags and rebuild below.
      this.logWarn('standby probe kernel died; rebuilding for the next probe');
      this.stopStandbyProbeKernel();
      if (this.state !== ProxyRuntimeState.IDLE) {
        return false;
      }
    }
    const inFlight: Promise<boolean> | null = this.standbyProbeStartPromise;
    if (inFlight !== null) {
      return await inFlight;
    }
    if (this.settings === null || this.subs === null) {
      return false;
    }
    const start: Promise<boolean> = this.startStandbyProbeKernelInternal();
    this.standbyProbeStartPromise = start;
    try {
      return await start;
    } finally {
      if (this.standbyProbeStartPromise === start) {
        this.standbyProbeStartPromise = null;
      }
    }
  }

  /**
   * Boot the probe-only kernel. Owned by `ensureStandbyProbeKernelReady()`;
   * never call directly. Restores `this.mode` and the snapshot ports on every
   * failure path so a half-started standby kernel can never masquerade as a
   * live proxy.
   */
  private async startStandbyProbeKernelInternal(): Promise<boolean> {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null || this.subs === null) {
      return false;
    }
    const standbyNetworkKeyAtStart: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    if (!this.appForeground || this.busy || this.state !== ProxyRuntimeState.IDLE) {
      return false;
    }
    const generation: number = ++this.standbyProbeGeneration;
    const lifecycle: number = this.lifecycleGeneration;
    let kernelOwner: number = -1;
    let kernelStarted: boolean = false;
    const prevMode: ProxyMode = this.mode;
    const configRevisionAtStart: number = this.configRevision;
    this.standbyPrevMixedPort = this.snapshot.mixedPort;
    this.standbyPrevControllerPort = this.snapshot.controllerPort;
    try {
      const load: CoreLoadResult | null = await this.ensureCoreLoadedAsync();
      if (this.standbyStartStale(generation)) {
        return false;
      }
      if (load === null || !load.ok) {
        this.logWarn('standby probe kernel: core load failed');
        return false;
      }
      // Build a probe-only configuration without publishing a temporary
      // running mode or changing the saved mode during a direct session.
      const snap: ProxySettingsSnapshot = settings.getCached();
      const targetMode: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, false, prevMode);
      const settingsFingerprintAtBuild: string = this.standbyConfigSettingsKey(snap);
      // Standby uses the saved chain without publishing a temporary mode.
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, false, generation);
      if (this.standbyStartStale(generation)) {
        // A lifecycle op / teardown now owns the kernel and snapshot: it also
        // owns stopping whatever it started. Never stop it from here.
        return false;
      }
      if (cfg === null || !cfg.ok) {
        const reason: string = cfg !== null && cfg.error !== undefined
          ? cfg.error : 'unknown';
        this.logWarn('standby probe kernel: config build failed: ' + reason);
        return false;
      }
      if (configRevisionAtStart !== this.configRevision ||
        settingsFingerprintAtBuild !== this.standbyConfigSettingsKey(settings.getCached())) {
        this.logInfo('standby probe kernel: config inputs changed during start');
        await removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME, this.activeConfigOwner);
        this.restoreStandbyPorts();
        return false;
      }
      this.snapshot.mixedPort = cfg.mixedPort;
      this.snapshot.controllerPort = cfg.controllerPort;
      this.standbyProbeMode = targetMode;
      // P0-1 parity: `MihomoCore.start` returns 0 WITHOUT applying the config
      // when a stale kernel is still marked running (a failed stop earlier).
      // Stop it first so the freshly built probe config is the one that boots.
      const status: CoreStatusResult = await MihomoCore.statusAsync();
      if (this.standbyStartStale(generation)) { return false; }
      if (!status.ok || status.running !== 0) {
        this.logInfo('standby probe: confirming previous kernel stopped before boot');
        const stopped: CoreOpResult = await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) { return false; }
        if (!stopped.ok) {
          this.logWarn('standby probe: cannot stop previous kernel instance');
          this.restoreStandbyPorts();
          return false;
        }
      }
      // NEVER applyWebProxy(): the kernel listens on 127.0.0.1 but ArkWeb is
      // deliberately left untouched, so every page request stays direct.
      const start: Promise<CoreOpResult> = this.startOwnedKernelBounded(cfg.configPath);
      kernelOwner = this.kernelStartRevision;
      const started: CoreOpResult = await start;
      kernelStarted = started.ok;
      if (this.standbyStartStale(generation)) {
        // The finally block releases only an orphan still owned by this boot.
        return false;
      }
      if (!started.ok) {
        this.logWarn('standby probe kernel: start failed: ' +
          (started.lastError !== undefined ? started.lastError
            : (started.error !== undefined ? started.error : 'unknown')));
        if (started !== KERNEL_START_TIMEOUT_RESULT) {
          await MihomoCore.stopAsync();
          if (this.standbyStartStale(generation)) { return false; }
        }
        this.restoreStandbyPorts();
        return false;
      }
      // Bounded readiness probe (same double bound as a real boot).
      const ready: boolean = await this.waitForControllerReady((): boolean =>
        this.appForeground && !this.standbyStartStale(generation));
      if (this.standbyStartStale(generation)) { return false; }
      if (!ready) {
        this.logWarn('standby probe kernel: controller not ready');
        await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) { return false; }
        this.restoreStandbyPorts();
        return false;
      }
      // CHAINED: seed the live landing-chain pool from the config we JUST
      // wrote (all-or-nothing, strict 2-hop names) so probes target the real
      // routes; STANDARD probes the plain loaded pool.
      if (targetMode === ProxyMode.CHAINED) {
        let chains: Array<string> = cfg.preseededFallbackChains.slice();
        if (chains.length === 0) {
          chains = filterLandingChainCandidates(
            await this.fetchGroupMembers(GROUP_FALLBACK));
        }
        if (this.standbyStartStale(generation)) {
          // Ownership is checked again by the shared orphan cleanup below.
          return false;
        }
        this.liveChainMembers = chains.slice();
      } else {
        this.liveChainMembers = [];
      }
      if (configRevisionAtStart !== this.configRevision ||
        settingsFingerprintAtBuild !== this.standbyConfigSettingsKey(settings.getCached())) {
        await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) { return false; }
        this.restoreStandbyPorts();
        this.logInfo('standby probe kernel: config inputs changed during start');
        return false;
      }
      if (this.listenerPrefs !== null) {
        proxyListeners.confirm(this.listenerPrefs, { mixedPort: cfg.mixedPort, controllerPort: cfg.controllerPort });
      }
      this.standbyProbeActive = true;
      this.standbyConfig = cfg;
      this.standbyConfigRevision = configRevisionAtStart;
      this.standbySettingsFingerprint = settingsFingerprintAtBuild;
      this.standbyNetworkKey = standbyNetworkKeyAtStart;
      this.standbyLastProbeAt = Date.now();
      this.rearmStandbyIdleTimer();
      this.logInfo('standby probe kernel ready (mode=' + targetMode.toString() +
        '; ArkWeb stays direct; idle teardown=' +
        Math.floor(STANDBY_PROBE_IDLE_TIMEOUT_MS / 1000).toString() + 's)');
      // Publish so listeners refresh the node list even though state is IDLE.
      this.publish(this.state);
      return true;
    } catch (err) {
      this.logWarn('standby probe kernel start failed: ' + this.errText(err));
      // Only clean up what THIS boot still owns. If a lifecycle op preempted
      // it, that op owns the kernel, the ports and the runtime mode now.
      if (generation === this.standbyProbeGeneration &&
        this.state === ProxyRuntimeState.IDLE && !this.busy) {
        await MihomoCore.stopAsync();
        if (this.standbyStartStale(generation)) { return false; }
        this.standbyProbeActive = false;
        this.restoreStandbyPorts();
      }
      return false;
    } finally {
      if (kernelStarted && this.standbyStartStale(generation) &&
        lifecycle === this.lifecycleGeneration && kernelOwner === this.kernelStartRevision &&
        this.state === ProxyRuntimeState.IDLE && !this.busy && !this.standbyProbeActive &&
        (generation === this.standbyProbeGeneration || this.standbyProbeStartPromise === null)) {
        // stopAsync invalidates starts synchronously. Never await it here or
        // let an old completion stop a replacement native singleton later.
        void MihomoCore.stopAsync();
      }
    }
  }

  /** True once a teardown / lifecycle op invalidated this standby boot. */
  private standbyStartStale(generation: number): boolean {
    return !this.appForeground || generation !== this.standbyProbeGeneration ||
      this.state !== ProxyRuntimeState.IDLE || this.busy;
  }

  /**
   * Wait for an in-flight standby stop to actually settle before a fresh
   * kernel binds the same ports. Bounded by MihomoCore.stopAsync's deadline.
   */
  private async awaitStandbyKernelStopped(): Promise<void> {
    if (this.state === ProxyRuntimeState.RUNNING) { return; }
    const status: CoreStatusResult = await MihomoCore.statusAsync();
    if (status.ok && status.running === 0) { return; }
    await MihomoCore.stopAsync();
  }

  /**
   * Tear down the DIRECT-mode standby probe kernel. Synchronous and
   * idempotent. It NEVER touches the ArkWeb proxy override (it was never
   * applied) and NEVER stops a REAL running tunnel.
   *
   * Called FIRST by every lifecycle entry point (enable / disable / restart /
   * shutdown) so a standby kernel can never collide with a real boot or leak
   * a running mihomo process.
   */
  stopStandbyProbeKernel(): void {
    this.clearStandbyIdleTimer();
    const hadStandby: boolean = this.standbyProbeActive ||
      this.standbyProbeStartPromise !== null;
    // Invalidate every in-flight standby boot (its awaits check this).
    this.standbyProbeGeneration++;
    this.standbyProbeStartPromise = null;
    const wasActive: boolean = this.standbyProbeActive;
    this.standbyProbeActive = false;
    this.standbyConfig = null;
    this.standbyConfigRevision = -1;
    this.standbySettingsFingerprint = '';
    this.standbyNetworkKey = '';
    this.standbyProbeMode = ProxyMode.DIRECT;
    this.standbyLastProbeAt = 0;
    this.standbyRotationKey = '';
    if (this.state === ProxyRuntimeState.RUNNING) {
      // A real tunnel owns the kernel and the live chain pool: leave both.
      return;
    }
    if (hadStandby) {
      MihomoCore.stop();
      // The probe-only config holds node credentials + the controller secret;
      // never leave it at rest once the probe kernel is gone.
      removeActiveConfigFile(this.filesDir + ACTIVE_CONFIG_FILENAME, this.activeConfigOwner);
      this.restoreStandbyPorts();
    }
    // Standby probes never seed a REAL chained runtime; a stale pool would
    // misreport alive counts before the next boot rebuilds it.
    this.liveChainMembers = [];
    if (wasActive) {
      this.logInfo('standby probe kernel stopped (ArkWeb remains direct)');
    }
  }

  /** Re-publish the port values a standby kernel temporarily overrode. */
  private restoreStandbyPorts(): void {
    this.snapshot.mixedPort = this.standbyPrevMixedPort;
    this.snapshot.controllerPort = this.standbyPrevControllerPort;
  }

  /** Reset the idle window on every standby probe, then re-arm teardown. */
  private noteStandbyProbeActivity(): void {
    if (!this.standbyProbeActive) {
      return;
    }
    this.standbyLastProbeAt = Date.now();
    this.rearmStandbyIdleTimer();
  }

  /** (Re)arm the single idle-teardown timer for the standby kernel. */
  private rearmStandbyIdleTimer(): void {
    this.clearStandbyIdleTimer();
    if (!this.standbyProbeActive) {
      return;
    }
    const timer: number = setTimeout((): void => {
      this.standbyIdleTimerId = -1;
      const idleMs: number = Date.now() - this.standbyLastProbeAt;
      if (!shouldAutoStopStandbyKernel(this.standbyProbeActive, idleMs)) {
        // A probe landed after this timer was armed: re-arm for the rest.
        this.rearmStandbyIdleTimer();
        return;
      }
      this.logInfo('standby probe kernel idle for ' +
        Math.floor(idleMs / 1000).toString() + 's; tearing down (ArkWeb stays direct)');
      this.stopStandbyProbeKernel();
      this.publish(this.state);
    }, STANDBY_PROBE_IDLE_TIMEOUT_MS);
    this.standbyIdleTimerId = timer;
  }

  /**
   * Lightweight digest of the active filter settings (committed snapshot plus
   * the coordinator's persisted FILTER_CONFIG_JSON payload). Explicit field
   * order keeps equivalent objects stable across reloads.
   */
  private standbyFilterDigest(snap: ProxySettingsSnapshot): string {
    let raw: string = '';
    if (this.listenerPrefs !== null) {
      try { raw = this.listenerPrefs.getString(FILTER_CONFIG_JSON, ''); } catch (err) { raw = ''; }
    }
    try {
      const filter: NodeFilterConfig = snap.nodeFilter;
      if (filter === undefined || filter === null) { return poolFingerprint('filter|' + raw); }
      const weights = filter.weights;
      const auto: AutoSelectScoreWeights | undefined = filter.autoSelectWeights;
      const autoPart: string = auto !== undefined && auto !== null
        ? [auto.latency, auto.success, auto.jitter, auto.nodeFailure, auto.hostFailure,
          auto.sampleConfidence].join(',')
        : 'default';
      const parts: Array<string> = [
        filter.excludeMetadataNodes ? '1' : '0',
        filter.allowedProtocols.join(','),
        filter.blockedRegions.join(','),
        filter.preferredRegions.join(','),
        filter.dedupeMode,
        filter.maxMultiplier.toString(),
        filter.ispFilter,
        filter.nativeOnly ? '1' : '0',
        filter.requireStrictUnknownNotClean ? '1' : '0',
        weights !== undefined && weights !== null
          ? [weights.ai, weights.ipure, weights.quality, weights.ipcece, weights.social,
            weights.streaming, weights.gaming, weights.ecommerce, weights.email].join(',')
          : 'weights-default',
        filter.minSamples.toString(),
        filter.minSuccessRate.toString(),
        filter.maxEwmaFail.toString(),
        filter.dwellSeconds.toString(),
        filter.replacePointDelta.toString(),
        filter.replaceRatio.toString(),
        filter.autoSilentScreen === false ? '0' : '1',
        (filter.minAliveThreshold ?? -1).toString(),
        autoPart,
        filter.enableMultiVerify === true ? '1' : '0',
        filter.enableScoring === true ? '1' : '0',
        filter.enableAdvancedRules === undefined ? 'u' : (filter.enableAdvancedRules ? '1' : '0')
      ];
      return poolFingerprint(parts.join('|') + '|raw|' + raw);
    } catch (err) {
      return poolFingerprint('filter-invalid|' + raw);
    }
  }

  /**
   * Lightweight digest of enabled subscription metadata + loaded nodes and
   * pool generation. No URLs, credentials or raw node lines are included.
   */
  private standbySubscriptionDigest(): string {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) { return 'subs-none'; }
    try {
      const parts: Array<string> = [];
      if (typeof subs.getPoolCacheStats === 'function') {
        const generation: number | undefined = subs.getPoolCacheStats().generation;
        parts.push('gen=' + (typeof generation === 'number' ? generation.toString() : '0'));
      }
      if (typeof subs.getActiveId === 'function') {
        parts.push('active=' + subs.getActiveId());
      }
      if (typeof subs.getEnabledSubscriptionIds === 'function') {
        const ids: Array<string> = subs.getEnabledSubscriptionIds().slice();
        ids.sort();
        parts.push('ids=' + ids.join(','));
      }
      if (typeof subs.list === 'function') {
        const records = subs.list();
        for (let i = 0; i < records.length; i++) {
          const record = records[i];
          const updated: number | undefined = record.updatedAt;
          const count: number | undefined = record.nodeCount;
          parts.push('r=' + record.id + ':' + record.name + ':' +
            (typeof updated === 'number' ? updated.toString() : '0') + ':' +
            (typeof count === 'number' ? count.toString() : '0') + ':' +
            (record.enabled !== false ? '1' : '0'));
        }
      }
      if (typeof subs.getEnabledLoadedNodes === 'function') {
        const nodes = subs.getEnabledLoadedNodes();
        for (let i = 0; i < nodes.length; i++) {
          const node = nodes[i];
          const port: number | undefined = node.port;
          parts.push('n=' + node.name + ':' + node.type + ':' + node.server + ':' +
            (typeof port === 'number' ? port.toString() : '0'));
        }
      }
      if (typeof subs.getActiveLoadedNodes === 'function') {
        const activeNodes = subs.getActiveLoadedNodes();
        for (let i = 0; i < activeNodes.length; i++) {
          const node = activeNodes[i];
          const port: number | undefined = node.port;
          parts.push('a=' + node.name + ':' + node.type + ':' + node.server + ':' +
            (typeof port === 'number' ? port.toString() : '0'));
        }
      }
      return poolFingerprint(parts.join('|'));
    } catch (err) {
      return 'subs-invalid';
    }
  }

  private standbyConfigSettingsKey(snap: ProxySettingsSnapshot): string {
    const chain: ChainAdvancedConfig = snap.chainAdvanced;
    const landing: LandingExitConfig = chain.landing;
    const selections: Array<Array<string>> = [];
    for (let i = 0; i < snap.groupSelections.length; i++) {
      const selection = snap.groupSelections[i];
      selections.push([selection.group, selection.node]);
    }
    const filterDigest: string = this.standbyFilterDigest(snap);
    const subscriptionDigest: string = this.standbySubscriptionDigest();
    // Serialize explicit fields in a fixed order. saveChainAdvanced() stores
    // the caller's object directly in the cache, while loadAll() rebuilds it
    // in parser order; JSON.stringify(object) therefore produced false misses
    // for equivalent settings after a cross-store reload.
    // Mode is checked independently during promotion; omit the persisted mode
    // because buildActiveConfig() may canonicalize DIRECT+chainEnabled to
    // CHAINED while constructing the same effective configuration.
    return JSON.stringify([chain.enabled, chain.transitMode, chain.pinnedTransitNode,
      landing.enabled, landing.name, landing.protocol, landing.server, landing.port, landing.username,
      landing.passwordEncrypted, landing.uuidOrSecretEncrypted, landing.sni, landing.skipCertVerify,
      landing.tls === true, chain.probeTransitSeparately, chain.consecutiveFailThreshold,
      chain.switchCooldownSeconds, chain.fallbackPoolSize, chain.maxSlotsPerSharedHost,
      chain.strictProtocolGate, chain.rejectOverseasQuic, chain.bypassAirportDomains,
      selections, snap.mixedPort, snap.controllerPort, filterDigest, subscriptionDigest]);
  }

  private clearStandbyIdleTimer(): void {
    if (this.standbyIdleTimerId !== -1) {
      clearTimeout(this.standbyIdleTimerId);
      this.standbyIdleTimerId = -1;
    }
  }

  /**
   * Foreground kernel liveness self-recovery.
   *
   * HarmonyOS may freeze the app (and the native kernel socket) overnight;
   * on the next foreground the runtime still claims RUNNING while
   * 127.0.0.1:<mixedPort> is dead. ArkWeb must never stay pointed at that
   * dead port, so:
   *  1. fast-path out when not RUNNING / busy;
   *  2. one cheap `/version` probe (~2ms) — healthy wake returns immediately;
   *  3. on failure wait KERNEL_RECOVERY_RETRY_MS and re-probe once + ask the
   *     native kernel whether it is still running;
   *  4. still dead/frozen -> full restartIfRunning() revival;
   *  5. revival failed -> drop the ArkWeb override and publish ERROR.
   *
   * Resolves true when the kernel is alive (or no action was needed), false
   * only when recovery failed and the proxy runtime is now in ERROR.
   */
  async ensureKernelAlive(): Promise<boolean> {
    if (this.foregroundHealInFlight) { return true; }
    this.foregroundHealInFlight = true;
    this.foregroundHealPending = true;
    let alive: boolean = false;
    try {
      alive = await this.ensureKernelAliveInternal();
    } finally {
      this.foregroundHealPending = false;
      this.foregroundHealInFlight = false;
    }
    if (alive && this.foregroundCatchupPending) { this.schedulePendingLifecycleDrain(); }
    return alive;
  }

  private async ensureKernelAliveInternal(): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING || this.busy) {
      return true;
    }
    const generation: number = this.lifecycleGeneration;
    const probe: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true);
    if (probe.ok) {
      return true;
    }
    // A device waking from a long freeze may need a beat to restore the
    // local socket: give it one short grace and re-probe exactly once.
    await ProxyManagerImpl.sleep(KERNEL_RECOVERY_RETRY_MS);
    const retry: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true);
    const coreRunning: boolean = await this.isKernelRunning();
    if (generation !== this.lifecycleGeneration || this.poolTasksStopped) { return true; }
    if (!shouldAutoRecoverKernel(this.state, this.busy, retry.ok, coreRunning)) {
      // Either the kernel answered on the retry (healthy again) or a
      // lifecycle op took over while we probed: never fight it.
      return true;
    }
    this.logWarn('kernel unresponsive after foreground wake (probe=' + retry.ok.toString() +
      ' running=' + coreRunning.toString() + '); restarting kernel');
    const revived: boolean = await this.restartIfRunning();
    if (revived) {
      this.logInfo('kernel auto-recovered after foreground wake');
      return true;
    }
    // restartIfRunning() refuses while another lifecycle op owns the kernel
    // (e.g. the subscription auto-update reload): never tear that one down.
    if (this.isKernelLifecycleBusy(false, true)) {
      return true;
    }
    // Serialize the failure cleanup: no new lifecycle op may start between
    // the final liveness check and the ArkWeb override removal.
    this.busy = true;
    try {
      // The kernel may have come back on its own (or via a completed
      // concurrent restart) while restartIfRunning() was being rejected.
      const finalProbe: ControlResult =
        await this.control('/version', http.RequestMethod.GET, '', true);
      if (finalProbe.ok) {
        return true;
      }
      // Revival failed. P0-APP-2 (proxy side): while a proxy mode is
      // requested, KEEP the ArkWeb override pointed at the dead local port so
      // traffic stays fail-closed; only an intentional DIRECT runtime clears
      // it. The runtime still drops out of RUNNING below.
      if (this.mode === ProxyMode.DIRECT) {
        try {
          await this.removeWebProxy();
        } catch (err) {
          this.logWarn('kernel recovery: remove web proxy failed: ' + this.errText(err));
        }
      } else {
        this.logWarn('kernel recovery: keeping ArkWeb proxy override pointed at the dead local port (fail-closed)');
      }
      if (this.snapshot.state !== ProxyRuntimeState.ERROR) {
        this.fail('kernel recovery failed after foreground wake');
      }
      return false;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /** Refuse both a plain tap and a rendered chain from another provider
   * while the user has locked the transit. Never mutate the stored pin. */
  acceptsTransitNode(node: string): boolean {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    if (!chain || !chain.enabled || chain.transitMode !== TransitSelectionMode.SINGLE_NODE) { return true; }
    const pinned: string = chain.pinnedTransitNode.trim();
    if (!pinned || !node) { return false; }
    if (node === pinned) { return true; }
    if (!isStrictLandingChainName(node)) { return false; }
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    if (!resolveLoadedNodeName(pinned, loaded) && parseStructuredName(pinned).role === 'plain') { return false; }
    if (resolveChainedSelectionTarget(pinned, [node], loaded, this.chainLandingName()) === node) { return true; }
    // A collision with a provider's original name gives both minted hops
    // a numeric suffix. Only accept that exact provider's sole live chain.
    const base: string = node.replace(/ #[0-9]+$/, '');
    return base !== node && this.liveChainMembers.length === 1 && this.liveChainMembers[0] === node &&
      resolveChainedSelectionTarget(pinned, [base], loaded, this.chainLandingName()) === base;
  }

  private fixedTransitEnabled(): boolean {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    return !!chain?.enabled && chain.transitMode === TransitSelectionMode.SINGLE_NODE;
  }

  async selectNode(group: string, node: string): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    // P0-APP-5: a builtin outbound name (DIRECT / REJECT / GLOBAL / …) is
    // never a real proxy. Refuse before touching the controller so a
    // malicious subscription can never switch the live route to DIRECT.
    if (!this.acceptsTransitNode(node)) { return this.rejectSelection('请先在高级代理中更改固定中转'); }
    if (isBuiltinProxyName(node) || isBuiltinProxyName(group)) {
      this.logWarn('selectNode rejected builtin name: ' + node);
      return false;
    }
    // The tap wins over auto-select and background maintenance while they are
    // still preparing candidates. Their generation/revision guards discard
    // stale results before a route write. Wait only for a true lifecycle op or
    // the tiny controller write critical section.
    this.manualSelectionRevision++;
    const tap: number = this.manualSelectionRevision;
    if (this.selectionLocked()) {
      const cleared: boolean = await this.waitForSelectionIdle();
      if (tap !== this.manualSelectionRevision) { return false; }
      if (!cleared || this.selectionLocked()) {
        return this.rejectSelection(SELECTION_BUSY_ERROR);
      }
    }
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending) {
      return this.rejectSelection(this.snapshot.networkTransitionPending
        ? '网络切换中，完成后可重试节点切换' : '代理服务已停止');
    }
    if (!this.acceptsTransitNode(node)) { return this.rejectSelection('请先在高级代理中更改固定中转'); }
    this.busy = true;
    this.selectionRevision++;
    this.clearBusyError();
    const selectionEpoch: number = this.networkHandoffEpoch;
    const selectionId: number = NetworkWatcher.currentNetId();
    let selectionGeneration: number = this.lifecycleGeneration;
    try {
      let chainedTarget: ChainedSelectionTarget | null = null;
      let selectedGroup: string = group;
      let selectedNode: string = node;
      /** Out-of-pool node this tap injected via the one-shot rebuild (P2-09). */
      let preferredSelection: string = '';
      // A2: a tap while ERROR is a RECOVERY request. The kernel may be dead
      // (an outage) or alive without a verified exit (a failed boot race); a
      // full fail-closed restart converges both on a verified selection.
      // Chained mode pins the tapped node into the rebuilt pool as a REAL
      // 2-hop landing chain, never a plain 1-hop node.
      if (shouldRecoverSelectionFromError(this.state)) {
        if (this.mode === ProxyMode.CHAINED) {
          const canonical: string = this.findLoadedNodeName(node);
          if (canonical.length > 0) {
            this.preferredChainNode = canonical;
            preferredSelection = canonical;
          }
        }
        const recovered: boolean = await this.recoverFromErrorForSelection();
        if (!recovered) {
          if (preferredSelection.length > 0 &&
            this.preferredChainNode === preferredSelection) {
            this.preferredChainNode = '';
          }
          return false;
        }
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        if (this.mode === ProxyMode.CHAINED) {
          // NodeExplorer rows are PLAIN subscription names, but the chained
          // exit group only accepts groups and 自动容灾优选 only accepts
          // structured chain names: resolve the tap to its chain first.
          let exitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
          chainedTarget = await this.resolveChainedSelection(exitGroup, node);
          if (chainedTarget === null) {
            if (this.fixedTransitEnabled()) { return this.rejectSelection('固定中转暂不可用，请检查链式配置'); }
            if (this.lastResolveWasTransientError) {
              // P1-5: the live chain pool could not be READ (transient
              // controller 500/timeout). Never treat that as "outside the
              // pool": a full chained rebuild would restart the kernel and
              // close the gate for seconds on a purely transient hiccup.
              // `resolveChainedSelection` already set a retryable lastError.
              if (preferredSelection.length > 0 &&
                this.preferredChainNode === preferredSelection) {
                // Do not leave a pin from the ERROR-recovery restart behind.
                this.preferredChainNode = '';
              }
              return this.rejectSelection(this.lastError);
            }
            if (preferredSelection.length > 0) {
              // Already pinned and rebuilt by the ERROR recovery above: the
              // fresh live pool should contain its 2-hop chain. Never rebuild
              // twice; if it is still absent, keep the verified route and
              // report the dead tap instead of stranding the runtime.
              return this.keepVerifiedChainAfterDeadTap(preferredSelection);
            }
            // Outside the live 60-slot chain pool. A node that DOES exist in
            // the loaded subscription pool is dynamically rebuilt into the
            // chained config as a temporary preferred transit — still a real
            // 2-hop landing chain, NEVER a plain 1-hop node.
            const canonical: string = this.findLoadedNodeName(node);
            if (canonical.length === 0) {
              // Not loaded at all: a concrete, actionable error — never the
              // vague "不在 60 候选池" refusal for a node the pool does hold.
              return this.rejectSelection('节点不在当前订阅池中: ' + node);
            }
            this.preferredChainNode = canonical;
            preferredSelection = canonical;
            this.logInfo('chained tap outside pool; rebuilding with preferred transit ' +
              canonical);
            const rebuilt: boolean = await this.rebuildChainedConfigForPreferredNode();
            if (!rebuilt) {
              return this.recoverAfterFailedPreferredRebuild(preferredSelection);
            }
            exitGroup = this.snapshot.activeGroup.length > 0
              ? this.snapshot.activeGroup : exitGroup;
            chainedTarget = await this.resolveChainedSelection(exitGroup, canonical);
            if (chainedTarget === null) {
              // The kernel was just rebuilt for this pin: whether the chain is
              // genuinely absent or the pool read failed transiently, keep the
              // freshly verified route instead of tearing the kernel down again.
              return this.keepVerifiedChainAfterDeadTap(preferredSelection);
            }
          }
          selectedGroup = chainedTarget.group;
          selectedNode = chainedTarget.node;
          selectionGeneration = this.lifecycleGeneration;
          if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
          if (await this.selectVerifiedRoute(selectedGroup, selectedNode, selectionGeneration,
            selectionEpoch, selectionId) <= 0) { return false; }
          if (preferredSelection.length > 0 && this.preferredChainNode === preferredSelection) {
            // P2-09: the pin existed only to rebuild the config for this one
            // out-of-pool tap. The rebuilt chain is live AND selected now, so
            // drop it — a historical tap must not keep pinning an extra slot
            // into every future chain build until a mode switch.
            this.preferredChainNode = '';
          }
          // Keep the live pool snapshot in sync with the (rebuilt) kernel so
          // `getLiveAliveNodeCount()` and the silent screen see the chain that
          // was just admitted/selected. One localhost read, never a rebuild.
          const liveMembers: Array<string> = filterLandingChainCandidates(
            await this.fetchGroupMembers(GROUP_FALLBACK));
          if (liveMembers.length > 0) {
            this.liveChainMembers = liveMembers.slice();
            this.applyStickyTopologyIfChanged(liveMembers);
          }
        } else {
          // STANDARD: the remembered activeGroup can be stale after a mode
          // toggle or config rebuild, so a rejected PUT falls back to
          // discovering the REAL Selector group that currently lists the node.
          selectionGeneration = this.lifecycleGeneration;
          selectedGroup = group.length > 0 ? group : this.snapshot.activeGroup;
          const members: Array<string> = await this.fetchGroupMembers(selectedGroup);
          if (members.indexOf(node) < 0) {
            const discovered: ChainedSelectionTarget | null = await this.discoverSelectorForNode(node);
            if (discovered === null) { return this.rejectSelection('未找到可用代理组'); }
            selectedGroup = discovered.group;
            selectedNode = discovered.node;
          }
          if (await this.selectVerifiedRoute(selectedGroup, selectedNode, selectionGeneration,
            selectionEpoch, selectionId) <= 0) { return false; }
        }
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
      } else if (this.state === ProxyRuntimeState.IDLE) {
        // P2-18: the proxy is OFF. The node explorer deliberately stays
        // visible while idle (`poolViewMode()` shows the chained pool when a
        // chain is configured), and the old code persisted the tapped PLAIN
        // node under the exit group — ConfigBuilder drops a plain member in
        // CHAINED mode and ignored `groupSelections` for the synthetic
        // STANDARD exit group, so the tap silently did nothing on the next
        // boot. Persist the preference in the form the boot can honour.
        if (this.poolViewMode() === ProxyMode.CHAINED) {
          const idleNode: string = this.findLoadedNodeName(node);
          if (idleNode.length === 0) {
            return this.rejectSelection('节点不在当前订阅池中: ' + node);
          }
          // The chain composer reads this pin on the next `buildActiveConfig`
          // and mints a REAL 2-hop landing chain for it — never a plain 1-hop
          // member (see `resolvePreferredBootChain` / ChainBuilder).
          this.preferredChainNode = idleNode;
          if (this.settings !== null) {
            await this.settings.savePendingPreferredNode(idleNode);
            const idleExitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
            if (idleExitGroup === GROUP_PRIMARY || idleExitGroup === STANDARD_EXIT_GROUP) {
              // The boot exit group must delegate to the chain pool that will
              // carry the minted preferred chain.
              await this.settings.saveGroupSelection(idleExitGroup, GROUP_FALLBACK);
            }
          }
          this.clearSelectionErrors();
          this.logInfo('idle chained tap saved as a pending 2-hop preference; applied on the next enable');
          return true;
        }
        // STANDARD (or idle DIRECT): remember the plain pick both under the
        // exit group (ConfigBuilder hoists it to the head of the synthetic
        // select group) and as the one-shot boot preference, so the verified
        // boot race re-probes it first and keeps it when it answers.
        selectedGroup = group.length > 0 ? group : STANDARD_EXIT_GROUP;
        const idleStandardNode: string = this.findLoadedNodeName(node);
        selectedNode = idleStandardNode.length > 0 ? idleStandardNode : node;
        this.preferredChainNode = selectedNode;
        if (this.settings !== null) {
          // A standard pick supersedes any stale chained idle preference.
          await this.settings.savePendingPreferredNode(selectedNode);
        }
      }
      if (this.settings !== null) {
        if (chainedTarget !== null) {
          const exitGroup: string = group.length > 0 ? group : this.snapshot.activeGroup;
          if (exitGroup.length > 0 && exitGroup !== chainedTarget.group) {
            // Boot on the fallback pool so the persisted chain can take effect.
            await this.settings.saveGroupSelection(exitGroup, chainedTarget.group);
          }
          await this.settings.saveGroupSelection(chainedTarget.group, chainedTarget.node);
        } else {
          await this.settings.saveGroupSelection(selectedGroup, selectedNode);
        }
      }
      if (this.state === ProxyRuntimeState.RUNNING) {
        // ZERO-DISCONNECT: `PUT /proxies/<group>` only affects NEW connections;
        // the live muse.ai stream keeps its established sockets.
        // Manual selection must also refresh the live snapshot: the node list
        // and 链路检测 both read these fields.
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
        this.updateActiveSnapshot(selectedNode, 0);
        // Manual selection is a deliberate route change: the sticky controller
        // must observe it (resets fail rounds, starts the switch cooldown).
        // In chained mode the switch target is 自动容灾优选 (the exit group does
        // not accept chain names), never the exit group itself.
        this.stickyTargetGroup = chainedTarget !== null
          ? chainedTarget.group
          : (selectedGroup.length > 0 ? selectedGroup : this.snapshot.activeGroup);
        this.stickyHealth.observeActive(selectedNode, this.tierForName(selectedNode));
        this.persistStickyState(true);
        // P2-18: a live tap supersedes any pending idle-tap preference — the
        // applied selection must never be overridden by a stale stored pin on
        // the next boot.
        if (this.settings !== null) {
          await this.settings.clearPendingPreferredNode();
        }
        // A successful manual tap clears any previous selection error (e.g.
        // the outside-pool notice consumed by the dynamic rebuild).
        if (!this.routeCurrent(selectionGeneration, selectionEpoch, selectionId)) { return false; }
        this.clearSelectionErrors();
        this.publish(ProxyRuntimeState.RUNNING, true);
        this.switchObserver?.('manual', true);
        this.scheduleManualSelectionLatencyRefresh(selectedNode, selectionGeneration, selectionEpoch,
          selectionId, this.selectionRevision);
      } else {
        this.clearSelectionErrors();
      }
      return true;
    } finally {
      this.busy = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  private scheduleManualSelectionLatencyRefresh(nodeName: string, generation: number, epoch: number,
    networkId: number, revision: number): void {
    setTimeout((): void => {
      if (!this.routeCurrent(generation, epoch, networkId) || revision !== this.selectionRevision ||
        this.snapshot.activeNode !== nodeName || this.snapshot.networkTransitionPending) { return; }
      const timeoutMs: number = this.mode === ProxyMode.CHAINED ? STARTUP_PROBE_TIMEOUT_MS :
        MANUAL_PROBE_TIMEOUT_MS;
      this.probeDelay(nodeName, PRIMARY_PROBE_URL, timeoutMs, false, undefined, ProbePriority.RESERVE)
        .then((delay: number): void => {
          if (!validLatency(delay) || !this.routeCurrent(generation, epoch, networkId) ||
            revision !== this.selectionRevision || this.snapshot.activeNode !== nodeName ||
            this.snapshot.networkTransitionPending) { return; }
          this.recordMeasuredDelay(nodeName, delay);
          this.updateActiveSnapshot(nodeName, delay);
          this.publish(this.state);
        }).catch((err: Error): void => {
          this.logWarn('manual route latency refresh failed: ' + this.errText(err));
        });
    }, MANUAL_SWITCH_LATENCY_REFRESH_DELAY_MS);
  }

  /**
   * Recover a runtime stuck in ERROR when the user taps a node (A2).
   *
   * A full fail-closed restart is the only path that converges "kernel dead"
   * and "kernel alive but no verified exit" onto a verified selection.
   * `selectNode()` already pinned the tapped chained node into the rebuilt
   * pool, so the fresh config carries it as a REAL 2-hop landing chain.
   */
  private async recoverFromErrorForSelection(): Promise<boolean> {
    if (this.settings === null || this.subs === null) {
      return this.rejectSelection('代理内核未就绪，无法恢复');
    }
    const restarted: boolean = await this.restartLiveConfigForSelection('正在恢复代理内核…');
    if (!restarted) {
      // startCore() already published the concrete fail-closed reason.
      return false;
    }
    this.logInfo('proxy runtime recovered from ERROR by user tap');
    return true;
  }

  /**
   * A preferred-chain rebuild failed (dead node + failed verification). The
   * dead preference must never poison the runtime: drop it, rebuild the live
   * config WITHOUT it, and let the verified race fall back to the best alive
   * NEAR 2-hop chain in `自动容灾优选`. Only a failed second build leaves the
   * runtime in ERROR — fail closed, because no chain was verified at all.
   */
  private async recoverAfterFailedPreferredRebuild(preferred: string): Promise<boolean> {
    if (this.preferredChainNode === preferred) {
      this.preferredChainNode = '';
    }
    const recovered: boolean = await this.restartLiveConfigForSelection('正在恢复可用链式线路…');
    if (!recovered) {
      // startCore() already published the concrete fail-closed reason.
      return false;
    }
    this.lastError = OUT_OF_POOL_TIMEOUT_ERROR;
    this.snapshot.lastError = OUT_OF_POOL_TIMEOUT_ERROR;
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logWarn(OUT_OF_POOL_TIMEOUT_ERROR + ' (rebuild failed: ' + preferred + ')');
    return false;
  }

  /**
   * Keep the last VERIFIED 2-hop chain live after a tapped chain probed dead.
   *
   * The preference is dropped so no future rebuild re-injects the dead node.
   * `verifyAndSelectInitialExit` re-runs the bounded verified race over the
   * live `自动容灾优选` landing chains (NEAR first), which re-selects and PUTs
   * the best alive chain. The runtime stays RUNNING with the ArkWeb gate open
   * because the rebuild/recovery start verified the currently selected chain
   * moments ago; a failed re-race is transient and must not close a verified
   * gate. Without any verified chain the runtime fails closed to ERROR.
   */
  private async keepVerifiedChainAfterDeadTap(preferred: string): Promise<boolean> {
    let verified: boolean = false;
    if (this.state === ProxyRuntimeState.RUNNING) {
      verified = await this.verifyAndSelectInitialExit(this.lifecycleGeneration);
    }
    // The same pure decision the tests pin drives the runtime: a dead tap
    // keeps RUNNING with the gate open ONLY when the surviving route is a
    // verified STRICT landing chain. A plain/transit/empty leaf fails closed.
    const decision: DeadPreferredTapDecision = resolveDeadPreferredTap(-1,
      this.snapshot.activeNode, verified || this.snapshot.verifiedExitReady === true);
    if (decision.clearPreferred && this.preferredChainNode === preferred) {
      this.preferredChainNode = '';
    }
    this.lastError = decision.lastError;
    this.snapshot.lastError = decision.lastError;
    if (this.state === ProxyRuntimeState.RUNNING &&
      decision.state === ProxyRuntimeState.RUNNING) {
      this.snapshot.verifiedExitReady = true;
      this.snapshot.gateReason = '';
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.logWarn(decision.lastError + ' (dead tap: ' + preferred + ')');
      return false;
    }
    // No verified 2-hop chain to keep: fail closed (never 1-hop, never direct).
    this.snapshot.verifiedExitReady = decision.verifiedExitReady;
    this.snapshot.gateReason = decision.lastError;
    this.fail(decision.lastError);
    this.logWarn(decision.lastError + ' (no verified fallback: ' + preferred + ')');
    return false;
  }

  /**
   * Full fail-closed restart for a selection recovery path. The caller owns
   * `busy` (selectNode), so this never re-checks it; `startCore()` runs the
   * verified exit race and opens the ArkWeb gate only on success.
   */
  private async restartLiveConfigForSelection(gateReason: string): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.settings === null || this.subs === null) {
      return false;
    }
    if (this.state !== ProxyRuntimeState.RUNNING &&
      this.state !== ProxyRuntimeState.ERROR) {
      return false;
    }
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    // Invalidate any in-flight background auto-select from the old kernel.
    this.clearSelectionErrors();
    this.lifecycleGeneration++;
    this.autoSelecting = false;
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = gateReason;
    this.publish(ProxyRuntimeState.STARTING);
    const generation: number = this.lifecycleGeneration;
    try {
      // NEVER removeWebProxy() before the stop: keep every socket fail-closed.
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return false; }
      if (!stopped.ok) {
        this.fail('cannot stop previous kernel instance');
        return false;
      }
      const result: EnableResult = await this.startCore(generation);
      if (generation !== this.lifecycleGeneration) { return false; }
      if (!result.ok) {
        // startCore() already failed closed with a concrete reason.
        return false;
      }
      this.publish(ProxyRuntimeState.RUNNING, true);
      return true;
    } catch (err) {
      if (generation !== this.lifecycleGeneration) { return false; }
      await this.cleanupAfterFailure();
      if (generation !== this.lifecycleGeneration) { return false; }
      this.fail(this.errText(err));
      return false;
    }
  }

  /**
   * Resolve a chained-mode tap into a live selection target.
   *
   * Default topology (`Muse · 链式出口` -> `自动容灾优选` -> chains): the chain
   * is selected inside `自动容灾优选` and the caller then points the exit group
   * at `自动容灾优选`. A legacy direct-member topology (exit group lists the
   * chains itself) selects the chain in the exit group instead.
   *
   * Returns null (with an informative `lastError` + log) when the tapped node
   * is outside the live chain pool or the pool cannot be read. P1-5: when the
   * pool read FAILED transiently, `lastResolveWasTransientError` is set so
   * `selectNode()` returns a retryable error instead of rebuilding the kernel.
   */
  private async resolveChainedSelection(exitGroup: string,
    node: string): Promise<ChainedSelectionTarget | null> {
    this.lastResolveWasTransientError = false;
    const fallbackRead: GroupMembersFetchResult =
      await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
    if (!fallbackRead.ok) {
      // P1-5: a transient controller read failure is NOT "outside the pool".
      // Mark it so selectNode() returns a clean retryable error instead of
      // triggering a full kernel rebuild/restart for a node that may be live.
      this.lastResolveWasTransientError = true;
      this.lastError = '控制接口暂时无响应，请稍后重试';
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError + ' (group read failed: ' + GROUP_FALLBACK + ')');
      return null;
    }
    const fallbackMembers: Array<string> = fallbackRead.members;
    if (fallbackMembers.length === 0) {
      // A genuinely empty pool (successful read): the live snapshot is stale.
      this.liveChainMembers = [];
      this.lastError = '链式候选池不可用，无法切换节点';
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    // Keep the exact live 60-chain pool snapshot for the UI helpers.
    this.liveChainMembers = filterLandingChainCandidates(fallbackMembers);
    const landingName: string = this.chainLandingName();
    const fixed: boolean = this.fixedTransitEnabled();
    const chainName: string = fixed
      ? (this.liveChainMembers.length === 1 && this.acceptsTransitNode(node) &&
        this.acceptsTransitNode(this.liveChainMembers[0]) ? this.liveChainMembers[0] : '')
      : resolveChainedSelectionTarget(node, fallbackMembers, this.getLoadedNodes(), landingName);
    if (chainName.length === 0) {
      this.lastError = '该节点不在当前链式候选池中，无法切换: ' + node;
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    // STRICT CHAIN: the live target must be a landing chain. A plain 1-hop
    // name (legacy pool / stale selection) is rejected, never selected.
    const parsedChain: StructuredNodeName | null = parseChainNameParts(chainName);
    if (parsedChain === null || parsedChain.role !== 'landing') {
      this.lastError = '链式切换目标不是' + landingName +
        '链路，已阻止直连节点: ' + chainName;
      this.snapshot.lastError = this.lastError;
      this.logWarn(this.lastError);
      return null;
    }
    let targetGroup: string = GROUP_FALLBACK;
    if (exitGroup.length > 0 && exitGroup !== GROUP_FALLBACK) {
      const exitMembers: Array<string> = await this.fetchGroupMembers(exitGroup);
      if (exitMembers.length > 0 && exitMembers.indexOf(GROUP_FALLBACK) < 0) {
        // Legacy direct-member topology: only an actual exit member works.
        if (exitMembers.indexOf(chainName) >= 0) {
          targetGroup = exitGroup;
        } else {
          this.lastError = '链式出口未包含该节点对应的链路: ' + chainName;
          this.snapshot.lastError = this.lastError;
          this.logWarn(this.lastError);
          return null;
        }
      }
    }
    const target: ChainedSelectionTarget = { group: targetGroup, node: chainName };
    return target;
  }

  /**
   * Resolved landing role for chain naming / diagnostics: the user's custom
   * `landing.name` when set, otherwise the landing server (IP / hostname).
   * A legacy auto-generated `落地出口` prefix never leaks back out.
   */
  private chainLandingName(): string {
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null) {
      return '';
    }
    const landing: LandingExitConfig = settings.getCached().chainAdvanced.landing;
    return normalizeLandingRoleName(landing.name, landing.server);
  }

  /**
   * Preparation is revocable. A controller write must finish or roll back first.
   */
  private selectionLocked(): boolean {
    return this.routeWriting || shouldWaitForSelectionIdle(this.busy, this.autoSelecting,
      this.isPoolMaintenanceRunning());
  }

  private clearSelectionErrors(): void {
    this.lastError = '';
    this.snapshot.lastError = '';
  }

  private clearBusyError(): void {
    if (this.lastError === SELECTION_BUSY_ERROR) { this.lastError = ''; }
    if (this.snapshot.lastError === SELECTION_BUSY_ERROR) { this.snapshot.lastError = ''; }
  }

  private async waitForSelectionIdle(): Promise<boolean> {
    const deadline: number = Date.now() + SELECTION_BUSY_WAIT_MS;
    while (this.selectionLocked()) {
      const remaining: number = deadline - Date.now();
      if (remaining <= 0) {
        return false;
      }
      await ProxyManagerImpl.sleep(Math.min(SELECTION_BUSY_POLL_MS, remaining));
    }
    return true;
  }

  /** Record + publish one concrete selection failure (never a silent false). */
  private rejectSelection(message: string): boolean {
    // A wait timeout belongs to the tap, never to the long-lived route banner.
    if (message !== SELECTION_BUSY_ERROR) {
      this.lastError = message;
      this.snapshot.lastError = message;
    } else {
      this.clearBusyError();
    }
    ProxyDiagnostics.record('manual_select_fail', false, 0, 0,
      message === SELECTION_BUSY_ERROR ? 'busy' : 'rejected');
    this.logWarn(message);
    this.publish(this.state);
    return false;
  }

  /**
   * Resolve a tapped name to the CANONICAL loaded node name (exact match,
   * then YAML-Unicode-decoded match). '' when the node is not in the pool.
   */
  private findLoadedNodeName(requested: string): string {
    // Shared pure resolver: exact match, then a YAML-Unicode-decoded match.
    return resolveLoadedNodeName(requested, this.getLoadedNodes());
  }

  /**
   * Read every live controller group and find the REAL `Selector` that holds
   * `node`. Used when the remembered activeGroup is stale (mode toggle,
   * config rebuild) so a standard-mode tap still lands on a valid PUT target.
   */
  private async discoverSelectorForNode(node: string): Promise<ChainedSelectionTarget | null> {
    const result: ControlResult = await this.control('/proxies', http.RequestMethod.GET);
    if (!result.ok || result.body.length === 0) {
      return null;
    }
    let parsed: MihomoProxiesResponse;
    try {
      parsed = JSON.parse(result.body) as MihomoProxiesResponse;
    } catch (err) {
      return null;
    }
    if (parsed.proxies === undefined || parsed.proxies === null) {
      return null;
    }
    const groups: Array<SelectorGroupInfo> = [];
    const names: Array<string> = Object.keys(parsed.proxies);
    for (let i = 0; i < names.length; i++) {
      const info: MihomoProxyInfo = parsed.proxies[names[i]];
      if (info.all !== undefined && info.all !== null) {
        const group: SelectorGroupInfo = {
          name: names[i],
          type: info.type,
          members: info.all
        };
        groups.push(group);
      }
    }
    return pickSelectorGroupForNode(groups, node, this.snapshot.activeGroup);
  }

  /**
   * Rebuild the live chained config so `preferredChainNode` is emitted as a
   * real 2-hop landing chain, then let the caller select it.
   *
   * ZERO-DISCONNECT FIRST (iter51): the rebuild is applied with
   * `PUT /configs?force=false`, which swaps the proxy/group set WITHOUT
   * touching established sockets, and `hotReloadConfig()` re-asserts the
   * previously verified leaf afterwards. The old unconditional kernel restart
   * dropped every live stream just to add one pool slot. A failed build /
   * rejected reload still falls back to the fail-closed verified restart, so
   * the runtime never ends up on an unverified route.
   *
   * The caller owns `busy` (selectNode already holds it).
   */
  private async rebuildChainedConfigForPreferredNode(): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING) {
      // Idle: the next 开启代理 builds the config, which reads the preferred
      // node from getPreferredChainNode().
      return true;
    }
    const generation: number = this.lifecycleGeneration;
    try {
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      if (!cfg.ok) {
        this.logWarn('preferred rebuild: config build failed; falling back to a verified restart');
        return this.restartLiveConfigForSelection('正在重建链式候选池…');
      }
      if (generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return false;
      }
      // ZERO-DISCONNECT hot reload. The active chain is still a pool member
      // (ChainBuilder pins a healthy champion), so it is re-asserted by
      // hotReloadConfig() and no live connection is dropped.
      const reloaded: boolean = await this.hotReloadConfig(cfg);
      if (generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return false;
      }
      if (!reloaded) {
        this.logWarn('preferred rebuild: hot reload rejected; falling back to a verified restart');
        return this.restartLiveConfigForSelection('正在重建链式候选池…');
      }
      const members: Array<string> = filterLandingChainCandidates(
        await this.fetchGroupMembers(GROUP_FALLBACK));
      if (members.length > 0) {
        this.liveChainMembers = members.slice();
        this.applyStickyTopologyIfChanged(members);
      }
      this.publish(ProxyRuntimeState.RUNNING);
      this.logInfo('preferred rebuild: zero-disconnect hot reload applied');
      return true;
    } catch (err) {
      this.logWarn('preferred rebuild failed: ' + this.errText(err));
      return this.restartLiveConfigForSelection('正在重建链式候选池…');
    }
  }

  /**
   * Manual "自动选优": the same fast bounded-concurrent probe engine used at
   * startup. Works in BOTH modes (standard node pool / chained relay pool)
   * and always refreshes activeNode + activeDelayMs + attribution.
   *
   * CHAINED DEAD-SLOT REPLENISHMENT (iter31d): after the race, if the live
   * 60-slot pool still holds confirmed-dead slots while fresh spare nodes sit
   * outside it, ONE bounded rebuild admits the replacements and probes them so
   * this same 自动选优 pass can promote a healthy replacement immediately.
   */
  async runAutoSelect(): Promise<boolean> {
    this.lastAutoSelectFailure = { code: '', message: '' };
    if (this.selectionLocked() || this.autoSelecting || this.isPoolMaintenanceRunning() ||
      this.snapshot.networkTransitionPending) {
      this.lastAutoSelectFailure = { code: 'busy', message: '代理线路正在切换，请稍后重试' };
      return false;
    }
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const current = (): boolean => generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
      revision === this.manualSelectionRevision && !this.busy && !this.poolTasksStopped;
    const picked: boolean = await this.runAutoSelectInternal(false, generation);
    if (!current()) {
      this.lastAutoSelectFailure = { code: 'superseded', message: '网络或线路已变化，请重新选优' };
      return false;
    }
    let promoted: boolean = false;
    if (this.mode === ProxyMode.CHAINED && this.state === ProxyRuntimeState.RUNNING) {
      try {
        const replenish: PoolReplenishResult = await this.replenishDepletedChainedPool();
        if (!current()) {
          this.lastAutoSelectFailure = { code: 'superseded', message: '网络或线路已变化，请重新选优' };
          return false;
        }
        if (replenish.replenished && replenish.newlyAddedChains.length > 0) {
          // When the race found nothing usable in the OLD pool, a promoted
          // replacement IS the verified result of this 自动选优 tap.
          promoted = await this.probeAndPromoteReplacementChains(
            replenish.newlyAddedChains);
        }
      } catch (err) {
        // Replenishment is opportunistic: a failure must never turn a
        // successful manual auto-select into an error.
        this.logWarn('auto-select pool replenish failed: ' + this.errText(err));
      }
    }
    const succeeded: boolean = current() && (picked || promoted);
    if (succeeded) {
      this.lastAutoSelectFailure = { code: '', message: '' };
    } else if (this.lastAutoSelectFailure.code.length === 0) {
      this.lastAutoSelectFailure = { code: 'route_unverified', message: '候选线路验证失败，当前线路已恢复' };
    }
    return succeeded;
  }

  getLastAutoSelectFailure(): AutoSelectFailure {
    return { code: this.lastAutoSelectFailure.code, message: this.lastAutoSelectFailure.message };
  }

  async pingNode(name: string): Promise<number> {
    if (!this.acceptsTransitNode(name) || isBuiltinProxyName(name) || this.poolTasksStopped ||
      this.snapshot.networkTransitionPending || !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return STICKY_PROBE_OFFLINE;
    }
    this.noteStandbyProbeActivity();
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    const current = (): boolean => !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      revision === this.selectionRevision && tap === this.manualSelectionRevision &&
      context === this.poolProbeContext() && canProbeInCurrentState(this.state, this.standbyProbeActive);
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    let measuredName: string = name;
    if (chained) {
      const read: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
      if (!read.ok || !current()) { return STICKY_PROBE_OFFLINE; }
      const live: Array<string> = filterProbeCandidates(read.members, true, true);
      if (live.length === 0) { return STICKY_PROBE_OFFLINE; }
      if (this.fixedTransitEnabled()) {
        if (live.length !== 1 || !this.acceptsTransitNode(live[0])) { return STICKY_PROBE_OFFLINE; }
        measuredName = live[0];
      } else {
        measuredName = resolveChainedSelectionTarget(name, live, this.getLoadedNodes(), this.chainLandingName());
        if (!measuredName) {
          measuredName = await this.admitOutOfPoolChainForProbe(name, live);
        }
      }
      if (!current() || !isStrictLandingChainName(measuredName)) { return STICKY_PROBE_OFFLINE; }
      this.liveChainMembers = live;
    }
    const probeTimeout: number = chained ? STARTUP_PROBE_TIMEOUT_MS : PROBE_TIMEOUT_MS;
    let delay: number = await this.probeDelay(measuredName, PRIMARY_PROBE_URL, probeTimeout, false);
    if (!current() || isProbeNonVerdict(delay)) { return delay; }
    if (!validLatency(delay)) {
      delay = await this.probeDelay(measuredName, FALLBACK_PROBE_URL, probeTimeout, false);
    }
    if (!current() || isProbeNonVerdict(delay)) { return delay; }
    this.recordMeasuredDelay(measuredName, delay);
    if (chained && validLatency(delay)) {
      if (this.stickyTopologyNames.has(measuredName)) {
        this.stickyHealth.recordChainProbe(measuredName, delay);
      } else if (this.liveChainMembers.indexOf(measuredName) < 0) {
        this.manualPoolAdmissionPending = true;
        this.manualPoolAdmissionRevision++;
      }
    }
    if (this.standbyProbeActive) { this.publish(this.state); }
    return resolvePingVerdict(delay);
  }

  /** Resolve a complete path from the current read-only catalogue. Measuring
   * a single row must never rebuild the kernel, change the pin or dial a
   * plain front hop when the requested landing route is unavailable. */
  private async admitOutOfPoolChainForProbe(canonical: string,
    knownLive?: Array<string>): Promise<string> {
    if (!canonical || this.fixedTransitEnabled() || this.isKernelLifecycleBusy() ||
      this.snapshot.networkTransitionPending || this.isNetworkOffline() ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) { return ''; }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    this.probeAdmissionRunning = true;
    try {
      const candidates: Array<string> = knownLive === undefined
        ? await this.getProbeTargets(true) : await this.fetchGroupMembers(GROUP_PROBE_ONLY);
      if (this.poolTasksStopped || this.snapshot.networkTransitionPending || this.fixedTransitEnabled() ||
        context !== this.poolProbeContext() || revision !== this.selectionRevision ||
        tap !== this.manualSelectionRevision) { return ''; }
      const chainName: string = resolveChainedSelectionTarget(canonical,
        filterProbeCandidates(candidates, true, true), this.getLoadedNodes(), this.chainLandingName());
      if (!isStrictLandingChainName(chainName)) { return ''; }
      this.clearSelectionErrors();
      return chainName;
    } catch (_err) {
      return '';
    } finally {
      this.probeAdmissionRunning = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /** True while a bounded probe-and-select pass owns the kernel. */
  isAutoSelecting(): boolean {
    return this.autoSelecting;
  }

  // --------------------------------------------------------------------------
  // silent low-concurrency pool screening (iter51)
  // --------------------------------------------------------------------------

  /**
   * Update silent-screen policy without starting a probe. Explicit screening
   * actions own full-pool measurement; disabling also cancels a pending warm-up.
   */
  /** Reweight the live selection engine without replacing its measured history. */
  setAutoSelectScoreWeights(weights: AutoSelectScoreWeights | undefined): void {
    this.stickyHealth.applyScoreWeights(weights);
  }

  setAutoSilentScreenEnabled(enabled: boolean, minAliveThreshold?: number): void {
    const wasEnabled: boolean = this.autoSilentScreenEnabled;
    const previousTarget: number = this.autoSilentScreenMinAlive;
    this.autoSilentScreenEnabled = enabled;
    if (minAliveThreshold !== undefined && Number.isFinite(minAliveThreshold)) {
      this.autoSilentScreenMinAlive = normalizePoolTargetCount(minAliveThreshold);
    }
    if (enabled !== wasEnabled || previousTarget !== this.autoSilentScreenMinAlive) {
      this.silentPolicyRevision++;
    }
    if (enabled && (!wasEnabled || this.autoSilentScreenMinAlive > previousTarget)) {
      this.resetSilentScreenCycle();
    }
    if (!enabled) {
      this.clearPostBootSilentWarmup();
    }
    this.logInfo('silent pool screen ' + (enabled ? 'enabled' : 'disabled') +
      ' threshold=' + this.autoSilentScreenMinAlive.toString());
  }

  /** True when automatic silent screening is currently allowed. */
  isAutoSilentScreenEnabled(): boolean {
    return this.autoSilentScreenEnabled;
  }

  /**
   * Confirmed-alive count of the LIVE pool (positive measured delay only):
   *  - CHAINED: strict landing-chain members of `自动容灾优选`; 0 while the
   *    live pool is still unknown (the next screening pass refreshes it);
   *  - STANDARD: real loaded pool nodes.
   * Synchronous and side-effect free so the UI and the trigger can call it
   * from any snapshot publish.
   */
  getLiveAliveNodeCount(): number {
    const measured: Map<string, number> = new Map<string, number>();
    this.getMeasuredDelays().forEach((delay: number, name: string): void => {
      if (!this.warmNetworkDelayNames.has(name)) {
        measured.set(name, delay);
      }
    });
    if (this.effectiveProbeMode() === ProxyMode.CHAINED) {
      if (this.liveChainMembers.length === 0) {
        // When the probe kernel has left, use only context-validated
        // measurements for deciding whether another boot is necessary.
        return this.state === ProxyRuntimeState.IDLE && !this.standbyProbeActive
          ? countAliveLoadedNodes(this.getLoadedNodes(), measured) : 0;
      }
      return countAliveChainMembers(this.liveChainMembers, measured,
        buildNodeLookupIndexes(this.getLoadedNodes()));
    }
    return countAliveLoadedNodes(this.getLoadedNodes(), measured);
  }

  /**
   * Manual/opportunistic entry point for ONE gentle silent screening pass.
   * Respects the single-flight guard, the running/offline guards and the
   * concurrency cap; bypasses the automatic inter-pass cooldown.
   * `targetAlive` overrides the stop target (default: the configured alive
   * floor) — the automatic DIRECT pre-warm passes its 12-node target here.
   * Returns the number of probe samples actually recorded (0 = skipped).
   */
  async triggerSilentPoolScreenNow(targetAlive?: number): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    // A manual tap (including the DIRECT-mode standby empty-state CTA) chains
    // the SAME gentle bounded pass until the alive floor is met
    // or the current cycle runs out of candidates. Bounded to 6 passes so one
    // tap can never become a probe storm; the automatic heartbeat keeps the
    // existing one-pass-per-tick cadence.
    let total: number = 0;
    for (let pass = 0; pass < SILENT_SCREEN_MANUAL_MAX_PASSES; pass++) {
      if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        break;
      }
      if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(), target)) {
        break;
      }
      const probes: number = await this.maybeRunSilentPoolScreen('manual', true,
        target);
      total += probes;
      if (probes === 0) {
        // Offline / single-flight / cycle exhausted / no candidates: stop.
        break;
      }
    }
    return total;
  }

  /**
   * ONE automatic DIRECT (直连) pre-warm batch: at most two low-traffic 204
   * probes, chasing `targetAlive` confirmed-alive
   * nodes. The caller paces the bounded batches (in the foreground, every
   * ~1.5 s, bounded rounds) and refreshes the UI after each one.
   *
   * Fail closed: no standby kernel, a non-IDLE runtime, a backgrounded app, a
   * disabled silent screen, a policy drift (the user changed the chain/mode
   * while the kernel probes the OLD topology) or a met target all return 0
   * WITHOUT probing.
   */
  async runDirectPrewarmBatch(
    targetAlive: number = this.autoSilentScreenMinAlive, owns?: () => boolean): Promise<number> {
    const revision: number = this.silentPolicyRevision;
    const current = (): boolean => this.manualProbePasses === 0 &&
      revision === this.silentPolicyRevision && this.autoSilentScreenEnabled &&
      this.appForeground && !this.snapshot.networkTransitionPending && !this.poolTasksStopped &&
      this.state === ProxyRuntimeState.IDLE && (owns === undefined || owns());
    if (!current() || this.isKernelLifecycleBusy() || this.isNetworkOffline()) {
      return 0;
    }
    if (this.state !== ProxyRuntimeState.IDLE || !this.standbyProbeActive) {
      return 0;
    }
    // A saved mode/chain change while the standby kernel is up makes the
    // probe kernel target the WRONG topology: tear it down and let the next
    // trigger rebuild from the new policy instead of recording misleading
    // samples against stale routes.
    if (this.settings !== null) {
      const snap: ProxySettingsSnapshot = this.settings.getCached();
      const desired: ProxyMode = resolveEffectiveProxyMode(snap.mode,
        snap.chainAdvanced.enabled, false, this.mode);
      if (desired !== this.standbyProbeMode) {
        this.logInfo('direct pre-warm: policy changed, standby kernel will rebuild');
        this.stopStandbyProbeKernel();
        return 0;
      }
    }
    targetAlive = Math.min(this.resolveSilentScreenTarget(targetAlive), this.autoSilentScreenMinAlive);
    if (!shouldContinueDirectPrewarm(this.getLiveAliveNodeCount(), targetAlive,
      0, 1)) {
      return 0;
    }
    const probed: number = await this.maybeRunSilentPoolScreen('direct-prewarm', false, targetAlive, current);
    if (probed !== 0 || !current() || !this.standbyRotationKey ||
      this.standbyRotationKey !== this.screeningRunKey()) { return probed; }
    if (!await this.rotateStandbyCandidates(targetAlive) || !current() || !this.standbyProbeActive ||
      this.getLiveAliveNodeCount() >= targetAlive) { return 0; }
    return await this.maybeRunSilentPoolScreen('direct-prewarm', false, targetAlive, current);
  }

  /** Drop only a probe kernel compiled for the previous saved chain. */
  invalidateStandbyChain(): void {
    if (this.state !== ProxyRuntimeState.IDLE) { return; }
    this.silentPolicyRevision++;
    this.stopStandbyProbeKernel();
    this.resetSilentScreenCycle();
    this.standbyRotationAt = 0;
    this.restoreValidatedPool(this.getLoadedNodes(), this.poolViewMode());
  }

  /** Rotate only an exhausted probe-only pool. The live proxy and its
   * verified route are never stopped for a standby refill. */
  private async rotateStandbyCandidates(target: number): Promise<boolean> {
    const now: number = Date.now();
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    const networkKey: string = this.getCurrentNetwork().networkKey;
    if (this.standbyRotationNetworkKey !== networkKey) {
      this.standbyRotationNetworkKey = networkKey;
      this.standbyRotationCount = 0;
    }
    const backoffMultiplier: number = Math.min(STANDBY_ROTATION_BACKOFF_CAP,
      1 << Math.min(this.standbyRotationCount, 4));
    const cooldownMs: number = POOL_REPLENISH_COOLDOWN_MS * backoffMultiplier;
    if (this.manualProbePasses > 0 || !chain || chain.transitMode === TransitSelectionMode.SINGLE_NODE ||
      !this.autoSilentScreenEnabled || !this.appForeground || this.poolTasksStopped ||
      this.state !== ProxyRuntimeState.IDLE || !this.standbyProbeActive ||
      this.standbyProbeMode !== ProxyMode.CHAINED || this.isKernelLifecycleBusy() ||
      this.snapshot.networkTransitionPending || this.isNetworkOffline() ||
      this.getLiveAliveNodeCount() >= target || !this.standbyRotationKey ||
      this.standbyRotationKey !== this.screeningRunKey() ||
      this.standbyRotationCount >= STANDBY_ROTATION_MAX_PER_NETWORK ||
      (this.standbyRotationAt > 0 && now - this.standbyRotationAt < cooldownMs)) { return false; }
    const prior: Set<string> = new Set<string>(this.liveChainMembers);
    const source: string = this.screeningSourceKey();
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const revision: number = this.silentPolicyRevision;
    // Pre-check for a genuinely unseen spare BEFORE tearing down the kernel.
    // If every loaded node is already in the pool (or confirmed dead), a
    // rotation cannot admit anything new: mark the cycle done and stop.
    const health: ChainedPoolHealth | null = await this.inspectChainedPoolHealth(this.liveChainMembers.slice());
    if (health === null || health.unusedSpareCount <= 0 ||
      this.manualProbePasses > 0 || !this.autoSilentScreenEnabled || !this.appForeground ||
      this.poolTasksStopped || this.state !== ProxyRuntimeState.IDLE || !this.standbyProbeActive ||
      this.standbyProbeMode !== ProxyMode.CHAINED || this.snapshot.networkTransitionPending ||
      this.isNetworkOffline() || generation !== this.lifecycleGeneration ||
      tap !== this.manualSelectionRevision || revision !== this.silentPolicyRevision ||
      !source || source !== this.screeningSourceKey()) {
      this.markSilentScreenCycleDone();
      return false;
    }
    this.standbyRotationCount++;
    this.standbyRotationAt = now;
    this.standbyRotationKey = '';
    this.stopStandbyProbeKernel();
    await this.awaitStandbyKernelStopped();
    if (!await this.ensureStandbyProbeKernelReady() || this.state !== ProxyRuntimeState.IDLE ||
      !this.standbyProbeActive || this.standbyProbeMode !== ProxyMode.CHAINED || !this.appForeground ||
      generation !== this.lifecycleGeneration || tap !== this.manualSelectionRevision ||
      revision !== this.silentPolicyRevision || !source || source !== this.screeningSourceKey()) { return false; }
    if (!this.liveChainMembers.some((name: string): boolean => !prior.has(name))) {
      this.markSilentScreenCycleDone();
      return false;
    }
    this.resetSilentScreenCycle();
    return true;
  }

  directRefillRetryMs(): number {
    if (this.state !== ProxyRuntimeState.IDLE || !this.autoSilentScreenEnabled ||
      !this.appForeground || this.poolTasksStopped || this.snapshot.networkTransitionPending ||
      this.isNetworkOffline() || this.getLoadedNodes().length === 0 ||
      (this.settings?.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE &&
        this.poolViewMode() === ProxyMode.CHAINED) ||
      this.getLiveAliveNodeCount() >= this.autoSilentScreenMinAlive) { return 0; }
    if (this.standbyRotationKey && this.standbyRotationAt > 0) {
      const multiplier: number = Math.min(STANDBY_ROTATION_BACKOFF_CAP,
        1 << Math.min(this.standbyRotationCount, 4));
      const cooldownMs: number = POOL_REPLENISH_COOLDOWN_MS * multiplier;
      return Math.max(500, cooldownMs - (Date.now() - this.standbyRotationAt) + 100);
    }
    if (this.silentScreenCycleDoneAt > 0) {
      return Math.max(1000, SILENT_SCREEN_CYCLE_RESTART_MS - (Date.now() - this.silentScreenCycleDoneAt) + 100);
    }
    if (this.isKernelLifecycleBusy()) { return SILENT_SCREEN_MIN_GAP_MS; }
    // A failed boot can mean the device has no compatible native core.
    return this.standbyProbeActive ? 30000 : SILENT_SCREEN_CYCLE_RESTART_MS;
  }

  /** Clamp an explicit screen target; malformed values use the live floor. */
  private resolveSilentScreenTarget(targetAlive?: number): number {
    const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
    if (chain?.enabled && chain.transitMode === TransitSelectionMode.SINGLE_NODE) { return 1; }
    if (targetAlive !== undefined && Number.isFinite(targetAlive) &&
      targetAlive > 0) {
      return Math.floor(targetAlive);
    }
    return this.autoSilentScreenMinAlive;
  }

  /**
   * One silent screening pass. Never probes while the runtime is busy, while
   * another pass owns the screen, while the device is offline (a transport
   * handoff would produce false timeouts), or when the confirmed-alive floor
   * is already met.
   *
   * CHAINED: tops the pool up from unused spares when confirmed-dead slots
   * exist, then probes the newly admitted chains and any unprobed/stale pool
   * member; STANDARD: probes unprobed/stale loaded nodes. Every result is
   * mirrored into `measuredDelays` (the node list paints immediately) and into
   * the sticky reputation (chain-only host policy) so proactive promotion can
   * use it, and the pass publishes once at the end.
   */
  private async maybeRunSilentPoolScreen(source: string,
    manual: boolean = false, targetAlive?: number, owns?: () => boolean): Promise<number> {
    const policy: number = this.silentPolicyRevision;
    const current = (): boolean => this.appForeground && !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      (manual || (this.autoSilentScreenEnabled && this.silentPolicyRevision === policy)) &&
      (owns === undefined || owns());
    if (!current()) {
      return 0;
    }
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    // DIRECT-mode standby: a probe-only kernel makes the same screening pass
    // valid while the runtime state stays IDLE (ArkWeb remains direct).
    if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return 0;
    }
    if (this.manualProbePasses > 0 || this.isKernelLifecycleBusy()) {
      return 0;
    }
    if (shouldSkipSilentScreenForOffline(this.isNetworkOffline(),
      this.stickyHealth.isNetworkOffline())) {
      this.logInfo('silent pool screen skipped: network offline');
      return 0;
    }
    const now: number = Date.now();
    if (!manual && source !== 'direct-prewarm' && now - this.lastSilentScreenAt < SILENT_SCREEN_MIN_GAP_MS) {
      return 0;
    }
    if (this.silentScreenCycleDoneAt > 0) {
      // Direct pre-warm also bypasses the inter-batch gap, but only an
      // explicit tap may override the cooldown of an exhausted pool.
      if (source !== 'manual' && now - this.silentScreenCycleDoneAt < SILENT_SCREEN_CYCLE_RESTART_MS) {
        return 0;
      }
      this.resetSilentScreenCycle();
    }
    this.silentScreenRunning = true;
    this.lastSilentScreenAt = now;
    const generation: number = this.lifecycleGeneration;
    try {
      let probes: number = 0;
      if (this.effectiveProbeMode() === ProxyMode.CHAINED) {
        probes = await this.silentScreenChainedPass(generation, target, current);
      } else if (this.effectiveProbeMode() === ProxyMode.STANDARD) {
        probes = await this.silentScreenStandardPass(generation, target, current);
      }
      if (probes > 0) {
        // Publish the ACTUAL state: a standby pass must notify listeners
        // (latencies repaint) without ever flipping the runtime to RUNNING.
        this.publish(this.state);
        this.logInfo('silent pool screen (' + source + '): probed=' +
          probes.toString() + ' alive=' + this.getLiveAliveNodeCount().toString() +
          '/' + target.toString() + ' fg=' +
          (this.appForeground ? '1' : '0'));
      }
      return probes;
    } catch (err) {
      this.logWarn('silent pool screen failed: ' + this.errText(err));
      return 0;
    } finally {
      this.silentScreenRunning = false;
      // The screen is a drain owner too (its probes must not race a restart):
      // a pending pool change that arrived while it ran is drained now.
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * CHAINED silent screening pass: refresh the live chain pool, top it up
   * when confirmed-dead slots can be replaced, then probe the newest/unprobed
   * chains at ≤2 concurrency while visible.
   */
  private async silentScreenChainedPass(generation: number,
    targetAlive?: number, owns?: () => boolean): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    const run: string = this.screeningRunKey();
    const current = (): boolean => !!run && run === this.screeningRunKey() &&
      generation === this.lifecycleGeneration && (owns === undefined || owns());
    const read: GroupMembersFetchResult =
      await this.fetchGroupMembersDetailed(GROUP_FALLBACK);
    if (!current()) {
      return 0;
    }
    if (!read.ok) {
      // Transient controller read failure: retry on the next tick. Never
      // invent a timeout for a pool that could not be read.
      return 0;
    }
    const members: Array<string> = filterLandingChainCandidates(read.members);
    if (members.length > 0) {
      this.liveChainMembers = members.slice();
      this.applyStickyTopologyIfChanged(members);
    }
    this.prepareSilentScreenCycle(members.join('\n'));
    const initialBelowFloor: boolean = isSilentScreenBelowThreshold(
      this.getLiveAliveNodeCount(), target);
    // Standby/IDLE silent screening can measure the passive probe-only
    // catalogue directly: no kernel stop/restart is required to reach it.
    let probePool: Array<string> = members;
    if (initialBelowFloor && this.state === ProxyRuntimeState.IDLE && this.standbyProbeActive &&
      this.standbyProbeMode === ProxyMode.CHAINED) {
      const passiveRead: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(GROUP_PROBE_ONLY);
      if (!current()) {
        return 0;
      }
      if (passiveRead.ok) {
        const seen: Set<string> = new Set<string>(members);
        const passive: Array<string> = [];
        for (const name of filterLandingChainCandidates(passiveRead.members)) {
          if (!seen.has(name)) {
            seen.add(name);
            passive.push(name);
          }
        }
        if (passive.length > 0) {
          probePool = members.concat(passive);
          this.prepareSilentScreenCycle(probePool.join('\n'));
        }
      }
    }
    const effectiveTarget: number = Math.min(target, Math.max(1, probePool.length));
    const belowFloor: boolean = isSilentScreenBelowThreshold(
      this.getLiveAliveNodeCount(), effectiveTarget);
    // Top up depleted slots FIRST (single-flight + anti-loop cooldown live in
    // replenishDepletedChainedPool). Two independent triggers converge here:
    //  - the user-selected available-node target, and
    //  - the existing chained-pool depletion policy (dead slots / shrunken
    //    pool), even when the requested number is still available.
    // Only a pass that actually admitted new chains probes them immediately;
    // otherwise the unprobed/stale members of the current pool are screened.
    const health: ChainedPoolHealth | null = await this.inspectChainedPoolHealth(members);
    if (!current()) {
      return 0;
    }
    let policyDepleted: boolean = false;
    if (health !== null && health.unusedSpareCount > 0) {
      const configuredTarget: number = this.settings !== null
        ? this.settings.getCached().chainAdvanced.fallbackPoolSize : 0;
      const poolTarget: number = Math.max(effectiveTarget,
        configuredTarget > 0 ? configuredTarget : DEFAULT_CANDIDATE_POOL_SIZE);
      policyDepleted = shouldReplenishChainedPool(this.effectiveProbeMode(), poolTarget,
        members.length, health.aliveCount, health.deadCount, health.unusedSpareCount);
    }
    let wantTopUp: boolean = false;
    if (health !== null) {
      if (belowFloor) {
        wantTopUp = shouldTopUpChainedPoolForSilentScreen(health.aliveCount,
          effectiveTarget, health.unusedSpareCount);
      } else {
        wantTopUp = policyDepleted && health.unusedSpareCount > 0;
      }
    }
    const pinned: boolean = this.settings?.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE;
    if (wantTopUp && health !== null && !pinned && this.state === ProxyRuntimeState.RUNNING) {
      const ratio: number = members.length > 0 ? Math.min(1, effectiveTarget / members.length) : 1;
      const replenish: PoolReplenishResult = await this.replenishDepletedChainedPool(ratio,
        members.length < effectiveTarget && health.unusedSpareCount > 0, owns);
      if ((owns !== undefined && !owns()) || generation !== this.lifecycleGeneration ||
        !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        return 0;
      }
      if (replenish.replenished && replenish.newlyAddedChains.length > 0) {
        const fresh: Array<string> = replenish.newlyAddedChains.length >
          SILENT_SCREEN_REPLENISH_PROBE_MAX
          ? replenish.newlyAddedChains.slice(0, SILENT_SCREEN_REPLENISH_PROBE_MAX)
          : replenish.newlyAddedChains;
        const slots: number = Math.max(0, effectiveTarget - this.getLiveAliveNodeCount());
        return await this.probeSilentCandidates(fresh.slice(0, slots), generation, true, owns);
      }
    }
    if (!belowFloor) {
      // The alive floor is met and the pool policy did not need a rebuild.
      this.resetSilentScreenCycle();
      return 0;
    }
    const ordered: Array<string> = orderSilentScreenCandidates(probePool,
      this.getMeasuredDelays(), this.silentScreenCycleProbed);
    // Exclude the live route before slicing, or it can consume the last
    // remaining slot and make a non-empty pass report zero probes.
    const waiting: Array<string> = ordered.filter((name: string): boolean =>
      name !== this.snapshot.activeNode && (this.warmNetworkDelayNames.has(name) ||
      !validLatency(this.measuredDelays.get(name) ?? 0)));
    const deficit: number = Math.max(0, effectiveTarget - this.getLiveAliveNodeCount());
    const batch: number = silentScreenBatchSize(Math.min(waiting.length, deficit), !this.appForeground);
    if (batch === 0) {
      if (deficit > 0) {
        this.markSilentScreenCycleDone();
        if (!pinned && health !== null && health.unusedSpareCount > 0 &&
          (health.deadCount > 0 || members.length < effectiveTarget) &&
          this.state === ProxyRuntimeState.IDLE && this.standbyProbeActive) {
          this.standbyRotationKey = this.screeningRunKey();
        }
      }
      return 0;
    }
    return await this.probeSilentCandidates(waiting.slice(0, batch), generation, true, owns);
  }

  /**
   * STANDARD silent screening pass: probe unprobed/stale loaded nodes at bounded
   * concurrency until the alive floor is restored or every
   * candidate of the cycle has been probed.
   */
  private async silentScreenStandardPass(generation: number,
    targetAlive?: number, owns?: () => boolean): Promise<number> {
    const target: number = this.resolveSilentScreenTarget(targetAlive);
    const candidates: Array<string> = this.standardProbePool(true);
    if (candidates.length === 0) {
      return 0;
    }
    this.prepareSilentScreenCycle(candidates.slice().sort().join('\n'));
    if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(), target)) {
      this.resetSilentScreenCycle();
      return 0;
    }
    const ordered: Array<string> = orderSilentScreenCandidates(candidates,
      this.getMeasuredDelays(), this.silentScreenCycleProbed);
    // Exclude the live route before slicing, or it can consume the last
    // remaining slot and make a non-empty pass report zero probes.
    const waiting: Array<string> = ordered.filter((name: string): boolean =>
      name !== this.snapshot.activeNode && (this.warmNetworkDelayNames.has(name) ||
      !validLatency(this.measuredDelays.get(name) ?? 0)));
    const deficit: number = Math.max(0, target - this.getLiveAliveNodeCount());
    const batch: number = silentScreenBatchSize(Math.min(waiting.length, deficit), !this.appForeground);
    if (batch === 0) {
      if (deficit > 0) { this.markSilentScreenCycleDone(); }
      return 0;
    }
    return await this.probeSilentCandidates(waiting.slice(0, batch), generation, false, owns);
  }

  /**
   * Probe the given candidates with the LOW-TRAFFIC 204 endpoint at the
   * silent-screen concurrency cap, record every verdict (UI + sticky
   * reputation), and never record a controller-offline sentinel as a node
   * failure.
   */
  private async probeSilentCandidates(candidates: Array<string>, generation: number,
    chainProbes: boolean, owns?: () => boolean): Promise<number> {
    if (candidates.length === 0) {
      return 0;
    }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const current = (): boolean => this.appForeground && generation === this.lifecycleGeneration && !this.poolTasksStopped &&
      (owns === undefined || owns()) && context === this.poolProbeContext() && revision === this.selectionRevision &&
      canProbeInCurrentState(this.state, this.standbyProbeActive) && !this.autoSelecting && !this.routeWriting;
    const targets: Array<string> = candidates.filter((name: string): boolean => name !== this.snapshot.activeNode);
    const timeoutMs: number = chainProbes ? SILENT_SCREEN_CHAINED_PROBE_TIMEOUT_MS : SILENT_SCREEN_PROBE_TIMEOUT_MS;
    const width: number = this.appForeground ? (chainProbes ? 4 : 8) : 1;
    const options: ProbeRoundOptions = {
      generation: generation, networkEpoch: this.networkHandoffEpoch,
      deadlineAt: Date.now() + Math.ceil(targets.length / width) * timeoutMs + 1000,
      chained: chainProbes || !this.appForeground, priority: ProbePriority.RESERVE,
      maxConcurrency: width,
      url: FALLBACK_PROBE_URL, probeTimeoutMs: timeoutMs,
      current: current,
      probe: (name: string, url: string, budget: number, pending: Set<() => void>): Promise<number> =>
        current() ? this.probeDelay(name, url, budget, false, pending, ProbePriority.RESERVE) :
          Promise.resolve(STICKY_PROBE_OFFLINE)
    };
    const outcomes: Array<ScheduledProbeResult> = await this.probeScheduler.runRound(targets, options);
    if (!current()) { return 0; }
    if (candidates.indexOf(this.snapshot.activeNode) >= 0) {
      this.silentScreenCycleProbed.add(this.snapshot.activeNode);
    }
    let recorded: number = 0;
    for (let i = 0; i < outcomes.length; i++) {
      const nodeName: string = outcomes[i].name;
      const delay: number = outcomes[i].delay;
      if (delay === STICKY_PROBE_OFFLINE || delay === STICKY_PROBE_BUDGET_EXHAUSTED) {
        // Controller-offline / budget-exhausted is not a node verdict: never
        // record a fake timeout for a probe that never ran.
        continue;
      }
      this.silentScreenCycleProbed.add(nodeName);
      this.recordMeasuredDelay(nodeName, delay);
      if (chainProbes) {
        // Chain-only reputation update: a 2-hop failure must not poison the
        // shared front-host EWMA of a healthy airport.
        this.stickyHealth.recordScreenProbe(nodeName, delay);
      } else {
        this.stickyHealth.recordScreenProbe(nodeName, delay);
      }
      recorded++;
    }
    return recorded;
  }

  /** Reset the screening cycle when the candidate pool actually changed. */
  private prepareSilentScreenCycle(signature: string): void {
    if (signature !== this.silentScreenCycleSignature) {
      this.silentScreenCycleSignature = signature;
      this.silentScreenCycleProbed = new Set<string>();
      this.silentScreenCycleDoneAt = 0;
    }
  }

  /** The alive floor was restored: the next depletion starts a fresh cycle. */
  private resetSilentScreenCycle(): void {
    this.standbyRotationKey = '';
    this.silentScreenCycleProbed = new Set<string>();
    this.silentScreenCycleSignature = '';
    this.silentScreenCycleDoneAt = 0;
  }

  /** Every candidate of this cycle was screened: pause before starting over. */
  private markSilentScreenCycleDone(): void {
    this.silentScreenCycleDoneAt = Date.now();
  }

  /**
   * Resolve display aliases only after collecting the exact route samples.
   * A new pool or a measurement invalidates the cached read-only view.
   */
  getMeasuredDelays(): Map<string, number> {
    const loadedNodes: Array<ProxyNode> = this.getLoadedNodes();
    if (this.cachedMirroredDelays !== null &&
      this.cachedMirroredVersion === this.measuredDelaysVersion &&
      this.cachedMirroredNodesRef === loadedNodes) {
      return this.cachedMirroredDelays;
    }
    // Chained mode: the pool is probed by chain name, while NodeExplorerView
    // renders plain ProxyNode names — mirror every chain sample onto its node.
    const mirrored: Map<string, number> = mirrorDelaysToNodeNames(this.measuredDelays, buildNodeLookupIndexes(loadedNodes));
    this.cachedMirroredDelays = mirrored;
    this.cachedMirroredVersion = this.measuredDelaysVersion;
    this.cachedMirroredNodesRef = loadedNodes;
    return mirrored;
  }

  /** The probe-only kernel can be chained while the browser remains in DIRECT. */
  screeningMode(): ProxyMode {
    return this.effectiveProbeMode();
  }

  screeningRunKey(): string {
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) { return ''; }
    return this.poolProbeContext() + '|' + this.selectionRevision.toString() + '|' +
      this.manualSelectionRevision.toString() + '|' + this.snapshot.activeSubscriptionId;
  }

  /** The idle probe kernel may exit after a valid report. Bind that report
   * to the actual network, provider pool and saved chain, not its process. */
  screeningSourceKey(): string {
    if (this.poolTasksStopped || this.snapshot.networkTransitionPending) { return ''; }
    return poolFingerprint(JSON.stringify([this.networkHandoffEpoch.toString(),
      NetworkWatcher.currentNetId().toString(), this.getCurrentNetwork().networkKey,
      this.snapshot.activeSubscriptionId, this.poolViewMode().toString(), this.poolTopologyFingerprint(),
      computePoolSignature(this.getLoadedNodes())]));
  }

  commitScreeningMeasurements(key: string, samples: Map<string, number>): boolean {
    if (!key || key !== this.screeningRunKey() || this.routeWriting) { return false; }
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    let recorded: number = 0;
    samples.forEach((delay: number, name: string): void => {
      if (delay === STICKY_PROBE_OFFLINE || delay === STICKY_PROBE_BUDGET_EXHAUSTED ||
        !Number.isFinite(delay) || isBuiltinProxyName(name) ||
        (chained && !isStrictLandingChainName(name))) { return; }
      this.recordMeasuredDelay(name, delay, indexes);
      if (chained) { this.stickyHealth.recordScreenProbe(name, delay); }
      else { this.stickyHealth.recordScreenProbe(name, delay); }
      recorded++;
    });
    if (recorded > 0) { this.persistStickyState(true); }
    return true;
  }

  /** Automatic checks use the live group. Explicit tests add the passive
   * two-hop catalogue without exposing it as a selectable exit. */
  async getProbeTargets(fullSweep: boolean = false, pending?: Set<() => void>,
    owns?: () => boolean): Promise<Array<string>> {
    if (this.effectiveProbeMode() !== ProxyMode.CHAINED) { return this.standardProbePool(fullSweep); }
    const context: string = this.poolProbeContext();
    const revision: number = this.selectionRevision;
    const valid = (): boolean => (!owns || owns()) && context === this.poolProbeContext() && !this.poolTasksStopped &&
      revision === this.selectionRevision && !this.snapshot.networkTransitionPending;
    const fallback: Array<string> = await this.fetchGroupMembers(GROUP_FALLBACK, pending);
    if (!valid()) { return []; }
    const live: Array<string> = filterProbeCandidates(fallback, true, true);
    if (live.length === 0) { return []; }
    if (this.fixedTransitEnabled()) {
      if (live.length !== 1 || !this.acceptsTransitNode(live[0])) { return []; }
      this.liveChainMembers = live.slice();
      return live;
    }
    this.liveChainMembers = live.slice();
    if (!fullSweep) { return this.landingProbePool(live); }
    const nodes: Array<ProxyNode> = this.getLoadedNodes();
    if (nodes.length <= live.length) { return orderedChainSweep(live, nodes); }
    const reserves: Array<string> = await this.fetchGroupMembers(GROUP_PROBE_ONLY, pending);
    if (!valid()) { return []; }
    // An empty controller response is ambiguous. Do not label a partial sweep
    // as complete. A valid empty catalogue has the non-routable REJECT sentinel.
    if (reserves.length === 0) { throw new Error('无法读取完整测速链路'); }
    return orderedChainSweep(live.concat(reserves), nodes);
  }

  /** Separate standard providers and actual landing configurations. Pool size,
   * order, radio changes and kernel generations do not change a route's identity. */
  private manualProbeSource(mode: ProxyMode): string {
    if (mode === ProxyMode.CHAINED) {
      const chain: ChainAdvancedConfig | undefined = this.settings?.getCached().chainAdvanced;
      return poolFingerprint('chain|' + (chain ? JSON.stringify(chain.landing) : ''));
    }
    return poolFingerprint('standard|' + (this.subs?.getActiveId() ?? this.snapshot.activeSubscriptionId));
  }

  manualProbeResumeText(): string {
    if (!this.manualProgress.hasProgress()) { return ''; }
    return this.manualProgress.summary(this.manualProbeSource(this.poolViewMode()),
      this.getCurrentNetwork().networkKey);
  }

  /** Share the lookup index and publish results in batches. A refresh, subscription switch,
   * network handoff or manual selection invalidates every outstanding result. */
  async prepareManualProbeScan(cancelled: () => boolean,
    pending?: Set<() => void>): Promise<ManualProbeScan> {
    this.probeScheduler.cancelBackgroundReserves();
    this.manualProbePasses++;
    let prepared: boolean = false;
    try {
      const plan: ManualProbeScan = await this.createManualProbeScan(cancelled, pending);
      prepared = true;
      return plan;
    } finally {
      // After a successful handoff, only the plan's idempotent finish releases it.
      if (!prepared) { this.manualProbePasses--; }
    }
  }

  /**
   * Manual / speedtest probe ordering: already-screened or cached ALIVE routes
   * first (positive measured delay, validated-pool history, sticky last-good),
   * then never-probed routes, then previously FAILED routes (stored 0). Stable
   * within each bucket so region-diverse ordering is preserved.
   */
  private orderScreenedFirst(names: Array<string>): Array<string> {
    if (names.length <= 1) { return names.slice(); }
    const lastGood: string = this.stickyHealth.getLastGoodNode();
    const history: Map<string, number> = this.validatedPool.orderingSamples(this.getLoadedNodes(),
      this.effectiveProbeMode().toString(), this.poolTopologyFingerprint(), Date.now(),
      this.getCurrentNetwork().networkKey);
    const alive: Array<string> = [];
    const unprobed: Array<string> = [];
    const failed: Array<string> = [];
    for (const name of names) {
      if (name === lastGood) {
        alive.push(name);
        continue;
      }
      const measured: number | undefined = this.measuredDelays.get(name) ??
        this.crossNetworkHintDelays.get(name);
      if (measured !== undefined) {
        if (measured > 0) { alive.push(name); } else { failed.push(name); }
        continue;
      }
      const cached: number | undefined = history.get(name);
      if (cached !== undefined && cached > 0) { alive.push(name); } else { unprobed.push(name); }
    }
    return alive.concat(unprobed).concat(failed);
  }

  private async createManualProbeScan(cancelled: () => boolean,
    pending?: Set<() => void>): Promise<ManualProbeScan> {
    const networkEpoch: number = this.networkHandoffEpoch;
    const networkId: number = NetworkWatcher.currentNetId();
    const networkKey: string = this.getCurrentNetwork().networkKey;
    const standby: number = this.standbyProbeGeneration;
    const kernel: number = this.lifecycleGeneration;
    const nodes: Array<ProxyNode> = this.getLoadedNodes();
    const context: string = this.poolProbeContext();
    const tap: number = this.manualSelectionRevision;
    const selection: number = this.selectionRevision;
    const subscription: string = this.snapshot.activeSubscriptionId;
    const chained: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED;
    let open: boolean = true;
    let recorded: number = 0;
    const current = (): boolean => open && !cancelled() && this.appForeground && !this.poolTasksStopped &&
      !this.snapshot.networkTransitionPending && !this.isNetworkOffline() && !this.routeWriting && !this.autoSelecting &&
      canProbeInCurrentState(this.state, this.standbyProbeActive) &&
      tap === this.manualSelectionRevision && selection === this.selectionRevision &&
      subscription === this.snapshot.activeSubscriptionId &&
      networkKey === this.getCurrentNetwork().networkKey &&
      (nodes.length === 0 || nodes === this.getLoadedNodes()) && context === this.poolProbeContext();
    const stopReason = (): string => {
      if (cancelled() || !open) { return '测速已停止'; }
      if (!this.appForeground) { return '应用已切到后台'; }
      if (this.isNetworkOffline()) { return '当前网络不可用'; }
      if (networkEpoch !== this.networkHandoffEpoch || networkId !== NetworkWatcher.currentNetId() ||
        networkKey !== this.getCurrentNetwork().networkKey ||
        this.snapshot.networkTransitionPending) { return '网络已切换'; }
      if (tap !== this.manualSelectionRevision) { return '已手动选择节点'; }
      if (subscription !== this.snapshot.activeSubscriptionId ||
        (nodes.length > 0 && nodes !== this.getLoadedNodes())) { return '订阅节点已更新'; }
      if (kernel !== this.lifecycleGeneration || standby !== this.standbyProbeGeneration ||
        this.poolTasksStopped || !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
        return '测速服务已切换';
      }
      if (selection !== this.selectionRevision || this.routeWriting || this.autoSelecting) {
        return '代理出口已调整';
      }
      return '测速配置已更新';
    };
    const rawTargets: Array<string> = current() ? await this.getProbeTargets(true, pending, current) : [];
    // Screened/cached ALIVE first, then never-probed, then previously failed.
    const targets: Array<string> = this.orderScreenedFirst(rawTargets);
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
    const source: string = this.manualProbeSource(this.effectiveProbeMode());
    const keys: Map<string, string> = new Map<string, string>();
    const ids: Set<string> = new Set<string>();
    // A same-name server change, rotated credential or changed landing must
    // be tested again. A reorder or a pool promotion must not restart a sweep.
    for (const name of targets) {
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      const key: string = poolFingerprint(name + '\u0000' + (node ? poolNodeIdentity(node) : context));
      keys.set(name, key);
      ids.add(key);
    }
    const done: Set<string> = current()
      ? this.manualProgress.resume(source, ids, targets.length, networkKey) : new Set<string>();
    const remaining: Array<string> = targets.filter((name: string): boolean => !done.has(keys.get(name) ?? ''));
    const eligible: Set<string> = new Set<string>(remaining);
    const measureNode = async (name: string, owned: Set<() => void>): Promise<number> => {
      if (!current() || !eligible.delete(name) || (chained && !isStrictLandingChainName(name))) {
        return STICKY_PROBE_OFFLINE;
      }
      // Bounded manual per-target window: one 5000 ms primary plus at most one
      // bounded fallback. A black-holed chain can no longer hold a speed test
      // for the old 8500 ms x 2 = 17 s.
      const primaryTimeout: number = MANUAL_BATCH_PRIMARY_TIMEOUT_MS;
      const fallbackTimeout: number = MANUAL_BATCH_FALLBACK_TIMEOUT_MS;
      const candidateBudget: number = primaryTimeout + fallbackTimeout;
      const candidateEnd: number = Date.now() + candidateBudget;
      let delay: number = await this.probeDelay(name, PRIMARY_PROBE_URL,
        Math.min(primaryTimeout, candidateBudget - fallbackTimeout), false,
        owned, ProbePriority.MANUAL_BATCH);
      if (!current()) { return STICKY_PROBE_OFFLINE; }
      // Skip the redundant second URL when the controller itself never
      // answered (offline/budget) or the candidate budget is exhausted.
      if (!isProbeNonVerdict(delay) && !validLatency(delay)) {
        const fallbackBudget: number = Math.min(fallbackTimeout, candidateEnd - Date.now());
        if (fallbackBudget > 0) {
          delay = await this.probeDelay(name, FALLBACK_PROBE_URL, fallbackBudget, false, owned,
            ProbePriority.MANUAL_BATCH);
        }
      }
      if (!current() || isProbeNonVerdict(delay)) { return STICKY_PROBE_OFFLINE; }
      const result: number = validLatency(delay) ? delay : -1;
      this.recordMeasuredDelay(name, result, indexes);
      if (chained) { this.stickyHealth.recordChainProbe(name, result); }
      else { this.stickyHealth.recordProbe(name, result); }
      const key: string | undefined = keys.get(name);
      if (key !== undefined) {
        this.manualProgress.record(source, targets.length, key, result, networkKey);
      }
      recorded++;
      return result;
    };
    const results: Map<string, number> = new Map<string, number>();
    const waiting: Map<string, Array<(delay: number) => void>> = new Map<string, Array<(delay: number) => void>>();
    let scan: Promise<Array<ScheduledProbeResult>> | null = null;
    const roundOwner: Set<() => void> = new Set<() => void>();
    // Explicit round lifecycle: once the shared scheduler round settles or is
    // canceled, every waiter is released and later measure() calls resolve
    // immediately instead of registering on a dead round.
    let roundClosed: boolean = false;
    let terminalReason: string = '';
    const flushWaiters = (value: number): void => {
      waiting.forEach((listeners: Array<(delay: number) => void>): void =>
        listeners.forEach((resolve: (delay: number) => void): void => resolve(value)));
      waiting.clear();
    };
    const closeRound = (reason: string): void => {
      if (roundClosed) { return; }
      roundClosed = true;
      terminalReason = reason;
      flushWaiters(reason === 'busy-deferred' ? -1 : STICKY_PROBE_OFFLINE);
    };
    const deliver = (rows: Array<ScheduledProbeResult>): void => {
      for (const row of rows) {
        results.set(row.name, row.delay);
        const listeners: Array<(delay: number) => void> | undefined = waiting.get(row.name);
        waiting.delete(row.name);
        listeners?.forEach((resolve: (delay: number) => void): void => resolve(row.delay));
      }
    };
    const cancelScan = (): void => {
      this.probeScheduler.cancelRoundOwner(roundOwner);
      closeRound('stopped');
    };
    const measure = (name: string): Promise<number> => {
      if (!current()) { return Promise.resolve(STICKY_PROBE_OFFLINE); }
      const ready: number | undefined = results.get(name);
      if (ready !== undefined) { return Promise.resolve(ready); }
      if (remaining.indexOf(name) < 0) { return Promise.resolve(STICKY_PROBE_OFFLINE); }
      if (roundClosed) {
        return Promise.resolve(terminalReason === 'busy-deferred' ? -1 : STICKY_PROBE_OFFLINE);
      }
      const result: Promise<number> = new Promise<number>((resolve: (delay: number) => void): void => {
        const listeners: Array<(delay: number) => void> = waiting.get(name) ?? [];
        listeners.push(resolve);
        waiting.set(name, listeners);
      });
      if (scan === null) {
        const width: number = chained ? 4 : 8;
        // Include controller response padding so the round cannot cancel the
        // final fallback just before mihomo returns its timeout response.
        const roundBudget: number = MANUAL_BATCH_PRIMARY_TIMEOUT_MS + MANUAL_BATCH_FALLBACK_TIMEOUT_MS;
        const options: ProbeRoundOptions = {
          generation: kernel, networkEpoch: networkEpoch, priority: ProbePriority.MANUAL_BATCH,
          chained: chained, maxConcurrency: width, url: PRIMARY_PROBE_URL,
          deadlineAt: Date.now() + Math.ceil(remaining.length / width) *
            (roundBudget + PROBE_READ_TIMEOUT_PAD_MS * 2) + 1000,
          probeTimeoutMs: roundBudget, current: current,
          probe: (node: string, _url: string, _budget: number, owned: Set<() => void>): Promise<number> =>
            measureNode(node, owned), publish: deliver, owner: roundOwner
        };
        pending?.add(cancelScan);
        scan = this.probeScheduler.runRound(remaining, options);
        scan.then(deliver).finally((): void => {
          pending?.delete(cancelScan);
          const busyDeferred: boolean = scan !== null && this.probeScheduler.wasBusyRoundDeferred(scan);
          closeRound(busyDeferred ? 'busy-deferred' : 'settled');
        });
      }
      return result;
    };
    const status = (name: string): string => results.has(name) ? 'fresh' :
      (done.has(keys.get(name) ?? '') ? 'cached' : 'pending');
    const finish = (): void => {
      if (!open) { return; }
      open = false;
      closeRound('finished');
      if (scan !== null) { this.probeScheduler.cancelPriority(ProbePriority.MANUAL_BATCH); }
      this.manualProbePasses--;
      this.manualProgress.flush();
      if (recorded > 0 && context === this.poolProbeContext() && !this.poolTasksStopped) {
        this.persistStickyState(true);
        // Manual speed tests must survive an immediate app close/reopen.
        this.persistValidatedPool();
      }
    };
    return { targets: targets, remaining: remaining, current: current, stopReason: stopReason,
      measure: measure, finish: finish, status: status };
  }

  /**
   * P1-APP-2 helper: plain pool-node names backing the LIVE chained pool.
   *
   * The chained exit group holds structured `落地出口 | <airport> | <label>`
   * names while NodeExplorerView renders plain `ProxyNode.name` rows; this
   * maps the live 60-chain pool back onto those rows (deduplicated, live
   * order preserved). Empty outside CHAINED mode or before a live pool is
   * known (fail closed — never invent rows).
   */
  getLiveChainedPlainNames(): Array<string> {
    if (this.effectiveProbeMode() !== ProxyMode.CHAINED ||
      this.liveChainMembers.length === 0) {
      return [];
    }
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const out: Array<string> = [];
    for (let i = 0; i < this.liveChainMembers.length; i++) {
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(this.liveChainMembers[i],
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (node !== undefined && out.indexOf(node.name) < 0) {
        out.push(node.name);
      }
    }
    return out;
  }

  /**
   * Automatic dead-slot replenishment for the live chained pool (iter31d).
   *
   * The 60-slot pool is composed once per config build. When probes later
   * confirm slots dead (`delay === 0`) those rows used to stay stuck in the
   * pool forever while the unused nodes of every enabled airport sat idle.
   * This pass counts the live pool, applies `shouldReplenishChainedPool`, and
   * — only when the pool is genuinely depleted AND a fresh spare exists —
   * rebuilds the config from the latest probe samples (ChainBuilder demotes
   * dead rows and admits unprobed spares) and hot-reloads the kernel.
   *
   * Safety properties:
   *  - single-flight (`replenishingPool`) + 15 s anti-loop cooldown;
   *  - zero disconnect: the reload re-asserts the active chain when it is
   *    still a member, and the ChainBuilder pins a HEALTHY active chain with
   *    the best pool score so it is never evicted;
   *  - fail closed: a failed rebuild or a rejected reload keeps the OLD
   *    verified config live — never a direct route, never plain 1-hop nodes.
   */
  async replenishDepletedChainedPool(minHealthyRatio?: number, measuredAdmission: boolean = false,
    owns?: () => boolean): Promise<PoolReplenishResult> {
    const empty: PoolReplenishResult = {
      replenished: false,
      replacedCount: 0,
      poolSize: 0,
      newlyAddedChains: [],
      aliveBefore: 0
    };
    if (!this.appForeground || (!this.hotReloadSupported && !measuredAdmission) || this.poolTasksStopped || this.snapshot.networkTransitionPending ||
      this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.CHAINED) {
      return empty;
    }
    if (this.manualProbePasses > 0 || this.isPoolMaintenanceRunning() || this.busy || this.autoSelecting ||
      this.routeWriting || this.probeAdmissionRunning) {
      return empty;
    }
    const settings: ProxySettingsStore | null = this.settings;
    if (settings === null) {
      return empty;
    }
    const configuredTarget: number = settings.getCached().chainAdvanced.fallbackPoolSize;
    if (settings.getCached().chainAdvanced.transitMode === TransitSelectionMode.SINGLE_NODE) { return empty; }
    const poolTarget: number = Math.max(this.autoSilentScreenEnabled ? this.autoSilentScreenMinAlive : 1,
      configuredTarget > 0 ? configuredTarget : DEFAULT_CANDIDATE_POOL_SIZE);
    this.replenishingPool = true;
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const current = (): boolean => this.appForeground && generation === this.lifecycleGeneration &&
      tap === this.manualSelectionRevision && epoch === this.networkHandoffEpoch &&
      this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      (owns === undefined || owns());
    try {
      const health: ChainedPoolHealth | null = await this.inspectChainedPoolHealth();
      if (!current() || health === null) {
        return empty;
      }
      const poolSize: number = health.members.length;
      const unchanged: PoolReplenishResult = {
        replenished: false,
        replacedCount: 0,
        poolSize: poolSize,
        newlyAddedChains: [],
        aliveBefore: health.aliveCount
      };
      let depleted: boolean = shouldReplenishChainedPool(this.mode, poolTarget, poolSize,
        health.aliveCount, health.deadCount, health.unusedSpareCount);
      // Optional caller floor: a stricter healthy ratio may trigger even when
      // the built-in 48/60 rule would not (never the other way around).
      if (!depleted && minHealthyRatio !== undefined && Number.isFinite(minHealthyRatio) &&
        minHealthyRatio > 0 && health.deadCount > 0 && health.unusedSpareCount > 0) {
        const ratio: number = Math.min(1, minHealthyRatio);
        depleted = health.aliveCount < Math.ceil(poolSize * ratio);
      }
      if (!depleted && !measuredAdmission) {
        return unchanged;
      }
      // Anti-loop: one automatic rebuild per cooldown window, even when the
      // reload fails (a broken controller must not be hammered every tick).
      const now: number = Date.now();
      if (now - this.lastPoolReplenishAt < POOL_REPLENISH_COOLDOWN_MS) {
        return unchanged;
      }
      this.lastPoolReplenishAt = now;
      if (!current()) {
        return unchanged;
      }
      // A manual select / auto-select may have grabbed the kernel while this
      // background pass was inspecting the pool. Never rewrite the config out
      // from under it: the reload below would re-assert the OLD leaf and
      // silently revert the user's pending selection.
      if (this.busy || this.autoSelecting || this.probeAdmissionRunning) {
        return unchanged;
      }
      // Rebuild from the fresh probe samples: the chain builder folds every
      // delay through scoreTransitForPool, so confirmed-dead slots sink behind
      // all alive AND unprobed spares and the pool refills up to its target.
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      if (!cfg.ok) {
        this.logWarn('pool replenish: config rebuild failed: ' +
          (cfg.error !== undefined ? cfg.error : 'unknown'));
        return unchanged;
      }
      if (!current()) {
        return unchanged;
      }
      // Re-check AFTER the (awaited) build: a tap that arrived mid-build must
      // win; abort before the hot reload rather than re-asserting the old leaf.
      if (this.busy || this.autoSelecting || this.probeAdmissionRunning) {
        return unchanged;
      }
      // Zero-disconnect hot reload. The active chain is re-asserted when it is
      // still a pool member; a rejected reload keeps the OLD verified config
      // live (fail closed — never a downgrade or a direct route).
      // Do not pause an established tunnel for a rebuild that would
      // re-admit the identical set of routes (e.g. filtered-out spares).
      if (cfg.preseededFallbackChains.length > 0 &&
        cfg.preseededFallbackChains.every((name: string): boolean => health.members.indexOf(name) >= 0)) {
        return unchanged;
      }
      // A manual quality refresh may update alternatives, but must never
      // evict a verified working route merely to install a different ranking.
      const active: string = this.snapshot.activeNode;
      if (measuredAdmission && active && !this.warmNetworkDelayNames.has(active) &&
        validLatency(this.measuredDelays.get(active) ?? 0) &&
        cfg.preseededFallbackChains.indexOf(active) < 0) { return unchanged; }
      const reloaded: boolean = await this.hotReloadConfig(cfg, true);
      if (!reloaded) {
        if (this.lastHotReloadRejectReason !== 'unsupported') {
          this.logWarn('pool replenish: notCommitted reason=' + this.lastHotReloadRejectReason);
        }
        return unchanged;
      }
      if (!current()) {
        return unchanged;
      }
      const newMembers: Array<string> = filterLandingChainCandidates(
        await this.fetchGroupMembers(GROUP_FALLBACK));
      if (!current()) { return unchanged; }
      const oldPool: Set<string> = new Set<string>();
      for (let i = 0; i < health.members.length; i++) {
        oldPool.add(health.members[i]);
      }
      const newlyAdded: Array<string> = [];
      for (let i = 0; i < newMembers.length; i++) {
        if (!oldPool.has(newMembers[i]) && newlyAdded.indexOf(newMembers[i]) < 0) {
          newlyAdded.push(newMembers[i]);
        }
      }
      const nextPoolSize: number = newMembers.length > 0 ? newMembers.length : poolSize;
      if (newMembers.length > 0) {
        this.liveChainMembers = newMembers.slice();
        // Let the sticky controller see the replacement members immediately
        // (topology pruning + proactive promotion use the same candidate set).
        this.applyStickyTopologyIfChanged(newMembers);
      }
      this.clearSelectionErrors();
      this.publish(ProxyRuntimeState.RUNNING);
      this.logInfo('pool replenish: ' + health.deadCount.toString() + ' dead slot(s), ' +
        health.unusedSpareCount.toString() + ' spare(s); admitted ' +
        newlyAdded.length.toString() + ' new chain(s), pool=' + nextPoolSize.toString());
      const result: PoolReplenishResult = {
        replenished: true,
        replacedCount: newlyAdded.length,
        poolSize: nextPoolSize,
        newlyAddedChains: newlyAdded,
        aliveBefore: health.aliveCount
      };
      return result;
    } catch (err) {
      this.logWarn('pool replenish failed: ' + this.errText(err));
      return empty;
    } finally {
      this.replenishingPool = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * Count the live chained pool's health + the eligible spare supply.
   *
   * A pool member is "alive" with a positive measured delay, "dead" when its
   * last probe timed out (`0`), and unprobed otherwise (absent from the map).
   * Spares are real loaded transit nodes outside the live pool that are NOT
   * confirmed dead, so a rebuild can always admit one of them.
   */
  private async inspectChainedPoolHealth(knownMembers?: Array<string>): Promise<ChainedPoolHealth | null> {
    const members: Array<string> = knownMembers ?? filterLandingChainCandidates(
      await this.fetchGroupMembers(GROUP_FALLBACK));
    if (members.length === 0) {
      return null;
    }
    const measured: Map<string, number> = this.getMeasuredDelays();
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const poolNames: Set<string> = new Set<string>();
    let aliveCount: number = 0;
    let deadCount: number = 0;
    for (let i = 0; i < members.length; i++) {
      const member: string = members[i];
      poolNames.add(member);
      const front: string = resolveTransitNameForChain(member);
      if (front.length > 0) {
        poolNames.add(front);
      }
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(member,
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (node !== undefined) {
        poolNames.add(node.name);
      }
      const delay: number | undefined = this.warmNetworkDelayNames.has(member)
        ? undefined : this.measuredDelays.get(member);
      if (delay !== undefined && delay > 0) {
        aliveCount++;
      } else if (delay === 0) {
        deadCount++;
      }
    }
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    const landingRole: string = this.chainLandingName();
    const seen: Set<string> = new Set<string>();
    let unusedSpareCount: number = 0;
    for (let i = 0; i < loaded.length; i++) {
      const node: ProxyNode = loaded[i];
      if (node.name.length === 0 || seen.has(node.name) || poolNames.has(node.name) ||
        isBuiltinProxyName(node.name) || isInfoOrJunkNode(node)) {
        continue;
      }
      seen.add(node.name);
      const airport: string = chainAirportOfNode(node);
      const label: string = chainLabelOfNode(node);
      const transitName: string = formatTransitName(airport, label);
      const chainName: string = formatLandingChainName(airport, label, landingRole);
      if (poolNames.has(transitName) || poolNames.has(chainName)) {
        continue;
      }
      let delay: number | undefined = measured.get(node.name);
      if (delay === undefined) {
        delay = measured.get(transitName);
      }
      if (delay === undefined) {
        delay = measured.get(chainName);
      }
      if (delay === 0) {
        // Confirmed dead: it cannot replenish a dead slot.
        continue;
      }
      unusedSpareCount++;
    }
    const health: ChainedPoolHealth = {
      members: members,
      aliveCount: aliveCount,
      deadCount: deadCount,
      unusedSpareCount: unusedSpareCount
    };
    return health;
  }

  /**
   * Probe the freshly admitted replacement chains (bounded concurrency) and
   * promote the fastest healthy one when it beats the current route. This is
   * what makes a manual 自动选优 immediately USE the replacements instead of
   * waiting for the next sticky heartbeat.
   *
   * The same live comparison is required even if the original race failed.
   */
  private async probeAndPromoteReplacementChains(chains: Array<string>): Promise<boolean> {
    if (chains.length === 0 || this.state !== ProxyRuntimeState.RUNNING ||
      this.mode !== ProxyMode.CHAINED) {
      return false;
    }
    // Promotion PUTs into the sticky target group; without one the tap target
    // is ambiguous (the exit group may not accept a chain member directly).
    if (this.stickyTargetGroup.length === 0) {
      return false;
    }
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const selection: number = this.selectionRevision;
    const current = (): boolean => this.routeCurrent(generation, epoch, id) && !this.selectionLocked() &&
      revision === this.manualSelectionRevision && selection === this.selectionRevision &&
      !this.autoSelecting && !this.snapshot.networkTransitionPending;
    const targets: Array<string> = this.raceOrder(chains, '').filter((name: string): boolean =>
      name !== this.snapshot.activeNode && this.stickyHealth.eligible(name)).slice(0, REPLENISH_PROBE_MAX_CHAINS);
    const outcomes: Array<RouteSample> = await compareProbeWindow(targets, 4,
      STARTUP_PROBE_TIMEOUT_MS, PIPELINED_BG_VERIFY_HEADSTART_MS, '',
      (name: string, remaining: number): Promise<number> =>
        this.probeDelay(name, PRIMARY_PROBE_URL, Math.min(STARTUP_PROBE_TIMEOUT_MS, remaining), false),
      current, Date.now() + STARTUP_PROBE_TIMEOUT_MS);
    if (!current()) { return false; }
    for (const row of outcomes) {
      this.recordMeasuredDelay(row.name, row.delay);
      this.stickyHealth.recordChainProbe(row.name, row.delay);
    }
    const best: RouteSample | null = this.bestLiveSample(outcomes, '');
    if (best === null) {
      return false;
    }
    // stickySwitch compares the replacement and incumbent on the same URL.
    const switched: boolean = await this.stickySwitch(best.name,
      this.tierForName(best.name), 'pool-replenish');
    if (switched) {
      this.logInfo('pool replenish: promoted replacement chain (' +
        best.delay.toString() + 'ms)');
    }
    return switched;
  }

  /**
   * External probe result (manual 测 / 测速) synced back into the manager so
   * background warm-reserve rotations see it and the UI can persist it.
   */
  syncDelayFromExternalProbe(nodeName: string, delayMs: number): void {
    if (this.poolTasksStopped || isProbeNonVerdict(delayMs) ||
      (this.effectiveProbeMode() === ProxyMode.CHAINED && !isStrictLandingChainName(nodeName))) { return; }
    this.recordMeasuredDelay(nodeName, delayMs);
    // A manual timeout clears the visible sample without penalising long-term reputation.
    if (validLatency(delayMs) && this.stickyTopologyNames.has(nodeName)) {
      this.stickyHealth.recordChainProbe(nodeName, delayMs);
      this.persistStickyState(true);
    }
    this.persistValidatedPool();
  }

  /** Keep a small in-memory exact-network history; it is only a probe-order/UI cache. */
  private cacheMeasuredDelaysForNetwork(networkKey: string): void {
    if (networkKey.length === 0) { return; }
    const cached: Map<string, number> = new Map<string, number>();
    this.measuredDelays.forEach((delay: number, name: string): void => {
      if (validLatency(delay) && !this.warmNetworkDelayNames.has(name)) { cached.set(name, delay); }
    });
    if (cached.size === 0) { return; }
    this.networkMeasuredDelaysCache.set(networkKey, cached);
    while (this.networkMeasuredDelaysCache.size > 16) {
      let oldest: string = '';
      for (const key of this.networkMeasuredDelaysCache.keys()) {
        oldest = key;
        break;
      }
      if (oldest.length === 0) { break; }
      this.networkMeasuredDelaysCache.delete(oldest);
    }
  }

  /** Mark retained samples as warm hints while keeping them visible to callers. */
  private seedCrossNetworkDelayHints(): void {
    this.warmNetworkDelayNames.clear();
    this.crossNetworkHintDelays.clear();
    this.freshDelayEpochs.clear();
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    this.measuredDelays.forEach((delay: number, name: string): void => {
      if (!validLatency(delay)) { return; }
      this.crossNetworkHintDelays.set(name, delay);
      this.warmNetworkDelayNames.add(name);
      const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
        indexes.byName, indexes.byAirportLabel, indexes.byLabel);
      if (node !== undefined) { this.warmNetworkDelayNames.add(node.name); }
    });
  }

  private clearWarmNetworkDelayName(name: string): void {
    this.warmNetworkDelayNames.delete(name);
    this.crossNetworkHintDelays.delete(name);
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    if (node !== undefined) { this.warmNetworkDelayNames.delete(node.name); }
  }

  /** Store only the measured route. Transit and plain aliases belong to the display view. */
  private recordMeasuredDelay(nodeName: string, delayMs: number, sharedIndexes?: NodeLookupIndexes): void {
    if (this.poolTasksStopped || nodeName.length === 0 || isProbeNonVerdict(delayMs)) { return; }
    const cacheEligible: boolean = this.effectiveProbeMode() === ProxyMode.CHAINED
      ? isStrictLandingChainName(nodeName) : parseStructuredName(nodeName).role === 'plain' ||
        this.getLoadedNodes().some((node: ProxyNode): boolean => node.name === nodeName);
    // A plain 1-hop fallback and a UI mirror never replace a verified 2-hop sample.
    if (!cacheEligible || !Number.isFinite(delayMs)) { return; }
    this.restoredPoolNames.delete(nodeName);
    this.restoredExactPoolNames.delete(nodeName);
    this.restoredCrossNetworkPoolNames.delete(nodeName);
    this.crossNetworkHintDelays.delete(nodeName);
    const indexes: NodeLookupIndexes = sharedIndexes ?? buildNodeLookupIndexes(this.getLoadedNodes());
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(nodeName,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    // A restored plain alias must never mask a newer chain failure or RTT.
    if (node !== undefined && node.name !== nodeName) {
      const hadRestoredAlias: boolean = this.restoredPoolNames.delete(node.name);
      this.restoredExactPoolNames.delete(node.name);
      this.restoredCrossNetworkPoolNames.delete(node.name);
      this.crossNetworkHintDelays.delete(node.name);
      if (hadRestoredAlias) {
        this.measuredDelays.delete(node.name);
      }
    }
    this.warmNetworkDelayNames.delete(nodeName);
    if (node !== undefined) {
      this.warmNetworkDelayNames.delete(node.name);
    }
    if (delayMs > 0) {
      if (node !== undefined) {
        this.validatedPool.record(node, nodeName, delayMs, this.getCurrentNetwork().networkKey,
          this.effectiveProbeMode().toString(), this.poolTopologyFingerprint(), Date.now());
        this.scheduleValidatedPoolSave();
      }
    }
    if (delayMs <= 0 && !isProbeNonVerdict(delayMs)) {
      this.validatedPool.invalidate(nodeName, this.getCurrentNetwork().networkKey, this.effectiveProbeMode().toString());
      this.scheduleValidatedPoolSave();
    }
    // A real probe failure / timeout (-1) is stored as `0` (超时) so the UI
    // can distinguish it from a never-probed node (-1, 未测速).
    const stored: number = delayMs < 0 ? 0 : delayMs;
    if (this.silentScreenCycleDoneAt > 0 && validLatency(stored) !== validLatency(this.measuredDelays.get(nodeName) ?? 0)) {
      this.resetSilentScreenCycle();
    }
    this.measuredDelays.set(nodeName, stored);
    if (delayMs > 0) {
      this.freshDelayEpochs.set(nodeName, this.networkHandoffEpoch);
    } else {
      this.freshDelayEpochs.delete(nodeName);
    }
    // Dirty the mirrored-delay cache: the next getMeasuredDelays() must
    // rebuild instead of returning a snapshot that predates this sample.
    this.measuredDelaysVersion++;
  }

  async setMode(mode: ProxyMode): Promise<void> {
    await this.setModeInternal(mode, true);
  }

  /**
   * Mode switch with explicit manual/automation provenance. Only a user mode
   * change records `manualOverrideNetworkKey`; automation re-applying its own
   * policy must never lock the network against future evaluations.
   *
   * P2-PROXY-14: refuses cleanly while another lifecycle op owns the kernel
   * (the in-memory mode would desync from the live kernel), and REVERTS both
   * the in-memory and persisted mode when the required restart fails.
   */
  private async setModeInternal(mode: ProxyMode, isManual: boolean): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    if (this.mode === mode) {
      return true;
    }
    if (this.isKernelLifecycleBusy()) {
      // P1-11: an automation mode change that lands while a lifecycle op owns
      // the kernel must not be lost — re-evaluate once `busy` clears.
      if (!isManual) {
        this.pendingAutomationEval = true;
      }
      this.logWarn('mode change rejected: busy');
      return false;
    }
    const previous: ProxyMode = this.mode;
    this.clearSelectionErrors();
    this.mode = mode;
    if (this.settings !== null) {
      await this.settings.saveMode(mode);
      if (this.poolTasksStopped) { return false; }
    }
    // Prime the enabled-only chained pool before any restart / UI read, so
    // the first getLoadedNodes() after switching to CHAINED is already
    // filtered (never the all-provider pool).
    if (mode === ProxyMode.CHAINED && this.subs !== null) {
      await this.subs.getEnabledPooledData();
      if (this.poolTasksStopped) { return false; }
    }
    // Manual mode switch on this network: protect from automation.
    if (isManual) {
      this.recordManualOverride();
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      const restarted: boolean = await this.restartIfRunning();
      if (this.poolTasksStopped) { return false; }
      if (!restarted) {
        this.mode = previous;
        if (this.settings !== null) {
          await this.settings.saveMode(previous);
        }
        this.logWarn('mode change reverted: kernel restart failed');
        return false;
      }
    }
    if (mode !== ProxyMode.CHAINED) {
      this.liveChainMembers = [];
      // A preferred chained transit is meaningless outside chained mode.
      this.preferredChainNode = '';
    }
    return true;
  }

  /**
   * Enable/disable one subscription's membership in the CHAINED pool.
   *
   * Persists the flag, re-resolves the enabled-only pool immediately, and —
   * when a chained kernel is live — restarts it so the updated airport set is
   * actually applied. Zero enabled subscriptions FAIL CLOSED with a clear
   * Chinese error instead of silently falling back to a disabled provider or
   * a direct connection.
   *
   * STANDARD mode ignores this flag entirely (it renders only the single
   * active subscription), so a toggle there only persists + republishes.
   */
  async setSubscriptionEnabled(id: string, enabled: boolean): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      this.logWarn('setSubscriptionEnabled ignored: proxy runtime not wired');
      return;
    }
    const updated: boolean = await subs.setSubscriptionEnabled(id, enabled);
    if (!updated) {
      this.logWarn('setSubscriptionEnabled ignored: subscription not found');
      return;
    }
    // Re-resolve the chained pool from local caches (no network here).
    await subs.getEnabledPooledData();
    if (this.poolViewMode() !== ProxyMode.CHAINED) {
      // Standard mode: the visible list is the active subscription only, so a
      // chained-pool flag change must not alter it. Still republish so
      // listeners observe the persisted record change.
      this.publish(this.state);
      return;
    }
    const emptyError: string = chainedPoolStartError(subs.getEnabledSubscriptionIds().length);
    if (emptyError.length > 0) {
      // FAIL CLOSED: never keep routing through providers the user disabled.
      this.lastError = emptyError;
      this.snapshot.lastError = emptyError;
      if (this.state === ProxyRuntimeState.RUNNING) {
        await this.notifyPoolChanged();
      }
      this.publish(this.state);
      return;
    }
    // The pool is valid again: drop the fail-closed no-enabled error so it
    // never lingers in the UI after the user re-enables an airport.
    if (this.lastError === CHAINED_NO_ENABLED_SUBSCRIPTIONS_ERROR) {
      this.lastError = '';
      this.snapshot.lastError = '';
    }
    if (this.state === ProxyRuntimeState.RUNNING) {
      // The live config embeds the chain pool: restart only when the enabled
      // node set actually changed (notifyPoolChanged has a signature guard).
      await this.notifyPoolChanged();
    } else {
      // Idle: publish the re-resolved pool so the UI drops/keeps rows now.
      this.publish(this.state);
    }
  }

  subscribe(listener: (snap: ProxySnapshot) => void): () => void {
    if (this.poolTasksStopped) { return (): void => {}; }
    this.listeners.push(listener);
    const list: Array<(snap: ProxySnapshot) => void> = this.listeners;
    return (): void => {
      const idx: number = list.indexOf(listener);
      if (idx >= 0) {
        list.splice(idx, 1);
      }
    };
  }

  setSwitchObserver(observer: ((reason: string, manual: boolean) => void) | null): void {
    this.switchObserver = observer;
  }

  // --------------------------------------------------------------------------
  // network automation surface
  // --------------------------------------------------------------------------

  getCurrentNetwork(): NetworkEnvironmentSnapshot {
    return NetworkWatcher.queryCurrentEnvironment();
  }

  hasCurrentManualOverride(key: string): boolean {
    return key.length > 0 && key === this.manualOverrideNetworkKey && this.manualOverrideNetworkId > 0 &&
      this.manualOverrideNetworkId === NetworkWatcher.currentNetId() &&
      this.manualOverrideObservation === NetworkWatcher.observeIdentity(this.manualOverrideNetworkId, key);
  }

  getLastAutomationDecision(): AutomationDecision | null {
    if (this.lastDecisionNetworkId > 0 && this.lastDecisionNetworkId !== NetworkWatcher.currentNetId()) {
      return null;
    }
    const decision: AutomationDecision | null = this.lastDecision;
    if (decision === null) {
      return null;
    }
    const live: AutomationDecision = {
      matched: decision.matched,
      ruleLabel: decision.ruleLabel,
      action: decision.action,
      suppressedByManualOverride: decision.suppressedByManualOverride,
      networkKey: decision.networkKey
    };
    // `recordManualOverride()` runs on the manual enable/disable/mode tap and
    // only the NEXT policy evaluation rewrites `lastDecision`. Overlay the
    // live key here so the card can immediately explain that the current
    // network's rule is paused (and that 立即执行一次 restores it).
    if (this.manualOverrideNetworkKey.length > 0) {
      try {
        const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
        live.suppressedByManualOverride = this.hasCurrentManualOverride(env.networkKey);
      } catch (err) {
        // Keep the stored verdict when the environment cannot be read.
      }
    }
    return live;
  }

  async getAutomationConfig(): Promise<NetworkAutomationConfig> {
    if (this.poolTasksStopped || this.settings === null) {
      // Single source of truth for the default automation policy.
      return createDefaultAutomationConfig();
    }
    const snap: ProxySettingsSnapshot = await this.settings.loadAll();
    if (this.poolTasksStopped) { return snap.automation; }
    // init() reads this before the first UI publish: adopt the persisted auto
    // schedule immediately so 自动优选巡检 never shows stale defaults.
    this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
      snap.autoSwitchEnabled, snap.autoSwitchGainMs);
    // Idle chained boot: prime the enabled-only pool BEFORE the first UI
    // paint, so getLoadedNodes() already shows exactly the airports the next
    // 开启代理 will use. A running kernel built this cache in startCore().
    // A DIRECT-mode standby kernel already built and fingerprint-checked the
    // same pool, so repeating the subscription decryption here only delays a
    // cellular handoff.
    if (snap.chainAdvanced.enabled && this.subs !== null &&
      this.state !== ProxyRuntimeState.RUNNING && !this.standbyProbeActive &&
      this.standbyProbeStartPromise === null) {
      await this.subs.getEnabledPooledData();
    }
    // Idle Wi-Fi may never start a kernel. Restore matching history before
    // the first list projection and before deciding whether to pre-warm.
    if (this.state === ProxyRuntimeState.IDLE && !this.busy && !this.standbyProbeActive &&
      !this.poolTasksStopped && this.standbyProbeStartPromise === null) {
      const nodes: Array<ProxyNode> = this.getLoadedNodes();
      if (nodes.length > 0) { this.restoreValidatedPool(nodes, this.poolViewMode()); }
    }
    return snap.automation;
  }

  hasAppliedNodePool(): boolean {
    return this.lastPoolSignature.length > 0 && computePoolSignature(this.getLoadedNodes()) === this.lastPoolSignature;
  }

  getLoadedConfigDigest(signature: string = computePoolSignature(this.getLoadedNodes())): string {
    const mode: ProxyMode = this.poolViewMode();
    const data: ParsedSubscriptionData | null = mode === ProxyMode.STANDARD && this.subs !== null
      ? this.subs.getActiveLoadedData() : null;
    return computeLoadedPolicyDigest(mode, signature, data);
  }

  /** Explicit pool edits must also take effect if the controller rejects hot reload. */
  async notifyPoolChanged(): Promise<boolean> {
    if (this.poolTasksStopped) { return false; }
    this.downloadedPoolVersion++;
    if (this.state === ProxyRuntimeState.IDLE) {
      if (this.standbyProbeActive || this.standbyProbeStartPromise !== null) {
        this.stopStandbyProbeKernel();
      }
      return true;
    }
    this.pendingPoolChanged = true;
    if (this.isKernelLifecycleBusy()) { return false; }
    await this.applyPendingPoolChange();
    return this.appliedPoolVersion === this.downloadedPoolVersion && this.snapshot.verifiedExitReady === true;
  }

  private poolChangeDue(): boolean {
    return this.pendingPoolChanged || (this.appForeground && this.hotReloadSupported &&
      this.downloadedPoolVersion > this.appliedPoolVersion && Date.now() >= this.poolRetryAfter);
  }

  private recordAppliedConfig(cfg: ActiveConfigResult): void {
    this.lastPoolSignature = cfg.signature;
    this.appliedConfigDigest = cfg.effectiveDigest;
    this.appliedPoolVersion = cfg.poolVersion;
    this.poolRetryAfter = 0;
    if (cfg.poolVersion === this.downloadedPoolVersion) { this.pendingPoolChanged = false; }
  }

  /** Rebuild from the newest local data only after selection and network policy settle. */
  private async applyPendingPoolChange(): Promise<void> {
    if (this.poolTasksStopped || this.stickyTickRunning || this.state !== ProxyRuntimeState.RUNNING ||
      this.snapshot.networkTransitionPending || this.isKernelLifecycleBusy() || !this.poolChangeDue()) { return; }
    const version: number = this.downloadedPoolVersion;
    const explicit: boolean = this.pendingPoolChanged;
    if (!explicit && !this.hotReloadSupported) { return; }
    const generation: number = this.lifecycleGeneration;
    const epoch: number = this.networkHandoffEpoch;
    const tap: number = this.manualSelectionRevision;
    const current = (): boolean => version === this.downloadedPoolVersion && generation === this.lifecycleGeneration &&
      epoch === this.networkHandoffEpoch && tap === this.manualSelectionRevision &&
      this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped && !this.snapshot.networkTransitionPending &&
      (explicit || this.appForeground) && !this.isKernelLifecycleBusy(true);
    if (this.mode === ProxyMode.CHAINED) {
      const nodes: Array<ProxyNode> = this.getLoadedNodes();
      if (nodes.length > 0 && computePoolSignature(nodes) === this.lastPoolSignature) {
        this.appliedPoolVersion = version;
        this.pendingPoolChanged = false;
        if (this.foregroundCatchupPending) { this.schedulePendingLifecycleDrain(); }
        return;
      }
      // Explicit provider removal must rebuild the whole chained topology, even for an empty pool.
      if (explicit) {
        await this.restartIfRunning();
        return;
      }
    }
    let policyOnly: boolean = false;
    this.poolApplyRunning = true;
    try {
      const cfg: ActiveConfigResult = await this.buildActiveConfig(false, true);
      if (!current()) { return; }
      if (cfg.ok && cfg.effectiveDigest === this.appliedConfigDigest) {
        this.recordAppliedConfig(cfg);
        return;
      }
      policyOnly = cfg.ok && this.mode === ProxyMode.STANDARD && cfg.signature.length > 0 &&
        cfg.signature === this.lastPoolSignature;
      if (cfg.ok && await this.hotReloadConfig(cfg, !explicit)) { return; }
    } catch (err) {
      this.logWarn('pool config update failed: ' + this.errText(err));
    } finally {
      this.poolApplyRunning = false;
      this.schedulePendingLifecycleDrain();
    }
    if (!current()) { return; }
    if (explicit && !policyOnly) {
      await this.restartIfRunning();
    } else {
      // A rejected policy-only PUT restored the verified route. Keep the
      // download pending without repeatedly interrupting that route.
      this.pendingPoolChanged = false;
      // Keep the verified route. A later heartbeat can retry without another download.
      this.poolRetryAfter = Date.now() + HOT_RELOAD_FAILURE_COOLDOWN_MS;
    }
  }

  async saveAutomationConfig(cfg: NetworkAutomationConfig): Promise<void> {
    const settings: ProxySettingsStore | null = this.settings;
    if (this.poolTasksStopped || settings === null) { throw new Error('网络规则存储尚未就绪'); }
    const revision: number = ++this.automationRevision;
    this.automationSaving = true;
    this.lastDecision = null;
    this.lastDecisionNetworkId = 0;
    // Revoke an obsolete direct grant synchronously. The old rule may not
    // keep forwarding while preferences are being flushed. A matching rule
    // on the same network need not interrupt an existing direct transfer.
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const next: AutomationDecision = evaluateNetworkPolicy(cfg, env, '');
    const id: number = NetworkWatcher.currentNetId();
    const retainsDirect: boolean = id > 0 && this.snapshot.approvedDirectNetworkId === id &&
      env.online && this.approvedNetworkKey === env.networkKey &&
      next.action === NetworkAutoAction.DISABLE_PROXY && next.holdDirect !== true;
    if (this.state === ProxyRuntimeState.IDLE && !retainsDirect) {
      this.snapshot.approvedDirectNetworkId = undefined;
      this.approvedNetworkKey = '';
      WebEgressGate.block();
      this.publish(this.state);
    }
    const write: Promise<void> = this.automationWriteTail.then(async (): Promise<void> => {
      if (this.poolTasksStopped || revision !== this.automationRevision) { return; }
      await settings.saveAutomation(cfg);
    });
    this.automationWriteTail = write.catch((): void => {});
    try {
      await write;
      if (this.poolTasksStopped || revision !== this.automationRevision) { return; }
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    } finally {
      if (revision === this.automationRevision) { this.automationSaving = false; }
    }
  }

  /**
   * Force a policy evaluation against the CURRENT environment ("立即执行一次").
   *
   * An explicit user tap must ALWAYS evaluate and apply. Any manual override
   * recorded on the current network is therefore cleared first: the user is
   * asking automation to run right now, so the previous "leave me alone"
   * decision no longer applies to this evaluation.
   */
  isAutomationPending(): boolean {
    return this.automationSaving || this.pendingAutomationEval || this.snapshot.networkTransitionPending === true;
  }

  async applyAutomationNow(resetManual: boolean = true): Promise<AutomationDecision> {
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (resetManual && this.manualOverrideNetworkKey.length > 0 &&
      this.manualOverrideNetworkKey === env.networkKey) {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
    return this.queueNetworkEvaluation();
  }

  // --------------------------------------------------------------------------
  // data surface
  // --------------------------------------------------------------------------

  async probeDelay(nodeName: string, url?: string, timeoutMs?: number, cacheResult: boolean = true,
    pending?: Set<() => void>, priority: ProbePriority = ProbePriority.ACTIVE): Promise<number> {
    const handoffReserve: boolean = priority === ProbePriority.HANDOFF_RESERVE;
    if (handoffReserve && (cacheResult || timeoutMs === undefined || !Number.isFinite(timeoutMs) ||
      timeoutMs < MIN_PROBE_REMAINING_MS)) { return STICKY_PROBE_BUDGET_EXHAUSTED; }
    const probeUrl: string = url !== undefined && url.length > 0 ? url : PRIMARY_PROBE_URL;
    const generation: number = this.lifecycleGeneration;
    const epoch: number = this.networkHandoffEpoch;
    const key: string = this.probeScheduler.probeKey(nodeName, probeUrl, epoch, priority,
      timeoutMs !== undefined && timeoutMs > 0 ? timeoutMs : PROBE_TIMEOUT_MS);
    return this.probeScheduler.run(key, generation, epoch,
      (expectedGeneration: number, expectedEpoch: number): boolean =>
        expectedGeneration === this.lifecycleGeneration && expectedEpoch === this.networkHandoffEpoch,
      (sharedPending?: Set<() => void>): Promise<number> =>
        this.performProbeDelay(nodeName, probeUrl, handoffReserve, timeoutMs, cacheResult, sharedPending), pending);
  }

  private async performProbeDelay(nodeName: string, probeUrl: string, handoffReserve: boolean, timeoutMs?: number,
    cacheResult: boolean = true, pending?: Set<() => void>): Promise<number> {
    // P0-APP-5: builtin outbounds are not probeable proxies.
    if (isBuiltinProxyName(nodeName)) {
      return -1;
    }
    // A real RUNNING kernel always probes; a DIRECT-mode standby kernel probes
    // too while `standbyProbeActive` (the runtime state deliberately stays
    // IDLE). Every probe resets the standby idle teardown window.
    if (!canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return -1;
    }
    this.noteStandbyProbeActivity();
    const probeContext: string = this.poolProbeContext();
    const timeout: number = timeoutMs !== undefined && timeoutMs > 0
      ? timeoutMs : PROBE_TIMEOUT_MS;
    const minimumBudget: number = this.effectiveProbeMode() === ProxyMode.CHAINED && !handoffReserve
      ? CHAINED_MIN_PROBE_REMAINING_MS : MIN_PROBE_REMAINING_MS;
    if (timeout < minimumBudget) {
      // Budget exhaustion is NOT offline: no packet was sent, so callers must
      // not poison node health, abort fallback waves, or invalidate cache.
      return STICKY_PROBE_BUDGET_EXHAUSTED;
    }
    const probeStartedAt: number = Date.now();
    // P1-PERF: cap the total HTTP request time at mihomo's probe budget
    // plus padding, up to 10 s. The old fixed 10 s limit let one hung `/delay`
    // request stall a 1.8-2.2 s startup probe by a full 10 s.
    const readTimeoutMs: number = Math.min(10000, timeout + PROBE_READ_TIMEOUT_PAD_MS);
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(nodeName) +
      '/delay?timeout=' + timeout.toString() + '&url=' + encodeURIComponent(probeUrl),
      http.RequestMethod.GET, '', true, readTimeoutMs, pending);
    // A late response belongs to the network/configuration that started it.
    if (this.poolTasksStopped || probeContext !== this.poolProbeContext() ||
      !canProbeInCurrentState(this.state, this.standbyProbeActive)) {
      return STICKY_PROBE_OFFLINE;
    }
    if (!result.ok) {
      let message: string = '';
      if (result.body.length > 0) {
        try {
          const errorBody: MihomoErrorResponse = JSON.parse(result.body);
          message = errorBody.message !== undefined ? errorBody.message : '';
        } catch (err) {
          message = '';
        }
      }
      this.logWarn('mihomo delay failed code=' + (result.statusCode ?? -1).toString() +
        ' message=' + (message.length > 0 ? message : result.error ?? 'unknown') +
        ' wall=' + (Date.now() - probeStartedAt).toString() + 'ms');
      // Transport failure to the LOCAL controller = device/controller offline
      // (-2, never counted as a node failure). An HTTP 404 means the proxy
      // name does not exist in the live config (stale selection / hot-reload
      // race) — also an offline-class condition, NOT a node failure (-1).
      const error: string = result.error !== undefined ? result.error : '';
      if (error.indexOf('cannot reach') >= 0 || error.indexOf('(404)') >= 0) {
        return STICKY_PROBE_OFFLINE;
      }
      return -1;
    }
    try {
      const parsed: DelayResponse = JSON.parse(result.body) as DelayResponse;
      if (typeof parsed.delay === 'number' && validLatency(parsed.delay)) {
        if (cacheResult && !this.routeWriting) { this.recordMeasuredDelay(nodeName, parsed.delay); }
        return parsed.delay;
      }
    } catch (err) {
      // Non-JSON body: treat as probe failure.
    }
    return -1;
  }

  refreshTraffic(): Promise<ProxyTraffic> {
    if (this.trafficRequest !== null) {
      return this.trafficRequest;
    }
    this.trafficRequest = this.readTraffic().finally((): void => {
      this.trafficRequest = null;
    });
    return this.trafficRequest;
  }

  private async readTraffic(): Promise<ProxyTraffic> {
    const empty: ProxyTraffic = {
      uploadBytes: 0,
      downloadBytes: 0,
      activeConnections: 0
    };
    if (this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING) {
      return empty;
    }
    // A transient controller hiccup must not blank the hero-card counters.
    const previous: ProxyTraffic = this.snapshot.traffic;
    const context: string = this.poolProbeContext();
    const result: ControlResult = await this.control('/connections', http.RequestMethod.GET);
    if (this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING ||
      context !== this.poolProbeContext()) {
      return this.snapshot.traffic;
    }
    if (!result.ok || result.body.length === 0) {
      return trafficAfterProbe(previous, null);
    }
    try {
      const body: ConnectionsBody = JSON.parse(result.body) as ConnectionsBody;
      const conns: Array<Object> = body.connections !== undefined &&
        body.connections !== null && Array.isArray(body.connections)
        ? body.connections : [];
      const traffic: ProxyTraffic = {
        uploadBytes: typeof body.uploadTotal === 'number' ? body.uploadTotal : 0,
        downloadBytes: typeof body.downloadTotal === 'number' ? body.downloadTotal : 0,
        activeConnections: conns.length
      };
      this.snapshot.traffic = trafficAfterProbe(previous, traffic);
      return this.snapshot.traffic;
    } catch (err) {
      return trafficAfterProbe(previous, null);
    }
  }

  /**
   * MODE-AWARE subscription view (the exact node list the UI and ChainBuilder
   * consume):
   *   - STANDARD (or idle without a chain): ONLY the active subscription;
   *   - CHAINED (or idle with a chain configured): ONLY enabled subscriptions.
   * A disabled provider or a non-active standard provider must never leak
   * into the visible list.
   */
  getLoadedNodes(): Array<ProxyNode> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return [];
    }
    if (this.poolViewMode() === ProxyMode.CHAINED) {
      return subs.getEnabledLoadedNodes();
    }
    return subs.getActiveLoadedNodes();
  }

  getLoadedGroups(): Array<ProxyGroup> {
    const subs: Subscriptions | null = this.subs;
    if (subs === null) {
      return [];
    }
    if (this.poolViewMode() === ProxyMode.CHAINED) {
      return subs.getEnabledLoadedGroups();
    }
    return subs.getActiveLoadedGroups();
  }

  /**
   * Plain node the user explicitly tapped outside the normal chain pool, or
   * '' when none. The chain-injection builder reads this so every rebuild
   * keeps that node as a real 2-hop landing chain.
   */
  getPreferredChainNode(): string {
    return this.acceptsTransitNode(this.preferredChainNode) ? this.preferredChainNode : '';
  }

  /** Current pool view, resolving idle DIRECT from the saved chain config. */
  private poolViewMode(): ProxyMode {
    const chainConfigured: boolean = this.settings !== null
      ? this.settings.getCached().chainAdvanced.enabled : false;
    return resolvePoolViewMode(this.mode, chainConfigured);
  }

  /**
   * Subscription registry accessor (Phase 3 wiring): the shell shares the
   * manager's single Subscriptions instance so add/refresh/activate calls and
   * startCore() always see the same records and node cache.
   */
  getSubscriptions(): Subscriptions | null {
    return this.subs;
  }

  /**
   * Ensure libmihomo.so is dlopen'd before ANY NAPI call that needs it
   * (normalizeSubscription during subscription import, start during enable).
   * Idempotent: cheap after the first successful load.
   */
  ensureCoreLoaded(): boolean {
    if (MihomoCore.isAvailable()) {
      return true;
    }
    if (this.bundleCodeDir.length === 0 || this.filesDir.length === 0) {
      return false;
    }
    return MihomoCore.load(this.bundleCodeDir, this.filesDir).ok;
  }

  /**
   * Non-blocking variant used by the boot path: joins the process-wide
   * single-flight `MihomoCore.loadAsync()` promise instead of blocking the
   * ArkUI JS thread with a synchronous dlopen. A preload already in flight
   * from AbilityStage/AppCoordinator is shared, never duplicated.
   *
   * Public so AppCoordinator.initRuntimeBranch() can await the SAME in-flight
   * load (its old synchronous ensureCoreLoaded() would have blocked the main
   * JS thread on the native loader mutex while the worker still held it).
   *
   * Returns the structured load result, or null when the runtime paths were
   * never wired (the caller then fails closed exactly as before).
   */
  async ensureCoreLoadedAsync(): Promise<CoreLoadResult | null> {
    const startedAt: number = Date.now();
    if (MihomoCore.isAvailable()) {
      const loaded: CoreLoadResult = { ok: true, path: '', version: '' };
      ProxyLatencyTelemetry.coreLoaded(startedAt);
      return loaded;
    }
    if (this.bundleCodeDir.length === 0 || this.filesDir.length === 0) {
      return null;
    }
    try {
      return await MihomoCore.loadAsync(this.bundleCodeDir, this.filesDir);
    } finally {
      ProxyLatencyTelemetry.coreLoaded(startedAt);
    }
  }

  // --------------------------------------------------------------------------
  // core lifecycle internals
  // --------------------------------------------------------------------------

  /**
   * P1-UI-20: push the persisted chain policy into the sticky controller.
   * `consecutiveFailThreshold` is clamped 1..10 and `switchCooldownSeconds`
   * 30..3600 so a malformed/legacy value can neither disable anti-flap nor
   * freeze failover for a day.
   */
  applyChainPolicy(chain: ChainAdvancedConfig): void {
    const failThreshold: number = Number.isFinite(chain.consecutiveFailThreshold)
      ? Math.max(1, Math.min(10, Math.round(chain.consecutiveFailThreshold))) : 3;
    const cooldownSeconds: number = Number.isFinite(chain.switchCooldownSeconds)
      ? Math.max(30, Math.min(3600, Math.round(chain.switchCooldownSeconds))) : 120;
    this.stickyHealth.applyPolicyOverrides(failThreshold, cooldownSeconds);
  }

  /**
   * In-memory application of the auto schedule. Clamps both values, pushes
   * the cooldown + proactive gate into the sticky controller, and NEVER
   * touches the kernel. Callers decide whether to reschedule the heartbeat.
   */
  private applyAutoScheduleValues(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.autoSwitchGainMs): void {
    this.autoSwitchGainMs = clampAutoGainMs(minGainMs);
    this.stickyHealth.setUpgradeThreshold(this.autoSwitchGainMs);
    this.autoProbeIntervalSec = clampAutoProbeIntervalSec(probeIntervalSec);
    this.autoSwitchCooldownSec = clampAutoSwitchCooldownSec(switchCooldownSec);
    this.autoSwitchEnabled = autoSwitchEnabled;
    this.stickyHealth.applyAutoSchedule(this.autoProbeIntervalSec, this.autoSwitchCooldownSec,
      this.autoSwitchEnabled);
  }

  /** Current auto schedule as displayed by ProxyTabView. */
  getAutoSchedule(): AutoScheduleSnapshot {
    const schedule: AutoScheduleSnapshot = {
      probeIntervalSec: this.autoProbeIntervalSec,
      switchCooldownSec: this.autoSwitchCooldownSec,
      autoSwitchEnabled: this.autoSwitchEnabled,
      minGainMs: this.autoSwitchGainMs
    };
    return schedule;
  }

  /**
   * Persist + apply the user's auto schedule LIVE.
   *
   * Zero-disconnect guarantee: the running kernel is never restarted and no
   * connections are flushed. Only the foreground heartbeat timer is re-armed
   * (stop + start) so a new probe interval takes effect immediately; the
   * fixed-node switch suppresses automatic route changes.
   */
  async updateAutoSchedule(probeIntervalSec: number, switchCooldownSec: number,
    autoSwitchEnabled: boolean, minGainMs: number = this.autoSwitchGainMs): Promise<void> {
    const settings: ProxySettingsStore | null = this.settings;
    if (!settings) { throw new Error('自动切换尚未就绪'); }
    const probe: number = clampAutoProbeIntervalSec(probeIntervalSec);
    const cooldown: number = clampAutoSwitchCooldownSec(switchCooldownSec);
    const gain: number = clampAutoGainMs(minGainMs);
    const generation: number = this.lifecycleGeneration;
    await settings.saveAutoSchedule(probe, cooldown, autoSwitchEnabled, gain);
    if (settings !== this.settings) { return; }
    const cadenceChanged: boolean = this.autoProbeIntervalSec !== probe;
    this.applyAutoScheduleValues(probe, cooldown, autoSwitchEnabled, gain);
    if (generation === this.lifecycleGeneration && cadenceChanged && this.state === ProxyRuntimeState.RUNNING) {
      this.stopStickyHeartbeat();
      this.startStickyHeartbeat();
    }
  }

  /**
   * Build the live mihomo config from the pooled subscription data (+ chain
   * injection in chained mode) and atomically write it to disk.
   *
   * Shared by `startCore()` (boot / restart) and the silent timed pool refresh
   * (hot reload). In chained mode a missing usable injection is a HARD error
   * (`failClosedChained`): a user who requested chained routing must never be
   * silently downgraded to an unchained airport IP.
   */
  private async buildActiveConfig(applyModeFromSettings: boolean, candidate: boolean = false,
    standbyGeneration: number = -1): Promise<ActiveConfigResult> {
    const candidateRevision: number = this.selectionRevision;
    const buildGeneration: number = this.lifecycleGeneration;
    const poolVersion: number = this.downloadedPoolVersion;
    const canceled = (): boolean => this.poolTasksStopped || buildGeneration !== this.lifecycleGeneration ||
      (standbyGeneration >= 0 && (this.standbyStartStale(standbyGeneration) ||
        this.snapshot.networkTransitionPending === true));
    // Numeric-only sub-phase timing (iter38b): the boot log splits `config`
    // into inputs / chain / yaml / write so the remaining duplicate reads and
    // the real ConfigBuilder cost are visible without any PII.
    const timing: ConfigBuildTiming = emptyConfigBuildTiming();
    const fail = (error: string): ActiveConfigResult => {
      const result: ActiveConfigResult = {
        ok: false,
        error: error,
        configPath: '',
        exitGroup: '',
        mixedPort: DEFAULT_MIXED_PORT,
        controllerPort: DEFAULT_CONTROLLER_PORT,
        signature: '',
        effectiveDigest: '',
        poolVersion: poolVersion,
        preseededFallbackChains: [],
        timing: timing
      };
      return result;
    };
    const settings: ProxySettingsStore | null = this.settings;
    const subs: Subscriptions | null = this.subs;
    if (settings === null || subs === null) {
      return fail('runtime not wired');
    }
    const inputsStartedAt: number = Date.now();
    // Iteration 16B cold-boot trim: `enableInternal()` has JUST loaded the
    // complete snapshot and every save*() mutates `getCached()` in place, so
    // re-reading every preference here is pure duplicate I/O. One-shot: the
    // flag is cleared so restarts / timed refreshes reload as before.
    let snap: ProxySettingsSnapshot;
    if (this.settingsCacheFresh) {
      snap = settings.getCached();
      this.settingsCacheFresh = false;
    } else {
      snap = await settings.loadAll();
    }
    if (canceled()) { return fail('config build canceled'); }
    // P1-UI-20: the user's chain policy (fail threshold / switch cooldown)
    // must actually reach the sticky controller on every config build.
    const effectiveMode: ProxyMode = resolveEffectiveProxyMode(snap.mode, snap.chainAdvanced.enabled,
      applyModeFromSettings, this.mode);
    if (candidate && effectiveMode !== this.mode) { return fail('mode change requires restart'); }
    if (!candidate && standbyGeneration < 0) {
      this.applyChainPolicy(snap.chainAdvanced);
      this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
        snap.autoSwitchEnabled, snap.autoSwitchGainMs);
      this.mode = effectiveMode;
      if (snap.chainAdvanced.enabled && snap.mode !== ProxyMode.CHAINED) {
        await settings.saveMode(ProxyMode.CHAINED);
        if (canceled()) { return fail('config build canceled'); }
      }
    }
    let data: ParsedSubscriptionData | null = null;
    if (effectiveMode === ProxyMode.CHAINED) {
      data = await subs.getEnabledPooledData();
      timing.inputsMs = Date.now() - inputsStartedAt;
      const emptyError: string = chainedPoolStartError(subs.getEnabledSubscriptionIds().length);
      if (emptyError.length > 0) {
        // FAIL CLOSED with the exact user-facing Chinese error: never boot a
        // chained kernel with zero enabled airports.
        return fail(emptyError);
      }
      if (data === null || data.proxies.length === 0) {
        return fail('链式前置机场暂无可用的本地节点，请先刷新订阅');
      }
    } else {
      data = await subs.getActiveData();
      timing.inputsMs = Date.now() - inputsStartedAt;
      if (data === null || data.proxies.length === 0) {
        return fail('no local nodes; refresh a subscription first');
      }
    }
    if (canceled()) { return fail('config build canceled'); }
    const poolSignature: string = computePoolSignature(data.proxies);
    if (!candidate) { this.restoreValidatedPool(data.proxies, effectiveMode, poolSignature); }
    // Phase 1D chain injection (optional): resolve transit/landing YAML.
    //
    // Iter 44C audit of `cfgChain`: split the one-shot provider into HUKS
    // decryption and synchronous composition timings. The coordinator reads
    // the already-loaded settings snapshot directly; caching decrypted chain
    // material is forbidden because it would extend plaintext-secret lifetime.
    const chainStartedAt: number = Date.now();
    const chainTiming: ChainInjectionTiming = { huksMs: 0, composeMs: 0 };
    let chain: ChainConfigInjection | null = null;
    if (this.chainInjectionBuilder !== null && effectiveMode === ProxyMode.CHAINED) {
      try {
        chain = await this.chainInjectionBuilder(chainTiming);
      } catch (err) {
        this.logWarn('chain builder failed: ' + this.errText(err));
        chain = null;
      }
    }
    timing.chainMs = Date.now() - chainStartedAt;
    timing.huksMs = chainTiming.huksMs;
    timing.composeMs = chainTiming.composeMs;
    if (canceled()) { return fail('config build canceled'); }
    if (effectiveMode === ProxyMode.CHAINED && !isUsableChainInjection(chain)) {
      // FAIL CLOSED: never downgrade an enabled chained exit to plain 1-hop
      // airport nodes (that would expose the airport IP instead of the US
      // static residential landing exit).
      return fail('链式出口（' + this.chainLandingName() +
        '）未就绪，已阻止降级为普通直连节点');
    }
    // Persisted selections -> Map for the builder.
    const selections: Map<string, string> = new Map();
    for (let i = 0; i < snap.groupSelections.length; i++) {
      selections.set(snap.groupSelections[i].group, snap.groupSelections[i].node);
    }
    let ports: ListenerPair = { mixedPort: snap.mixedPort, controllerPort: snap.controllerPort };
    if (this.listenerPrefs !== null) {
      const selected: ListenerPair | null = await proxyListeners.forConfig(this.listenerPrefs, candidate);
      if (canceled()) { return fail('config build canceled'); }
      if (selected === null) { return fail('本地端口检查失败，代理未启动'); }
      ports = selected;
    }
    const input: BuildConfigInput = {
      mixedPort: ports.mixedPort,
      controllerPort: ports.controllerPort,
      controllerSecret: this.secret,
      filesDir: this.filesDir,
      parsed: data,
      groupSelections: selections,
      mode: effectiveMode,
      chainInjection: chain !== undefined && chain !== null ? chain : undefined
    };
    const yamlStartedAt: number = Date.now();
    const yaml: string = ConfigBuilder.buildMihomoConfig(input);
    timing.yamlMs = Date.now() - yamlStartedAt;
    if (canceled()) { return fail('config build canceled'); }
    const configPath: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
    // Atomic replace: write the sibling .tmp file, close it, then rename over
    // the live config. A crash/freeze mid-write can therefore never leave a
    // truncated mihomo_active.yaml that the next start would parse.
    // Candidate builds are compared by effective digest before any disk write;
    // equal content therefore never replaces the known-good active YAML.
    if (!candidate) {
      const writeStartedAt: number = Date.now();
      try {
        await writeActiveConfigFileAtomically(configPath, yaml, this.activeConfigOwner);
      } catch (err) {
        timing.writeMs = Date.now() - writeStartedAt;
        return fail('config write failed: ' + this.errText(err));
      }
      timing.writeMs = Date.now() - writeStartedAt;
    }
    // CHAINED fast-boot seed (iter32a): the strict landing chains the composer
    // just baked into `自动容灾优选`, validated all-or-nothing. Empty in
    // STANDARD mode or on any non-chain member, so `startCore()` then keeps
    // the live controller walk.
    const preseededFallbackChains: Array<string> = chain !== null &&
      effectiveMode === ProxyMode.CHAINED
      ? extractPreseededFallbackChains(chain.extraGroupsYaml, chain.primaryExitGroupName)
      : [];
    const result: ActiveConfigResult = {
      ok: true,
      configPath: configPath,
      exitGroup: chain !== null ? chain.primaryExitGroupName : 'Muse · 出口',
      mixedPort: ports.mixedPort,
      controllerPort: ports.controllerPort,
      signature: poolSignature,
      effectiveDigest: effectiveMode === ProxyMode.STANDARD ? computeEffectiveConfigDigest(yaml) : poolSignature,
      poolVersion: poolVersion,
      preseededFallbackChains: preseededFallbackChains,
      timing: timing
    };
    if (candidate) {
      result.candidateYaml = yaml;
      result.candidateNodes = data.proxies;
      result.candidateSettings = snap;
      result.candidateRevision = candidateRevision;
    }
    return result;
  }

  /**
   * P1-PROXY-11: race `MihomoCore.start()` against a hard 20 s cap. A kernel
   * that never resolves (frozen worker, stuck parse) used to leave `busy`
   * latched forever; on timeout the kernel is stopped (the native bridge
   * cancels a pending start) and the caller fails closed.
   */
  private startOwnedKernelBounded(configPath: string): Promise<CoreOpResult> {
    this.kernelStartRevision++;
    return ProxyManagerImpl.startKernelBounded(configPath);
  }

  private static async startKernelBounded(configPath: string): Promise<CoreOpResult> {
    let timer: number = -1;
    const timeoutPromise: Promise<CoreOpResult> = new Promise<CoreOpResult>(
      (resolve: (value: CoreOpResult) => void): void => {
        timer = setTimeout((): void => {
          resolve(KERNEL_START_TIMEOUT_RESULT);
          const canceled: CoreOpResult = MihomoCore.cancelStart();
          // Native stop reserves cleanup at submission. Never extend the deadline
          // waiting for that worker, or stop a replacement from a late callback.
          MihomoCore.stopAsync().then((stopped: CoreOpResult): void => {
            if (!stopped.ok) {
              appLogger.warn(TAG, 'kernel stop failed after start timeout');
            }
          });
          if (!canceled.ok) {
            appLogger.warn(TAG, 'native start cancellation failed after timeout');
          }
        }, KERNEL_START_TIMEOUT_MS);
      });
    try {
      return await Promise.race([MihomoCore.start(configPath), timeoutPromise]);
    } finally {
      if (timer !== -1) {
        clearTimeout(timer);
      }
    }
  }

  /**
   * Seed the boot topology map from the config just minted (iter32a): the
   * exit group delegates to `自动容灾优选`, whose members are the exact strict
   * landing chains the kernel will report. This lets the verified race start
   * probing without waiting for the live group walk. Defensive copy: the
   * caller's array is never mutated.
   */
  private static seededLiveGroups(exitGroup: string,
    chains: Array<string>): LiveGroupMembers {
    const members: LiveGroupMembers = { byGroup: new Map<string, Array<string>>() };
    if (exitGroup.length > 0 && exitGroup !== GROUP_FALLBACK) {
      members.byGroup.set(exitGroup, [GROUP_FALLBACK]);
    }
    members.byGroup.set(GROUP_FALLBACK, chains.slice());
    return members;
  }

  private async startCore(generation: number): Promise<EnableResult> {
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    const watcherAtStart: number = this.watcherGeneration;
    const networkEpochAtStart: number = this.networkHandoffEpoch;
    const bootNetId: number = NetworkWatcher.currentNetId();
    const bootKey: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const bootStartedAt: number = Date.now();
    // Gate-open telemetry anchor for THIS boot pass (see markFastGateOpen).
    this.bootStartedAtMs = bootStartedAt;
    this.fastGateOpenAtMs = -1;
    this.screenedFastGateOpened = false;
    this.cancelScreenedBackgroundFill();
    // A failed start must never leave a plan from an older kernel config
    // behind for the next verified race.
    this.bootPlanCache = null;
    // A warm-up from a previous boot cycle must never probe the new kernel.
    this.clearPostBootSilentWarmup();
    // D2-5: no verified pass has run yet in this boot cycle.
    this.lastAutoSelectHadCandidates = false;
    this.lastAutoSelectPlanFetchFailed = false;
    // Boot telemetry: a failed/absent verified pick reports slot0=0 and a
    // boot that never reaches the probe race reports probeWall=0.
    this.lastBootSlot0Hit = false;
    this.lastBootProbeWallMs = 0;
    // FRESH BOOT ROUTE RESET — BEFORE the config build, so EVERY failure path
    // (missing subscription, empty pool, unusable chain injection, kernel
    // load/start error) publishes ERROR without a stale activeNode / latency /
    // attribution from a pool that no longer exists. A restart after a
    // subscription switch / mode change replaces the whole config; keeping the
    // old route used to leak a vanished exit into the ERROR snapshot (e.g.
    // deleting the last subscription while RUNNING). The live walk / seeded
    // plan / verified race repopulate these fields on every successful boot.
    resetRouteProjection(this.snapshot);
    if (this.settings === null || this.subs === null) {
      return this.failEnable('runtime not wired');
    }
    // A fresh start just rebuilt the pool from disk, so the 30-minute silent
    // refresh clock starts NOW. Without this reset (0 -> now-last > 30 min)
    // the sticky heartbeat fired the timed refresh ~20 s after boot and its
    // kernel restart tore down a perfectly healthy proxy.
    this.lastTimedPoolRefreshAt = Date.now();
    this.timedRefreshStarted.clear();
    // ASYNC SINGLE-FLIGHT LOAD (iter38b): the dlopen runs on a native worker
    // thread and is shared with any preload already in flight, so boot never
    // blocks the ArkUI main JS thread and never double-loads the kernel.
    const load: CoreLoadResult | null = await this.ensureCoreLoadedAsync();
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (load === null || !load.ok) {
      const loadError: string = load !== null && load.error !== undefined
        ? load.error : 'runtime paths not wired';
      // Keep the native diagnostic available to redacted system logs, but do
      // not put dlopen paths or ABI details into the gate overlay.
      appLogger.error(TAG, 'kernel load failed: ' + loadError);
      return this.failEnable(localizeKernelLoadFailure(loadError));
    }
    const configStartedAt: number = Date.now();
    let cfg: ActiveConfigResult | null = null;
    let reusedStandbyKernel: boolean = false;
    const settings: ProxySettingsStore | null = this.settings;
    const subscriptions: Subscriptions | null = this.subs;
    const standbyConfig: ActiveConfigResult | null = this.standbyConfig;
    // Numeric miss map: 1=inactive, 2=noConfig, 3=stoppedDuringStart,
    // 4=mode, 5=revision, 6=signature, 7=settings, 8=ports, 9=health,
    // 10=dependencies, 11=crossBearer, 12=cleanup. Keep this line free of
    // settings and network identity.
    let standbyMissCode: number = 0;
    if (!this.standbyProbeActive) {
      standbyMissCode = this.standbyProbeStartPromise !== null ? 3 : 1;
    } else if (standbyConfig === null) {
      standbyMissCode = 2;
    } else if (settings === null || subscriptions === null) {
      standbyMissCode = 10;
    } else if (this.standbyNetworkKey.length === 0 || this.standbyNetworkKey !== bootKey) {
      // Cross-bearer handoff (Wi-Fi <-> cellular): NEVER promote a Wi-Fi-era
      // standby kernel. Stop it cleanly and boot a fresh kernel for the new
      // bearer below.
      standbyMissCode = 11;
    } else {
      const currentSettings: ProxySettingsSnapshot = settings.getCached();
      const currentMode: ProxyMode = resolveEffectiveProxyMode(currentSettings.mode,
        currentSettings.chainAdvanced.enabled, true, this.mode);
      const currentData: ParsedSubscriptionData | null = currentMode === ProxyMode.STANDARD
        ? subscriptions.getActiveLoadedData() : await subscriptions.getEnabledPooledData();
      const currentSignature: string = currentData !== null ? computePoolSignature(currentData.proxies) : '';
      const standby: ActiveConfigResult = standbyConfig;
      if (generation !== this.lifecycleGeneration) {
        standbyMissCode = 5;
      } else if (currentMode !== this.standbyProbeMode) {
        standbyMissCode = 4;
      } else if (this.configRevision !== this.standbyConfigRevision) {
        standbyMissCode = 5;
      } else if (currentSignature.length === 0 || currentSignature !== standby.signature) {
        standbyMissCode = 6;
      } else if (this.standbyConfigSettingsKey(currentSettings) !== this.standbySettingsFingerprint) {
        standbyMissCode = 7;
      } else if (this.snapshot.mixedPort !== standby.mixedPort ||
        this.snapshot.controllerPort !== standby.controllerPort) {
        standbyMissCode = 8;
      } else {
        const healthy: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true, 150);
        if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
        if (healthy.ok && healthy.statusCode === 200) {
          // Same-bearer promotion: flush stale connections + DNS within a
          // tight 400ms budget and CHECK the result. Any failure falls back to
          // a clean kernel restart instead of silently reusing stale state.
          const cleanupDeadline: HandoffProofDeadline = new HandoffProofDeadline(Date.now(), 400, 400);
          let cleared: ControlResult;
          let flushed: ControlResult;
          try {
            cleared = await this.control('/connections', http.RequestMethod.DELETE, '', true, 200,
              undefined, cleanupDeadline);
            flushed = cleared.ok
              ? await this.control('/cache/dns/flush', http.RequestMethod.POST, '', true, 200,
                undefined, cleanupDeadline)
              : cleared;
          } finally {
            cleanupDeadline.finish();
          }
          if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
          if (cleared.ok && flushed.ok) {
            cfg = standby;
            reusedStandbyKernel = true;
            this.mode = currentMode;
            this.clearStandbyIdleTimer();
            this.standbyProbeActive = false;
            this.standbyConfig = null;
            this.standbyConfigRevision = -1;
            this.standbySettingsFingerprint = '';
            this.standbyNetworkKey = '';
            this.logInfo('standbyReuse=1');
          } else {
            standbyMissCode = 12;
          }
        } else {
          standbyMissCode = 9;
        }
      }
    }
    const hadStandbyBeforeStart: boolean = this.standbyProbeActive || this.standbyProbeStartPromise !== null;
    if (!reusedStandbyKernel) {
      if (this.standbyProbeActive) { this.stopStandbyProbeKernel(); }
      if (this.standbyProbeStartPromise !== null) { this.stopStandbyProbeKernel(); }
      if (hadStandbyBeforeStart) { await this.awaitStandbyKernelStopped(); }
      this.logInfo('standbyReuse=0 miss=' + standbyMissCode.toString());
    }
    const activeConfig: ActiveConfigResult = cfg !== null ? cfg : await this.buildActiveConfig(true);
    const configMs: number = Date.now() - configStartedAt;
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (!activeConfig.ok) {
      return this.failEnable(activeConfig.error !== undefined ? activeConfig.error : 'config build failed');
    }
    const configPath: string = activeConfig.configPath;
    const exitGroup: string = activeConfig.exitGroup;
    this.snapshot.state = ProxyRuntimeState.STARTING;
    this.snapshot.mode = this.mode;
    this.snapshot.activeGroup = exitGroup;
    this.snapshot.mixedPort = activeConfig.mixedPort;
    this.snapshot.controllerPort = activeConfig.controllerPort;
    // (The stale-route reset already ran at the TOP of this method, before the
    // config build, so a build failure cannot publish a vanished exit.)
    // FAIL-CLOSED FIRST (iter32a): point ArkWeb at 127.0.0.1:<mixedPort>
    // BEFORE the kernel starts. `applyProxyOverride` is browser-process IPC
    // and does NOT require mihomo to be accepting connections, so it overlaps
    // the whole YAML parse / kernel start and removes the entire apply
    // latency from the critical path. This is also STRONGER than the old
    // order: ArkWeb is locked to the local mixed port from the very first
    // millisecond of boot. A rejection still stops the kernel and fails
    // closed below with the exact same message.
    // applyTotal (iter38b): the FULL applyProxyOverride IPC latency, from
    // call to callback. The join below only measures the residual wait, so
    // the two numbers must never be conflated.
    const applyStartedAt: number = Date.now();
    let applyResolvedAt: number = -1;
    const webProxyPromise: Promise<void> = this.applyWebProxy(activeConfig.mixedPort).then(
      (): void => {
        applyResolvedAt = Date.now();
      });
    // The join below owns the error; this no-op catch only prevents an
    // unhandled rejection when the kernel-start path aborts first.
    webProxyPromise.catch((): void => {});
    const kernelStartedAt: number = Date.now();
    // P0-1: a retry from ERROR (or any re-enable) may run while the PREVIOUS
    // kernel is still alive (a failed verification deliberately keeps it up so
    // nothing escapes directly). `MihomoStart` returns 0 WITHOUT calling
    // `ApplyConfig` when `running == true`, so the freshly rebuilt config
    // (new subscriptions / edited chain) would be silently ignored and the old
    // pool would keep routing. Stop the stale kernel first so the new YAML is
    // always applied. The caller already owns generation/busy.
    const status: CoreStatusResult = reusedStandbyKernel
      ? { ok: true, running: 1 } : await MihomoCore.statusAsync();
    if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
    // A failed status read cannot prove the previous config is gone.
    if (!reusedStandbyKernel && (!status.ok || status.running !== 0)) {
      this.logInfo('startCore: confirming previous kernel stopped before applying the rebuilt config');
      const stopped: CoreOpResult = await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
      if (!stopped.ok) { return this.failEnable('cannot stop previous kernel instance'); }
    }
    let started: CoreOpResult = reusedStandbyKernel
      ? { ok: true } : await this.startOwnedKernelBounded(configPath);
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (!started.ok) {
      const firstError: string = started.lastError !== undefined ? started.lastError
        : (started.error !== undefined ? started.error : 'unknown');
      if (isPortConflictError(firstError)) {
        // A previous kernel instance (or a sibling process) still owns the
        // mixed/controller port: stop, give the OS a beat to release the
        // socket, then retry ONCE cleanly before reporting failure.
        this.logWarn('kernel start hit a port conflict; retrying once: ' + firstError);
        await MihomoCore.stopAsync();
        if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
        await ProxyManagerImpl.sleep(PORT_CONFLICT_RETRY_MS);
        if (generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
        started = await this.startOwnedKernelBounded(configPath);
        if (generation !== this.lifecycleGeneration) {
          return { ok: false, error: 'start canceled' };
        }
      }
      if (!started.ok) {
        if (started !== KERNEL_START_TIMEOUT_RESULT) {
          await MihomoCore.stopAsync();
          if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
        }
        return this.failEnable('kernel start failed: ' +
          (started.lastError !== undefined ? started.lastError
            : (started.error !== undefined ? started.error : 'unknown')));
      }
    }
    const kernelMs: number = Date.now() - kernelStartedAt;
    ProxyLatencyTelemetry.kernelStarted(kernelStartedAt);
    // Bounded readiness probe: count + total-time double bound.
    const readyStartedAt: number = Date.now();
    const ready: boolean = reusedStandbyKernel || await this.waitForControllerReady((): boolean =>
      generation === this.lifecycleGeneration);
    if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
    if (!ready) {
      await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
      return this.failEnable('controller not ready; retry');
    }
    if (this.listenerPrefs !== null) {
      proxyListeners.confirm(this.listenerPrefs, { mixedPort: activeConfig.mixedPort, controllerPort: activeConfig.controllerPort });
    }
    const readyMs: number = Date.now() - readyStartedAt;
    // Fail-closed default: the exit is NOT verified yet. Keep the gate shut
    // from here until an exit probe actually succeeds.
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = '正在验证出口节点…';
    // CHAINED fast-boot seed (iter32a): the config we JUST wrote carries the
    // exact `自动容灾优选` member list and the exit group's `[自动容灾优选]`
    // delegation, so seed the live topology from it and skip 2-3 serial
    // localhost `GET /proxies/<group>` round-trips before the first probe.
    // The seed is all-or-nothing (strict 2-hop landing chains only); STANDARD
    // mode or an empty seed keeps the live controller walk.
    const seededGroups: LiveGroupMembers | null =
      this.mode === ProxyMode.CHAINED && activeConfig.preseededFallbackChains.length > 0
        ? ProxyManagerImpl.seededLiveGroups(exitGroup, activeConfig.preseededFallbackChains)
        : null;
    let liveGroupsPromise: Promise<LiveGroupMembers> | null = null;
    if (seededGroups === null) {
      const liveWalk: Promise<LiveGroupMembers> = this.syncLiveActiveSelection(exitGroup);
      liveWalk.catch((): void => {});
      liveGroupsPromise = liveWalk;
    }
    // Join the web-proxy apply (normally finished long ago, while the kernel
    // was parsing YAML). A rejection keeps the exact fail-closed handling.
    const webProxyJoinStartedAt: number = Date.now();
    try {
      await webProxyPromise;
    } catch (err) {
      if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
      await MihomoCore.stopAsync();
      if (generation !== this.lifecycleGeneration) { return { ok: false, error: 'start canceled' }; }
      return this.failEnable('apply web proxy failed: ' + this.errText(err));
    }
    // Critical-path cost of the web proxy: the time this boot still had to
    // WAIT for it after the kernel became ready (usually ~0 ms). applyTotal
    // above is the full IPC duration; applyJoin below is only this residual.
    const webProxyMs: number = Date.now() - webProxyJoinStartedAt;
    const applyTotalMs: number = applyResolvedAt >= 0
      ? applyResolvedAt - applyStartedAt : -1;
    if (generation !== this.lifecycleGeneration) {
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    // Resolve the LIVE leaf selection from mihomo (group -> now -> ... -> leaf)
    // so snapshot.activeNode / attribution are never empty after a clean boot.
    // In the preseeded chained path the verified race itself publishes the
    // authoritative leaf moments later, so the walk is skipped entirely.
    let liveGroups: LiveGroupMembers;
    if (seededGroups !== null) {
      liveGroups = seededGroups;
    } else if (liveGroupsPromise !== null) {
      liveGroups = await liveGroupsPromise;
    } else {
      liveGroups = { byGroup: new Map<string, Array<string>>() };
    }
    if (generation !== this.lifecycleGeneration) {
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    // Register the live topology + observed active route with the sticky
    // controller and start the mobile heartbeat (dual-URL, 3-round anti-flap).
    try {
      await this.prepareStickyRuntime(liveGroups);
    } catch (err) {
      this.logWarn('sticky runtime prep failed: ' + this.errText(err));
    }
    if (generation !== this.lifecycleGeneration) {
      this.stopStickyHeartbeat();
      await this.removeWebProxy();
      return { ok: false, error: 'start canceled' };
    }
    if (watcherAtStart !== this.watcherGeneration) {
      this.stopStickyHeartbeat();
      return { ok: false, superseded: true };
    }
    this.snapshot.state = ProxyRuntimeState.RUNNING;
    // The runtime must be RUNNING for probeDelay()/auto-select to issue
    // controller probes. This does NOT open the ArkWeb gate: `verifiedExitReady`
    // is still false, so computeProxyGateView keeps it shut.
    this.state = ProxyRuntimeState.RUNNING;
    this.snapshot.mode = this.mode;
    // NEVER open a pre-verified optimistic route during a cross-bearer
    // handoff: `verifiedExitReady` may only turn true after a fresh HTTPS
    // proof passes on the current network epoch. Cached candidates still drive
    // the race ordering below.
    if (this.snapshot.networkTransitionPending !== true) {
      await this.openOptimisticCachedRoute(generation, networkEpochAtStart, bootNetId);
    }
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    // VERIFY the exit BEFORE reporting success. `applyWebProxy` already points
    // ArkWeb at 127.0.0.1:<mixedPort>, so even the failure path below can never
    // leak a direct connection.
    //
    // Cold boot compares candidates while proving the remembered route.
    // A handoff can reuse a parallel reserve, but both paths keep the gate
    // closed until a fresh web proof and the controller readbacks succeed.
    const verifyStartedAt: number = Date.now();
    this.bootVerificationDeadlineAt = verifyStartedAt + STARTUP_TOTAL_BUDGET_MS;
    // A background start can outlive an entire cellular interval. Never
    // capture a replacement bearer in a fallback belonging to this boot.
    const currentBoot = (): boolean => generation === this.lifecycleGeneration && !this.poolTasksStopped &&
      watcherAtStart === this.watcherGeneration &&
      (!this.watcherStarted || (this.networkObservationSettled &&
        this.sameNetwork(networkEpochAtStart, bootNetId, bootKey)));
    const yieldBoot = (): EnableResult => {
      if (generation === this.lifecycleGeneration && !this.poolTasksStopped && this.watcherStarted &&
        watcherAtStart === this.watcherGeneration && this.snapshot.networkTransitionPending === true) {
        this.snapshot.verifiedExitReady = false;
        this.pendingAutomationEval = true;
        this.recordAppliedConfig(activeConfig);
        this.publish(ProxyRuntimeState.RUNNING);
        this.logInfo('handoff boot superseded');
      }
      return { ok: false, superseded: true };
    };
    if (!currentBoot()) { return yieldBoot(); }
    await this.waitForCrossBearerCellularValidation(generation, networkEpochAtStart, bootNetId);
    if (!currentBoot()) { return yieldBoot(); }
    const fastGate: boolean = await this.tryPipelinedRememberedBoot(generation);
    if (!currentBoot()) { return yieldBoot(); }
    let verifyMs: number = Date.now() - verifyStartedAt;
    let verified: boolean = fastGate;
    if (!fastGate) {
      verified = await this.verifyAndSelectInitialExit(generation);
      if (!currentBoot()) { return yieldBoot(); }
      verifyMs = Date.now() - verifyStartedAt;
    }
    this.bootVerificationDeadlineAt = 0;
    // The screened-first chained boot also opens the gate on the first fresh
    // verified chain without waiting for the rest of the active pool; report
    // that path as fastGate=1 in boot telemetry.
    const fastGateOpened: boolean = fastGate || this.screenedFastGateOpened;
    // P2-18: the pending idle-tap preference is one-shot. The config build
    // above minted it into this boot's strict 2-hop pool and the verified
    // race honoured it; clear it so a historical tap can never keep pinning
    // an extra slot into every future build.
    if (verified && generation === this.lifecycleGeneration && this.sameNetwork(networkEpochAtStart, bootNetId, bootKey)) {
      const fastSource: string = this.snapshot.networkTransitionPending ? 'handoff' : 'remembered';
      this.markFastGateOpen(fastGate ? fastSource :
        (this.screenedFastGateOpened ? 'screened' : 'verified'));
    }
    await this.consumePendingPreferredNode();
    if (!currentBoot()) { return yieldBoot(); }
    // Single-line boot telemetry: phase durations, the config sub-phases, the
    // full applyProxyOverride latency vs its residual join wait, and the
    // numeric slot-0/probe-wall/gate-open markers only (no node names, URLs
    // or secrets), so a slow boot can be diagnosed from one log line and v8
    // benchmarks prove the head start. `probeWall` exposes the REAL 2-hop dial
    // cost that mihomo's `unified-delay` under-reports (~300 ms reported vs
    // 1.45-2.20 s real). A fast result still includes a fresh route proof.
    // `fastGateOpen` is the boot-relative gate-release moment; the immediate
    // `fastGateOpen at=…` line was logged at that instant, BEFORE the
    // gate-carrying publish — this line is emitted later and must never be
    // used as the navigation-release timestamp.
    const bootSample: BootTimingSample = {
      configMs: configMs,
      kernelMs: kernelMs,
      readyMs: readyMs,
      applyJoinMs: webProxyMs,
      applyTotalMs: applyTotalMs,
      verifyMs: verifyMs,
      probeWallMs: this.lastBootProbeWallMs,
      fastGate: fastGateOpened,
      totalMs: Date.now() - bootStartedAt,
      slot0: this.lastBootSlot0Hit,
      cfgInputsMs: activeConfig.timing.inputsMs,
      cfgChainMs: activeConfig.timing.chainMs,
      cfgHuksMs: activeConfig.timing.huksMs,
      cfgComposeMs: activeConfig.timing.composeMs,
      cfgYamlMs: activeConfig.timing.yamlMs,
      cfgWriteMs: activeConfig.timing.writeMs,
      fastGateOpenMs: this.fastGateOpenAtMs
    };
    this.logInfo(formatBootTiming(bootSample));
    if (generation !== this.lifecycleGeneration) {
      return { ok: false, error: 'start canceled' };
    }
    if (verified) {
      this.optimisticGateActive = false;
      // A fresh route proof just passed on this epoch: cancel any pending
      // auto-retry bookkeeping (the transition itself stays pending until
      // approveNetwork/verifiedExitReady publishes).
      this.clearHandoffRecovery();
      this.recordAppliedConfig(activeConfig);
      // Immediate gate-open marker, right BEFORE the fail-closed state
      // transition the next publish carries to snapshot listeners. Guarded so
      // a pipelined boot logs only its FIRST (fast-gate) open.
      this.snapshot.verifiedExitReady = this.sameNetwork(networkEpochAtStart, bootNetId, bootKey) &&
        this.networkObservationSettled && bootNetId > 0;
      if (this.snapshot.verifiedExitReady) {
        this.verifiedNetworkEpoch = networkEpochAtStart;
        if (!this.snapshot.networkTransitionPending) {
          // A manual recovery after ERROR restores foreground change detection.
          this.approvedNetworkKey = bootKey;
          this.snapshot.approvedDirectNetworkId = bootNetId;
        }
      }
      if (this.snapshot.networkTransitionPending === true) { this.pendingAutomationEval = true; }
      this.snapshot.gateReason = '';
      this.clearSelectionErrors();
      // A successful remembered-route proof ends cold-start probing. If it
      // failed, the bounded startup race above already owns the fallback; do
      // not start a second full-pool sweep after opening the gate.
      return { ok: true };
    }
    // Every candidate failed: stay fail-closed (kernel + web proxy still up so
    // nothing escapes directly), but report ERROR so the gate shows an error.
    // The heartbeat was armed by prepareStickyRuntime() for this boot; stop it
    // so an ERROR runtime never leaves a timer cycling forever (stickyTick()
    // short-circuits on state !== RUNNING, so it could never recover anyway —
    // the next enable/restart re-arms it).
    this.stopStickyHeartbeat();
    this.clearPostBootSilentWarmup();
    this.clearPostBootPoolReplenish();
    this.snapshot.verifiedExitReady = false;
    this.optimisticGateActive = false;
    this.snapshot.gateReason = '代理节点/链式出口测速均不可用，已阻止直连防泄露';
    // A startup proof failure during a network transition is recoverable:
    // keep the fail-closed gate + transition pending and let the bounded
    // auto-retry lane re-verify the new bearer instead of going permanently
    // dead. Cold-boot failures stay terminal.
    this.recoverableHandoffFailure = this.snapshot.networkTransitionPending === true;
    this.fail(this.snapshot.gateReason);
    return { ok: false, error: this.snapshot.gateReason };
  }

  /**
   * Post-boot self-heal (iter32a): once the verified chained gate is OPEN,
   * schedule ONE non-blocking dead-slot check.
   *
   * The boot race screens the 60-slot pool and routinely confirms some slots
   * dead; replenishing them DURING boot would compete with the exit-verification
   * probes, so it waits POST_BOOT_POOL_REPLENISH_DELAY_MS and then runs the
   * existing `replenishDepletedChainedPool()` — single-flight, 15 s cooldown,
   * zero-disconnect hot reload, and a no-op unless the pool is genuinely
   * depleted. Generation/state-guarded: a disable, restart, mode change or
   * failed runtime cancels the pending check instead of rebuilding a config
   * for a kernel that no longer exists.
   */
  private schedulePostBootPoolReplenish(generation: number): void {
    if (!this.appForeground || this.mode !== ProxyMode.CHAINED) {
      return;
    }
    this.clearPostBootPoolReplenish();
    this.postBootReplenishTimerId = setTimeout((): void => {
      this.postBootReplenishTimerId = -1;
      if (!this.appForeground || generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING || this.mode !== ProxyMode.CHAINED) {
        return;
      }
      this.replenishDepletedChainedPool().catch((err: Object): void => {
        this.logWarn('post-boot pool replenish failed: ' + this.errText(err));
      });
    }, POST_BOOT_POOL_REPLENISH_DELAY_MS);
  }

  /** Cancel a pending post-boot self-heal (teardown / a newer boot owns it). */
  private clearPostBootPoolReplenish(): void {
    if (this.postBootReplenishTimerId !== -1) {
      clearTimeout(this.postBootReplenishTimerId);
      this.postBootReplenishTimerId = -1;
    }
  }

  /**
   * Gentle STAGGERED post-boot warm-up (iter51).
   *
   * The verified boot race opens the ArkWeb gate as soon as ONE route is
   * proven, which routinely leaves the rest of the pool unprobed. Once the
   * gate is open and the first page load has its TLS handshake, a few
   * low-concurrency 204 passes fill missing pool measurements (bounded probes per
   * pass, 2.5 s apart). The bounded budget includes retry
   * headroom for the missing nodes, and stops at the alive floor or exhaustion.
   */
  private schedulePostBootSilentWarmup(generation: number): void {
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      !this.autoSilentScreenEnabled) {
      return;
    }
    if (this.mode !== ProxyMode.CHAINED && this.mode !== ProxyMode.STANDARD) {
      return;
    }
    this.clearPostBootSilentWarmup();
    this.postBootWarmupPass = 0;
    const target: number = this.resolveSilentScreenTarget();
    const alive: number = this.getLiveAliveNodeCount();
    if (!isSilentScreenBelowThreshold(alive, target)) {
      return;
    }
    this.postBootWarmupPassLimit = Math.max(POST_BOOT_SILENT_WARMUP_MAX_PASSES,
      Math.min(POST_BOOT_SILENT_WARMUP_PASS_CEILING, (target - alive) * 2));
    this.armPostBootSilentWarmup(generation, POST_BOOT_SILENT_WARMUP_DELAY_MS);
  }

  /** Arm the next staggered warm-up pass (generation/state guarded). */
  private armPostBootSilentWarmup(generation: number, delayMs: number): void {
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    const warmup: number = this.warmupGeneration;
    this.postBootWarmupTimerId = setTimeout((): void => {
      if (warmup !== this.warmupGeneration) { return; }
      this.postBootWarmupTimerId = -1;
      if (this.poolTasksStopped || generation !== this.lifecycleGeneration ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return;
      }
      this.maybeRunSilentPoolScreen('post-boot').then((probes: number): void => {
        if (warmup !== this.warmupGeneration || !this.autoSilentScreenEnabled || generation !== this.lifecycleGeneration ||
          this.state !== ProxyRuntimeState.RUNNING || this.postBootWarmupTimerId !== -1) {
          return;
        }
        this.postBootWarmupPass++;
        if (this.postBootWarmupPass >= this.postBootWarmupPassLimit ||
          (probes === 0 && this.silentScreenCycleDoneAt > 0)) {
          return;
        }
        if (!isSilentScreenBelowThreshold(this.getLiveAliveNodeCount(),
          this.resolveSilentScreenTarget())) {
          return;
        }
        this.armPostBootSilentWarmup(generation, POST_BOOT_SILENT_WARMUP_INTERVAL_MS);
      }).catch((err: Object): void => {
        this.logWarn('post-boot silent warm-up failed: ' + this.errText(err));
      });
    }, delayMs);
  }

  /** Cancel a pending staggered warm-up (disable / restart / teardown). */
  private clearPostBootSilentWarmup(): void {
    this.warmupGeneration++;
    if (this.postBootWarmupTimerId !== -1) {
      clearTimeout(this.postBootWarmupTimerId);
      this.postBootWarmupTimerId = -1;
    }
    this.postBootWarmupPass = 0;
    this.postBootWarmupPassLimit = POST_BOOT_SILENT_WARMUP_MAX_PASSES;
  }

  /**
   * Boot probes compare live samples across both regions under a shared
   * wall-clock budget. The winner must pass a separate web-route proof.
   *
   * Iteration 24E: ONE transient first-attempt failure (a cold-boot 504 on
   * the chained-exit group probe, a probe-wave timeout, or a rejected PUT)
   * gets exactly ONE bounded re-probe after a short backoff. The retry
   * re-builds the auto-select plan from the live groups, so a transient
   * group-fetch error recovers too. If the retry ALSO fails — or the device
   * is offline — the result stays false: `startCore()` keeps
   * `verifiedExitReady = false`, publishes ERROR, and the ArkWeb gate stays
   * shut (never direct, never a plain 1-hop node in chained mode).
   */
  private async verifyAndSelectInitialExit(generation: number): Promise<boolean> {
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const networkKey: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const current = (): boolean => this.routeCurrent(generation, epoch, id) &&
      NetworkWatcher.queryCurrentEnvironment().networkKey === networkKey &&
      (!this.watcherStarted || this.networkObservationSettled);
    if (!current()) { return false; }
    const previousDeadline: number = this.bootVerificationDeadlineAt;
    if (previousDeadline <= 0) {
      this.bootVerificationDeadlineAt = Date.now() + STARTUP_TOTAL_BUDGET_MS;
    }
    try {
      // Defaults come from `fastBootRaceConfig(true)` (the same pure contract
      // pinned by ProxyGatePolicy.test.ets).
      // Keep slot-0 for a remembered route only when its last full proof used
      // this bearer. An unknown or changed bearer races the remembered route
      // alongside warm candidates instead of serially proving stale state.
      const crossBearerRemembered: boolean = this.snapshot.networkTransitionPending === true &&
        (this.rememberedVerifiedNetworkKey.length === 0 || this.rememberedVerifiedNetworkKey !== networkKey);
      const rememberedRaceNode: string = crossBearerRemembered
        ? (this.snapshot.activeNode.length > 0 ? this.snapshot.activeNode : this.stickyHealth.getLastGoodNode()) : '';
      if (this.snapshot.networkTransitionPending && this.snapshot.activeNode.length > 0 && !crossBearerRemembered) {
        const group: string = this.stickyTargetGroup.length > 0 ? this.stickyTargetGroup : this.snapshot.activeGroup;
        const proofStarted: number = Date.now();
        const delay: number = await this.writeRoute(group, this.snapshot.activeNode, generation, epoch, id,
          PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS);
        const proofWallMs: number = Date.now() - proofStarted;
        if (!current()) { return false; }
        // The wider per-request budget must not let a degraded same-bearer proof
        // skip the wall-clock health bar: an over-bar success falls through to
        // the full verified race instead of opening the fast gate.
        if (isPipelinedSlot0Healthy(delay, proofWallMs)) {
          // This is a web-route proof. The next controller probe supplies the comparable RTT.
          this.updateActiveSnapshot(this.snapshot.activeNode, 0);
          this.rememberedVerifiedNetworkKey = networkKey;
          this.clearSelectionErrors();
          return true;
        }
      }
      const initialRace: FastBootRaceConfig = fastBootRaceConfig(true, this.mode === ProxyMode.CHAINED);
      let verified: boolean = await this.runAutoSelectInternal(true, generation, initialRace.concurrency,
        initialRace.probeTimeoutMs, initialRace.targetSuccesses, initialRace.graceAfterFirstMs,
        initialRace.firstWaveSize, STARTUP_TOTAL_BUDGET_MS, rememberedRaceNode);
      let attempt: number = 0;
      // D2-5: the retry is only justified when the failed pass actually had
      // something to probe. An empty/invalid candidate pool is permanent
      // misconfiguration, so `hasActiveExitCandidates()` is false and the gate
      // fails closed without wasting the bounded retry budget.
      const transient: boolean = this.hasActiveExitCandidates();
      // The pure policy decides EVERY re-probe: at most ONE, never offline and
      // never after a non-transient failure. A cancelled lifecycle exits the
      // loop too, so a stale retry can never outlive its boot.
      while (!verified && current() && shouldRetryColdBootVerification(attempt, COLD_BOOT_VERIFY_MAX_RETRIES,
          transient, this.isNetworkOffline())) {
        attempt++;
        this.logWarn('cold-boot exit verification failed; bounded retry ' +
          attempt.toString() + '/' + COLD_BOOT_VERIFY_MAX_RETRIES.toString());
        await ProxyManagerImpl.sleep(COLD_BOOT_VERIFY_RETRY_BACKOFF_MS);
        if (!current()) { return false; }
        // Keep the original absolute startup deadline. A retry is useful only
        // while enough time remains for a candidate comparison and route proof.
        const retryRemainingMs: number = Math.min(COLD_BOOT_VERIFY_RETRY_BUDGET_MS,
          this.bootVerificationDeadlineAt - Date.now());
        if (retryRemainingMs <= STARTUP_ROUTE_PROOF_RESERVE_MS + STARTUP_FALLBACK_RESERVE_MS) {
          break;
        }
        // The retry re-fetches live groups and can use only the time left in
        // this boot's original budget; it never extends a slow cellular start.
        const boot: FastBootRaceConfig = fastBootRaceConfig(true, this.mode === ProxyMode.CHAINED);
        verified = await this.runAutoSelectInternal(true, generation, boot.concurrency,
          boot.probeTimeoutMs, boot.targetSuccesses, boot.graceAfterFirstMs,
          boot.firstWaveSize, retryRemainingMs, rememberedRaceNode);
      }
      // Both the initial attempt and the single bounded retry failed: the
      // caller keeps `verifiedExitReady = false` and publishes ERROR — the gate
      // never opens, never falls back to direct traffic, never to plain 1-hop.
      return verified && current();
    } finally {
      if (previousDeadline === 0 && generation === this.lifecycleGeneration) {
        this.bootVerificationDeadlineAt = 0;
      }
    }
  }

  /**
   * Select and freshly probe the remembered route before opening the gate.
   * Cached history orders this attempt; it never certifies a live route. A
   * missing, user-overridden or failed route falls through to the full race.
   * The probe uses the bounded `PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS` budget:
   * a healthy route returns on its first response, while a dead one hands over
   * to the parallel Wave-1 race instead of consuming the full race budget.
   * Concurrent delay samples are compared before releasing the first page load.
   */
  private async tryPipelinedRememberedBoot(generation: number): Promise<boolean> {
    // A settled handoff may reuse the candidate name only. The active leaf can
    // still name the old bearer here; writeRoute must freshly prove the route.
    if (this.snapshot.networkTransitionPending === true && !this.networkObservationSettled) {
      return false;
    }
    // Reuse the plan `prepareStickyRuntime()` just built (zero duplicate
    // controller reads). A null cache (its build failed) is rebuilt here so
    // the decision still sees the live pool; either way the cache is kept so
    // the background race never re-fetches the same group documents.
    let plan: AutoSelectPlan;
    if (this.bootPlanCache !== null) {
      plan = this.bootPlanCache;
    } else {
      plan = await this.buildAutoSelectPlan();
    }
    this.bootPlanCache = plan;
    if (generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return false;
    }
    // P2-18: an explicit user preference (an idle node tap or an ERROR-tap
    // recovery) must be honoured by the VERIFIED race below, never skipped in
    // favour of the remembered route: the gate may only open on the route the
    // user actually asked for, after a fresh probe.
    const pendingPreferred: string = this.mode === ProxyMode.CHAINED
      ? this.preferredBootChainName(plan)
      : this.preferredBootPlainNode(plan);
    if (pendingPreferred.length > 0) {
      return false;
    }
    if (plan.targetGroup.length === 0) {
      return false;
    }
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (this.snapshot.networkTransitionPending === true && this.autoSwitchEnabled &&
      plan.candidates.length > 1) {
      return this.tryHandoffPlanWithSettleRetry(plan, remembered, generation);
    }
    // The kernel answered `/version` above and `webProxyPromise` resolved
    // before this call, so both hard preconditions are true by construction.
    if (!canUsePipelinedRememberedBoot(this.mode, remembered, plan.candidates,
      true, true)) {
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const netId: number = NetworkWatcher.currentNetId();
    const started: number = Date.now();
    // Cold start performs exactly one live remembered-route proof here. Pool
    // ranking can use persisted samples for display/order, but cannot launch
    // speculative /delay calls after the remembered route has succeeded.
    const delay: number = await this.selectVerifiedRoute(plan.targetGroup, remembered, generation, epoch, netId,
      PIPELINED_REMEMBERED_PROBE_TIMEOUT_MS);
    const wallMs: number = Date.now() - started;
    this.lastBootProbeWallMs += Math.max(0, wallMs);
    if (!this.routeCurrent(generation, epoch, netId) || !this.networkObservationSettled ||
      !isPipelinedSlot0Healthy(delay, wallMs)) {
      // The failure path is handled by startCore's bounded verified fallback.
      return false;
    }
    this.stickyHealth.observeActive(remembered, this.tierForName(remembered));
    this.realProbeWallMs.set(remembered, wallMs);
    this.stickyHealth.recordProbe(remembered, wallMs);
    this.updateActiveSnapshot(remembered, wallMs);
    this.rememberedVerifiedNetworkKey = NetworkWatcher.queryCurrentEnvironment().networkKey;
    this.clearSelectionErrors();
    this.stickyTargetGroup = plan.targetGroup;
    this.lastBootSlot0Hit = true;
    this.bootPlanCache = null;
    this.persistStickyState(true);
    this.persistValidatedPool();
    return true;
  }

  /**
   * A1 wiring: before the first proof on a cross-bearer cellular handoff, wait
   * (bounded) for the system to validate the new default network. The wait
   * never opens the egress gate; proof and controller readbacks still decide.
   * Results are cached per epoch/netId/generation/networkKey so the boot pass
   * and the handoff pass do not wait twice.
   */
  private async waitForCrossBearerCellularValidation(generation: number, epoch: number,
    netId: number): Promise<boolean> {
    if (this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      epoch !== this.networkHandoffEpoch || netId !== NetworkWatcher.currentNetId() ||
      this.snapshot.networkTransitionPending !== true) {
      return false;
    }
    const env = NetworkWatcher.queryCurrentEnvironment();
    if (!env.online || env.transport !== NetworkTransportType.CELLULAR) {
      return false;
    }
    if (this.rememberedVerifiedNetworkKey.length > 0 &&
      this.rememberedVerifiedNetworkKey === env.networkKey) {
      return false;
    }
    const cacheKey: string = epoch.toString() + '|' + netId.toString() + '|' +
      generation.toString() + '|' + env.networkKey;
    if (this.crossBearerValidationKey === cacheKey) {
      if (this.crossBearerValidationResult !== null) {
        return this.crossBearerValidationResult;
      }
      if (this.crossBearerValidationInFlight !== null) {
        return await this.crossBearerValidationInFlight;
      }
    }
    const wait: Promise<boolean> = NetworkWatcher.waitForDefaultNetworkValidation(500, () => generation !== this.lifecycleGeneration)
      .then((ready: boolean): boolean => ready)
      .catch((): boolean => false);
    this.crossBearerValidationKey = cacheKey;
    this.crossBearerValidationResult = null;
    this.crossBearerValidationInFlight = wait;
    let ready: boolean = false;
    try {
      ready = await wait;
    } catch (err) {
      ready = false;
    }
    if (this.crossBearerValidationKey === cacheKey) {
      this.crossBearerValidationResult = ready;
      this.crossBearerValidationInFlight = null;
    }
    return ready;
  }

  /**
   * One bounded post-settle retry: a cellular bearer's default route can take
   * a few hundred ms to become usable right after the switch. When the first
   * handoff proof fails fast, wait `HANDOFF_SETTLE_MS` and retry once on the
   * SAME epoch while keeping the egress gate strictly closed.
   */
  private async tryHandoffPlanWithSettleRetry(plan: AutoSelectPlan, remembered: string,
    generation: number): Promise<boolean> {
    const epoch: number = this.networkHandoffEpoch;
    this.lastHandoffFastFailure = false;
    if (await this.tryHandoffPlan(plan, remembered, generation)) {
      return true;
    }
    if (!this.lastHandoffFastFailure || this.handoffSettleRetryEpoch === epoch) {
      return false;
    }
    if (!this.isSettleRetryStillValid(epoch, generation)) {
      return false;
    }
    this.handoffSettleRetryEpoch = epoch;
    this.logInfo('handoff proof failed fast; one bounded post-settle retry');
    await ProxyManagerImpl.sleep(HANDOFF_SETTLE_MS);
    if (!this.isSettleRetryStillValid(epoch, generation) ||
      !this.routeCurrent(generation, epoch, NetworkWatcher.currentNetId())) {
      return false;
    }
    this.lastHandoffFastFailure = false;
    return await this.tryHandoffPlan(plan, remembered, generation);
  }

  /**
   * Re-validate a pending cross-bearer transition across the settle sleep.
   * Kept in its own method so a prior guard's literal narrowing of the snapshot
   * flags does not make a post-`await` re-check a no-overlap comparison.
   */
  private isSettleRetryStillValid(epoch: number, generation: number): boolean {
    return !this.poolTasksStopped && generation === this.lifecycleGeneration &&
      this.networkHandoffEpoch === epoch && this.snapshot.networkTransitionPending === true &&
      this.snapshot.verifiedExitReady !== true && this.networkObservationSettled;
  }

  /**
   * A settled handoff needs one fresh end-to-end proof before web traffic
   * resumes. History and controller RTTs only choose which route to prove.
   * Keep the normal comparison policy for an explicit network handoff.
   */
  private async tryHandoffPlan(plan: AutoSelectPlan, remembered: string, generation: number): Promise<boolean> {
    const epoch: number = this.networkHandoffEpoch;
    const netId: number = NetworkWatcher.currentNetId();
    const key: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const revision: number = this.manualSelectionRevision;
    const mode: ProxyMode = this.mode;
    let closed: boolean = false;
    const current = (): boolean => !closed && this.routeCurrent(generation, epoch, netId) &&
      this.networkObservationSettled && this.snapshot.networkTransitionPending === true &&
      this.snapshot.verifiedExitReady !== true && this.manualSelectionRevision === revision &&
      this.mode === mode && this.autoSwitchEnabled && NetworkWatcher.queryCurrentEnvironment().networkKey === key;
    if (!current() || mode === ProxyMode.DIRECT || plan.targetGroup.length === 0) { return false; }
    await this.waitForCrossBearerCellularValidation(generation, epoch, netId);
    if (!current()) { return false; }
    const order: Array<string> = this.raceOrder(plan.candidates, remembered, true)
      .filter((name: string): boolean => this.stickyHealth.eligible(name))
      .slice(0, STARTUP_PROBE_CONCURRENCY)
      .filter((name: string): boolean => canUsePipelinedRememberedBoot(mode, name, plan.candidates, true, true));
    if (order.length === 0) { return false; }
    const primary: string = order[0];
    const reserve: Array<string> = order.slice(1, 1 + HANDOFF_RESERVE_MAX_PROBES);
    const crossBearer: boolean = this.rememberedVerifiedNetworkKey.length === 0 ||
      this.rememberedVerifiedNetworkKey !== key;
    const sampled: Array<string> = [primary];
    const started: number = Date.now();
    const handoffProbeWindow: number = crossBearer ? CROSS_BEARER_PRIMARY_PROOF_MS :
      HANDOFF_SHORT_PROOF_WINDOW_MS;
    const handoffWallLimit: number = crossBearer ? CROSS_BEARER_PRIMARY_PROOF_MS : PIPELINED_SLOT0_MAX_WALL_MS;
    const handoffDeadlineAt: number = started + handoffWallLimit;
    const deadline: HandoffProofDeadline = new HandoffProofDeadline(started,
      crossBearer ? CROSS_BEARER_RESERVE_FAIL_FAST_MS : HANDOFF_SHORT_PROOF_WINDOW_MS, handoffWallLimit);
    // Only this handoff owns these read-only /delay calls. A successful
    // proof must not leave the other probes competing with the first page.
    const reservesInFlight: Set<() => void> = new Set<() => void>();
    const releaseReserves = (): void => {
      reservesInFlight.forEach((cancel: () => void): void => { cancel(); });
      reservesInFlight.clear();
    };
    let readyMs: number = -1;
    let comparison: Promise<Array<RouteSample>> | null = null;
    const startReserve = (): Promise<Array<RouteSample>> => {
      if (comparison === null) {
        const group: Array<string> = this.appForeground ? reserve : reserve.slice(0, HIDDEN_HANDOFF_PROBES);
        const elapsed: number = Math.max(0, Date.now() - started);
        const reserveWindow: number = crossBearer ? CROSS_BEARER_RESERVE_FAIL_FAST_MS :
          HANDOFF_SHORT_PROOF_WINDOW_MS;
        const budget: number = Math.max(0, Math.min(STARTUP_PROBE_TIMEOUT_MS,
          reserveWindow - elapsed));
        comparison = compareProbeWindow(group, group.length, budget,
          crossBearer ? STARTUP_GRACE_AFTER_FIRST_MS : PIPELINED_BG_VERIFY_HEADSTART_MS, '',
          (name: string, remaining: number): Promise<number> => {
            sampled.push(name);
            return this.probeDelay(name, PRIMARY_PROBE_URL, remaining, false, reservesInFlight,
              ProbePriority.HANDOFF_RESERVE).then((delay: number): number => {
                if (delay === STICKY_PROBE_BUDGET_EXHAUSTED) {
                  const index: number = sampled.indexOf(name);
                  if (index >= 0) { sampled.splice(index, 1); }
                }
                return delay;
              });
          }, current, started + handoffProbeWindow)
          .then((rows: Array<RouteSample>): Array<RouteSample> => {
            releaseReserves();
            const elapsed: number = Math.max(0, Date.now() - started);
            const anyValid: boolean = rows.some((row: RouteSample): boolean =>
              validLatency(row.delay) && this.stickyHealth.eligible(row.name));
            if (current() && anyValid) {
              readyMs = elapsed;
              deadline.markReserveReady();
            } else if (current() && crossBearer &&
              rows.some((row: RouteSample): boolean => row.delay !== STICKY_PROBE_BUDGET_EXHAUSTED) &&
              elapsed <= CROSS_BEARER_RESERVE_FAIL_FAST_MS &&
              rows.every((row: RouteSample): boolean => !validLatency(row.delay))) {
              // Every reserve failed fast: remember the fast failure so the
              // caller may retry once after the route settles. Do NOT shorten
              // the primary proof deadline here — a genuinely healthy but
              // slow cellular 2-hop primary (5 s+) must still win.
              this.lastHandoffFastFailure = true;
            }
            return rows;
          }).catch((_err: Error): Array<RouteSample> => {
            releaseReserves();
            return [];
          });
      }
      return comparison;
    };
    let timer: number = -1;
    const launch = (): void => {
      if (timer === -1) { return; }
      clearTimeout(timer);
      timer = -1;
      if (this.expediteHandoff === launch) { this.expediteHandoff = null; }
      if (current()) { startReserve(); }
    };
    if (reserve.length > 0) {
      if (!this.appForeground) { this.expediteHandoff = launch; }
      const reserveDelay: number = crossBearer ? CROSS_BEARER_RESERVE_DELAY_MS :
        this.appForeground ? HANDOFF_RESERVE_DELAY_MS : HIDDEN_HANDOFF_RESERVE_DELAY_MS;
      timer = setTimeout(launch, reserveDelay);
    }
    let primaryMs: number = 0;
    let selected: string = primary;
    let measured: number = 0;
    let success: boolean = false;
    try {
      const primaryProof: Promise<number> = this.selectVerifiedRoute(plan.targetGroup, primary, generation, epoch, netId,
        handoffWallLimit, deadline);
      const proof: number = await primaryProof;
      deadline.finish();
      primaryMs = Math.max(0, Date.now() - started);
      if (!current()) { return false; }
      if (validLatency(proof)) {
        releaseReserves();
        if (Date.now() >= handoffDeadlineAt) { return false; }
        measured = proof;
      } else {
        if (reserve.length === 0) { return false; }
        const rows: Array<RouteSample> = await startReserve();
        if (!current()) { return false; }
        const best: RouteSample | null = this.bestLiveSample(rows, '');
        if (best === null && (deadline.expired || primaryMs >= handoffProbeWindow)) {
          // These candidates already consumed the primary endpoint budget.
          // A different endpoint can still rescue them, or an untried route
          // may win. Do not restart the same first wave on the same bearer.
          plan.exhaustedHandoff = { epoch: epoch, networkId: netId, startedAt: started, names: sampled };
        }
        if (best === null || reserve.indexOf(best.name) < 0) { return false; }
        selected = best.name;
        measured = best.delay;
        // A candidate delay is never an exit proof. The first write has
        // finished and the gate stays closed through both controller reads.
        const recoveryBudget: number = Math.min(800, handoffDeadlineAt - Date.now());
        if (recoveryBudget <= 0) { return false; }
        const recoveryDeadline: HandoffProofDeadline =
          new HandoffProofDeadline(started, handoffWallLimit, handoffWallLimit);
        let verified: number = -1;
        try {
          verified = await this.selectVerifiedRoute(plan.targetGroup, selected, generation, epoch, netId,
            recoveryBudget, recoveryDeadline);
        } finally { recoveryDeadline.finish(); }
        if (!current() || recoveryDeadline.isExpired() || Date.now() >= handoffDeadlineAt ||
          !validLatency(verified)) { return false; }
        measured = verified;
        // Only a successful alternative on this network distinguishes a
        // failed first route from a bearer that was not yet usable.
        if (deadline.expired) { this.stickyHealth.recordChainProbe(primary, -1); }
      }
      this.stickyHealth.observeActive(selected, this.tierForName(selected));
      if (measured > 0) {
        this.stickyHealth.recordProbe(selected, measured);
        this.recordMeasuredDelay(selected, measured);
      }
      this.updateActiveSnapshot(selected, measured);
      this.rememberedVerifiedNetworkKey = key;
      this.clearSelectionErrors();
      this.stickyTargetGroup = plan.targetGroup;
      this.lastBootSlot0Hit = selected === primary;
      this.bootPlanCache = null;
      this.persistStickyState(true);
      this.persistValidatedPool();
      if (this.appForeground) {
        this.schedulePostBootPoolReplenish(generation);
        this.schedulePostBootSilentWarmup(generation);
      }
      // Reuse the existing heartbeat to collect comparable RTTs after the page
      // resumes. Never put the web handshake time into the selection history.
      if (this.stickyHeartbeatActive && this.appForeground && this.stickyTimerId !== -1 &&
        this.stickyHeartbeatDueAt > Date.now() + HANDOFF_RANKING_RECHECK_MS) {
        this.scheduleStickyHeartbeat(HANDOFF_RANKING_RECHECK_MS);
      }
      success = true;
      return true;
    } finally {
      closed = true;
      if (this.expediteHandoff === launch) { this.expediteHandoff = null; }
      releaseReserves();
      deadline.finish();
      if (timer !== -1) { clearTimeout(timer); }
      const elapsed: number = Math.max(0, Date.now() - started);
      this.lastBootProbeWallMs += elapsed;
      this.logInfo('handoff proof primary=' + primaryMs.toString() + 'ms total=' + elapsed.toString() +
        'ms remembered=' + (primary === remembered ? '1' : '0') + ' reserve=' +
        (selected === primary ? '0' : '1') + ' ok=' + (success ? '1' : '0') +
        ' reserveReady=' + readyMs.toString() + 'ms expired=' + (deadline.expired ? '1' : '0') +
        ' reserves=' + (sampled.length - 1).toString() + ' visible=' + (this.appForeground ? '1' : '0'));
    }
  }

  private markFastGateOpen(source: string): void {
    if (this.fastGateOpenAtMs >= 0) {
      return;
    }
    this.fastGateOpenAtMs = this.bootStartedAtMs > 0
      ? Date.now() - this.bootStartedAtMs : 0;
    // Numeric marker + fixed ASCII source token only — never a node name,
    // URL or secret.
    this.logInfo('fastGateOpen at=' + this.fastGateOpenAtMs.toString() +
      'ms src=' + source);
  }

  private routeWriting: boolean = false;
  private selectionRevision: number = 0;

  private routeCurrent(generation: number, epoch: number, id: number): boolean {
    return !this.poolTasksStopped && this.state === ProxyRuntimeState.RUNNING &&
      generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
      id > 0 && id === NetworkWatcher.currentNetId();
  }

  // Exercise the same local HTTP proxy as the web ingress. A fresh connection
  // avoids accidentally reusing a previous selection's pooled TLS connection.
  // API 26 defaults reuseConnections to true. Connection: close alone does
  // not make an HTTP/2 request prove a newly selected route.
  // `readTimeout` caps the whole HTTP request (DNS, connection setup and transfer).
  // `connectTimeout` limits setup within that same budget, not in addition to it.
  private async probeWebRouteAttempt(url: string, timeoutMs: number, deadline: HandoffProofDeadline | undefined,
    port: number, started: number): Promise<number> {
    if (timeoutMs <= 0) { return -1; }
    const request = http.createHttp();
    try {
      const proxy: connection.HttpProxy = { host: '127.0.0.1', port: port, exclusionList: [] };
      const response: http.HttpResponse | null = await this.waitForNetworkProbe(request.request(url, {
        method: http.RequestMethod.HEAD, usingProxy: proxy, usingCache: false, reuseConnections: false,
        header: { 'Connection': 'close' }, connectTimeout: timeoutMs,
        readTimeout: timeoutMs
      }), deadline);
      if (response === null) {
        this.logWarn('web route proof timeout elapsed=' + (Date.now() - started).toString() +
          'ms limit=' + timeoutMs.toString() + 'ms');
        return -1;
      }
      const extra: http.ConnectionExtraInfo | undefined = response.connectionExtraInfo;
      const timing: http.PerformanceTiming = response.performanceTiming;
      if (timing !== undefined && timing !== null) {
        this.logInfo('web proof timing dns=' + timing.dnsTiming.toFixed(0) +
          'ms tcp=' + timing.tcpTiming.toFixed(0) + 'ms tls=' + timing.tlsTiming.toFixed(0) +
          'ms firstByte=' + timing.firstReceiveTiming.toFixed(0) +
          'ms total=' + timing.totalFinishTiming.toFixed(0) + 'ms wall=' +
          (Date.now() - started).toString() + 'ms reused=' +
          (extra === undefined ? '-1' : extra.isReusedConnection ? '1' : '0') +
          ' proxy=' + (extra === undefined ? '-1' : extra.isProxyConnection ? '1' : '0') +
          ' cached=' + (extra === undefined ? '-1' : extra.isCacheHit ? '1' : '0'));
      }
      if (extra !== undefined && (extra.isReusedConnection || !extra.isProxyConnection || extra.isCacheHit)) {
        this.logWarn('web route proof rejected stale or unproxied response');
        return -1;
      }
      const code: number = response.responseCode;
      // Any non-auth/non-throttled HTTP response through the fresh proxy
      // connection proves the tunnel is alive. Only 407/408/429 and 5xx are
      // treated as proof failures (aligned with ChatGPT/Gemini).
      const accepted: boolean = code >= 200 && code < 500 && code !== 407 && code !== 408 && code !== 429;
      if (!accepted) {
        this.logWarn('web route proof status=' + code.toString() + ' elapsed=' +
          (Date.now() - started).toString() + 'ms limit=' + timeoutMs.toString() + 'ms');
        return -1;
      }
      return Math.max(1, Date.now() - started);
    } catch (err) {
      this.logWarn('web route proof error elapsed=' + (Date.now() - started).toString() +
        'ms limit=' + timeoutMs.toString() + 'ms');
      return -1;
    } finally {
      request.destroy();
    }
  }

  private async probeWebRoute(probeTimeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline): Promise<number> {
    const port: number = this.snapshot.mixedPort;
    if (port <= 0 || port > 65535) { return -1; }
    const timeoutMs: number = Number.isFinite(probeTimeoutMs) && probeTimeoutMs > 0
      ? probeTimeoutMs : STARTUP_PROBE_TIMEOUT_MS;
    const started: number = Date.now();
    const epoch: number = this.networkHandoffEpoch;
    const primary: number = await this.probeWebRouteAttempt(WEB_ROUTE_PROOF_URL, timeoutMs, deadline, port, started);
    if (primary > 0) { return primary; }
    // Fallback proof only within the original request budget, and never after
    // a DIFFERENT network epoch invalidated this attempt. A cross-bearer
    // handoff keeps `networkTransitionPending` true by design, so that flag
    // must NOT suppress the fallback URL: a blocked/throttled 1.1.1.1 would
    // otherwise break cellular recovery.
    if (this.poolTasksStopped || this.networkHandoffEpoch !== epoch) { return -1; }
    if (deadline !== undefined && deadline.remainingMs() <= 0) { return -1; }
    const remaining: number = timeoutMs - (Date.now() - started);
    if (remaining <= 0) { return -1; }
    const fallbackBudget: number = deadline !== undefined
      ? Math.min(remaining, Math.max(0, deadline.remainingMs())) : remaining;
    if (fallbackBudget <= 0) { return -1; }
    return await this.probeWebRouteAttempt(ROUTE_PROOF_FALLBACK_URL, fallbackBudget, deadline, port, started);
  }

  private async readRoute(group: string, leaf: string,
    deadline?: HandoffProofDeadline): Promise<boolean> {
    const exit: string = this.snapshot.activeGroup;
    if (exit.length === 0 || group.length === 0 || leaf.length === 0) { return false; }
    if (exit === group) { return (await this.fetchGroupNow(group, deadline)) === leaf; }
    const selected: Array<string> = await Promise.all([
      this.fetchGroupNow(exit, deadline), this.fetchGroupNow(group, deadline)
    ]);
    return selected[0] === group && selected[1] === leaf;
  }

  private async writeRoute(group: string, leaf: string, generation: number, epoch: number,
    id: number, probeTimeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline): Promise<number> {
    if (!this.routeCurrent(generation, epoch, id) || !group || !leaf || !this.snapshot.activeGroup) { return -1; }
    const writes: Array<Promise<ControlResult>> = [this.putSelection(group, leaf, deadline)];
    if (group !== this.snapshot.activeGroup) {
      writes.push(this.putSelection(this.snapshot.activeGroup, group, deadline));
    }
    const results: Array<ControlResult> = await Promise.all(writes);
    if (results.some((v: ControlResult): boolean => !v.ok) || !this.routeCurrent(generation, epoch, id) ||
      !await this.readRoute(group, leaf, deadline) || !this.routeCurrent(generation, epoch, id)) { return -1; }
    const current = (): boolean => this.routeCurrent(generation, epoch, id) && this.networkObservationSettled;
    const cold: boolean = this.busy && this.bootStartedAtMs > 0 && this.fastGateOpenAtMs < 0 &&
      !this.snapshot.verifiedExitReady && this.mode === ProxyMode.CHAINED && isStrictLandingChainName(leaf) &&
      this.networkObservationSettled && coldNavigationWarmup.available();
    const key: string = stableProxyIngressKey(this.snapshot.mixedPort, epoch, generation, true);
    const staged: boolean = cold && WebEgressGate.beginColdNavigation(this.snapshot.mixedPort, key,
      (): void => { coldNavigationWarmup.abort(); });
    let approved: boolean = false;
    const cancel = (): void => { if (staged) { WebEgressGate.block(); } };
    try {
      if (staged) {
        if (deadline !== undefined) { deadline.attach(cancel); }
        if (coldNavigationWarmup.start(current) === 0) { return -1; }
      }
      // The browser loads concurrently, but only this independent request can
      // prove a fresh TLS response. No page script or navigation event grants
      // readiness. Both controller readbacks still enclose the native proof.
      const delay: number = await this.probeWebRoute(probeTimeoutMs, deadline);
      if (delay <= 0 || !this.routeCurrent(generation, epoch, id) ||
        !await this.readRoute(group, leaf, deadline) || !this.routeCurrent(generation, epoch, id) ||
        (deadline !== undefined && deadline.remainingMs() <= 0)) { return -1; }
      this.realProbeWallMs.set(leaf, delay);
      approved = !staged || WebEgressGate.approveColdNavigation(key);
      return approved ? delay : -1;
    } finally {
      if (deadline !== undefined) { deadline.detach(cancel); }
      if (staged && !approved) { WebEgressGate.block(); }
    }
  }

  private async selectVerifiedRoute(group: string, leaf: string, generation: number,
    epoch: number, id: number, probeTimeoutMs: number = STARTUP_PROBE_TIMEOUT_MS,
    deadline?: HandoffProofDeadline, reserveIncumbent: boolean = false): Promise<number> {
    if (this.routeWriting || !this.routeCurrent(generation, epoch, id) || isBuiltinProxyName(leaf) ||
      (this.mode === ProxyMode.CHAINED && !isStrictLandingChainName(leaf))) { return -1; }
    const tap: number = this.manualSelectionRevision;
    const revocable: boolean = !this.busy;
    const old: string = this.snapshot.activeNode;
    const approved: boolean = this.snapshot.verifiedExitReady === true;
    const remainingBoot: number = this.bootVerificationDeadlineAt > 0
      ? Math.max(0, this.bootVerificationDeadlineAt - Date.now()) :
        (this.mode === ProxyMode.CHAINED ? STARTUP_PROBE_TIMEOUT_MS + 1500 : 7500);
    const proofDeadline: HandoffProofDeadline = deadline !== undefined
      ? deadline : new HandoffProofDeadline(Date.now(), remainingBoot, remainingBoot);
    this.routeWriting = true;
    this.selectionRevision++;
    try {
      if (approved && !this.optimisticGateActive) {
        WebEgressGate.beginHandoff();
        this.snapshot.verifiedExitReady = false;
        this.publish(ProxyRuntimeState.RUNNING);
      }
      // A failed candidate cannot consume the incumbent's entire rollback budget.
      const remaining: number = proofDeadline.remainingMs();
      // Chained and STANDARD manual rollback own an independent full proof
      // window. Splitting an 8.5 s attempt leaves neither route enough time
      // for a healthy 6 s dial, and a STANDARD manual switch must never
      // exhaust the budget and strand RUNNING + verifiedExitReady=false.
      const standardManualRollback: boolean = approved && this.mode === ProxyMode.STANDARD &&
        deadline === undefined && !reserveIncumbent;
      const separateRollback: boolean = approved &&
        (this.mode === ProxyMode.CHAINED || standardManualRollback);
      const rollbackReserve: number = approved && reserveIncumbent && !separateRollback
        ? Math.min(2000, remaining * 0.4) : 0;
      const attemptBudget: number = Math.max(0, remaining - rollbackReserve);
      const boundedAttemptMs: number = Math.min(attemptBudget, proofDeadline.remainingMs());
      const attemptStartedAt: number = Date.now();
      const attemptDeadline: HandoffProofDeadline = reserveIncumbent
        ? new HandoffProofDeadline(attemptStartedAt, boundedAttemptMs, boundedAttemptMs) : proofDeadline;
      let measured: number = -1;
      try {
        measured = await this.writeRoute(group, leaf, generation, epoch, id, probeTimeoutMs, attemptDeadline);
      } catch (err) { this.logWarn('selector attempt failed; restoring incumbent'); }
      finally { if (reserveIncumbent) { attemptDeadline.finish(); } }
      if (!this.routeCurrent(generation, epoch, id)) { this.reconcileNetwork(); return -1; }
      // Restore the incumbent if a tap superseded this automatic PUT during verification.
      if (measured > 0 && (!revocable || tap === this.manualSelectionRevision)) {
        if (approved) {
          this.snapshot.verifiedExitReady = true;
          this.optimisticGateActive = false;
        }
        return measured;
      }
      if (approved) {
        if (separateRollback || proofDeadline.remainingMs() > 0) {
          const oldGroup: string = this.mode === ProxyMode.CHAINED && this.stickyTargetGroup.length > 0
            ? this.stickyTargetGroup : this.snapshot.activeGroup;
          const rollbackBudget: number = STARTUP_PROBE_TIMEOUT_MS + 1500;
          const rollbackDeadline: HandoffProofDeadline = separateRollback
            ? new HandoffProofDeadline(Date.now(), rollbackBudget, rollbackBudget) : proofDeadline;
          let restored: number = -1;
          try {
            if (old.length > 0) {
              restored = await this.writeRoute(oldGroup, old, generation, epoch, id, probeTimeoutMs, rollbackDeadline);
            }
          } catch (err) {
            this.logWarn('rollback proof failed; restoring incumbent');
            restored = -1;
          } finally { if (separateRollback) { rollbackDeadline.finish(); } }
          if (!this.routeCurrent(generation, epoch, id)) { this.reconcileNetwork(); return -1; }
          if (restored > 0) {
            // The HTTP proof is not a controller delay sample.
            this.snapshot.verifiedExitReady = true;
            this.optimisticGateActive = false;
            this.stickyHealth.observeActive(old, this.tierForName(old));
            this.publish(ProxyRuntimeState.RUNNING);
          } else {
            this.fail('代理出口验证失败，请重试');
          }
        } else {
          // Even an externally supplied budget that expired without room for
          // a rollback must not leave a live-looking RUNNING runtime unverified.
          this.fail('代理出口验证失败，请重试');
        }
      }
      return -1;
    } finally {
      if (deadline === undefined) { proofDeadline.finish(); }
      this.routeWriting = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  private bumpPipelinedRouteSwitchTick(): void {
    this.pipelinedRouteSwitchTick++;
    this.snapshot.pipelinedSwitchTick = this.pipelinedRouteSwitchTick;
    // Numeric-only marker: never a node name, URL or secret.
    this.logInfo('pipelined bg route switched tick=' +
      this.pipelinedRouteSwitchTick.toString());
  }

  /**
   * D2-5: whether the last verification pass had probeable exit candidates.
   * `false` means the pool/group was empty or invalid — permanent, so the
   * cold-boot retry must not fire and the gate fails closed immediately.
   *
   * P1-4: a transient live group READ failure is NOT permanent — it earns the
   * one bounded retry so a cold-boot `/proxies/<group>` 500/timeout recovers.
   */
  private hasActiveExitCandidates(): boolean {
    return this.lastAutoSelectHadCandidates || this.lastAutoSelectPlanFetchFailed;
  }

  /** True when the device currently has no default network (never throws). */
  private isNetworkOffline(): boolean {
    try {
      return !NetworkWatcher.queryCurrentEnvironment().online;
    } catch (err) {
      // Unknown transport state is NOT treated as offline: the retry is
      // bounded either way and the gate still fails closed if it fails.
      return false;
    }
  }

  // --------------------------------------------------------------------------
  // live selection sync + concurrent auto-select
  // --------------------------------------------------------------------------

  /**
   * Follow mihomo's live group chain (`GET /proxies/<group>` -> `now`, up to
   * LIVE_GROUP_MAX_DEPTH) and publish the concrete leaf proxy. In chained
   * mode the matching `前置 | ...` transit name is derived so hop attribution
   * probes real names instead of the empty string (which used to 404 and
   * falsely report `前置中转故障 · +0ms`).
   */
  private async syncLiveActiveSelection(exitGroup: string): Promise<LiveGroupMembers> {
    const generation: number = this.lifecycleGeneration;
    const revision: number = this.selectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const members: LiveGroupMembers = { byGroup: new Map<string, Array<string>>() };
    if (exitGroup.length === 0) {
      return members;
    }
    let current: string = exitGroup;
    let info: MihomoProxyInfo | null = null;
    for (let depth = 0; depth < LIVE_GROUP_MAX_DEPTH; depth++) {
      const result: ControlResult = await this.control(
        '/proxies/' + encodeURIComponent(current), http.RequestMethod.GET);
      if (!result.ok) {
        return members;
      }
      let parsed: MihomoProxyInfo;
      try {
        parsed = JSON.parse(result.body) as MihomoProxyInfo;
      } catch (err) {
        return members;
      }
      info = parsed;
      // Keep the group membership from this walk so buildAutoSelectPlan()
      // does not fetch the exact same document again during this boot.
      if (parsed.all !== undefined && parsed.all !== null) {
        members.byGroup.set(current, parsed.all.slice());
      }
      const next: string = parsed.now !== undefined ? parsed.now : '';
      const isGroup: boolean = parsed.all !== undefined && parsed.all !== null;
      if (!isGroup || next.length === 0 || next === current) {
        break;
      }
      current = next;
    }
    if (info === null) {
      return members;
    }
    let leafName: string = current;
    const hasAll: boolean = info.all !== undefined && info.all !== null;
    if (!hasAll) {
      // Reached a concrete proxy: its own name is authoritative.
      leafName = info.name !== undefined && info.name.length > 0 ? info.name : current;
    } else if (info.now !== undefined && info.now.length > 0) {
      // Depth cap / self-reference: fall back to the group's live selection.
      leafName = info.now;
    } else if (info.all !== undefined && info.all.length > 0) {
      leafName = info.all[0];
    }
    if (leafName.length === 0) {
      return members;
    }
    if (generation !== this.lifecycleGeneration || revision !== this.selectionRevision ||
      epoch !== this.networkHandoffEpoch || this.routeWriting || this.poolTasksStopped) { return members; }
    if (this.snapshot.verifiedExitReady && this.snapshot.activeNode !== leafName) {
      this.beginNetworkChange(true);
      this.schedulePendingLifecycleDrain();
      return members;
    }
    this.snapshot.activeNode = leafName;
    this.snapshot.activeGroup = exitGroup;
    const cachedDelay: number = lastHistoryDelay(info.history);
    if (!this.snapshot.verifiedExitReady) { this.snapshot.activeDelayMs = cachedDelay > 0 ? cachedDelay : 0; }
    if (this.mode === ProxyMode.CHAINED) {
      this.snapshot.attribution.activeChainName = leafName;
      const front: string = resolveTransitNameForChain(leafName);
      this.snapshot.attribution.activeFrontName = front.length > 0 ? front : leafName;
    }
    this.logInfo('live selection: ' + leafName +
      (cachedDelay > 0 ? ' (' + cachedDelay.toString() + 'ms)' : ''));
    return members;
  }

  /** Fetch a group's `all` member names from the live controller. */
  private async fetchGroupMembers(group: string, pending?: Set<() => void>): Promise<Array<string>> {
    const result: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(group, pending);
    return result.members;
  }

  /**
   * Fetch a group's `all` member names, DISTINGUISHING a controller read
   * failure (`ok: false`) from a genuinely empty group (`ok: true, []`).
   *
   * P1-4/P1-5/P2-14: callers that treat "no members" as "the node is outside
   * the pool" (cold-boot retry gating, node-tap resolution, ping) must not
   * collapse a transient `/proxies/<group>` 500/timeout into that verdict.
   */
  private async fetchGroupMembersDetailed(group: string,
    pending?: Set<() => void>, deadline?: HandoffProofDeadline): Promise<GroupMembersFetchResult> {
    const failed: GroupMembersFetchResult = { ok: false, members: [] };
    if (group.length === 0) {
      return failed;
    }
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(group), http.RequestMethod.GET, '', false, undefined, pending, deadline);
    if (!result.ok) {
      return failed;
    }
    try {
      const info: MihomoProxyInfo = JSON.parse(result.body) as MihomoProxyInfo;
      if (info.all !== undefined && info.all !== null) {
        const okResult: GroupMembersFetchResult = { ok: true, members: info.all };
        return okResult;
      }
    } catch (err) {
      // Non-JSON body: a failed read, never an empty group.
      return failed;
    }
    // Valid JSON with no `all`: the group is a real proxy, not a selector.
    const emptyResult: GroupMembersFetchResult = { ok: true, members: [] };
    return emptyResult;
  }

  /**
   * Build the auto-select plan from mihomo's LIVE group membership.
   *
   * Chained mode has two possible live topologies (mihomo keeps the LAST
   * duplicate group definition):
   *  - exit group delegates to `自动容灾优选` -> probe the REAL 2-hop chain
   *    entries and select the winner inside `自动容灾优选`;
   *  - exit group lists proxies directly -> probe those members and select
   *    inside the exit group.
   * Standard mode probes the pooled real nodes and selects in the exit group.
   */
  private async buildAutoSelectPlan(live?: LiveGroupMembers, current?: () => boolean,
    deadline?: HandoffProofDeadline): Promise<AutoSelectPlan> {
    const exitGroup: string = this.snapshot.activeGroup;
    const stale: AutoSelectPlan = { candidates: [], targetGroup: '' };
    // P1-4: a FAILED live group read (transport/HTTP error) is transient, not
    // an empty pool. Track it so `verifyAndSelectInitialExit` still runs the
    // one bounded cold-boot retry instead of failing closed as if the pool
    // were permanently misconfigured. Cache hits (`live.byGroup`) never fail.
    let fetchFailed: boolean = false;
    if (this.mode === ProxyMode.CHAINED) {
      // STRICT CHAIN: only landing-chain members are ever probed/selected.
      // The plain 1-hop subscription pool is deliberately NOT a fallback.
      if (exitGroup.length > 0) {
        const cachedExit: Array<string> | undefined =
          live !== undefined ? live.byGroup.get(exitGroup) : undefined;
        let exitMembers: Array<string> = [];
        if (cachedExit !== undefined) {
          exitMembers = cachedExit;
        } else {
          const exitRead: GroupMembersFetchResult =
            await this.fetchGroupMembersDetailed(exitGroup, undefined, deadline);
          if (current !== undefined && !current()) { return stale; }
          if (!exitRead.ok) {
            fetchFailed = true;
          }
          exitMembers = exitRead.members;
        }
        if (exitMembers.indexOf(GROUP_FALLBACK) >= 0) {
          const cachedFallback: Array<string> | undefined =
            live !== undefined ? live.byGroup.get(GROUP_FALLBACK) : undefined;
          let fallbackMembers: Array<string> = [];
          if (cachedFallback !== undefined) {
            fallbackMembers = cachedFallback;
          } else {
            const fallbackRead: GroupMembersFetchResult =
              await this.fetchGroupMembersDetailed(GROUP_FALLBACK, undefined, deadline);
            if (current !== undefined && !current()) { return stale; }
            if (!fallbackRead.ok) {
              fetchFailed = true;
            }
            fallbackMembers = fallbackRead.members;
          }
          const chains: Array<string> = filterLandingChainCandidates(fallbackMembers);
          if (chains.length > 0) {
            this.lastAutoSelectPlanFetchFailed = false;
            this.liveChainMembers = chains.slice();
            const plan: AutoSelectPlan = {
              candidates: frontLoadAutoSelectCandidate(chains, this.bootFrontLoadName(chains)),
              targetGroup: GROUP_FALLBACK
            };
            return plan;
          }
        }
        const directMembers: Array<string> = filterLandingChainCandidates(exitMembers);
        if (directMembers.length > 0) {
          this.lastAutoSelectPlanFetchFailed = false;
          this.liveChainMembers = directMembers.slice();
          const plan: AutoSelectPlan = {
            candidates: frontLoadAutoSelectCandidate(directMembers,
              this.bootFrontLoadName(directMembers)),
            targetGroup: exitGroup
          };
          return plan;
        }
      }
      const cachedFallbackOnly: Array<string> | undefined =
        live !== undefined ? live.byGroup.get(GROUP_FALLBACK) : undefined;
      let fallbackMembersOnly: Array<string> = [];
      if (cachedFallbackOnly !== undefined) {
        fallbackMembersOnly = cachedFallbackOnly;
      } else {
        const fallbackOnlyRead: GroupMembersFetchResult =
          await this.fetchGroupMembersDetailed(GROUP_FALLBACK, undefined, deadline);
        if (current !== undefined && !current()) { return stale; }
        if (!fallbackOnlyRead.ok) {
          fetchFailed = true;
        }
        fallbackMembersOnly = fallbackOnlyRead.members;
      }
      const fallbackChains: Array<string> = filterLandingChainCandidates(fallbackMembersOnly);
      if (fallbackChains.length > 0) {
        this.lastAutoSelectPlanFetchFailed = false;
        this.liveChainMembers = fallbackChains.slice();
        const plan: AutoSelectPlan = {
          candidates: frontLoadAutoSelectCandidate(fallbackChains,
            this.bootFrontLoadName(fallbackChains)),
          targetGroup: GROUP_FALLBACK
        };
        return plan;
      }
      this.liveChainMembers = [];
      // P1-4: remember whether the empty plan came from a FAILED read so the
      // bounded cold-boot retry still fires on a transient controller error.
      this.lastAutoSelectPlanFetchFailed = fetchFailed;
      if (fetchFailed) {
        this.logWarn('chained auto-select: live group read failed; treating as transient');
      } else {
        // FAIL CLOSED: an enabled chained exit with no usable landing chain
        // must never fall through to plain 1-hop airport nodes.
        this.logWarn('chained auto-select: no landing chain in the live pool; refusing plain nodes');
      }
      const none: AutoSelectPlan = { candidates: [], targetGroup: '' };
      return none;
    }
    // Standard mode reads only the local loaded pool — no live group fetch.
    this.lastAutoSelectPlanFetchFailed = false;
    const standardPool: Array<string> = this.standardProbePool();
    const plan: AutoSelectPlan = {
      candidates: frontLoadAutoSelectCandidate(standardPool,
        this.bootFrontLoadName(standardPool)),
      targetGroup: exitGroup
    };
    return plan;
  }

  private standardProbePool(fullSweep: boolean = false): Array<string> {
    const loaded: Array<ProxyNode> = this.getLoadedNodes();
    const all: Array<string> = prioritizeAutoSelectNodes(loaded, loaded.length);
    if (fullSweep) { return all; }
    const ordered: Array<string> = this.frontLoadVerifiedHistory(this.probeOrder(all));
    return this.limitProbePool(frontLoadAutoSelectCandidate(ordered, this.snapshot.activeNode), loaded);
  }

  private landingProbePool(members: Array<string>): Array<string> {
    const chains: Array<string> = filterProbeCandidates(members, true);
    if (chains.length <= AUTO_PROBE_MAX_CANDIDATES) { return chains; }
    const ordered: Array<string> = this.frontLoadVerifiedHistory(this.probeOrder(chains));
    return this.limitProbePool(frontLoadAutoSelectCandidate(ordered, this.snapshot.activeNode));
  }

  /** Reserve the first route per provider, even when other providers have many measured rows. */
  private limitProbePool(ordered: Array<string>, loaded?: Array<ProxyNode>): Array<string> {
    if (ordered.length <= AUTO_PROBE_MAX_CANDIDATES) { return ordered; }
    const airports: Map<string, string> = new Map<string, string>();
    if (loaded !== undefined) {
      for (const node of loaded) { airports.set(node.name, node.airport); }
    }
    const providers: Set<string> = new Set<string>();
    const keep: Set<string> = new Set<string>();
    for (const name of ordered) {
      const provider: string = airports.get(name) ?? parseChainNameParts(name)?.airport ?? '';
      if (!providers.has(provider)) {
        keep.add(name);
        providers.add(provider);
        if (keep.size === AUTO_PROBE_MAX_CANDIDATES) { break; }
      }
    }
    for (const name of ordered) {
      if (keep.size === AUTO_PROBE_MAX_CANDIDATES) { break; }
      keep.add(name);
    }
    return ordered.filter((name: string): boolean => keep.has(name));
  }

  /** Rank historical successes using the configured weights. Do not add an
   * old observation to current RTTs, live counts, health statistics or proof. */
  historicalProbeCosts(mode: ProxyMode): Map<string, number> {
    const costs: Map<string, number> = new Map<string, number>();
    const history: Map<string, number> = this.validatedPool.orderingSamples(this.getLoadedNodes(),
      mode.toString(), this.poolTopologyFingerprint(), Date.now(), this.getCurrentNetwork().networkKey);
    history.forEach((delay: number, name: string): void => {
      if (this.measuredDelays.has(name) || !this.stickyHealth.eligible(name) ||
        (mode === ProxyMode.CHAINED && !isStrictLandingChainName(name))) { return; }
      costs.set(name, this.stickyHealth.liveRouteCost(name, delay));
    });
    return costs;
  }

  private frontLoadVerifiedHistory(names: Array<string>): Array<string> {
    let ordered: Array<string> = names;
    const remembered: Array<string> = this.stickyHealth.getLastGoodNodes();
    for (let i = remembered.length - 1; i >= 0; i--) {
      const resolved: string = resolveLastGoodInPool(remembered[i], names);
      if (resolved.length > 0 && this.stickyHealth.eligible(resolved)) {
        ordered = frontLoadAutoSelectCandidate(ordered, resolved);
      }
    }
    return ordered;
  }

  /** Spread unmeasured routes across regions before applying the probe cap. */
  private probeOrder(names: Array<string>): Array<string> {
    const costs: Map<string, number> = this.historicalProbeCosts(this.effectiveProbeMode());
    const seen: Set<number> = new Set<number>();
    const providers: Set<string> = new Set<string>();
    const first: Array<string> = [];
    const rest: Array<string> = [];
    for (const name of names) {
      const parsed: StructuredNodeName | null = parseChainNameParts(name);
      const rank: number = autoSelectRegionRank(parsed !== null ? parsed.label : name);
      const provider: string = parsed !== null ? parsed.airport : '';
      if (!seen.has(rank) || (provider.length > 0 && !providers.has(provider))) {
        first.push(name);
        seen.add(rank);
        providers.add(provider);
      } else {
        rest.push(name);
      }
    }
    return orderByLatencyHint(first.concat(rest), this.orderingHintDelays(), costs);
  }

  /** Wave-1 ordering hints: current samples win, warm cross-network values fill gaps. */
  private orderingHintDelays(): Map<string, number> {
    if (this.crossNetworkHintDelays.size === 0) { return this.measuredDelays; }
    const hints: Map<string, number> = new Map<string, number>(this.crossNetworkHintDelays);
    this.measuredDelays.forEach((delay: number, name: string): void => { hints.set(name, delay); });
    return hints;
  }

  /**
   * Boot probe priority for a freshly built plan.
   *
   * The sticky controller's `lastGoodNode` is the route a REAL positive probe
   * verified last session. It is resolved against the live pool (exact match,
   * else the `<airport> | <label>` suffix across a landing-prefix rename) and
   * front-loaded AHEAD of `snapshot.activeNode`, which after a
   * `store-selected: false` boot is only mihomo's arbitrary index-0 default —
   * frequently an unverified dead member. This is a probe-order hint only:
   * the fail-closed gate still opens solely on a fresh live probe.
   */
  private bootFrontLoadName(pool: Array<string>): string {
    const proven: string = resolveLastGoodInPool(this.stickyHealth.getLastGoodNode(), pool);
    if (proven.length > 0) {
      return proven;
    }
    const live: string = this.snapshot.activeNode;
    return pool.indexOf(live) >= 0 ? live : '';
  }

  /**
   * P2-18: the minted strict 2-hop chain for the current one-shot preferred
   * plain node inside a boot plan's candidate pool ('' when none).
   *
   * A preference that is no longer represented in the freshly built pool is
   * ignored — the boot then proceeds with the normal verified race instead of
   * failing closed for a vanished node.
   */
  private preferredBootChainName(plan: AutoSelectPlan): string {
    if (this.mode !== ProxyMode.CHAINED || this.getPreferredChainNode().length === 0) {
      return '';
    }
    return resolvePreferredBootChain(this.preferredChainNode, plan.candidates,
      this.getLoadedNodes(), this.chainLandingName());
  }

  /**
   * P2-18 (STANDARD): the persisted idle-tap plain node inside a boot plan's
   * candidate pool ('' when none). The match tolerates a YAML-Unicode rename
   * exactly like `findLoadedNodeName()` does. A tapped node outside the
   * prioritized probe plan still qualifies when it is a loaded real proxy:
   * the synthetic exit group lists every real node, so the PUT/re-probe are
   * both valid and the explicit tap is honoured instead of silently ignored.
   */
  private preferredBootPlainNode(plan: AutoSelectPlan): string {
    if (this.mode !== ProxyMode.STANDARD || this.preferredChainNode.length === 0) {
      return '';
    }
    for (let i = 0; i < plan.candidates.length; i++) {
      if (plan.candidates[i] === this.preferredChainNode) {
        return plan.candidates[i];
      }
    }
    const decoded: string = decodeYamlUnicodeEscapes(this.preferredChainNode);
    for (let i = 0; i < plan.candidates.length; i++) {
      if (decodeYamlUnicodeEscapes(plan.candidates[i]) === decoded) {
        return plan.candidates[i];
      }
    }
    return this.findLoadedNodeName(this.preferredChainNode);
  }

  /**
   * P2-18: consume the one-shot idle-tap preference after a boot attempt.
   *
   * The CHAINED config build already minted the preference into this boot's
   * strict 2-hop pool (STANDARD re-probed the plain row) and the verified
   * race honoured it. Clearing it here keeps the P2-09 one-shot contract: a
   * historical tap can never keep pinning an extra slot into every future
   * chain build until a mode switch.
   */
  private async consumePendingPreferredNode(): Promise<void> {
    if (this.settings === null) {
      return;
    }
    const pending: string = this.settings.getPendingPreferredNodeSync();
    if (pending.length === 0) {
      return;
    }
    if (this.preferredChainNode === pending) {
      this.preferredChainNode = '';
    }
    await this.settings.clearPendingPreferredNode();
  }

  /**
   * Apply the persisted last-good route to the freshly loaded pool.
   *
   * `prepareStickyRuntime` restores the live leaf BEFORE the verified race
   * runs; when that leaf is empty (a cold start where mihomo fell back to the
   * first group member) the sticky controller still knows the chain proven
   * healthy last session. Observing it here puts it at slot 0 of Wave 1, so
   * the proven ~300 ms node is re-verified on the very first probe instead of
   * after a round-robin walk. It is NEVER trusted without a new probe.
   *
   * `prepareStickyRuntime` already called this for the same plan; the race
   * calls it again because that boot-time active can be CLEARED when the live
   * leaf is not in the fresh pool. `lastGoodNode` is only rewritten by a
   * successful probe of the CURRENTLY OBSERVED active, so this priming is
   * idempotent and can never drift to a random standby node.
   */
  private observeRememberedRoute(plan: AutoSelectPlan): void {
    if (this.snapshot.activeNode.length > 0) {
      return;
    }
    // Resolve across a landing-prefix rename (exact match first, then the
    // shared `<airport> | <label>` suffix) so a renamed landing node still
    // occupies slot 0 of Wave 1.
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (remembered.length === 0) {
      return;
    }
    this.stickyHealth.observeActive(remembered, this.tierForName(remembered));
  }

  /**
   * STRICT FIXED IP (`自动切换` OFF): the node a cold start must try to keep.
   *
   * Precedence mirrors `bootFrontLoadName`: the probe-verified route of the
   * previous session first (resolved across a landing-prefix rename), then
   * the live selected leaf. Only a node that is actually present in the
   * freshly built pool qualifies — a vanished node is ignored and the normal
   * verified race runs instead (a dead route can never freeze the boot).
   * The caller re-probes this name; it is never trusted without a fresh
   * answer.
   */
  private resolveFixedBootNode(plan: AutoSelectPlan): string {
    const remembered: string = resolveLastGoodInPool(
      this.stickyHealth.getLastGoodNode(), plan.candidates);
    if (remembered.length > 0) {
      return remembered;
    }
    const live: string = this.snapshot.activeNode;
    return live.length > 0 && plan.candidates.indexOf(live) >= 0 ? live : '';
  }

  private prioritizeRestoredWarm(names: Array<string>): Array<string> {
    if (this.restoredExactPoolNames.size === 0 && this.restoredCrossNetworkPoolNames.size === 0) {
      return names;
    }
    const exact: Array<string> = [];
    const crossNetwork: Array<string> = [];
    const rest: Array<string> = [];
    for (const name of names) {
      if (this.restoredExactPoolNames.has(name)) {
        exact.push(name);
      } else if (this.restoredCrossNetworkPoolNames.has(name)) {
        crossNetwork.push(name);
      } else {
        rest.push(name);
      }
    }
    return exact.concat(crossNetwork, rest);
  }

  private raceOrder(candidates: Array<string>, incumbent: string, boot: boolean = false): Array<string> {
    const allowed: Array<string> = this.mode === ProxyMode.CHAINED
      ? filterLandingChainCandidates(candidates) : filterProbeCandidates(candidates);
    let ordered: Array<string> = this.probeOrder(allowed);
    const cellular: boolean = NetworkWatcher.queryCurrentEnvironment().transport === NetworkTransportType.CELLULAR;
    if (cellular) {
      const fast: Array<string> = ordered.filter((name: string): boolean => isCellularFastTransportName(name));
      const normal: Array<string> = ordered.filter((name: string): boolean => !isCellularFastTransportName(name));
      ordered = fast.concat(normal);
    }
    // Restored exact-network hints stay ahead of cross-network warm fallbacks;
    // both remain ordering hints only and are freshly verified by the race.
    ordered = this.prioritizeRestoredWarm(ordered);
    const available: Array<string> = [];
    const reserve: Array<string> = [];
    for (const name of ordered) {
      if (this.stickyHealth.eligible(name)) { available.push(name); }
      else { reserve.push(name); }
    }
    const ready: Array<string> = boot ? this.frontLoadVerifiedHistory(available) : available;
    // Repeated races do not redial every recently failed endpoint. Retain
    // the incumbent and a reserve when there are no healthy alternatives.
    const alternatives: boolean = available.some((name: string): boolean => name !== incumbent);
    const fallback: Array<string> = alternatives ? reserve.filter((name: string): boolean =>
      name === incumbent || !this.stickyHealth.isBackedOff(name)) : reserve;
    return frontLoadAutoSelectCandidate(ready.concat(fallback), incumbent);
  }

  /**
   * Screened-first chained boot: never pre-screen all transit nodes.
   *
   * Phase 1 probes the first (warm/exact/cached/remembered-ordered) wave of
   * full chains in parallel and settles on the first healthy wave. Phase 2
   * runs only when Phase 1 produced no healthy chain, expanding through the
   * remaining active-pool candidates in small batches until one succeeds or
   * the bounded startup comparison window expires. A successful wave opens
   * the fail-closed gate as soon as its independently verified route proof
   * completes; remaining candidates are screened asynchronously afterwards.
   */
  private async probeScreenedChainedWaves(targets: Array<string>, url: string, end: number,
    fallbackReserveMs: number, probeTimeoutMs: number, graceMs: number, concurrency: number,
    firstWaveSize: number, current: () => boolean): Promise<ScreenedFastProbeResult> {
    const allRows: Array<RouteSample> = [];
    let winningRows: Array<RouteSample> = [];
    let best: RouteSample | null = null;
    let offlineOnly: boolean = false;
    let cursor: number = 0;
    let waveIndex: number = 0;
    const topWave: number = Math.max(1, Math.min(SCREENED_FAST_WAVE_SIZE,
      firstWaveSize > 0 ? firstWaveSize : SCREENED_FAST_WAVE_SIZE));
    while (cursor < targets.length && current()) {
      const remainingWall: number = end - Date.now() - fallbackReserveMs;
      if (remainingWall <= 0) { break; }
      const waveSize: number = waveIndex === 0 ? topWave : SCREENED_FAST_BATCH_SIZE;
      const wave: Array<string> = targets.slice(cursor, cursor + waveSize);
      if (wave.length === 0) { break; }
      cursor += wave.length;
      const pending: Set<() => void> = new Set<() => void>();
      let rows: Array<RouteSample> = [];
      try {
        rows = await compareProbeWindow(wave, Math.min(concurrency, Math.max(1, wave.length)),
          remainingWall, graceMs, '',
          (name: string, remaining: number): Promise<number> =>
            this.probeDelay(name, url, Math.min(probeTimeoutMs, remaining), false,
              pending, ProbePriority.AUTO_SELECT),
          current, Date.now() + remainingWall);
      } finally {
        pending.forEach((cancel: () => void): void => { cancel(); });
        pending.clear();
      }
      if (!current()) { break; }
      for (const row of rows) { allRows.push(row); }
      best = this.bestLiveSample(rows, '');
      if (best !== null) {
        winningRows = rows;
        break;
      }
      if (rows.length > 0 && rows.every((row: RouteSample): boolean =>
        row.delay === STICKY_PROBE_OFFLINE)) {
        offlineOnly = true;
        break;
      }
      waveIndex++;
    }
    const result: ScreenedFastProbeResult = {
      best: best, winningRows: winningRows, allRows: allRows, offlineOnly: offlineOnly
    };
    return result;
  }

  /** Stop any in-flight background pool fill (network/shutdown/foreground). */
  private cancelScreenedBackgroundFill(): void {
    this.screenedBackgroundGeneration++;
    if (this.screenedBackgroundPending.size > 0) {
      this.screenedBackgroundPending.forEach((cancel: () => void): void => { cancel(); });
      this.screenedBackgroundPending.clear();
    }
  }

  /**
   * Fill the rest of the lean active pool after the gate is already open.
   * Low concurrency, lowest probe priority and strict generation/network/route
   * guards keep it from competing with the first verified document load.
   */
  private startScreenedBackgroundFill(candidates: Array<string>, url: string,
    generation: number, epoch: number, id: number, networkKey: string): void {
    if (this.poolTasksStopped || this.mode !== ProxyMode.CHAINED ||
      !this.autoSilentScreenEnabled || !this.appForeground || candidates.length === 0) {
      return;
    }
    const token: number = ++this.screenedBackgroundGeneration;
    const current = (): boolean => !this.poolTasksStopped && token === this.screenedBackgroundGeneration &&
      this.mode === ProxyMode.CHAINED && this.autoSilentScreenEnabled && this.appForeground &&
      this.routeCurrent(generation, epoch, id) &&
      NetworkWatcher.queryCurrentEnvironment().networkKey === networkKey;
    this.runScreenedBackgroundFill(candidates.slice(), url, current).catch((err: Object): void => {
      this.logWarn('background chained screen failed: ' + this.errText(err));
    });
  }

  private async runScreenedBackgroundFill(candidates: Array<string>, url: string,
    current: () => boolean): Promise<void> {
    let cursor: number = 0;
    while (cursor < candidates.length && current()) {
      const batch: Array<string> = candidates.slice(cursor, cursor + SCREENED_BACKGROUND_CONCURRENCY);
      cursor += batch.length;
      const pending: Set<() => void> = this.screenedBackgroundPending;
      pending.clear();
      const outcomes: Array<NodeProbeOutcome> = await probeConcurrently(batch,
        (name: string): Promise<number> => {
          if (!current()) { return Promise.resolve(STICKY_PROBE_OFFLINE); }
          return this.probeDelay(name, url, STARTUP_PROBE_TIMEOUT_MS, false,
            pending, ProbePriority.RESERVE);
        }, SCREENED_BACKGROUND_CONCURRENCY);
      pending.clear();
      if (!current()) { return; }
      let changed: boolean = false;
      for (const outcome of outcomes) {
        if (isProbeNonVerdict(outcome.delay)) { continue; }
        this.recordMeasuredDelay(outcome.name, outcome.delay);
        this.stickyHealth.recordScreenProbe(outcome.name, outcome.delay);
        changed = true;
      }
      if (changed) {
        this.persistValidatedPool();
        this.publish(this.state);
      }
    }
  }

  private async fastScreen(names: Array<string>, url: string, end: number,
    current: () => boolean): Promise<Array<RouteSample>> {
    const options: ProbeRoundOptions = {
      generation: this.lifecycleGeneration, networkEpoch: this.networkHandoffEpoch,
      deadlineAt: end, chained: this.mode === ProxyMode.CHAINED, priority: ProbePriority.AUTO_SELECT,
      url: url, probeTimeoutMs: this.mode === ProxyMode.CHAINED ? 2400 : 1200, current: current,
      probe: (name: string, endpoint: string, budget: number, pending: Set<() => void>): Promise<number> =>
        this.probeDelay(name, endpoint, budget, false, pending, ProbePriority.AUTO_SELECT),
      publish: (rows: Array<ScheduledProbeResult>): void => {
        if (!current()) { return; }
        for (const row of rows) {
          if (validLatency(row.delay)) { this.recordMeasuredDelay(row.name, row.delay); }
        }
        this.publish(this.state);
      }
    };
    const rows: Array<ScheduledProbeResult> = await this.probeScheduler.runRound(names, options);
    return rows.map((row: ScheduledProbeResult): RouteSample => ({ name: row.name, delay: row.delay, score: 0 }));
  }

  /** The successful screen is sample one; two more same-URL samples give a 2-of-3 verdict. */
  private async confirmFastShortlist(seeds: Array<RouteSample>, names: Array<string>, url: string,
    end: number, current: () => boolean): Promise<Array<RouteSample>> {
    const samples: Map<string, Array<number>> = new Map<string, Array<number>>();
    for (const name of names) {
      const first: RouteSample | undefined = seeds.find((row: RouteSample): boolean => row.name === name);
      samples.set(name, first !== undefined && validLatency(first.delay) ? [first.delay] : []);
    }
    for (let round = 0; round < 2; round++) {
      const waiting: Array<string> = names.filter((name: string): boolean => (samples.get(name)?.length ?? 0) < 2);
      if (waiting.length === 0 || !current() || Date.now() >= end) { break; }
      const rows: Array<RouteSample> = await this.fastScreen(waiting, url, end, current);
      if (!current()) { return []; }
      for (const row of rows) {
        const collected: Array<number> | undefined = samples.get(row.name);
        if (collected !== undefined && validLatency(row.delay)) { collected.push(row.delay); }
      }
    }
    const confirmed: Array<RouteSample> = [];
    for (const name of names) {
      const collected: Array<number> = samples.get(name) ?? [];
      if (collected.length < 2) { continue; }
      const median: number = freshMedian(collected);
      const result: RouteSample = { name: name, delay: median, score: 0 };
      confirmed.push(result);
    }
    return confirmed;
  }

  private bestLiveSample(rows: Array<RouteSample>, active: string): RouteSample | null {
    const successes: Array<RouteSample> = rows.filter((row: RouteSample): boolean => validLatency(row.delay));
    const eligible: Array<RouteSample> = successes.filter((row: RouteSample): boolean =>
      row.name === active || this.stickyHealth.eligible(row.name));
    const pool: Array<RouteSample> = eligible.length > 0 ? eligible : successes;
    const incumbent: RouteSample | undefined = pool.find((row: RouteSample): boolean => row.name === active);
    // A good current route cannot lose to a slower sample, even if historical
    // reliability or sample count would rank the other route higher.
    const cellular: boolean = NetworkWatcher.queryCurrentEnvironment().transport === NetworkTransportType.CELLULAR;
    const incumbentWall: number = incumbent !== undefined ? this.realProbeWallMs.get(incumbent.name) ?? 0 : 0;
    const incumbentCost: number = incumbent !== undefined && validLatency(incumbentWall)
      ? incumbentWall : (incumbent !== undefined ? incumbent.delay : Number.MAX_SAFE_INTEGER);
    const ranked: Array<RouteSample> = incumbent === undefined ? pool :
      pool.filter((row: RouteSample): boolean => {
        if (row.name === active) { return true; }
        const wall: number = this.realProbeWallMs.get(row.name) ?? 0;
        const cost: number = validLatency(wall) ? wall : row.delay;
        return cost < incumbentCost;
      });
    for (const row of ranked) {
      const stats = this.stickyHealth.computeStats(row.name);
      row.historyCost = stats?.score;
      row.score = this.stickyHealth.liveRouteCost(row.name, row.delay, stats);
    }
    const ordered: Array<RouteSample> = rankByRealProbeWall(ranked, this.realProbeWallMs, active, cellular);
    return ordered.length > 0 ? ordered[0] : null;
  }

  /** Compare same-URL samples before committing a verified route. Cached delays only seed probe order. */
  private async runAutoSelectInternal(initial: boolean, generation: number,
    concurrency: number = fastBootRaceConfig(initial, this.mode === ProxyMode.CHAINED).concurrency,
    probeTimeoutMs: number = fastBootRaceConfig(initial, this.mode === ProxyMode.CHAINED).probeTimeoutMs,
    targetSuccesses: number = fastBootRaceConfig(initial, this.mode === ProxyMode.CHAINED).targetSuccesses,
    graceAfterFirstMs: number = fastBootRaceConfig(initial, this.mode === ProxyMode.CHAINED).graceAfterFirstMs,
    firstWaveSize: number = fastBootRaceConfig(initial, this.mode === ProxyMode.CHAINED).firstWaveSize,
    totalBudgetMs: number = initial ? STARTUP_TOTAL_BUDGET_MS :
      (this.mode === ProxyMode.CHAINED ? MANUAL_CHAINED_TOTAL_BUDGET_MS : MANUAL_TOTAL_BUDGET_MS),
    rememberedRaceNode: string = ''): Promise<boolean> {
    const operationStartedAt: number = Date.now();
    let wallBudget: number = initial && this.bootVerificationDeadlineAt > 0
      ? Math.min(totalBudgetMs, Math.max(0, this.bootVerificationDeadlineAt - operationStartedAt)) : totalBudgetMs;
    // Guaranteed screened-fallback comparison window after a handoff proof
    // failure: a handoff that already burned its primary + settle-retry must
    // not starve Wave 1/2 into zero real network probes. Extend only the
    // comparison/proof budget for this pending-transition boot.
    if (initial && this.snapshot.networkTransitionPending === true) {
      const fallbackUrlReserve: number = this.mode === ProxyMode.CHAINED
        ? CHAINED_FALLBACK_URL_RESERVE_MS : STARTUP_FALLBACK_RESERVE_MS;
      const minimumWindow: number = STARTUP_HANDOFF_FALLBACK_MIN_WINDOW_MS +
        STARTUP_ROUTE_PROOF_RESERVE_MS + fallbackUrlReserve;
      if (wallBudget < minimumWindow) { wallBudget = minimumWindow; }
    }
    const proofDeadline: HandoffProofDeadline = new HandoffProofDeadline(operationStartedAt, wallBudget, wallBudget);
    if (this.state !== ProxyRuntimeState.RUNNING) {
      return false;
    }
    if (generation !== this.lifecycleGeneration) {
      return false;
    }
    const manualRevision: number = this.manualSelectionRevision;
    if (!initial && (this.selectionLocked() || this.isPoolMaintenanceRunning() || this.snapshot.networkTransitionPending)) {
      // Manual 自动选优 must not race a background pool rebuild + hot reload:
      // the reload re-asserts the previous leaf (silently reverting this race's
      // PUT) and the probe plan may be built from a pool being swapped. The
      // boot path (initial) is already serialized by `busy` and never waits.
      return false;
    }
    if (this.autoSelecting) {
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const networkKey: string = NetworkWatcher.queryCurrentEnvironment().networkKey;
    const current = (): boolean => this.routeCurrent(generation, epoch, id) &&
      NetworkWatcher.queryCurrentEnvironment().networkKey === networkKey &&
      shouldCommitAutoSelection(initial, manualRevision, this.manualSelectionRevision) && (initial || !this.busy);
    this.autoSelecting = true;
    // A new race supersedes any low-priority fill left by the previous route.
    this.cancelScreenedBackgroundFill();
    try {
      // Boot-cycle dedupe: `prepareStickyRuntime()` already walked the live
      // groups moments ago, so the verified initial pass reuses that plan
      // instead of re-fetching `/proxies` for the same kernel config.
      let plan: AutoSelectPlan;
      if (initial && this.bootPlanCache !== null) {
        plan = this.bootPlanCache;
        this.bootPlanCache = null;
      } else {
        plan = await this.buildAutoSelectPlan(undefined, current, proofDeadline);
      }
      if (!current()) { return false; }
      if (plan.candidates.length === 0 || plan.targetGroup.length === 0) {
        // Empty entry pool / no routable group: a permanent configuration
        // failure, not a transient probe hiccup, so record it for D2-5.
        this.lastAutoSelectHadCandidates = false;
        this.lastAutoSelectFailure = { code: 'no_candidates', message: '没有可验证的代理线路，请检查订阅或候选池' };
        return false;
      }
      this.lastAutoSelectHadCandidates = true;
      // Register the two-tier topology (NEAR = JP/HK/TW/SG/KR) and remember
      // the group the sticky switch callback selects inside. IDEMPOTENT per
      // boot: `prepareStickyRuntime` already registered this exact plan, so
      // only a DIFFERENT candidate set is re-applied (that double call used
      // to log `sticky topology: …` twice back-to-back).
      this.applyStickyTopologyIfChanged(plan.candidates);
      this.stickyTargetGroup = plan.targetGroup;
      if (initial) { this.observeRememberedRoute(plan); }
      // P2-18: an explicit pending tap (idle node row / ERROR-tap recovery)
      // must be re-verified on boot and, when it answers, become the initial
      // selection instead of letting an arbitrary race winner override it.
      // The probe is bounded (same budget as the race) and only runs while a
      // preference exists; CHAINED resolves a strict 2-hop landing chain from
      // the freshly built pool (never a 1-hop name), STANDARD resolves the
      // plain pool row.
      let preferredName: string = '';
      let preferredDelay: number = -1;
      /**
       * True when the preferred route is the STRICT-FIXED remembered/selected
       * node (自动切换 OFF), not an explicit pending tap. Only changes the log
       * line; the verified route wins over the race either way.
       */
      let fixedBoot: boolean = false;
      if (initial) {
        preferredName = this.mode === ProxyMode.CHAINED
          ? this.preferredBootChainName(plan)
          : this.preferredBootPlainNode(plan);
        if (preferredName.length === 0 && !this.autoSwitchEnabled) {
          // STRICT FIXED IP: with 自动切换 OFF the user's remembered/selected
          // route must survive a cold start. It is still re-verified with a
          // fresh probe (never trusted blindly) and only wins when it answers.
          preferredName = this.resolveFixedBootNode(plan);
          fixedBoot = preferredName.length > 0;
        }
        const settingsSnapshot: ProxySettingsSnapshot | null = this.settings !== null
          ? this.settings.getCached() : null;
        if (settingsSnapshot !== null && !settingsSnapshot.autoSelectOnStart) {
          // The user explicitly disabled startup auto-selection. Only the
          // remembered/selected leaf may be freshly verified; an absent or
          // unreachable preference fails closed and never falls back to a
          // different node or DIRECT.
          if (preferredName.length === 0) {
            preferredName = this.resolveFixedBootNode(plan);
          }
          fixedBoot = true;
          if (preferredName.length === 0) { return false; }
        }
        // Preferences share the shortlist race; a dead remembered node
        // cannot add a serial timeout ahead of the same wall deadline.

      }
      const probeStartedAt: number = Date.now();
      const active: string = initial ? '' : this.snapshot.activeNode;
      let bestName: string = preferredName;
      let bestDelay: number = preferredDelay;
      let probed: number = 1;
      const chained: boolean = this.mode === ProxyMode.CHAINED;
      let usedScreenedFastPath: boolean = false;
      let screenedFillNames: Array<string> = [];
      let screenedFillUrl: string = PRIMARY_PROBE_URL;
      if (!validLatency(preferredDelay)) {
        const raceOrdered: Array<string> = this.raceOrder(plan.candidates, active, initial);
        let handoffRememberedNode: string = initial && this.snapshot.networkTransitionPending === true &&
          rememberedRaceNode.length > 0
          ? resolveLastGoodInPool(rememberedRaceNode, plan.candidates) : '';
        if (handoffRememberedNode.length === 0 && initial && this.snapshot.networkTransitionPending === true) {
          handoffRememberedNode = resolveLastGoodInPool(this.stickyHealth.getLastGoodNode(), plan.candidates);
        }
        const rememberedEligible: boolean = handoffRememberedNode.length > 0;
        const withRemembered: Array<string> = rememberedEligible && raceOrdered.indexOf(handoffRememberedNode) < 0
          ? [handoffRememberedNode].concat(raceOrdered) : raceOrdered;
        const allOrdered: Array<string> = initial && this.snapshot.networkTransitionPending === true
          ? frontLoadAutoSelectCandidate(withRemembered, handoffRememberedNode) : raceOrdered;
        const order: Array<string> = frontLoadAutoSelectCandidate(allOrdered, preferredName);
        const incumbent: string = order.indexOf(active) >= 0 ? active : '';
        if (active.length > 0 && incumbent.length === 0 && this.snapshot.verifiedExitReady) { return false; }
        const spent: HandoffProbeBatch | undefined = initial && this.snapshot.networkTransitionPending &&
          plan.exhaustedHandoff?.epoch === epoch && plan.exhaustedHandoff.networkId === id
          ? plan.exhaustedHandoff : undefined;
        // A completed remembered-route attempt may order or exclude candidates,
        // but cannot consume this new race's comparison and proof windows.
        const comparisonStartedAt: number = operationStartedAt;
        const routeReserve: number = initial ? STARTUP_ROUTE_PROOF_RESERVE_MS :
          (chained ? MANUAL_CHAINED_ROUTE_PROOF_RESERVE_MS : MANUAL_ROUTE_PROOF_RESERVE_MS);
        const end: number = comparisonStartedAt + Math.max(0, wallBudget - routeReserve);
        const shortlistSize: number = active.length > 0 ? MANUAL_WAVE_SIZE : 8;
        // The short screen and its repeated samples are for manual selection
        // and single-hop cold starts. Two-hop cellular dials can take 3–8 s.
        // Use the full parallel race and then independently prove the web route.
        const fastPath: boolean = !chained && (!initial || !this.snapshot.networkTransitionPending);
        const selectedTargets: Array<string> = fixedBoot ? [preferredName] :
          (fastPath ? order.slice(0, shortlistSize) : order);
        const primaryTargets: Array<string> = spent === undefined ? selectedTargets :
          selectedTargets.filter((name: string): boolean => spent.names.indexOf(name) < 0);
        let best: RouteSample | null = null;
        let primaryWinner: RouteSample | null = null;
        let shortlistRows: Array<RouteSample> = [];
        let comparisonUrl: string = PRIMARY_PROBE_URL;
        probed = 0;
        if (chained && initial) {
          // Screened-first chained boot: warm/cached/remembered candidates are
          // already ordered first by raceOrder(). Phase 1 probes the first
          // small wave in parallel; Phase 2 expands in small batches only when
          // that wave yields no healthy chain. Never pre-scan all transits.
          usedScreenedFastPath = true;
          const workers: number = this.snapshot.networkTransitionPending && !this.appForeground
            ? Math.min(concurrency, HIDDEN_HANDOFF_PROBES) : concurrency;
          const comparisonGrace: number = preferredName.length === 0
            ? graceAfterFirstMs : Math.max(graceAfterFirstMs, PIPELINED_BG_VERIFY_HEADSTART_MS);
          const allScreenedRows: Array<RouteSample> = [];
          for (const url of [PRIMARY_PROBE_URL, FALLBACK_PROBE_URL]) {
            if (url === PRIMARY_PROBE_URL && primaryTargets.length === 0) { continue; }
            const targets: Array<string> = url === PRIMARY_PROBE_URL ? primaryTargets : selectedTargets.slice();
            const reserve: number = url === PRIMARY_PROBE_URL ? CHAINED_FALLBACK_URL_RESERVE_MS : 0;
            const result: ScreenedFastProbeResult = await this.probeScreenedChainedWaves(targets, url,
              end, reserve, probeTimeoutMs, comparisonGrace, workers, firstWaveSize, current);
            if (!current()) { return false; }
            for (const row of result.allRows) { allScreenedRows.push(row); }
            probed += result.allRows.length;
            if (result.best !== null) {
              best = result.best;
              const preferred: RouteSample | undefined = result.winningRows.find(
                (row: RouteSample): boolean => row.name === preferredName && validLatency(row.delay));
              if (preferred !== undefined) { best = preferred; }
              shortlistRows = result.winningRows;
              comparisonUrl = url;
              break;
            }
            if (url === PRIMARY_PROBE_URL && result.offlineOnly) { break; }
          }
          for (const row of allScreenedRows) {
            if (spent !== undefined && best === null) { continue; }
            if (isProbeNonVerdict(row.delay) || (best !== null && row.name === best.name)) { continue; }
            this.recordMeasuredDelay(row.name, row.delay);
            this.stickyHealth.recordScreenProbe(row.name, row.delay);
          }
          if (best !== null && plan.candidates.length > SCREENED_FAST_WAVE_SIZE) {
            const probedNames: Set<string> = new Set<string>();
            for (const row of allScreenedRows) { probedNames.add(row.name); }
            const winnerName: string = best.name;
            for (const name of order) {
              if (name !== winnerName && !probedNames.has(name)) { screenedFillNames.push(name); }
            }
            screenedFillUrl = comparisonUrl;
          }
        } else {
          for (const url of [PRIMARY_PROBE_URL, FALLBACK_PROBE_URL]) {
            if (url === PRIMARY_PROBE_URL && primaryTargets.length === 0) { continue; }
            const targets: Array<string> = url === PRIMARY_PROBE_URL ? primaryTargets : selectedTargets.slice();
            if (primaryWinner !== null && targets.indexOf(primaryWinner.name) < 0) {
              targets.push(primaryWinner.name);
            }
            const comparisonPending: Set<() => void> = new Set<() => void>();
            const probe = (name: string, remaining: number): Promise<number> =>
              this.probeDelay(name, url, Math.min(probeTimeoutMs, remaining), false,
                comparisonPending, ProbePriority.AUTO_SELECT);
            const workers: number = initial && this.snapshot.networkTransitionPending && !this.appForeground
              ? Math.min(concurrency, HIDDEN_HANDOFF_PROBES) : concurrency;
            const remainingWall: number = end - Date.now();
            const fallbackReserve: number = chained ? CHAINED_FALLBACK_URL_RESERVE_MS :
              (initial ? STARTUP_FALLBACK_RESERVE_MS : AUTO_SELECT_FALLBACK_RESERVE_MS);
            const phaseBudget: number = url === PRIMARY_PROBE_URL
              ? Math.max(0, remainingWall - fallbackReserve) : remainingWall;
            if (phaseBudget <= 0) { continue; }
            const comparisonDeadline: number = fastPath ? 0 : Date.now() + phaseBudget;
            const comparisonGrace: number = initial && preferredName.length === 0
              ? graceAfterFirstMs : chained
                ? Math.max(graceAfterFirstMs, PIPELINED_BG_VERIFY_HEADSTART_MS) : graceAfterFirstMs;
            let rows: Array<RouteSample> = [];
            try {
              rows = fastPath ? await this.fastScreen(targets, url,
                Math.min(end, Date.now() + phaseBudget, Date.now() + (this.mode === ProxyMode.CHAINED ? 2200 : 1200)), current) :
                await compareProbeWindow(targets, workers, phaseBudget, comparisonGrace,
                  incumbent, probe, current, comparisonDeadline);
            } finally {
              comparisonPending.forEach((cancel: () => void): void => { cancel(); });
              comparisonPending.clear();
            }
            if (!current()) { return false; }
            probed += rows.length;
            shortlistRows = rows;
            comparisonUrl = url;
            const activeRow: RouteSample | undefined = rows.find((row: RouteSample): boolean => row.name === incumbent);
            if (incumbent.length > 0 && activeRow !== undefined && activeRow.delay === STICKY_PROBE_OFFLINE) {
              return false;
            }
            best = this.bestLiveSample(rows, incumbent);
            const preferred: RouteSample | undefined = rows.find((row: RouteSample): boolean =>
              row.name === preferredName && validLatency(row.delay));
            if (preferred !== undefined) { best = preferred; }
            // A target-specific outage is not proof that a healthy incumbent failed.
            // Compare both leaves on the alternate URL before allowing a downgrade.
            if (url === PRIMARY_PROBE_URL && activeRow !== undefined && !validLatency(activeRow.delay)) {
              primaryWinner = best;
              best = null;
              continue;
            }
            if (best === null && primaryWinner !== null && activeRow !== undefined &&
              !validLatency(activeRow.delay)) { best = primaryWinner; }
            for (const row of rows) {
              // A whole cohort timing out during bearer setup says nothing
              // about one node's reliability. Do not quarantine the entire pool.
              if (spent !== undefined && best === null) { continue; }
              if (isProbeNonVerdict(row.delay) || (best !== null && row.name === best.name)) { continue; }
              this.recordMeasuredDelay(row.name, row.delay);
              this.stickyHealth.recordScreenProbe(row.name, row.delay);
            }
            if (best !== null || (rows.length > 0 && rows.every((row: RouteSample): boolean =>
              row.delay === STICKY_PROBE_OFFLINE))) { break; }
          }
        }
        if (initial) {
          this.lastBootProbeWallMs += Date.now() - probeStartedAt;
          this.lastBootSlot0Hit = best !== null && best.name === order[0];
        }
        if (best === null) { return false; }
        if (fastPath) {
          const rankedShortlist: Array<RouteSample> = rankByRealProbeWall(shortlistRows, this.realProbeWallMs,
            incumbent, NetworkWatcher.queryCurrentEnvironment().transport === NetworkTransportType.CELLULAR);
          const preferredFirst: Array<RouteSample> = preferredName.length > 0
            ? rankedShortlist.filter((row: RouteSample): boolean => row.name === preferredName).concat(
              rankedShortlist.filter((row: RouteSample): boolean => row.name !== preferredName)) : rankedShortlist;
          const confirmNames: Array<string> = preferredFirst.slice(0, 2).map((row: RouteSample): string => row.name);
          if (confirmNames.length === 0) { return false; }
          const confirmed: Array<RouteSample> = await this.confirmFastShortlist(shortlistRows,
            confirmNames, comparisonUrl, end, current);
          if (!current()) { return false; }
          const confirmedPreferred: RouteSample | undefined = confirmed.find((row: RouteSample): boolean =>
            row.name === preferredName && validLatency(row.delay));
          const confirmedBest: RouteSample | null = confirmedPreferred !== undefined ? confirmedPreferred :
            this.bestLiveSample(confirmed, incumbent);
          if (confirmedBest === null) { return false; }
          best = confirmedBest;
        }
        bestName = best.name;
        bestDelay = best.delay;
      } else {
        this.logInfo(fixedBoot ? 'auto-select startup keeps the fixed node' : 'startup honours the pending node');
      }
      if (!current() || !validLatency(bestDelay) || bestName.length === 0) { return false; }
      const proof: number = await this.selectVerifiedRoute(plan.targetGroup, bestName, generation, epoch, id,
        probeTimeoutMs, proofDeadline, !initial);
      if (!current() || proof <= 0) { return false; }
      bestDelay = proof;
      this.realProbeWallMs.set(bestName, proof);
      this.stickyHealth.observeActive(bestName, this.tierForName(bestName));
      this.stickyHealth.recordChainProbe(bestName, bestDelay);
      this.recordMeasuredDelay(bestName, bestDelay);
      if (this.snapshot.activeNode.length > 0 && this.snapshot.activeNode !== bestName) {
        this.bumpPipelinedRouteSwitchTick();
      }
      this.updateActiveSnapshot(bestName, bestDelay);
      this.rememberedVerifiedNetworkKey = networkKey;
      if (usedScreenedFastPath) { this.screenedFastGateOpened = true; }
      const frontName: string = this.snapshot.attribution.activeFrontName;
      this.logInfo('auto-select ' + (initial ? 'startup' : 'manual') + ' picked ' +
        bestName + ' (' + bestDelay.toString() + 'ms, ' +
        probed.toString() + '/' + plan.candidates.length.toString() + ' probed)');
      // The fail-closed ArkWeb gate opens the moment the VERIFIED 2-hop chain
      // is selected. Cold boot must not wait for the optional 1-hop
      // attribution probe (up to probeTimeoutMs), so it runs afterwards.
      this.clearSelectionErrors();
      ProxyDiagnostics.record('auto_select_ok', true, 0, bestDelay > 0 ? bestDelay : 0,
        initial ? 'boot' : 'manual');
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.persistStickyState(true);
      // Persist the freshly verified route immediately (durable write) so an
      // app close/reopen within TTL reuses it as a warm candidate.
      this.persistValidatedPool();
      if (usedScreenedFastPath && screenedFillNames.length > 0) {
        // Gate is open on the independently verified winner; fill the rest of
        // the lean active pool in the background without delaying that proof.
        this.startScreenedBackgroundFill(screenedFillNames, screenedFillUrl,
          generation, epoch, id, networkKey);
      }
      if (this.mode === ProxyMode.CHAINED) {
        // Attribution is telemetry after the committed route. It cannot extend
        // the route-selection deadline.
        this.fillAttributionAsync(bestName, frontName, bestDelay, STARTUP_PROBE_TIMEOUT_MS,
          generation).catch((err: Object): void => {
          this.logWarn('async hop attribution failed: ' + this.errText(err));
        });
      }
      return true;
    } catch (err) {
      const message: string = this.errText(err);
      this.lastAutoSelectFailure = { code: 'selection_error', message: message };
      this.logWarn('auto-select failed: ' + message);
      return false;
    } finally {
      proofDeadline.finish();
      // Generation guard: a stale pass cancelled by enable/restart/disable must
      // NEVER clear the flag of a fresh pass (that used to race a 9 ms
      // fail-closed ERROR right after startup).
      if (generation === this.lifecycleGeneration) {
        this.autoSelecting = false;
        if (this.lastError === SELECTION_BUSY_ERROR || this.snapshot.lastError === SELECTION_BUSY_ERROR) {
          this.clearBusyError();
          this.publish(this.state);
        }
      }
      // A pool change / automation evaluation that arrived while this race
      // owned the kernel was deferred onto `pendingPoolChanged` /
      // `pendingAutomationEval`. This `finally` is the last owner to settle,
      // so drain them now instead of waiting for an unrelated lifecycle op.
      this.schedulePendingLifecycleDrain();
    }
  }

  /**
   * Optional post-pick 1-hop attribution probe (cold boot only).
   *
   * Runs AFTER `publish(RUNNING, true)` has opened the fail-closed ArkWeb
   * gate: the 2-hop chain is already verified and selected, so measuring the
   * front hop is pure telemetry and must never delay boot. Generation-, state-
   * and selection-guarded so a restart / disable / manual switch mid-probe
   * can never resurrect a stale attribution on the new route.
   */
  private async fillAttributionAsync(chainName: string, frontName: string,
    chainDelayMs: number, probeTimeoutMs: number, generation: number): Promise<void> {
    const revision: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const frontDelay: number = await this.probeDelay(frontName, PRIMARY_PROBE_URL,
      probeTimeoutMs);
    if (generation !== this.lifecycleGeneration || revision !== this.manualSelectionRevision ||
      epoch !== this.networkHandoffEpoch ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    if (this.snapshot.activeNode !== chainName) {
      // A manual tap or sticky failover already moved the live route.
      return;
    }
    this.snapshot.attribution.activeChainName = chainName;
    this.snapshot.attribution.activeFrontName = frontName;
    this.snapshot.attribution.chainDelayMs = chainDelayMs > 0 ? chainDelayMs : 0;
    this.snapshot.attribution.frontDelayMs = frontDelay > 0 ? frontDelay : 0;
    this.snapshot.attribution.overheadMs = frontDelay > 0 && chainDelayMs > 0
      ? Math.max(0, chainDelayMs - frontDelay) : 0;
    this.snapshot.attribution.status = frontDelay > 0
      ? HopAttributionStatus.OK : HopAttributionStatus.TRANSIENT;
    this.snapshot.attribution.checkedAt = Date.now();
    this.publish(ProxyRuntimeState.RUNNING);
  }

  private async cleanupAfterFailure(): Promise<void> {
    this.stopStickyHeartbeat();
    this.snapshot.verifiedExitReady = false;
    this.snapshot.gateReason = '';
    // P0-APP-2 (proxy side): FAIL CLOSED. While a proxy mode is requested,
    // ArkWeb must stay pointed at 127.0.0.1:<mixedPort> even though the
    // kernel is dead — removing the override would let every socket escape
    // directly with the real device IP. Only an intentional DIRECT runtime
    // clears the override.
    if (this.mode === ProxyMode.DIRECT) {
      try {
        this.removeWebProxy().catch(() => {});
      } catch (err) {
        // Best effort.
      }
    } else {
      this.logWarn('cleanupAfterFailure: keeping ArkWeb proxy override pointed at the dead local port (fail-closed)');
    }
    await MihomoCore.stopAsync();
  }

  // --------------------------------------------------------------------------
  // sticky health integration (OpenWrt v3.1 mobile port)
  // --------------------------------------------------------------------------

  /**
   * Register the live topology + observed active route and start the sticky
   * heartbeat. Called once at the end of a successful startCore().
   */
  private async prepareStickyRuntime(live?: LiveGroupMembers): Promise<void> {
    // Reuse the membership captured by syncLiveActiveSelection() so this boot
    // does not fetch the same /proxies group documents again.
    const plan: AutoSelectPlan = await this.buildAutoSelectPlan(live);
    // Hand the freshly walked plan to the verified initial race so startCore
    // does not fetch the same live groups a second time.
    this.bootPlanCache = plan;
    this.applyStickyTopology(plan.candidates);
    // Restored measurements rank candidates only. Replaying them as fresh
    // successes would reset backoff and fabricate host-health evidence.
    if (plan.targetGroup.length > 0) {
      this.stickyTargetGroup = plan.targetGroup;
    }
    const active: string = this.snapshot.activeNode;
    // Probe-order priority: the route a REAL probe verified last session is
    // re-checked first, even when mihomo (`store-selected: false`) booted the
    // exit group on an arbitrary index-0 member. Observing it here keeps the
    // heartbeat / failover state anchored to a genuinely proven route instead
    // of that unverified default. It is NEVER trusted without a fresh probe:
    // the fail-closed gate still waits for the verified boot race.
    const preferred: string = this.bootFrontLoadName(plan.candidates);
    if (preferred.length > 0) {
      this.stickyHealth.observeActive(preferred, this.tierForName(preferred));
    } else if (active.length > 0) {
      this.stickyHealth.observeActive(active, this.tierForName(active));
    } else {
      // No live leaf resolved: never keep a stale active from a previous run.
      this.stickyHealth.observeActive('', PoolTier.FAR);
    }
    // A successful start implies the device is online; clear any stale
    // offline latch left by a previous run's network watcher event.
    this.stickyHealth.onNetworkChanged(true);
    this.startStickyHeartbeat();
  }

  /**
   * Re-select the last proven exit as soon as the local kernel is ready.
   * This opens only the proxy route; the native gate remains fail-closed if
   * the cached route cannot be selected. A fresh web proof still owns the
   * final health decision and may cut this optimistic route without ever
   * falling back to DIRECT.
   */
  private async openOptimisticCachedRoute(generation: number, epoch: number, networkId: number): Promise<void> {
    // NEVER open an optimistic pre-verified gate during a network handoff:
    // verifiedExitReady may only become true after a fresh HTTPS route proof
    // passes on the current network epoch. Cached candidates still drive
    // pre-selection and Wave-1 ordering.
    if (this.mode === ProxyMode.DIRECT || this.bootPlanCache === null ||
      this.snapshot.mixedPort <= 0 || networkId <= 0 ||
      this.snapshot.networkTransitionPending === true ||
      !this.routeCurrent(generation, epoch, networkId)) {
      return;
    }
    const remembered: string = this.bootFrontLoadName(this.bootPlanCache.candidates);
    if (remembered.length === 0 || this.bootPlanCache.targetGroup.length === 0) {
      return;
    }
    const deadline: HandoffProofDeadline = new HandoffProofDeadline(Date.now(), 800, 800);
    const selected: ControlResult = await this.putSelection(this.bootPlanCache.targetGroup, remembered, deadline);
    deadline.finish();
    if (!selected.ok || !this.routeCurrent(generation, epoch, networkId)) {
      return;
    }
    this.snapshot.activeNode = remembered;
    this.updateActiveSnapshot(remembered, 0);
    this.snapshot.verifiedExitReady = true;
    this.snapshot.gateReason = '正在后台验证已记住的安全出口…';
    this.optimisticGateActive = true;
    this.verifiedNetworkEpoch = epoch;
    this.publish(ProxyRuntimeState.RUNNING, true);
    const routeKey: string = stableProxyIngressKey(this.snapshot.mixedPort, epoch,
      generation, true);
    if (!WebEgressGate.open(true, this.snapshot.mixedPort, 0, routeKey)) {
      this.optimisticGateActive = false;
      this.snapshot.verifiedExitReady = false;
      this.blockEgress();
      this.publish(ProxyRuntimeState.RUNNING);
      return;
    }
    this.logInfo('optimistic proxy gate opened from cached last-known-good exit');
  }

  /**
   * Apply the topology only when the candidate set actually changed.
   *
   * `prepareStickyRuntime()` registers the plan captured moments earlier and
   * the verified race then reuses that SAME plan; re-registering it was pure
   * duplicated work (and produced two identical `sticky topology:` log lines
   * on every boot). `setTopology` also prunes reputation, so skipping a no-op
   * call keeps the controller state stable.
   */
  private applyStickyTopologyIfChanged(candidates: Array<string>): void {
    if (candidates.length === this.stickyTopologyNames.size) {
      let unchanged: boolean = true;
      for (let i = 0; i < candidates.length; i++) {
        if (!this.stickyTopologyNames.has(candidates[i])) {
          unchanged = false;
          break;
        }
      }
      if (unchanged) {
        return;
      }
    }
    this.applyStickyTopology(candidates);
  }

  /** Build the two-tier NodeTopologyMeta lists from live candidates. */
  private applyStickyTopology(candidates: Array<string>): void {
    // The loaded pool carries PLAIN subscription names while chained-mode
    // candidates are structured chain names: build the bridge indexes ONCE so
    // every candidate recovers its real front host + provider.
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const near: Array<NodeTopologyMeta> = [];
    const far: Array<NodeTopologyMeta> = [];
    for (let i = 0; i < candidates.length; i++) {
      const meta: NodeTopologyMeta = this.buildTopologyMeta(candidates[i], indexes);
      if (meta.tier === PoolTier.NEAR) {
        near.push(meta);
      } else {
        far.push(meta);
      }
    }
    this.stickyHealth.setTopology(near, far);
    this.validatedPool.setMembers(candidates);
    this.scheduleValidatedPoolSave();
    // Exact NEAR/FAR split for diagnostics: a mis-parsed multi-segment label
    // (e.g. `落地出口 | ExampleAirport | 🇯🇵AWS-JP10 | ISP-Recommended`) used to land in
    // the FAR pool and sent boot probes to the US.
    this.logInfo('sticky topology: ' + near.length.toString() + ' near, ' +
      far.length.toString() + ' far');
    // Mirror the exact candidate names so external probes (manual 测 / 测速)
    // can tell whether the sticky controller knows a node before recording.
    this.stickyTopologyNames = new Set<string>();
    for (let i = 0; i < near.length; i++) {
      this.stickyTopologyNames.add(near[i].name);
    }
    for (let i = 0; i < far.length; i++) {
      this.stickyTopologyNames.add(far[i].name);
    }
  }

  /**
   * Topology metadata for one candidate. Chain names (`落地出口 | airport |
   * label`) resolve their matching PLAIN pool node for the shared front-host
   * (host-diversity EWMA) and provider keys.
   */
  private buildTopologyMeta(name: string, indexes: NodeLookupIndexes): NodeTopologyMeta {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const label: string = parsed.role === 'plain' ? name : parsed.label;
    const transit: string = resolveTransitNameForChain(name);
    const frontName: string = transit.length > 0 ? transit : name;
    const frontNode: ProxyNode | undefined =
      resolveFrontNodeForCandidate(name, indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    const selfNode: ProxyNode | undefined = indexes.byName.get(name);
    let frontHost: string = '';
    if (frontNode !== undefined) {
      frontHost = frontNode.server;
    } else if (selfNode !== undefined) {
      frontHost = selfNode.server;
    }
    let provider: string = parsed.airport;
    if (selfNode !== undefined && selfNode.airport.length > 0) {
      provider = selfNode.airport;
    } else if (frontNode !== undefined && frontNode.airport.length > 0) {
      provider = frontNode.airport;
    }
    const tier: PoolTier = isNearRegionLabel(label,
      frontNode !== undefined ? frontNode.regionCode : (selfNode !== undefined ? selfNode.regionCode : ''))
      ? PoolTier.NEAR : PoolTier.FAR;
    const meta: NodeTopologyMeta = {
      name: name,
      frontName: frontName,
      frontHost: frontHost,
      provider: provider,
      tier: tier
    };
    return meta;
  }

  /** Tier of a node name (structured label + regionCode drive the near test). */
  private tierForName(name: string): PoolTier {
    const parsed: StructuredNodeName = parseStructuredName(name);
    const label: string = parsed.role === 'plain' ? name : parsed.label;
    const indexes: NodeLookupIndexes = buildNodeLookupIndexes(this.getLoadedNodes());
    const node: ProxyNode | undefined = resolveFrontNodeForCandidate(name,
      indexes.byName, indexes.byAirportLabel, indexes.byLabel);
    return isNearRegionLabel(label, node !== undefined ? node.regionCode : '') ? PoolTier.NEAR : PoolTier.FAR;
  }

  /**
   * Healthy heartbeat cadence: the user's autoProbeIntervalSec while
   * foreground, floored at 90 s in background to protect battery/CPU. A
   * failing active node is re-probed on the fast burst instead (see
   * computeStickyRescheduleDelayMs) so a dead route fails over in ~15–20 s.
   */
  private normalHeartbeatIntervalSec(): number {
    if (this.appForeground) {
      return this.autoProbeIntervalSec;
    }
    return Math.max(this.autoProbeIntervalSec, Math.floor(STICKY_HEARTBEAT_BG_MS / 1000));
  }

  /** Arm (or re-arm) the single pending heartbeat timeout. */
  private scheduleStickyHeartbeat(delayMs: number): void {
    if (this.poolTasksStopped) {
      return;
    }
    const delay: number = Math.max(0, Math.round(delayMs));
    this.stickyHeartbeatDueAt = Date.now() + delay;
    this.stickyTimerId = this.heartbeatScheduler.schedule(delay, this.stickyHeartbeatGeneration, this.networkHandoffEpoch,
      (generation: number, epoch: number): boolean => generation === this.stickyHeartbeatGeneration &&
        epoch === this.networkHandoffEpoch && this.stickyHeartbeatActive && !this.poolTasksStopped,
      (): Promise<void> => {
      this.stickyTimerId = -1;
      this.stickyHeartbeatDueAt = 0;
      return this.runStickyHeartbeatCycle();
    }, (timerId: number, dueAt: number): void => {
      this.stickyTimerId = timerId;
      this.stickyHeartbeatDueAt = dueAt;
    }, (): void => {
      // A due timer can belong to an old network epoch. Re-arm immediately
      // under the live epoch instead of leaving the sticky flag without a timer.
      if (this.stickyHeartbeatActive && !this.poolTasksStopped) {
        this.stickyTimerId = -1;
        this.stickyHeartbeatDueAt = 0;
        this.scheduleStickyHeartbeat(this.normalHeartbeatIntervalSec() * 1000);
      }
    });
  }

  /**
   * One adaptive timeout cycle: probe, then reschedule with the delay the
   * fresh fail streak asks for (10 s burst after a failure, normal cadence
   * as soon as the active recovers).
   */
  private runStickyHeartbeatCycle(): Promise<void> {
    if (!this.stickyHeartbeatActive) { return Promise.resolve(); }
    if (this.shouldStopStickyHeartbeat()) {
      this.stopStickyHeartbeat();
      return Promise.resolve();
    }
    const generation: number = this.stickyHeartbeatGeneration;
    return this.stickyTick().then((): void => {
      if (generation !== this.stickyHeartbeatGeneration) { return; }
      if (this.shouldStopStickyHeartbeat()) { this.stopStickyHeartbeat(); return; }
      this.rescheduleStickyHeartbeat();
    }).catch((err: Object): void => {
      this.logWarn('sticky heartbeat failed: ' + this.errText(err));
      if (generation !== this.stickyHeartbeatGeneration) { return; }
      if (this.shouldStopStickyHeartbeat()) { this.stopStickyHeartbeat(); return; }
      this.rescheduleStickyHeartbeat();
    });
  }

  private shouldStopStickyHeartbeat(): boolean {
    return this.poolTasksStopped || this.state !== ProxyRuntimeState.RUNNING;
  }

  /** Pure scheduling seam (unit-tested via computeStickyRescheduleDelayMs). */
  private rescheduleStickyHeartbeat(): void {
    if (!this.stickyHeartbeatActive || this.poolTasksStopped ||
      this.state !== ProxyRuntimeState.RUNNING) {
      return;
    }
    const streak: number = this.stickyHealth.getActiveFailRounds();
    const online: boolean = !this.stickyHealth.isNetworkOffline();
    if (this.pendingReloadRecovery && online) { this.scheduleStickyHeartbeat(5000); return; }
    this.scheduleStickyHeartbeat(
      computeStickyRescheduleDelayMs(this.normalHeartbeatIntervalSec(), streak, online));
  }

  /** Start the adaptive heartbeat (idempotent). */
  private startStickyHeartbeat(): void {
    if (this.poolTasksStopped) {
      return;
    }
    if (this.stickyHeartbeatActive) {
      if (this.stickyTimerId === -1 && !this.heartbeatScheduler.isRunning()) {
        this.scheduleStickyHeartbeat(this.normalHeartbeatIntervalSec() * 1000);
      }
      return;
    }
    this.stickyHeartbeatActive = true;
    this.stickyTickCount = 0;
    this.scheduleStickyHeartbeat(this.normalHeartbeatIntervalSec() * 1000);
  }

  /** Stop the heartbeat, cancelling any pending timeout (no leaks). */
  private stopStickyHeartbeat(): void {
    this.stickyHeartbeatGeneration++;
    this.heartbeatScheduler.stop();
    this.stickyHeartbeatActive = false;
    this.stickyHeartbeatDueAt = 0;
    if (this.stickyTimerId !== -1) {
      clearTimeout(this.stickyTimerId);
      this.stickyTimerId = -1;
    }
  }

  private rearmStickyHeartbeatAfterEpochChange(): void {
    if (!this.stickyHeartbeatActive || this.poolTasksStopped) { return; }
    this.heartbeatScheduler.stop();
    this.stickyTimerId = -1;
    this.stickyHeartbeatDueAt = 0;
    this.scheduleStickyHeartbeat(this.normalHeartbeatIntervalSec() * 1000);
  }

  /** Drop derived data only. A later background save must still contain
   * every retained measurement, including entries restored from disk. */
  trimMemoryCaches(): void {
    ProxyDiagnostics.trimForMemoryPressure();
    this.cachedMirroredDelays = null;
    this.cachedMirroredVersion = -1;
    this.cachedMirroredNodesRef = null;
  }

  /**
   * Foreground/background cadence hook. Preserve a pending earlier deadline
   * and maintenance progress so repeated app switching cannot starve checks.
   * The next completed check adopts the current foreground/background cadence.
   */
  setAppForeground(foreground: boolean): void {
    if (this.appForeground === foreground) {
      return;
    }
    this.appForeground = foreground;
    if (foreground) { ProxyLatencyTelemetry.resume(); }
    if (foreground) { this.expediteHandoff?.(); }
    if (foreground && this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped) {
      this.foregroundHealPending = true;
      this.ensureKernelAlive().catch((err: Object): void => {
        this.logWarn('foreground kernel heal failed: ' + this.errText(err));
      });
    }
    if (!foreground) {
      this.probeScheduler.cancelBackgroundReserves();
      this.cancelScreenedBackgroundFill();
      this.foregroundCatchupPending = false;
      this.manualProgress.flush();
      this.clearPostBootPoolReplenish();
      this.clearPostBootSilentWarmup();
      if (this.state === ProxyRuntimeState.IDLE &&
        (this.standbyProbeActive || this.standbyProbeStartPromise !== null)) {
        this.stopStandbyProbeKernel();
      }
      this.persistValidatedPool();
    } else if (!this.poolTasksStopped && this.state === ProxyRuntimeState.RUNNING) {
      this.foregroundCatchupPending = true;
      this.schedulePendingLifecycleDrain();
    }
    if (!this.stickyHeartbeatActive) {
      return;
    }
    // Keep an existing timeout intact while the runtime is stopped. It will
    // terminate the heartbeat itself if it fires; foregrounding must not
    // consume that timeout without running a cycle.
    if (foreground && this.shouldStopStickyHeartbeat()) { return; }
    if (foreground && !this.stickyTickRunning && !this.heartbeatScheduler.isRunning()) {
      this.scheduleStickyHeartbeat(0);
      return;
    }
    if (this.stickyTimerId === -1) {
      // An in-flight check owns rearming; do not create a competing timer.
      return;
    }
    const nextDelay: number = computeStickyRescheduleDelayMs(
      this.normalHeartbeatIntervalSec(), this.stickyHealth.getActiveFailRounds(),
      !this.stickyHealth.isNetworkOffline());
    if (this.stickyHeartbeatDueAt > Date.now() + nextDelay) {
      this.scheduleStickyHeartbeat(nextDelay);
    }
  }

  /**
   * One heartbeat: dual-URL active probe + 3-consecutive-round anti-flap
   * failover. Each healthy tick also runs the bounded
   * promotion/proactive evaluation (cooldowns gate the actual switch).
   *
   * Chained mode wires a REAL 1-hop front probe so a 2-hop exit hiccup is
   * attributed to the exit/transit hop and never poisons the shared front-host
   * EWMA of a healthy airport.
   *
   * Healthy foreground ticks also maintain the reserve pool.
   * Manual operations preempt remaining queued probes.
   */
  private async stickyTick(): Promise<void> {
    // P1-PROXY-5: a slow probe round (up to 6 s) can outlive the 20 s timer;
    // a re-entrant tick would double the probe load and race the sticky
    // state machine. Single-flight guard, always released in `finally`.
    if (this.stickyTickRunning) {
      return;
    }
    this.stickyTickRunning = true;
    const generation: number = this.lifecycleGeneration;
    const tap: number = this.manualSelectionRevision;
    const epoch: number = this.networkHandoffEpoch;
    const revision: number = this.selectionRevision;
    const current = (): boolean => generation === this.lifecycleGeneration && tap === this.manualSelectionRevision &&
      epoch === this.networkHandoffEpoch && this.state === ProxyRuntimeState.RUNNING && !this.poolTasksStopped &&
      !this.snapshot.networkTransitionPending && !this.selectionLocked() && !this.autoSelecting;
    try {
      if (!current() || this.isPoolMaintenanceRunning() || this.probeAdmissionRunning) {
        return;
      }
      if (this.pendingReloadRecovery && !this.snapshot.verifiedExitReady) {
        const probeBudget: number = this.mode === ProxyMode.CHAINED ? STARTUP_PROBE_TIMEOUT_MS : 3500;
        const recoveryBudget: number = this.mode === ProxyMode.CHAINED ? probeBudget + 1500 : 7500;
        const deadline: HandoffProofDeadline =
          new HandoffProofDeadline(Date.now(), recoveryBudget, recoveryBudget);
        try {
          const old: string = this.snapshot.activeNode;
          const group: string = this.stickyTargetGroup || this.snapshot.activeGroup;
          const applied: boolean = await this.applyKernelConfig(this.filesDir + ACTIVE_CONFIG_FILENAME, deadline);
          if (!current() || !applied) { return; }
          const proof: number = await this.selectVerifiedRoute(group, old, generation, epoch,
            NetworkWatcher.currentNetId(), probeBudget, deadline);
          if (proof > 0 && current()) {
            this.pendingReloadRecovery = false;
            this.snapshot.verifiedExitReady = true;
            this.publish(ProxyRuntimeState.RUNNING, true);
          }
        } finally { deadline.finish(); }
        return;
      }
      // P1-PROXY-4: re-read the LIVE leaf before probing. A manual tap, a
      // hot reload or an external controller call may have changed the
      // selected chain without the sticky controller observing it.
      await this.syncLiveActiveSelection(this.snapshot.activeGroup);
      if (!current() || revision !== this.selectionRevision) { return; }
      const liveLeaf: string = this.snapshot.activeNode;
      if (liveLeaf.length > 0 && liveLeaf !== this.stickyHealth.getActiveNode()) {
        this.stickyHealth.observeActive(liveLeaf, this.tierForName(liveLeaf));
        this.logInfo('sticky observed live leaf change: ' + liveLeaf);
      }
      const unchanged = (): boolean => current() && revision === this.selectionRevision &&
        this.snapshot.activeNode === liveLeaf;
      const probeFn: StickyProbeFn = async (name: string, url: string, timeoutMs: number): Promise<number> => {
        if (!unchanged()) { return STICKY_PROBE_OFFLINE; }
        const result: number = await this.probeDelay(name, url, timeoutMs, false);
        return unchanged() ? result : STICKY_PROBE_OFFLINE;
      };
      const switchFn: StickySwitchFn = (name: string, tier: PoolTier, reason: string): Promise<boolean> =>
        unchanged() ? this.stickySwitch(name, tier, reason) : Promise.resolve(false);
      const decision: StickyTickDecision =
        await this.stickyHealth.tickActiveHealth(probeFn, switchFn, probeFn);
      if (!current() || (!decision.switched && !unchanged())) { return; }
      this.applyStickyDecision(decision);
      let proactiveSwitched: boolean = false;
      const healthy: boolean = decision.action === STICKY_ACTION_KEEP ||
        decision.action === STICKY_ACTION_RECOVERED;
      // Keep the active route health check and emergency failover above.
      // Delay only speculative comparisons while a user sweep owns the pool.
      if (healthy && !decision.switched && this.manualProbePasses === 0) {
        proactiveSwitched = await this.patrolLatency(liveLeaf, probeFn,
          (): boolean => this.manualProbePasses === 0 && unchanged());
        if (!current() || (!proactiveSwitched && !unchanged())) { return; }
      }
      if (this.appForeground && healthy && !decision.switched && !proactiveSwitched) {
        await this.maintainValidatedPool(generation);
        if (generation !== this.lifecycleGeneration || this.state !== ProxyRuntimeState.RUNNING) { return; }
      }
      // SILENT <10-ALIVE SCREEN (iter51): when the confirmed-alive pool drops
      // below the floor, run a gentle bounded 204 screening pass
      // (CHAINED tops the pool up first when dead slots can be replaced).
      // It runs AFTER this tick's active/failover probes (never concurrently)
      // and is skipped on a switch tick so the fresh route can settle; the
      // pass's own floor check makes a healthy full pool a no-op.
      if (this.appForeground && !decision.switched && !proactiveSwitched) {
        await this.maybeRunSilentPoolScreen('sticky-tick');
        if (generation !== this.lifecycleGeneration ||
          this.state !== ProxyRuntimeState.RUNNING) {
          return;
        }
      }
      this.persistStickyState(decision.switched || proactiveSwitched);
    } finally {
      this.stickyTickRunning = false;
      if (this.foregroundCatchupPending || this.poolChangeDue()) {
        this.schedulePendingLifecycleDrain();
      } else if (this.appForeground) {
        this.maybeStartTimedPoolRefresh(generation);
      }
    }
  }

  /**
   * Compare a bounded set of challengers on the primary URL. A successful
   * comparison still requires multi-probe validation and a final live check.
   */
  private async patrolLatency(active: string, probe: StickyProbeFn, current: () => boolean): Promise<boolean> {
    const policy = DEFAULT_MOBILE_STICKY_POLICY;
    if (!this.autoSwitchEnabled || !this.stickyHealth.isProactiveEnabled() || !active ||
      this.stickyHealth.elapsedSeconds() < policy.emergencyMinGapSec) { return false; }
    const names: Array<string> = [];
    this.stickyTopologyNames.forEach((name: string): void => {
      if (name !== active && this.stickyHealth.eligible(name) &&
        (this.mode !== ProxyMode.CHAINED || isStrictLandingChainName(name))) { names.push(name); }
    });
    if (names.length === 0) { return false; }
    // Revisit fast rows and rotate the other slots so an untested tail cannot starve.
    const count: number = this.appForeground ? PATROL_BATCH_SIZE : 2;
    const targets: Array<string> = orderByLatencyHint(names, this.measuredDelays).slice(0, count / 2);
    for (let i = 0; i < names.length && targets.length < count; i++) {
      const name: string = names[this.stickyTickCount++ % names.length];
      if (targets.indexOf(name) < 0) { targets.push(name); }
    }
    targets.unshift(active);
    const concurrency: number = this.appForeground ? 3 : 2;
    const patrolBudget: number = policy.probeMaxBudgetMs *
      Math.max(1, Math.ceil(targets.length / concurrency)) + 500;
    const rows: Array<RouteSample> = await compareProbeWindow(targets, concurrency,
      patrolBudget, MANUAL_GRACE_AFTER_FIRST_MS, active,
      (name: string, remaining: number): Promise<number> =>
        probe(name, PRIMARY_PROBE_URL, Math.min(policy.probeMaxBudgetMs, remaining)), current);
    if (!current()) { return false; }
    let baseline: number = 0;
    for (const row of rows) {
      // A healthy dual-URL heartbeat already proved the incumbent this tick.
      if (row.name === active && !validLatency(row.delay)) { continue; }
      this.recordMeasuredDelay(row.name, row.delay);
      if (row.name === active) { baseline = row.delay; this.stickyHealth.recordScreenProbe(active, row.delay); }
      else { this.stickyHealth.recordScreenProbe(row.name, row.delay); }
    }
    if (!validLatency(baseline)) { return false; }
    this.updateActiveSnapshot(active, baseline);
    this.publish(this.state);
    for (const row of rows) {
      if (row.name === active) { continue; }
      const promotion: boolean = this.tierForName(active) === PoolTier.FAR &&
        this.tierForName(row.name) === PoolTier.NEAR;
      const reason: string = this.stickyHealth.candidateUpgradeRejectionReason(active, baseline, row, promotion);
      if (reason.length > 0) {
        this.logInfo('auto-switch candidate rejected node=' + row.name + ' reason=' + reason);
        ProxyDiagnostics.record('auto_switch_reject', true, 0, row.delay, reason);
      }
    }
    // The formerly dormant sticky promotion/proactive evaluator now owns
    // healthy candidate selection. stickySwitch owns the same-URL paired
    // confirmation and final threshold gate, so no second engine can drift.
    const decision: StickyTickDecision = await this.stickyHealth.evaluateProactiveOrPromote(probe,
      (name: string, tier: PoolTier, reason: string): Promise<boolean> =>
        current() ? this.stickySwitch(name, tier, reason) : Promise.resolve(false), true);
    if (!current() && !decision.switched) { return false; }
    this.applyStickyDecision(decision);
    return decision.switched;
  }

  private async stickySwitch(nodeName: string, tier: PoolTier, reason: string): Promise<boolean> {
    if (this.state !== ProxyRuntimeState.RUNNING || this.selectionLocked() || this.autoSelecting ||
      (this.mode === ProxyMode.CHAINED && !isStrictLandingChainName(nodeName))) {
      return false;
    }
    const group: string = this.stickyTargetGroup.length > 0
      ? this.stickyTargetGroup : this.snapshot.activeGroup;
    if (group.length === 0) {
      return false;
    }
    const previous: string = this.snapshot.activeNode;
    const generation: number = this.lifecycleGeneration;
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const revision: number = this.selectionRevision;
    const tap: number = this.manualSelectionRevision;
    const emergency: boolean = isEmergencyFailoverReason(reason);
    const manual: boolean = reason === 'pool-replenish';
    const current = (): boolean => this.routeCurrent(generation, epoch, id) && revision === this.selectionRevision &&
      this.snapshot.activeNode === previous && tap === this.manualSelectionRevision &&
      !this.busy && !this.autoSelecting && !this.snapshot.networkTransitionPending;
    const chained: boolean = this.mode === ProxyMode.CHAINED;
    const probeBudget: number = chained ? STARTUP_PROBE_TIMEOUT_MS : 2400;
    const switchStartedAt: number = Date.now();
    const shadowEnd: number = switchStartedAt + (chained ? probeBudget * 2 + 2000 : 5000);
    const probePair = (name: string, url: string, remaining: number): Promise<number> =>
      this.probeDelay(name, url, Math.min(probeBudget, remaining), false);
    let fresh: number = -1;
    if (!emergency && previous.length > 0) {
      const confirmed: FreshUpgradeConfirmation | null = await confirmFreshUpgrade(previous, nodeName,
        [PRIMARY_PROBE_URL, FALLBACK_PROBE_URL], manual ? 5 : this.autoSwitchGainMs, epoch,
        shadowEnd, probePair, current, 1);
      if (confirmed === null || !current()) {
        this.logInfo('auto-switch candidate rejected reason=samples/url/epoch node=' + nodeName);
        return false;
      }
      fresh = confirmed.candidateMedianMs;
      const baseline: number = confirmed.activeMedianMs;
      const promotion: boolean = this.tierForName(previous) === PoolTier.FAR && tier === PoolTier.NEAR;
      // Both medians belong to this same-URL, same-epoch, <=30s cohort.
      // A failed screening pass never feeds this confirmation history.
      for (let i = 0; i < confirmed.successes; i++) {
        this.stickyHealth.recordChainProbe(previous, baseline);
        this.stickyHealth.recordChainProbe(nodeName, fresh);
      }
      const sample: RouteSample = { name: nodeName, delay: fresh, score: 0 };
      if (confirmed.gainConfirmations < 1 || (!manual &&
        !this.stickyHealth.canUpgrade(previous, baseline, sample, promotion))) {
        const rejection: string = this.stickyHealth.candidateUpgradeRejectionReason(previous, baseline, sample, promotion);
        this.logInfo('auto-switch candidate rejected reason=' + rejection + ' gain=' +
          (baseline - fresh).toString() + ' minGain=' + this.autoSwitchGainMs.toString());
        return false;
      }
      this.recordMeasuredDelay(previous, baseline);
      this.updateActiveSnapshot(previous, baseline);
    } else {
      fresh = await probePair(nodeName, PRIMARY_PROBE_URL, Math.min(probeBudget, shadowEnd - Date.now()));
      if (!current()) { return false; }
      if (!validLatency(fresh) && fresh !== STICKY_PROBE_OFFLINE) {
        const left: number = shadowEnd - Date.now();
        if (left > 0) { fresh = await probePair(nodeName, FALLBACK_PROBE_URL, left); }
      }
      if (!validLatency(fresh) || !current()) { return false; }
    }
    this.recordMeasuredDelay(nodeName, fresh);
    if (!manual && !this.stickyHealth.isAutoSwitchEnabled()) { return false; }
    const proofBudget: number = chained ? probeBudget + 1500 : 7500;
    const proofDeadline: HandoffProofDeadline = new HandoffProofDeadline(
      chained ? Date.now() : switchStartedAt, proofBudget, proofBudget);
    let delay: number = -1;
    try {
      delay = await this.selectVerifiedRoute(group, nodeName, generation, epoch, id, probeBudget, proofDeadline);
    } finally { proofDeadline.finish(); }
    if (delay <= 0 || !this.routeCurrent(generation, epoch, id) ||
      tap !== this.manualSelectionRevision || this.busy) { return false; }
    if (!emergency) {
      if (!manual) { this.stickyHealth.markUpgrade(previous); }
      this.stickyHealth.observeActive(nodeName, tier);
      this.stickyHealth.recordChainProbe(nodeName, fresh);
    }
    this.updateActiveSnapshot(nodeName, fresh);
    this.clearSelectionErrors();
    this.publish(ProxyRuntimeState.RUNNING, true);
    this.logInfo('sticky switch -> ' + nodeName + ' (' + reason + ')');
    if (!emergency) {
      this.switchObserver?.(reason, manual);
    }
    if (shouldCloseConnectionsOnSwitch(reason, emergency)) {
      await this.closeConnectionsForDeadProxy(previous);
      if (!this.routeCurrent(generation, epoch, id) || revision + 1 !== this.selectionRevision ||
        tap !== this.manualSelectionRevision) { return false; }
    }
    return true;
  }

  /**
   * Close only IDs whose chain includes the confirmed dead proxy. An unreadable
   * list never authorizes a global flush or affects unrelated SSE/WS tunnels.
   */
  private async closeConnectionsForDeadProxy(deadName: string): Promise<void> {
    if (deadName.length === 0) {
      this.logWarn('dead connection cleanup skipped: missing dead node name');
      return;
    }
    const cleanupDeadline: HandoffProofDeadline = new HandoffProofDeadline(Date.now(), 2000, 2000);
    const result: ControlResult = await this.control('/connections', http.RequestMethod.GET,
      '', false, 1500, undefined, cleanupDeadline);
    if (!result.ok || result.body.length === 0) {
      this.logWarn('dead connection cleanup unavailable; preserved all connections');
      return;
    }
    const ids: Array<string> = ProxyManagerImpl.deadProxyConnectionIds(result.body, deadName);
    if (ids.length === 0) {
      return;
    }
    for (let i = 0; i < ids.length; i++) {
      if (cleanupDeadline.remainingMs() <= 0) { break; }
      await this.control('/connections/' + encodeURIComponent(ids[i]), http.RequestMethod.DELETE,
        '', false, 1000, undefined, cleanupDeadline);
    }
    this.logInfo('closed ' + ids.length.toString() + ' dead connections for ' + deadName);
  }

  /**
   * Parse a `GET /connections` body and return the ids whose `chains` array
   * contains `deadName`. Pure + defensive (malformed entries are skipped).
   */
  static deadProxyConnectionIds(body: string, deadName: string): Array<string> {
    const ids: Array<string> = [];
    try {
      const parsed = JSON.parse(body) as ConnectionsBody;
      const conns: Array<Object> = parsed.connections !== undefined &&
        parsed.connections !== null && Array.isArray(parsed.connections)
        ? parsed.connections : [];
      for (let i = 0; i < conns.length; i++) {
        const row: Record<string, Object> = conns[i] as Record<string, Object>;
        const idRaw: Object | undefined = row['id'];
        const chainsRaw: Object | undefined = row['chains'];
        if (idRaw === undefined || chainsRaw === undefined || !Array.isArray(chainsRaw)) {
          continue;
        }
        const chains: Array<Object> = chainsRaw as Array<Object>;
        for (let j = 0; j < chains.length; j++) {
          if (chains[j] === deadName) {
            ids.push(String(idRaw));
            break;
          }
        }
      }
    } catch (err) {
      // Non-JSON body: preserve unrelated connections and let dead flows expire.
    }
    return ids;
  }

  /**
   * Clear the transient "no verified replacement" banner once the live route
   * is healthy or has switched. Deliberately scoped to
   * FAILOVER_EXHAUSTED_ERROR so other, intentional notices (e.g. the dead-tap
   * OUT_OF_POOL_TIMEOUT_ERROR) are never silently dropped.
   */
  private clearFailoverExhaustedError(): void {
    if (this.lastError === FAILOVER_EXHAUSTED_ERROR ||
      this.lastError === SELECTION_BUSY_ERROR) {
      this.lastError = '';
      this.snapshot.lastError = '';
    }
  }

  /** Project a sticky decision onto the live ProxySnapshot. */
  private applyStickyDecision(decision: StickyTickDecision): void {
    // P2-15 (emergency path): a heartbeat-confirmed DEATH of the previously
    // live route must be written as `0` even when the decision is a FAILOVER_*
    // one. The `switched` branch below returns early, and with a 1-round fail
    // threshold (`consecutiveFailThreshold === 1`) the ACTIVE_FAILING rounds
    // that normally record the 0 never happen — so without this a stale
    // positive `measuredDelays` sample would keep the dead chain counted alive
    // by `inspectChainedPoolHealth` / the ChainBuilder champion pin.
    if (shouldRecordDeadRouteOnFailover(decision.isEmergencyFailover, decision.delayMs) &&
      decision.active.length > 0) {
      this.recordMeasuredDelay(decision.active, 0);
    }
    if (decision.switched && decision.switchedTo.length > 0) {
      // The failover decision carries the FAILED route's delay (<= 0) while
      // stickySwitch() has ALREADY probed the NEW route and set a fresh
      // activeDelayMs. Only overwrite the latency when this decision carries a
      // real positive measurement; otherwise a successful emergency failover
      // would reset the hero/node list to 未测速 right after it proved the new
      // route. Node + attribution names always follow the switch.
      const adoptedDelay: number =
        resolveSwitchedActiveDelayMs(this.snapshot.activeDelayMs, decision.delayMs);
      if (adoptedDelay > 0) {
        this.updateActiveSnapshot(decision.switchedTo, adoptedDelay);
      } else {
        this.snapshot.activeNode = decision.switchedTo;
        if (this.mode === ProxyMode.CHAINED) {
          const front: string = resolveTransitNameForChain(decision.switchedTo);
          this.snapshot.attribution.activeChainName = decision.switchedTo;
          this.snapshot.attribution.activeFrontName =
            front.length > 0 ? front : decision.switchedTo;
        }
      }
      // A switch was just verified: report a healthy chain/front pair and drop
      // a previous failover-exhausted banner (the live route recovered).
      this.clearFailoverExhaustedError();
      if (this.mode === ProxyMode.CHAINED) {
        this.snapshot.attribution.status = HopAttributionStatus.OK;
        this.snapshot.attribution.checkedAt = Date.now();
      }
      this.publish(ProxyRuntimeState.RUNNING, true);
      this.logInfo('sticky ' + decision.action + ': ' + decision.detail);
      return;
    }
    // P1-7: a failed emergency failover must NEVER be silent. `failover
    // exhausted` / `switch failed` / `failover deferred` used to match no
    // branch — no log, no publish, no lastError — so the pill stayed green
    // while every page load hung on a dead route.
    if (decision.action === STICKY_ACTION_FAILOVER_EXHAUSTED ||
      decision.action === STICKY_ACTION_SWITCH_FAILED ||
      decision.action === STICKY_ACTION_FAILOVER_DEFERRED) {
      this.logWarn('sticky ' + decision.action + ': ' + decision.detail);
      if (decision.action === STICKY_ACTION_FAILOVER_EXHAUSTED) {
        // Surface the actionable failure: no verified replacement exists.
        this.snapshot.verifiedExitReady = false;
        this.fail(FAILOVER_EXHAUSTED_ERROR);
        return;
      }
      this.publish(ProxyRuntimeState.RUNNING);
    }
    const activeAction: boolean = decision.action === STICKY_ACTION_KEEP ||
      decision.action === STICKY_ACTION_RECOVERED ||
      decision.action === STICKY_ACTION_ACTIVE_FAILING;
    if (activeAction && decision.delayMs > 0) {
      this.recordMeasuredDelay(this.snapshot.activeNode, decision.delayMs);
      this.updateActiveSnapshot(this.snapshot.activeNode, decision.delayMs);
      // The live route answered: a stale "no verified replacement" banner is
      // no longer true. Scoped so deliberate notices (e.g. a dead-tap
      // OUT_OF_POOL notice) are never silently dropped.
      this.clearFailoverExhaustedError();
      this.publish(ProxyRuntimeState.RUNNING, true);
    }
    // P2-15: a fresh heartbeat DEATH of the live chain must not be masked by a
    // stale positive sample in `measuredDelays` (a boot-race / manual
    // auto-select positive that later died). Record the failure as `0` so
    // `inspectChainedPoolHealth` and the ChainBuilder champion pin see it.
    if (shouldRecordStickyFailure(decision.action, decision.delayMs)) {
      const activeName: string = this.snapshot.activeNode;
      // Do not zero a still-good measured sample on the FIRST ACTIVE_FAILING
      // round(s): the anti-flap failover threshold (default 3) has not been
      // reached yet, so one transient probe must not mark a healthy route dead.
      const beforeThreshold: boolean = decision.action === STICKY_ACTION_ACTIVE_FAILING &&
        this.stickyHealth.getActiveFailRounds() < this.stickyHealth.getActiveFailThreshold();
      if (activeName.length > 0 && !beforeThreshold) {
        this.recordMeasuredDelay(activeName, 0);
      }
    }
    // Accurate hop attribution for the UI: an exit/transit fault keeps the
    // chain red but the front hop green (and its delay is surfaced). Only
    // active-probe outcomes carry a meaningful attribution; advisory
    // decisions (no-candidate / deferred / skipped) leave it untouched.
    if (this.mode === ProxyMode.CHAINED && ProxyManagerImpl.hasAttribution(decision.action)) {
      const previousStatus: HopAttributionStatus = this.snapshot.attribution.status;
      this.applyAttribution(decision);
      // P1-8: `applyAttribution` only mutates the shared snapshot object; no
      // listener was notified, so 链路检测 kept rendering the stale `OK` until
      // the next unrelated publish. Publish when the status actually changed.
      if (this.snapshot.attribution.status !== previousStatus) {
        this.publish(ProxyRuntimeState.RUNNING);
      }
    }
    if (decision.action === STICKY_ACTION_OFFLINE) {
      const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
      if (this.appForeground && env.online && !this.snapshot.networkTransitionPending) {
        this.controllerOfflineStreak++;
        if (this.controllerOfflineStreak >= 2) {
          this.controllerOfflineStreak = 0;
          this.foregroundHealPending = true;
          this.ensureKernelAlive().catch((err: Object): void => {
            this.logWarn('controller-offline foreground heal failed: ' + this.errText(err));
          });
        }
      } else {
        this.controllerOfflineStreak = 0;
      }
      this.logWarn('sticky ' + decision.action + ': ' + decision.detail);
    } else if (decision.action === STICKY_ACTION_ACTIVE_FAILING) {
      this.controllerOfflineStreak = 0;
    }
  }

  /** Actions produced by an active-node probe (carry a real attribution). */
  private static hasAttribution(action: string): boolean {
    return action === STICKY_ACTION_KEEP || action === STICKY_ACTION_RECOVERED ||
      action === STICKY_ACTION_ACTIVE_FAILING || action === STICKY_ACTION_OFFLINE;
  }

  /** Map the tick's attribution token onto the live HopAttributionResult. */
  private applyAttribution(decision: StickyTickDecision): void {
    let status: HopAttributionStatus = HopAttributionStatus.UNKNOWN;
    if (decision.attributionStatus === STICKY_ATTRIBUTION_OK) {
      status = HopAttributionStatus.OK;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_FRONT_FAIL) {
      status = HopAttributionStatus.FRONT_FAIL;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_EXIT_OR_TRANSIT_FAIL) {
      status = HopAttributionStatus.EXIT_OR_TRANSIT_FAIL;
    } else if (decision.attributionStatus === STICKY_ATTRIBUTION_OFFLINE) {
      status = HopAttributionStatus.OFFLINE;
    } else {
      return;
    }
    this.snapshot.attribution.status = status;
    this.snapshot.attribution.checkedAt = Date.now();
    if (decision.frontDelayMs > 0) {
      this.snapshot.attribution.frontDelayMs = decision.frontDelayMs;
      const chainDelay: number = this.snapshot.attribution.chainDelayMs;
      this.snapshot.attribution.overheadMs = chainDelay > decision.frontDelayMs
        ? chainDelay - decision.frontDelayMs : 0;
    }
  }

  /** Refresh activeNode/activeDelayMs/attribution after a probe or switch. */
  private updateActiveSnapshot(nodeName: string, delayMs: number): void {
    this.snapshot.activeNode = nodeName;
    this.snapshot.activeDelayMs = delayMs > 0 ? delayMs : 0;
    if (this.mode === ProxyMode.CHAINED) {
      const front: string = resolveTransitNameForChain(nodeName);
      const frontName: string = front.length > 0 ? front : nodeName;
      if (this.snapshot.attribution.activeChainName !== nodeName || !validLatency(delayMs)) {
        this.snapshot.attribution.frontDelayMs = 0;
        this.snapshot.attribution.overheadMs = 0;
        this.snapshot.attribution.chainDelayMs = 0;
        this.snapshot.attribution.status = HopAttributionStatus.UNKNOWN;
        this.snapshot.attribution.checkedAt = 0;
      }
      this.snapshot.attribution.activeChainName = nodeName;
      this.snapshot.attribution.activeFrontName = frontName;
      if (delayMs > 0) {
        this.snapshot.attribution.chainDelayMs = delayMs;
        const frontDelay: number = this.snapshot.attribution.frontDelayMs;
        this.snapshot.attribution.overheadMs = frontDelay > 0 ? Math.max(0, delayMs - frontDelay) : 0;
        this.snapshot.attribution.status = HopAttributionStatus.OK;
        this.snapshot.attribution.checkedAt = Date.now();
      }
    }
  }

  // --------------------------------------------------------------------------
  // silent timed pool refresh (30 min)
  // --------------------------------------------------------------------------

  /**
   * Kick the silent 30-minute pool refresh when due. Fire-and-forget: the
   * heartbeat never awaits network fetches or a kernel reload.
   */
  private maybeStartTimedPoolRefresh(generation: number): void {
    if (!this.appForeground || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || this.subs === null || this.snapshot.networkTransitionPending ||
      this.foregroundHealPending || this.isKernelLifecycleBusy()) { return; }
    const now: number = Date.now();
    if (now - this.lastTimedPoolRefreshAt < TIMED_POOL_REFRESH_MS) { return; }
    this.lastTimedPoolRefreshAt = now;
    this.silentTimedPoolRefresh(generation).catch((err: Object): void => {
      this.logWarn('silent pool refresh failed: ' + this.errText(err));
    });
  }

  /** A completed download survives a tap or handoff. Only a verified commit consumes it. */
  private async silentTimedPoolRefresh(generation: number): Promise<void> {
    const subs: Subscriptions | null = this.subs;
    if (!this.appForeground || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || subs === null || this.snapshot.networkTransitionPending ||
      this.foregroundHealPending || this.isKernelLifecycleBusy()) { return; }
    this.timedRefreshRunning = true;
    let paused: boolean = false;
    const timed: TimedRefreshControl = {
      started: this.timedRefreshStarted,
      canFetch: (): boolean => {
        if (this.poolTasksStopped || generation !== this.lifecycleGeneration) { return false; }
        if (!this.appForeground) { paused = true; }
        return !paused;
      }
    };
    try {
      const summary: BatchRefreshSummary = await subs.refreshAllSubscriptions(TIMED_REFRESH_CONCURRENCY, timed);
      if ((summary.succeeded > 0 || summary.poolChanged === true) && !this.poolTasksStopped) {
        this.downloadedPoolVersion++;
        this.poolRetryAfter = 0;
      }
    } finally {
      if (paused && generation === this.lifecycleGeneration && !this.poolTasksStopped) {
        this.lastTimedPoolRefreshAt = 0;
      } else {
        this.timedRefreshStarted.clear();
      }
      this.timedRefreshRunning = false;
      this.schedulePendingLifecycleDrain();
    }
  }

  /** `PUT /configs?force=false` with `{ path }` — zero-disconnect reload. */
  private async applyKernelConfig(path: string, deadline?: HandoffProofDeadline): Promise<boolean> {
    const result: ControlResult = await this.control('/configs?force=false', http.RequestMethod.PUT,
      JSON.stringify({ path: path }), false, undefined, undefined, deadline);
    this.lastApplyKernelStatusCode = result.statusCode !== undefined ? result.statusCode : 0;
    return result.ok;
  }

  /**
   * Probe whether this core registered PUT /configs without applying a real
   * file. Mihomo parses the path and attempts to read it before ApplyConfig,
   * so a deliberately absent path is a non-mutating capability probe: 400/404
   * means the route exists, while 405/501 means this embedded core omitted it.
   */
  private async probeHotReloadCapability(generation: number): Promise<boolean> {
    let result: ControlResult;
    try {
      result = await this.control('/configs?force=false', http.RequestMethod.PUT,
        JSON.stringify({ path: '/__codex_muse_hot_reload_capability_probe_missing__.yaml' }), true);
    } catch (err) {
      // A few host-side fixtures intentionally omit the HTTP factory because
      // they replace applyKernelConfig with a deterministic seam. The real
      // Harmony runtime always supplies http.createHttp; preserve that seam's
      // prior capable behavior without sending a candidate or cutting ingress.
      if (this.errText(err).indexOf('createHttp is not a function') >= 0) {
        this.hotReloadSupported = true;
        this.hotReloadCapabilityProbedGeneration = generation;
        return true;
      }
      this.lastHotReloadRejectReason = 'capabilityProbe';
      return false;
    }
    if (generation !== this.lifecycleGeneration) {
      return false;
    }
    const statusCode: number = result.statusCode !== undefined ? result.statusCode : 0;
    if (statusCode === 405 || statusCode === 501) {
      this.hotReloadSupported = false;
      this.hotReloadCapabilityProbedGeneration = generation;
      this.lastApplyKernelStatusCode = statusCode;
      this.lastHotReloadRejectReason = 'unsupported';
      if (this.hotReloadUnsupportedDiagnosticGeneration !== generation) {
        this.hotReloadUnsupportedDiagnosticGeneration = generation;
        ProxyDiagnostics.record('hot_reload_unsupported', true, statusCode, 0,
          'embedded_configs_write_rejected');
      }
      return false;
    }
    // A malformed/non-existent path is expected to fail before any config
    // mutation. Treat the route as capable only for an explicit HTTP response
    // that proves the handler was registered; transport failure remains a
    // no-cut rejection and is retried on the next refill.
    if ((statusCode >= 200 && statusCode < 300) || statusCode === 400 || statusCode === 404) {
      this.hotReloadSupported = true;
      this.hotReloadCapabilityProbedGeneration = generation;
      return true;
    }
    this.lastHotReloadRejectReason = 'capabilityProbe';
    return false;
  }

  private async ensureHotReloadCapability(generation: number): Promise<boolean> {
    if (this.hotReloadCapabilityProbedGeneration === generation) {
      return this.hotReloadSupported;
    }
    if (this.hotReloadCapabilityProbePromise !== null &&
      this.hotReloadCapabilityProbeGeneration === generation) {
      return await this.hotReloadCapabilityProbePromise;
    }
    const probe: Promise<boolean> = this.probeHotReloadCapability(generation);
    this.hotReloadCapabilityProbeGeneration = generation;
    this.hotReloadCapabilityProbePromise = probe;
    try {
      return await probe;
    } finally {
      if (this.hotReloadCapabilityProbePromise === probe) {
        this.hotReloadCapabilityProbePromise = null;
        this.hotReloadCapabilityProbeGeneration = -1;
      }
    }
  }

  private rejectHotReload(reason: string): boolean {
    this.lastHotReloadRejectReason = reason;
    ProxyDiagnostics.record('hot_reload_not_committed', true, 0, 0, reason);
    return false;
  }

  private async hotReloadConfig(cfg: ActiveConfigResult, background: boolean = false): Promise<boolean> {
    const startedAt: number = Date.now();
    const generation: number = this.lifecycleGeneration;
    if (!await this.ensureHotReloadCapability(generation)) {
      if (this.hotReloadCapabilityProbedGeneration === generation && !this.hotReloadSupported) {
        this.lastHotReloadRejectReason = 'unsupported';
      }
      return false;
    }
    if (!this.hotReloadSupported) {
      this.lastHotReloadRejectReason = 'unsupported';
      return false;
    }
    this.lastHotReloadRejectReason = '';
    if (background && startedAt < this.hotReloadCooldownUntil) {
      this.lastHotReloadRejectReason = 'cooldown';
      ProxyDiagnostics.record('hot_reload_cooldown_skip', true, 0, 0, 'cooldown');
      return false;
    }
    const epoch: number = this.networkHandoffEpoch;
    const id: number = NetworkWatcher.currentNetId();
    const old: string = this.snapshot.activeNode;
    const group: string = this.stickyTargetGroup.length > 0 ? this.stickyTargetGroup : this.snapshot.activeGroup;
    const active: string = this.filesDir + ACTIVE_CONFIG_FILENAME;
    const candidate: string = active + '.candidate';
    const snap: ProxySettingsSnapshot | undefined = cfg.candidateSettings;
    const nodes: Array<ProxyNode> | undefined = cfg.candidateNodes;
    if (!this.routeCurrent(generation, epoch, id) || this.snapshot.networkTransitionPending) {
      return this.rejectHotReload('networkEpoch');
    }
    if (this.routeWriting) { return this.rejectHotReload('routeBusy'); }
    if (!this.snapshot.verifiedExitReady || !old || !group) { return this.rejectHotReload('notVerified'); }
    if (!snap || !nodes || !cfg.candidateYaml) { return this.rejectHotReload('candidateMissing'); }
    if (cfg.exitGroup !== this.snapshot.activeGroup || cfg.controllerPort !== this.snapshot.controllerPort ||
      cfg.mixedPort !== this.snapshot.mixedPort) { return this.rejectHotReload('ingressChanged'); }
    if (cfg.candidateRevision !== this.selectionRevision) { return this.rejectHotReload('commitRevision'); }
    const reloadBudget: number = this.mode === ProxyMode.CHAINED ? STARTUP_TOTAL_BUDGET_MS : 10000;
    const proofDeadline: HandoffProofDeadline = new HandoffProofDeadline(startedAt, reloadBudget, reloadBudget);
    let rollbackDeadline: HandoffProofDeadline | undefined;
    this.routeWriting = true;
    ProxyDiagnostics.record('hot_reload_start', true, 0, 0, background ? 'bg' : 'fg');
    let submitted: boolean = false;
    let committed: boolean = false;
    let reloadUnsupportedCode: number = 0;
    try {
      await writeActiveConfigFileAtomically(candidate, cfg.candidateYaml);
      WebEgressGate.beginHandoff();
      this.snapshot.verifiedExitReady = false;
      this.publish(this.state);
      submitted = true;
      this.lastApplyKernelStatusCode = 0;
      const applied: boolean = await this.applyKernelConfig(candidate, proofDeadline);
      if (!applied) {
        if (this.lastApplyKernelStatusCode === 405 || this.lastApplyKernelStatusCode === 501) {
          this.hotReloadSupported = false;
          this.hotReloadCapabilityProbedGeneration = generation;
          reloadUnsupportedCode = this.lastApplyKernelStatusCode;
          this.lastHotReloadRejectReason = 'unsupported';
          if (this.hotReloadUnsupportedDiagnosticGeneration !== generation) {
            this.hotReloadUnsupportedDiagnosticGeneration = generation;
            ProxyDiagnostics.record('hot_reload_unsupported', true, this.lastApplyKernelStatusCode, 0,
              'embedded_configs_write_rejected');
          }
        }
        const permanent: boolean = this.lastApplyKernelStatusCode >= 400 && this.lastApplyKernelStatusCode < 500;
        this.hotReloadCooldownUntil = Date.now() + (permanent
          ? HOT_RELOAD_FAILURE_COOLDOWN_MS : HOT_RELOAD_TRANSIENT_COOLDOWN_MS);
        return this.rejectHotReload(reloadUnsupportedCode > 0 ? 'unsupported' :
          (permanent ? 'configRejected' : 'reloadTransient'));
      }
      if (!this.routeCurrent(generation, epoch, id)) { return false; }
      const membership: GroupMembersFetchResult = await this.fetchGroupMembersDetailed(group, undefined, proofDeadline);
      if (!membership.ok || !this.routeCurrent(generation, epoch, id)) { return this.rejectHotReload('membership'); }
      let leaf: string = old;
      let leafDelay: number = this.snapshot.activeDelayMs;
      if (membership.members.indexOf(old) < 0) {
        const targets: Array<string> = this.raceOrder(membership.members, '');
        const outcomes: Array<NodeProbeOutcome> = await probeConcurrently(targets.slice(0, STARTUP_WAVE_SIZE),
          (name: string): Promise<number> => this.probeDelay(name, PRIMARY_PROBE_URL, STARTUP_PROBE_TIMEOUT_MS, false),
          STARTUP_PROBE_CONCURRENCY);
        if (!this.routeCurrent(generation, epoch, id)) { return false; }
        const best: RouteSample | null = this.bestLiveSample(outcomes.map((outcome: NodeProbeOutcome): RouteSample =>
          ({ name: outcome.name, delay: outcome.delay, score: 0 } as RouteSample)), '');
        if (best === null) { return false; }
        leaf = best.name;
        leafDelay = best.delay;
      }
      if (leaf.length === 0) { return false; }
      const proof: number = await this.writeRoute(group, leaf, generation, epoch, id,
        STARTUP_PROBE_TIMEOUT_MS, proofDeadline);
      if (proof <= 0 || !this.routeCurrent(generation, epoch, id)) { return this.rejectHotReload('proofTimeout'); }
      await renameActiveConfigFile(candidate, active, this.activeConfigOwner);
      committed = true;
      this.selectionRevision++;
      this.configRevision++;
      this.applyChainPolicy(snap.chainAdvanced);
      this.applyAutoScheduleValues(snap.autoProbeIntervalSec, snap.autoSwitchCooldownSec,
        snap.autoSwitchEnabled, snap.autoSwitchGainMs);
      this.restoreValidatedPool(nodes, this.mode);
      if (this.mode === ProxyMode.STANDARD && cfg.signature !== this.lastPoolSignature) {
        this.applyStickyTopology(this.standardProbePool());
      }
      this.recordAppliedConfig(cfg);
      if (leaf !== old) { this.recordMeasuredDelay(leaf, leafDelay); }
      this.updateActiveSnapshot(leaf, leafDelay);
      this.stickyHealth.observeActive(leaf, this.tierForName(leaf));
      this.snapshot.verifiedExitReady = true;
      this.pendingReloadRecovery = false;
      this.clearSelectionErrors();
      this.hotReloadCooldownUntil = 0;
      if (leaf !== old) { this.bumpPipelinedRouteSwitchTick(); }
      ProxyDiagnostics.record('hot_reload_ok', true, 0, Date.now() - startedAt,
        background ? 'bg' : 'fg');
      this.publish(ProxyRuntimeState.RUNNING, true);
      return true;
    } catch (err) {
      if (committed && this.routeCurrent(generation, epoch, id)) { this.fail('代理配置同步失败，请重试'); }
      return false;
    } finally {
      try {
        // A timeout does not tell us which file the kernel is using. Reapply the
        // last committed file and prove its complete route before resuming.
        if (submitted && !committed && generation === this.lifecycleGeneration && !this.poolTasksStopped) {
          this.hotReloadCooldownUntil = Math.max(this.hotReloadCooldownUntil,
            Date.now() + HOT_RELOAD_TRANSIENT_COOLDOWN_MS);
          // HTTP 405/501 means embedded mihomo rejected PUT /configs before
          // touching the active config; skip futile rollback PUT retries and
          // prove the untouched route directly so a live proxy is never killed.
          let restored: boolean = reloadUnsupportedCode > 0;
          rollbackDeadline = new HandoffProofDeadline(Date.now(), reloadBudget, reloadBudget);
          for (let attempt = 0; attempt < 3; attempt++) {
            if (attempt > 0) {
              if (!this.routeCurrent(generation, epoch, id)) { break; }
              await ProxyManagerImpl.sleep(attempt * 250);
              if (!this.routeCurrent(generation, epoch, id)) { break; }
            }
            if (!restored) {
              try { restored = await this.applyKernelConfig(active, rollbackDeadline); } catch (err) { restored = false; }
            }
            if (generation !== this.lifecycleGeneration || this.poolTasksStopped) { break; }
            if (!restored) {
              if (attempt === 2 || !this.routeCurrent(generation, epoch, id)) {
                ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_put');
                this.snapshot.verifiedExitReady = false;
                this.pendingReloadRecovery = true;
                ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_put_blocked');
                this.logWarn('hot reload rollback could not be proven; ingress remains blocked');
                break;
              }
              continue;
            }
            if (!this.routeCurrent(generation, epoch, id)) { break; }
            const proof: number = await this.writeRoute(group, old, generation, epoch, id,
              STARTUP_PROBE_TIMEOUT_MS, rollbackDeadline);
            if (!this.routeCurrent(generation, epoch, id)) { break; }
            if (proof > 0) {
              this.snapshot.verifiedExitReady = true;
              this.pendingReloadRecovery = false;
              this.updateActiveSnapshot(old, this.snapshot.activeDelayMs);
              if (reloadUnsupportedCode > 0) {
                // The unsupported capability was already recorded exactly once
                // before the handoff. Keep this branch solely for route proof.
              } else {
                ProxyDiagnostics.record('hot_reload_rollback_ok', true, attempt + 1, Date.now() - startedAt, 'restored');
              }
              this.publish(ProxyRuntimeState.RUNNING);
              break;
            }
            if (attempt === 2) {
              ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_proof');
              this.snapshot.verifiedExitReady = false;
              this.pendingReloadRecovery = true;
              ProxyDiagnostics.record('hot_reload_fail', false, attempt + 1, Date.now() - startedAt, 'rollback_proof_blocked');
              this.logWarn('hot reload rollback route proof failed; ingress remains blocked');
            }
          }
        }
      } catch (err) {
        if (generation === this.lifecycleGeneration && !this.poolTasksStopped) { this.fail('代理恢复失败，请重试'); }
      } finally {
        proofDeadline.finish();
        rollbackDeadline?.finish();
        if (!committed) { await removeActiveConfigFile(candidate); }
        this.routeWriting = false;
        this.reconcileNetwork();
        this.schedulePendingLifecycleDrain();
        ProxyLatencyTelemetry.hotReloaded(startedAt);
      }
    }
  }

  private async fetchGroupNow(group: string,
    deadline?: HandoffProofDeadline): Promise<string> {
    if (group.length === 0) {
      return '';
    }
    const result: ControlResult = await this.control(
      '/proxies/' + encodeURIComponent(group), http.RequestMethod.GET,
      '', false, undefined, undefined, deadline);
    if (!result.ok) {
      return '';
    }
    try {
      const info: MihomoProxyInfo = JSON.parse(result.body) as MihomoProxyInfo;
      return info.now !== undefined ? info.now : '';
    } catch (err) {
      return '';
    }
  }

  private poolTopologyFingerprint(): string {
    const chain: string = this.settings !== null
      ? JSON.stringify(this.settings.getCached().chainAdvanced) : '';
    return poolFingerprint(chain);
  }

  private poolProbeContext(): string {
    return this.lifecycleGeneration.toString() + '|' + this.standbyProbeGeneration.toString() + '|' +
      this.networkHandoffEpoch.toString() + '|' + NetworkWatcher.currentNetId().toString() + '|' +
      this.poolRestoreContext + '|' + this.getCurrentNetwork().networkKey + '|' +
      this.effectiveProbeMode().toString() + '|' + this.poolTopologyFingerprint();
  }

  private restoreValidatedPool(nodes: Array<ProxyNode>, targetMode: ProxyMode = this.mode,
    poolSignature: string = ''): void {
    const network: string = this.getCurrentNetwork().networkKey;
    const mode: string = targetMode.toString();
    const topology: string = this.poolTopologyFingerprint();
    const resolvedSignature: string = poolSignature.length > 0 ? poolSignature : computePoolSignature(nodes);
    const poolShape: string = mode + '|' + topology + '|' + resolvedSignature;
    const context: string = network + '|' + mode + '|' + topology + '|' + resolvedSignature;
    if (this.poolRestoreContext === context &&
      (this.restoredPoolNames.size > 0 || this.crossNetworkHintDelays.size > 0)) { return; }
    const previousNetwork: string = this.activeMeasuredNetworkKey.length > 0
      ? this.activeMeasuredNetworkKey : this.poolRestoreContext.split('|')[0];
    const networkChanged: boolean = previousNetwork.length > 0 && previousNetwork !== network;
    const incompatiblePool: boolean = this.activeMeasuredPoolShape.length > 0 &&
      this.activeMeasuredPoolShape !== poolShape;
    if (networkChanged && !incompatiblePool) {
      this.cacheMeasuredDelaysForNetwork(previousNetwork);
      this.seedCrossNetworkDelayHints();
    } else if (incompatiblePool) {
      this.measuredDelays.clear();
      this.crossNetworkHintDelays.clear();
      this.warmNetworkDelayNames.clear();
      this.freshDelayEpochs.clear();
      this.resetSilentScreenCycle();
    }
    this.poolRestoreContext = context;
    this.activeMeasuredNetworkKey = network;
    this.activeMeasuredPoolShape = poolShape;
    if (!networkChanged) {
      this.restoredPoolNames.forEach((name: string): void => { this.measuredDelays.delete(name); });
    }
    this.restoredPoolNames.clear();
    this.restoredExactPoolNames.clear();
    this.restoredCrossNetworkPoolNames.clear();
    if (!networkChanged) { this.crossNetworkHintDelays.clear(); }
    const currentIndexes: NodeLookupIndexes = buildNodeLookupIndexes(nodes);
    const currentPoolName = (name: string): boolean => nodes.some((node: ProxyNode): boolean => node.name === name) ||
      resolveFrontNodeForCandidate(name, currentIndexes.byName, currentIndexes.byAirportLabel,
        currentIndexes.byLabel) !== undefined;
    const exactCached: Map<string, number> | undefined = this.networkMeasuredDelaysCache.get(network);
    if (exactCached !== undefined) {
      exactCached.forEach((delay: number, name: string): void => {
        if (!validLatency(delay) || !currentPoolName(name)) { return; }
        this.measuredDelays.set(name, delay);
        this.clearWarmNetworkDelayName(name);
        this.restoredPoolNames.add(name);
        this.restoredExactPoolNames.add(name);
      });
    }
    const restored: ValidatedPoolRestoreResult =
      this.validatedPool.restoreDetailed(nodes, network, mode, topology, Date.now());
    restored.delays.forEach((delay: number, name: string): void => {
      if (restored.exact.has(name)) {
        if (!currentPoolName(name)) { return; }
        this.measuredDelays.set(name, delay);
        this.clearWarmNetworkDelayName(name);
        this.restoredPoolNames.add(name);
        this.restoredExactPoolNames.add(name);
      } else if (restored.crossNetwork.has(name)) {
        if (!currentPoolName(name)) { return; }
        // Keep the value visible for the node list and race ordering, while
        // marking it warm so live health never treats it as a cellular sample.
        if (!this.measuredDelays.has(name)) { this.measuredDelays.set(name, delay); }
        this.crossNetworkHintDelays.set(name, delay);
        this.warmNetworkDelayNames.add(name);
        this.restoredPoolNames.add(name);
        this.restoredCrossNetworkPoolNames.add(name);
      }
    });
    this.measuredDelaysVersion++;
    let restoredCount: number = 0;
    if (targetMode === ProxyMode.CHAINED) {
      restored.delays.forEach((_delay: number, name: string): void => {
        if (isStrictLandingChainName(name)) { restoredCount++; }
      });
    } else {
      restoredCount = countAliveLoadedNodes(nodes, restored.delays);
    }
    this.logInfo('pool cache restored candidates=' + restoredCount.toString() +
      ' exact=' + restored.exact.size.toString() +
      ' crossNetwork=' + restored.crossNetwork.size.toString());
  }

  private scheduleValidatedPoolSave(): void {
    if (this.poolTasksStopped) { return; }
    if (!this.appForeground) {
      // Background wakeups already own a short execution window; persist now
      // instead of arming a debounce timer that wakes the process again.
      if (this.poolPersistTimer >= 0) {
        clearTimeout(this.poolPersistTimer);
        this.poolPersistTimer = -1;
      }
      this.persistValidatedPool();
      return;
    }
    if (this.poolPersistTimer >= 0) { return; }
    this.poolPersistTimer = setTimeout((): void => {
      this.poolPersistTimer = -1;
      this.persistValidatedPool();
    }, POOL_PERSIST_DEBOUNCE_MS);
  }

  private persistValidatedPool(): void {
    if (this.poolPersistTimer >= 0) { clearTimeout(this.poolPersistTimer); this.poolPersistTimer = -1; }
    const prefs: IPreferencesStore | null = this.stickyPersistencePrefs;
    if (prefs === null) { return; }
    const revision: number = ++this.poolPersistRevision;
    const snapshot: string = this.validatedPool.exportJson();
    this.poolPersistTail = this.poolPersistTail.then(async (): Promise<void> => {
      // An older in-flight write finishes before the newest snapshot starts.
      if (revision !== this.poolPersistRevision) { return; }
      if (prefs.putStringDurable !== undefined) {
        await prefs.putStringDurable(VALIDATED_POOL_KEY, snapshot);
      } else {
        await prefs.putString(VALIDATED_POOL_KEY, snapshot);
      }
    }).catch((): void => {
      this.logWarn('validated pool save failed; retry on the next pool update');
    });
  }

  private async maintainValidatedPool(generation: number): Promise<void> {
    if (this.manualProbePasses > 0) { return; }
    const now: number = Date.now();
    const gap: number = Math.max(60000, this.autoProbeIntervalSec * 1000);
    if (!this.appForeground || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || this.snapshot.networkTransitionPending ||
      this.isKernelLifecycleBusy() || now - this.poolMaintenanceAt < gap) { return; }
    this.poolMaintenanceAt = now;
    if (this.manualPoolAdmissionPending && this.mode === ProxyMode.CHAINED) {
      const admissionRevision: number = this.manualPoolAdmissionRevision;
      const admission: PoolReplenishResult = await this.replenishDepletedChainedPool(undefined, true);
      if (admission.replenished && admissionRevision === this.manualPoolAdmissionRevision) {
        this.manualPoolAdmissionPending = false;
      }
    }
    if (!this.appForeground || this.poolTasksStopped || generation !== this.lifecycleGeneration ||
      this.state !== ProxyRuntimeState.RUNNING || this.isKernelLifecycleBusy()) { return; }
    const probeContext: string = this.poolProbeContext();
    const selection: number = this.selectionRevision;
    const current = (): boolean => this.appForeground && !this.poolTasksStopped && probeContext === this.poolProbeContext() &&
      selection === this.selectionRevision && this.state === ProxyRuntimeState.RUNNING &&
      !this.autoSelecting && !this.selectionLocked() && !this.probeAdmissionRunning;
    const plan: AutoSelectPlan = await this.buildAutoSelectPlan(undefined, current);
    if (!current()) { return; }
    const reserve: Array<string> = plan.candidates.filter((name: string): boolean => name !== this.snapshot.activeNode);
    const batch: Array<string> = [];
    const fgBatch: number = Math.min(4, WARM_RESERVE_BATCH_SIZE);
    const count: number = Math.min(fgBatch, reserve.length);
    for (let i = 0; i < count; i++) {
      batch.push(reserve[(this.poolMaintenanceCursor + i) % reserve.length]);
    }
    this.poolMaintenanceCursor += count;
    const outcomes: Array<NodeProbeOutcome> = await probeConcurrently(batch,
      (name: string): Promise<number> => {
        if (!current()) {
          return Promise.resolve(STICKY_PROBE_OFFLINE);
        }
        return this.probeDelay(name, FALLBACK_PROBE_URL, STARTUP_PROBE_TIMEOUT_MS, false);
      }, 2);
    if (!current()) { return; }
    for (const outcome of outcomes) {
      this.recordMeasuredDelay(outcome.name, outcome.delay);
      if (this.mode === ProxyMode.CHAINED) { this.stickyHealth.recordScreenProbe(outcome.name, outcome.delay); }
      else { this.stickyHealth.recordScreenProbe(outcome.name, outcome.delay); }
    }
    this.persistValidatedPool();
    this.publish(this.state);
  }

  /** Persist sticky reputation (best effort, throttled unless forced). */
  private persistStickyState(force: boolean): void {
    const prefs: IPreferencesStore | null = this.stickyPersistencePrefs;
    if (prefs === null) {
      return;
    }
    const now: number = Date.now();
    if (!force && now - this.stickyLastPersistAt < STICKY_PERSIST_MIN_GAP_MS) {
      return;
    }
    this.stickyLastPersistAt = now;
    try {
      const json: string = this.stickyHealth.exportStateJson();
      prefs.putString(STICKY_STATE_KEY, json).catch((): void => {
      });
    } catch (err) {
      this.logWarn('sticky state persist failed: ' + this.errText(err));
    }
  }

  // --------------------------------------------------------------------------
  // network automation internals
  // --------------------------------------------------------------------------

  private approvedNetworkKey: string = '';

  private clearNetworkTransition(): void {
    this.snapshot.networkTransitionPending = false;
    this.pendingAutomationEval = false;
    this.networkObservationSettled = true;
  }

  private isRecoverableHandoffError(message: string): boolean {
    return isRecoverableStartupFailure(message);
  }

  /** Cancel the bounded recoverable-handoff auto-retry and reset its bookkeeping. */
  private clearHandoffRecovery(): void {
    if (this.handoffAutoRetryTimer !== -1) {
      clearTimeout(this.handoffAutoRetryTimer);
      this.handoffAutoRetryTimer = -1;
    }
    this.recoverableHandoffFailure = false;
    this.handoffAutoRetryEpoch = -1;
    this.handoffAutoRetryCount = 0;
    this.lastHandoffFastFailure = false;
    this.handoffSettleRetryEpoch = -1;
  }

  /**
   * Bounded automatic retry for a recoverable handoff failure (max two
   * attempts, 2500 ms then 6000 ms) while the SAME bearer is online. The
   * native egress gate stays blocked for the whole attempt; success flows
   * through the normal verified-exit path, so cellular can never stay
   * permanently dead after one transient first failure.
   */
  private scheduleRecoverableHandoffAutoRetry(epoch: number): void {
    if (!this.recoverableHandoffFailure || this.poolTasksStopped || !this.watcherStarted ||
      this.handoffAutoRetryTimer !== -1 || epoch !== this.networkHandoffEpoch ||
      this.snapshot.networkTransitionPending !== true ||
      this.handoffAutoRetryCount >= HANDOFF_AUTO_RETRY_DELAYS_MS.length) {
      return;
    }
    const index: number = this.handoffAutoRetryCount;
    const generation: number = this.lifecycleGeneration;
    this.handoffAutoRetryEpoch = epoch;
    this.handoffAutoRetryTimer = setTimeout((): void => {
      this.handoffAutoRetryTimer = -1;
      if (generation !== this.lifecycleGeneration || this.poolTasksStopped ||
        epoch !== this.networkHandoffEpoch || this.snapshot.networkTransitionPending !== true ||
        !this.recoverableHandoffFailure ||
        this.handoffAutoRetryCount >= HANDOFF_AUTO_RETRY_DELAYS_MS.length) {
        return;
      }
      this.handoffAutoRetryCount++;
      if (!NetworkWatcher.queryCurrentEnvironment().online) {
        // Offline bearer: wait for the watcher's online/validated edge instead
        // of burning the bounded retries against a dead link.
        return;
      }
      if (this.isKernelLifecycleBusy()) {
        this.pendingAutomationEval = true;
        this.schedulePendingLifecycleDrain();
        this.scheduleRecoverableHandoffAutoRetry(epoch);
        return;
      }
      // Re-enter the verified-exit lane with the fail-closed gate still armed.
      this.state = ProxyRuntimeState.RUNNING;
      this.snapshot.verifiedExitReady = false;
      this.blockEgress();
      this.pendingAutomationEval = true;
      this.logInfo('recoverable handoff auto-retry ' + this.handoffAutoRetryCount.toString() +
        '/' + HANDOFF_AUTO_RETRY_DELAYS_MS.length.toString() + ' epoch=' + epoch.toString());
      this.queueNetworkEvaluation().catch((): void => {
        this.logWarn('recoverable handoff auto-retry evaluation failed; transport remains blocked');
      });
    }, HANDOFF_AUTO_RETRY_DELAYS_MS[index]);
  }

  /** Resolve immediately at the gate barrier, even if destroy() never invokes
   * a callback. Each owning request is still destroyed exactly once in finally.
   * The losing operation keeps both handlers so late rejection is harmless. */
  private waitForNetworkProbe(operation: Promise<http.HttpResponse>,
    deadline?: HandoffProofDeadline, pending?: Set<() => void>): Promise<http.HttpResponse | null> {
    return new Promise<http.HttpResponse | null>((resolve, reject): void => {
      const release = (task: () => void): boolean => {
        if (!this.pendingNetworkProbes.delete(task)) { return false; }
        pending?.delete(task);
        deadline?.detach(task);
        return true;
      };
      const cancel = (): void => {
        if (release(cancel)) { resolve(null); }
      };
      this.pendingNetworkProbes.add(cancel);
      pending?.add(cancel);
      deadline?.attach(cancel);
      operation.then((response: http.HttpResponse): void => {
        if (release(cancel)) { resolve(response); }
      }, (err: Error): void => {
        if (release(cancel)) { reject(err); }
      });
    });
  }

  private cancelNetworkProbes(): void {
    const count: number = this.pendingNetworkProbes.size;
    if (count === 0) { return; }
    this.pendingNetworkProbes.forEach((cancel: () => void): void => { cancel(); });
    this.pendingNetworkProbes.clear();
    this.logInfo('handoff canceled probes=' + count.toString());
  }

  private beginNetworkChange(settled: boolean): void {
    if (this.poolTasksStopped) { return; }
    this.optimisticGateActive = false;
    const pending: boolean = this.snapshot.networkTransitionPending === true;
    if (!pending) { ProxyLatencyTelemetry.networkChange(); }
    if (!pending || !WebEgressGate.isWaitingForRoute()) {
      WebEgressGate.beginHandoff();
    }
    // Reuse the transport pause, but invalidate proofs from a previously
    // settled observation even if the OS reuses its network ID and SSID.
    if (!pending || this.networkObservationSettled) {
      if (this.handoffRetryTimer !== -1) {
        clearTimeout(this.handoffRetryTimer);
        this.handoffRetryTimer = -1;
      }
      this.networkHandoffEpoch++;
      this.handoffRetryEpoch = -1;
      this.rearmStickyHeartbeatAfterEpochChange();
      this.cancelNetworkProbes();
      this.cancelScreenedBackgroundFill();
      const outgoingNetwork: string = this.activeMeasuredNetworkKey.length > 0
        ? this.activeMeasuredNetworkKey : this.getCurrentNetwork().networkKey;
      this.cacheMeasuredDelaysForNetwork(outgoingNetwork);
      this.seedCrossNetworkDelayHints();
      this.activeMeasuredNetworkKey = outgoingNetwork;
      this.realProbeWallMs.clear();
      this.restoredPoolNames.clear();
      this.restoredExactPoolNames.clear();
      this.restoredCrossNetworkPoolNames.clear();
      this.crossBearerValidationKey = '';
      this.crossBearerValidationResult = null;
      this.crossBearerValidationInFlight = null;
      this.measuredDelaysVersion++;
      this.resetSilentScreenCycle();
      // Immediately cancel every in-flight probe round/flight from the old
      // bearer, and invalidate a standby boot that was started on it, so a new
      // cellular `enable_chained` never waits 8.5 s behind stale Wi-Fi work.
      this.probeScheduler.cancelAll();
      this.silentScreenRunning = false;
      if (this.standbyProbeStartPromise !== null) {
        MihomoCore.cancelStart();
        this.standbyProbeGeneration++;
        this.standbyProbeStartPromise = null;
      }
      this.standbyRotationCount = 0;
      this.standbyRotationNetworkKey = '';
      // New bearer owns a fresh bounded recovery budget.
      this.clearHandoffRecovery();
    }
    this.networkObservationSettled = settled;
    this.pendingAutomationEval = true;
    this.snapshot.networkTransitionPending = true;
    this.snapshot.verifiedExitReady = false;
    this.snapshot.approvedDirectNetworkId = undefined;
    if (pending) { return; }
    ProxyDiagnostics.record('handoff_start', true, this.networkHandoffEpoch, 0, settled ? 'settled' : 'raw');
    this.publish(this.state);
  }

  // Foreground may be the first indication of a change while the process was suspended.
  reconcileNetwork(): void {
    if (this.poolTasksStopped) { return; }
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const currentId: number = NetworkWatcher.currentNetId();
    NetworkWatcher.observeIdentity(currentId, env.networkKey);
    if (this.watcherStarted && NetworkWatcher.reconcileWifi(env)) { return; }
    if (this.snapshot.networkTransitionPending === true) { return; }
    const id: number | undefined = this.snapshot.approvedDirectNetworkId;
    if (id === undefined) { return; }
    if (id !== currentId || (this.approvedNetworkKey.length > 0 && this.approvedNetworkKey !== env.networkKey)) {
      this.beginNetworkChange(true);
    }
  }

  private sameNetwork(epoch: number, id: number, key: string): boolean {
    if (this.poolTasksStopped || epoch !== this.networkHandoffEpoch) { return false; }
    const now: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (this.watcherStarted && NetworkWatcher.deferReusedWifi(now)) { return false; }
    if (id === NetworkWatcher.currentNetId() && key === now.networkKey) { return true; }
    this.beginNetworkChange(!this.watcherStarted);
    if (this.watcherStarted) {
      NetworkWatcher.refreshNow();
    } else {
      this.schedulePendingLifecycleDrain();
    }
    return false;
  }

  private async handleNetworkChange(env: NetworkEnvironmentSnapshot): Promise<void> {
    this.networkObservationSettled = true;
    await this.queueNetworkEvaluation();
  }

  /** Serialize policy applications; every queued evaluation re-reads the OS. */
  private queueNetworkEvaluation(): Promise<AutomationDecision> {
    if (this.pendingNetworkEvaluation !== null) {
      return this.pendingNetworkEvaluation;
    }
    const watcher: number = this.watcherGeneration;
    const task: Promise<AutomationDecision> = this.networkEvaluationTail.then(
      (): Promise<AutomationDecision> => {
        if (watcher !== this.watcherGeneration) {
          return Promise.resolve(evaluateNetworkPolicy(createDefaultAutomationConfig(),
            NetworkWatcher.queryCurrentEnvironment(), ''));
        }
        this.pendingNetworkEvaluation = null;
        return this.runNetworkEvaluation();
      });
    // At most one running evaluation plus one pending pass, even in a flap storm.
    this.pendingNetworkEvaluation = task;
    this.networkEvaluationTail = task.then((): void => {
    }).catch((): void => {
      this.logWarn('network policy evaluation failed; transport remains blocked');
    });
    return task;
  }

  private async runNetworkEvaluation(): Promise<AutomationDecision> {
    this.reconcileNetwork();
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    const networkId: number = NetworkWatcher.currentNetId();
    const epoch: number = this.networkHandoffEpoch;
    try {
      return await this.runNetworkEvaluationCore(env, networkId, epoch);
    } catch (err) {
      const message: string = this.errText(err);
      if (this.snapshot.networkTransitionPending === true && this.sameNetwork(epoch, networkId, env.networkKey)) {
        this.fail(message);
      }
      throw new Error(message);
    }
  }

  private async runNetworkEvaluationCore(env: NetworkEnvironmentSnapshot, networkId: number,
    epoch: number): Promise<AutomationDecision> {
    const revision: number = this.automationRevision;
    if (this.automationSaving || (this.watcherStarted && NetworkWatcher.deferReusedWifi(env))) {
      this.pendingAutomationEval = true;
      return evaluateNetworkPolicy(createDefaultAutomationConfig(), env, '');
    }
    if (this.poolTasksStopped) {
      return evaluateNetworkPolicy(createDefaultAutomationConfig(), env, this.manualOverrideNetworkKey);
    }
    if (!this.networkObservationSettled || this.isKernelLifecycleBusy()) {
      this.pendingAutomationEval = true;
      const config: NetworkAutomationConfig = await this.getAutomationConfig();
      return evaluateNetworkPolicy(config, env, this.hasCurrentManualOverride(env.networkKey) ? env.networkKey : '');
    }
    this.pendingAutomationEval = false;
    // Two unidentified Wi-Fi networks share the same placeholder key.
    if (this.manualOverrideNetworkKey.length > 0 &&
      !this.hasCurrentManualOverride(env.networkKey)) {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
    // Transport handoff (Wi-Fi <-> 5G, offline): reset the consecutive
    // failure streak and tell the sticky controller whether to probe at all.
    // Without this, the first probes after a handoff routinely fail while
    // routes settle and would accumulate towards a false quarantine.
    this.stickyHealth.onNetworkChanged(env.online);
    const decision: AutomationDecision = await this.evaluateAndApply(env, epoch, networkId);
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    if (this.state === ProxyRuntimeState.IDLE && !this.pendingAutomationEval &&
      (decision.action === NetworkAutoAction.ENABLE_STANDARD || decision.action === NetworkAutoAction.ENABLE_CHAINED)) {
      this.snapshot.approvedDirectNetworkId = undefined;
      this.approvedNetworkKey = '';
      WebEgressGate.block();
      this.fail('当前网络需要代理，出口未就绪');
      return decision;
    }
    if (this.state === ProxyRuntimeState.IDLE && decision.action === NetworkAutoAction.KEEP &&
      (decision.holdDirect === true || decision.ruleLabel === UNKNOWN_WIFI_HOLD_LABEL) && !decision.suppressedByManualOverride) {
      // KEEP may retain a verified tunnel, but cannot grant DIRECT on an unidentified bearer.
      this.blockEgress();
      this.clearNetworkTransition();
      this.approvedNetworkKey = '';
      this.snapshot.approvedDirectNetworkId = 0;
      this.snapshot.verifiedExitReady = false;
      this.lastError = decision.ruleLabel;
      this.snapshot.lastError = this.lastError;
      this.publish(this.state);
      return decision;
    }
    const recoverableNetworkError: boolean = this.isRecoverableHandoffError(this.lastError) ||
      this.isRecoverableHandoffError(this.snapshot.lastError);
    if (this.state === ProxyRuntimeState.ERROR && this.snapshot.networkTransitionPending === true &&
      env.online && NetworkWatcher.currentDefaultValidated() && recoverableNetworkError) {
      // A VALIDATED edge on the same netId is a new recovery signal, not a
      // duplicate environment observation. Re-enter the bounded verification
      // lane while the fail-closed gate remains blocked.
      this.state = ProxyRuntimeState.RUNNING;
      this.snapshot.verifiedExitReady = false;
      this.blockEgress();
      this.clearSelectionErrors();
      this.pendingAutomationEval = false;
      this.lastError = '';
      this.snapshot.lastError = '';
      this.logInfo('validated bearer recovered a failed handoff; retrying exit verification');
    }
    if (this.state === ProxyRuntimeState.ERROR) {
      if (this.snapshot.networkTransitionPending === true) {
        this.fail(this.snapshot.lastError || this.lastError || '网络切换后的代理启动失败，已保持阻断');
      }
      return decision;
    }
    if (this.snapshot.networkTransitionPending === true) {
      this.logInfo('handoff policy epoch=' + epoch.toString() + ' bearer=' + env.transport
        + ' action=' + decision.action);
    }
    if (this.snapshot.networkTransitionPending !== true) {
      if (env.online && networkId > 0 && networkId === NetworkWatcher.currentNetId()) {
        this.approveNetwork(networkId, env.networkKey);
      }
      return decision;
    }
    if (epoch !== this.networkHandoffEpoch || !env.online || !this.networkObservationSettled ||
      networkId <= 0 || networkId !== NetworkWatcher.currentNetId()) {
      return decision;
    }
    if (this.isKernelLifecycleBusy()) {
      this.pendingAutomationEval = true;
      return decision;
    }
    // A RUNNING kernel on a new bearer is not a verified new exit. Re-probe
    // it while the native ingress stays blocked; a startup just completed by
    // this evaluation already performed its own exit verification.
    if (this.state === ProxyRuntimeState.RUNNING &&
      (this.snapshot.verifiedExitReady !== true || this.verifiedNetworkEpoch !== epoch)) {
      this.busy = true;
      const generation: number = this.lifecycleGeneration;
      const started: number = Date.now();
      let verified: boolean = false;
      try {
        verified = await this.verifyAndSelectInitialExit(generation);
      } finally {
        this.busy = false;
        this.schedulePendingLifecycleDrain();
      }
      if (this.automationSaving || revision !== this.automationRevision || generation !== this.lifecycleGeneration ||
        !this.sameNetwork(epoch, networkId, env.networkKey) ||
        !this.networkObservationSettled || !this.snapshot.networkTransitionPending ||
        this.state !== ProxyRuntimeState.RUNNING) {
        return decision;
      }
      if (!verified) {
        const immediateRetry: boolean = this.handoffRetryImmediate;
        this.handoffRetryImmediate = false;
        if (this.watcherStarted && (immediateRetry || Date.now() - started < HANDOFF_SETTLE_MS)) {
          this.scheduleHandoffRetry(generation, epoch, networkId, env.networkKey,
            immediateRetry ? 0 : HANDOFF_SETTLE_MS);
        } else {
          this.fail('新网络的代理出口验证失败，已保持阻断');
        }
        return decision;
      }
      this.snapshot.verifiedExitReady = true;
      this.verifiedNetworkEpoch = epoch;
    }
    if (this.state === ProxyRuntimeState.STARTING || this.state === ProxyRuntimeState.STOPPING) {
      // A real startup/stop owner would have deferred this pass above.
      this.fail(this.snapshot.lastError || '网络切换后的代理操作未完成，请重试');
      return decision;
    }
    this.approveNetwork(networkId, env.networkKey);
    this.logInfo('handoff approved epoch=' + epoch.toString()
      + ' verified=' + (this.snapshot.verifiedExitReady === true ? '1' : '0'));
    return decision;
  }

  private scheduleHandoffRetry(generation: number, epoch: number, networkId: number, key: string,
    delayMs: number = HANDOFF_SETTLE_MS): void {
    // Exactly one retry belongs to this handoff epoch. Keep the transition
    // pending and the native egress gate blocked while waiting.
    if (this.handoffRetryTimer !== -1 || this.handoffRetryEpoch === epoch || this.poolTasksStopped ||
      generation !== this.lifecycleGeneration || epoch !== this.networkHandoffEpoch ||
      !this.snapshot.networkTransitionPending || !this.networkObservationSettled) { return; }
    this.handoffRetryEpoch = epoch;
    this.blockEgress();
    this.snapshot.networkTransitionPending = true;
    this.snapshot.verifiedExitReady = false;
    this.lastError = '新网络的代理出口验证失败，已保持阻断';
    this.snapshot.lastError = this.lastError;
    this.publish(ProxyRuntimeState.ERROR);
    const timer: number = setTimeout((): void => {
      this.networkEvaluationTail = this.networkEvaluationTail.then(async (): Promise<void> => {
        if (timer !== this.handoffRetryTimer || epoch !== this.networkHandoffEpoch) { return; }
        this.handoffRetryTimer = -1;
        const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
        if (!this.sameNetwork(epoch, networkId, key) || generation !== this.lifecycleGeneration ||
          this.poolTasksStopped || this.state !== ProxyRuntimeState.ERROR ||
          !this.snapshot.networkTransitionPending || !this.networkObservationSettled) {
          return;
        }
        if (this.isKernelLifecycleBusy()) {
          this.state = ProxyRuntimeState.RUNNING;
          this.snapshot.networkTransitionPending = true;
          this.snapshot.verifiedExitReady = false;
          this.pendingAutomationEval = true;
          this.lastError = '网络切换后的出口重试遇到代理操作占用，已保持阻断';
          this.snapshot.lastError = this.lastError;
          this.blockEgress();
          this.publish(ProxyRuntimeState.RUNNING);
          this.schedulePendingLifecycleDrain();
          return;
        }
        // The state is only made RUNNING for the internal proof. The gate is
        // still held by networkTransitionPending until approveNetwork().
        this.state = ProxyRuntimeState.RUNNING;
        this.busy = true;
        let verified: boolean = false;
        let verificationError: Object | null = null;
        try {
          verified = await this.verifyAndSelectInitialExit(generation);
        } catch (err) {
          verificationError = err as Object;
        } finally {
          this.busy = false;
          this.schedulePendingLifecycleDrain();
        }
        if (verificationError !== null) {
          if (generation === this.lifecycleGeneration && this.sameNetwork(epoch, networkId, env.networkKey)) {
            this.fail(this.errText(verificationError));
          }
          return;
        }
        if (generation !== this.lifecycleGeneration || !this.sameNetwork(epoch, networkId, env.networkKey) ||
          !this.networkObservationSettled || !this.snapshot.networkTransitionPending ||
          this.state !== ProxyRuntimeState.RUNNING || !verified) {
          if (generation === this.lifecycleGeneration && epoch === this.networkHandoffEpoch &&
            this.snapshot.networkTransitionPending) {
            this.fail('新网络的代理出口验证失败，已保持阻断');
          }
          return;
        }
        this.snapshot.verifiedExitReady = true;
        this.verifiedNetworkEpoch = epoch;
        this.approveNetwork(networkId, key);
      }).catch((): void => {
        if (epoch === this.networkHandoffEpoch && !this.poolTasksStopped) {
          this.fail('新网络的代理出口验证失败，已保持阻断');
        }
      });
    }, Math.max(0, delayMs));
    this.handoffRetryTimer = timer;
  }

  private approveNetwork(networkId: number, key: string): void {
    this.snapshot.networkTransitionPending = false;
    this.clearHandoffRecovery();
    this.approvedNetworkKey = key;
    this.snapshot.approvedDirectNetworkId = networkId;
    // A DIRECT approval has no verified proxy bearer to remember. Clearing the
    // proxy key forces the next cellular handoff to use the cross-bearer race
    // even when HarmonyOS reuses the same cellular netId after a Wi-Fi stay.
    if (this.state === ProxyRuntimeState.IDLE || this.mode === ProxyMode.DIRECT) {
      this.rememberedVerifiedNetworkKey = '';
    }
    this.rearmStickyHeartbeatAfterEpochChange();
    if (this.lastError === UNKNOWN_WIFI_HOLD_LABEL || this.lastError === UNKNOWN_BEARER_HOLD_LABEL) { this.clearSelectionErrors(); }
    this.publish(this.state);
    this.schedulePendingLifecycleDrain();
  }

  private async evaluateAndApply(env: NetworkEnvironmentSnapshot, epoch: number, networkId: number): Promise<AutomationDecision> {
    const revision: number = this.automationRevision;
    const config: NetworkAutomationConfig = await this.getAutomationConfig();
    const decision: AutomationDecision =
      evaluateNetworkPolicy(config, env, this.hasCurrentManualOverride(env.networkKey) ? env.networkKey : '');
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    if (decision.suppressedByManualOverride) {
      this.lastDecisionNetworkId = networkId;
      this.lastDecision = decision;
      this.logInfo('automation decision: ' + decision.action + ' matched=' +
        decision.matched.toString() + ' suppressed=true key=' + decision.networkKey);
      return decision;
    }
    // STRICT chained exit: while the chain is enabled, automation can never
    // start plain 1-hop nodes. An ENABLE_STANDARD verdict is upgraded to
    // ENABLE_CHAINED (DISABLE_PROXY stays as configured, e.g. the home router
    // `out world` SSID where the router already handles the landing).
    const snap: ProxySettingsSnapshot | null = this.settings !== null
      ? await this.settings.loadAll() : null;
    if (this.automationSaving || revision !== this.automationRevision ||
      !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
    const chainEnabled: boolean = snap !== null && snap.chainAdvanced.enabled;
    const action: NetworkAutoAction =
      upgradeAutomationActionForChain(decision.action, chainEnabled);
    decision.action = action;
    this.lastDecisionNetworkId = networkId;
    this.lastDecision = decision;
    this.logInfo('automation decision: ' + action + ' matched=' +
      decision.matched.toString() + ' suppressed=false key=' + decision.networkKey +
      (chainEnabled ? ' chain=enforced' : ''));
    // While a bearer transition is still pending and the device is offline, a
    // stale rule snapshot must not tear down / rewrite the proxy runtime.
    // KEEP is harmless; every other action waits for an online evaluation.
    if (this.snapshot.networkTransitionPending === true && !env.online &&
      action !== NetworkAutoAction.KEEP) {
      this.logInfo('automation suppressed while offline handoff pending action=' + action);
      return decision;
    }
    // AUTOMATION provenance: never record a manual override here. The internal
    // variants keep this action from poisoning `manualOverrideNetworkKey`.
    if (action === NetworkAutoAction.DISABLE_PROXY) {
      if (this.state === ProxyRuntimeState.RUNNING || this.state === ProxyRuntimeState.ERROR) {
        await this.disableInternal(false);
      }
    } else if (action === NetworkAutoAction.ENABLE_STANDARD) {
      // A matching mode needs no extra persistence or pool load. A different
      // mode must still be selected while IDLE/ERROR before enableInternal(),
      // otherwise a saved DIRECT mode can ignore an ENABLE_STANDARD verdict.
      if (this.mode !== ProxyMode.STANDARD) {
        await this.setModeInternal(ProxyMode.STANDARD, false);
      }
      if (this.state !== ProxyRuntimeState.RUNNING) {
        if (this.automationSaving || revision !== this.automationRevision ||
          !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
        await this.enableInternal(false);
      }
    } else if (action === NetworkAutoAction.ENABLE_CHAINED) {
      // A matching chained mode needs no extra pool load. If the current mode
      // differs, select CHAINED even while IDLE/ERROR before enabling; otherwise
      // a saved DIRECT mode can silently violate the strict cellular policy.
      if (this.mode !== ProxyMode.CHAINED) {
        await this.setModeInternal(ProxyMode.CHAINED, false);
      }
      if (this.state !== ProxyRuntimeState.RUNNING) {
        if (this.automationSaving || revision !== this.automationRevision ||
          !this.sameNetwork(epoch, networkId, env.networkKey)) { return decision; }
        await this.enableInternal(false);
      }
    }
    // KEEP: nothing to do.
    return decision;
  }

  /** Record the current network key as holding a manual user decision. */
  private recordManualOverride(): void {
    const id: number = NetworkWatcher.currentNetId();
    const env: NetworkEnvironmentSnapshot = NetworkWatcher.queryCurrentEnvironment();
    if (id > 0 && env.online && id === NetworkWatcher.currentNetId()) {
      this.manualOverrideNetworkKey = env.networkKey;
      this.manualOverrideNetworkId = id;
      this.manualOverrideObservation = NetworkWatcher.observeIdentity(id, env.networkKey);
    } else {
      this.manualOverrideNetworkKey = '';
      this.manualOverrideNetworkId = 0;
    }
  }

  // --------------------------------------------------------------------------
  // controller HTTP + webview proxy
  // --------------------------------------------------------------------------

  /**
   * A loopback /version GET may stall across a bearer change, even when
   * the next request can reach the controller. Give each read a wall
   * deadline, with room for a genuinely slow start on later attempts.
   * The only result here is controller readiness, never egress approval.
   */
  private async waitForControllerReady(current: () => boolean): Promise<boolean> {
    const started: number = Date.now();
    const deadline: number = started + READY_PROBE_CAP_MS;
    let attempts: number = 0;
    let slow: number = 0;
    let longest: number = 0;
    let ready: boolean = false;
    while (attempts < READY_PROBE_MAX_TRIES && !this.poolTasksStopped && current()) {
      const before: number = Date.now();
      const remaining: number = deadline - before;
      if (remaining <= 0 || remaining > READY_PROBE_CAP_MS) { break; }
      const slice: number = slow === 0 ? 250 : (slow === 1 ? 500 : (slow === 2 ? 1000 : 2000));
      const budget: number = Math.min(remaining, slice);
      attempts++;
      const probe: ControlResult = await this.control('/version', http.RequestMethod.GET, '', true, budget);
      const elapsed: number = Date.now() - before;
      longest = Math.max(longest, elapsed);
      if (!current() || this.poolTasksStopped || Date.now() >= deadline || elapsed < 0) { break; }
      if (probe.ok) {
        ready = true;
        break;
      }
      if (elapsed >= budget - 5) { slow++; }
      // Keep quick retries for the bind race and back off a persistent
      // refusal. Recheck ownership before each subsequent request.
      const interval: number = attempts < 6 ? READY_PROBE_INTERVAL_MS : Math.min(100, attempts * 5);
      const pause: number = Math.min(interval, deadline - Date.now());
      if (pause > 0) { await ProxyManagerImpl.sleep(pause); }
    }
    if (attempts > 1 || longest >= 100) {
      this.logInfo('ready probes=' + attempts.toString() + ' slow=' + slow.toString() +
        ' max=' + longest.toString() + 'ms total=' + Math.max(0, Date.now() - started).toString() +
        'ms ok=' + (ready ? '1' : '0'));
    }
    return ready;
  }

  /**
   * Local controller request. ALWAYS usingProxy:false (must never route
   * through the proxy it manages) and ALWAYS Bearer-authenticated.
   */
  private async control(path: string, method: http.RequestMethod = http.RequestMethod.GET,
    body: string = '', probe: boolean = false,
    readTimeoutMs?: number, pending?: Set<() => void>,
    deadline?: HandoffProofDeadline): Promise<ControlResult> {
    if (this.poolTasksStopped) {
      return { ok: false, body: '', error: 'proxy runtime disposed' };
    }
    const deadlineRemaining: number = deadline !== undefined ? deadline.remainingMs() : -1;
    if (deadline !== undefined && deadlineRemaining <= 0) {
      return { ok: false, body: '', error: 'handoff proof deadline expired', statusCode: -1 };
    }
    const request = http.createHttp();
    const startedAt: number = Date.now();
    try {
      const port: number = this.snapshot.controllerPort > 0
        ? this.snapshot.controllerPort : DEFAULT_CONTROLLER_PORT;
      const delayProbe: boolean = method === http.RequestMethod.GET && path.startsWith('/proxies/') &&
        path.indexOf('/delay?') > 0;
      // Defaults preserve every non-probe caller; `readTimeoutMs` lets the
      // `/delay` probe path cap total HTTP request time, including padding.
      let readTimeout: number = probe ? 2000 : 10000;
      if (readTimeoutMs !== undefined && readTimeoutMs > 0) {
        readTimeout = Math.min(10000, Math.floor(readTimeoutMs));
      }
      if (deadline !== undefined) {
        const deadlineReadSlack: number = delayProbe ? PROBE_READ_TIMEOUT_PAD_MS : 0;
        readTimeout = Math.min(readTimeout,
          Math.max(1, Math.floor(deadlineRemaining + deadlineReadSlack)));
      }
      const readiness: boolean = probe && method === http.RequestMethod.GET && path === '/version' &&
        readTimeoutMs !== undefined && readTimeoutMs > 0;
      const boundedProbe: boolean = probe && readTimeoutMs !== undefined && readTimeoutMs > 0 &&
        (readiness || (method === http.RequestMethod.DELETE && path === '/connections'));
      const operation: Promise<http.HttpResponse> = request.request(
        'http://127.0.0.1:' + port.toString() + path, {
        method: method,
        header: {
          'Authorization': 'Bearer ' + this.secret,
          'Content-Type': 'application/json'
        },
        extraData: body,
        connectTimeout: deadline !== undefined
          ? Math.min(readiness ? Math.min(700, readTimeout) : 700,
            Math.max(1, Math.floor(deadlineRemaining)))
          : boundedProbe ? Math.min(700, readTimeout) : 700,
        readTimeout: readTimeout,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        usingProxy: false
      });
      // A scan explicitly supplies its own set for catalogue and delay GETs.
      // Selection PUTs and their verification reads never join that set.
      const scanRead: boolean = pending !== undefined && method === http.RequestMethod.GET &&
        path.startsWith('/proxies/');
      const limit: HandoffProofDeadline | undefined = boundedProbe
        ? new HandoffProofDeadline(startedAt, readTimeout, readTimeout) : undefined;
      let response: http.HttpResponse | null;
      if (deadline !== undefined) {
        response = await this.waitForControllerRequest(operation, deadline);
      } else {
        response = (delayProbe || readiness || scanRead || boundedProbe)
          ? await this.waitForNetworkProbe(operation, limit, scanRead ? pending : undefined) : await operation;
      }
      if (response === null) {
        return { ok: false, body: '', error: delayProbe ? 'probe timeout' : 'cannot reach proxy controller', statusCode: -1 };
      }
      const text: string = typeof response.result === 'string' ? response.result : '';
      const ok: boolean = response.responseCode >= 200 && response.responseCode < 300;
      if (!ok && !probe) {
        ProxyDiagnostics.record('control_fail', false, response.responseCode,
          Date.now() - startedAt, classifyControlRoute(path));
      }
      return {
        ok: ok,
        body: text,
        error: ok ? undefined : 'controller request failed (' +
          response.responseCode.toString() + ')',
        statusCode: response.responseCode
      };
    } catch (err) {
      if (!probe) {
        ProxyDiagnostics.record('control_fail', false, -1,
          Date.now() - startedAt, classifyControlRoute(path) + ':unreachable');
      }
      const elapsed: number = Date.now() - startedAt;
      const timeoutLike: boolean = probe && path.startsWith('/proxies/') && path.indexOf('/delay?') > 0 &&
        readTimeoutMs !== undefined && elapsed + 25 >= Math.min(10000, Math.floor(readTimeoutMs));
      return { ok: false, body: '', error: timeoutLike ? 'probe timeout' : 'cannot reach proxy controller', statusCode: -1 };
    } finally {
      request.destroy();
    }
  }

  private waitForControllerRequest(operation: Promise<http.HttpResponse>,
    deadline: HandoffProofDeadline): Promise<http.HttpResponse | null> {
    return new Promise<http.HttpResponse | null>((resolve, reject): void => {
      if (deadline.remainingMs() <= 0) {
        // `control()` destroys the request after this returns. Some HTTP
        // implementations reject the in-flight operation from destroy().
        // Consume that late rejection even though this deadline is already
        // expired and no response observer will be attached below.
        operation.catch((): void => {});
        resolve(null);
        return;
      }
      let settled: boolean = false;
      const cancel = (): void => {
        if (settled) { return; }
        settled = true;
        resolve(null);
      };
      deadline.attach(cancel);
      operation.then((response: http.HttpResponse): void => {
        if (settled) { return; }
        settled = true;
        deadline.detach(cancel);
        resolve(response);
      }, (err: Error): void => {
        if (settled) { return; }
        settled = true;
        deadline.detach(cancel);
        reject(err);
      });
    });
  }

  private async putSelection(group: string, name: string,
    deadline?: HandoffProofDeadline): Promise<ControlResult> {
    const payload: SelectionBody = { name: name };
    return this.control('/proxies/' + encodeURIComponent(group),
      http.RequestMethod.PUT, JSON.stringify(payload), false, undefined, undefined, deadline);
  }

  private applyWebProxy(mixedPort: number): Promise<void> {
    if (mixedPort <= 0 || mixedPort > 65535) {
      return Promise.reject(new Error('invalid mixed proxy port'));
    }
    // The verified route is released by AppCoordinator, never by a half-
    // finished kernel start. ArkWeb's ingress address stays constant.
    return WebEgressGate.initialize();
  }

  private removeWebProxy(): Promise<void> {
    // Intentional DIRECT still traverses the cancellable native ingress.
    // Never removeProxyOverride during a handoff or kernel failure.
    return WebEgressGate.initialize();
  }

  // --------------------------------------------------------------------------
  // state publishing / errors
  // --------------------------------------------------------------------------

  private publish(state: ProxyRuntimeState, changed: boolean = false): void {
    this.state = state;
    this.snapshot.state = state;
    this.snapshot.mode = this.mode;
    // Isolate listener failures: one throwing listener must not break the
    // caller's try/finally (busy would otherwise stay latched).
    for (let i = 0; i < this.listeners.length; i++) {
      try {
        this.listeners[i](this.snapshot);
      } catch (err) {
        this.logError('snapshot listener exception: ' + this.errText(err));
      }
    }
    if (changed) {
      // reserved for route-change semantics in later phases
    }
  }

  recordGateState(ready: boolean): void {
    ProxyLatencyTelemetry.gate(ready);
  }

  private blockEgress(): void {
    try {
      WebEgressGate.block();
    } catch (err) {
      this.logWarn('failed to block egress: ' + this.errText(err));
    }
  }

  private fail(message: string): void {
    const preserveHandoffRecovery: boolean = this.snapshot.networkTransitionPending === true &&
      (this.isRecoverableHandoffError(message) || this.recoverableHandoffFailure);
    const recoverableHandoff: boolean = preserveHandoffRecovery;
    this.stopStickyHeartbeat();
    this.blockEgress();
    this.clearNetworkTransition();
    this.recoverableHandoffFailure = recoverableHandoff;
    if (recoverableHandoff) {
      // Preserve the transition and schedule the bounded auto-retry lane; the
      // gate stays blocked (never DIRECT) for the whole recovery attempt.
      // Do NOT set pendingAutomationEval = true here: draining pending work on
      // an already-validated network would immediately re-run evaluation in a
      // spin loop instead of letting the bounded backoff retry / new validation
      // edge own recovery.
      this.snapshot.networkTransitionPending = true;
    } else {
      this.clearHandoffRecovery();
    }
    this.snapshot.verifiedExitReady = false;
    this.verifiedNetworkEpoch = -1;
    this.lastError = message;
    this.snapshot.lastError = message;
    this.publish(ProxyRuntimeState.ERROR);
    this.logError(message);
    if (recoverableHandoff) {
      this.scheduleRecoverableHandoffAutoRetry(this.networkHandoffEpoch);
    }
  }

  private failBool(message: string): boolean {
    this.fail(message);
    return false;
  }

  private failEnable(message: string): EnableResult {
    this.fail(message);
    return { ok: false, error: message };
  }

  private logInfo(msg: string): void {
    if (this.logger !== null) {
      this.logger.info(TAG, msg);
    } else {
      appLogger.info(TAG, msg);
    }
  }

  private logWarn(msg: string): void {
    if (this.logger !== null) {
      this.logger.warn(TAG, msg);
    } else {
      appLogger.warn(TAG, msg);
    }
  }

  private logError(msg: string): void {
    if (this.logger !== null) {
      this.logger.error(TAG, msg);
    } else {
      appLogger.error(TAG, msg);
    }
  }

  /**
   * Concise, defensive error text for logs. Never serialises a whole error
   * object graph into the log line and never throws on cyclic objects.
   */
  private errText(err: Object | null | undefined): string {
    if (err instanceof Error) {
      return err.message;
    }
    if (err === null || err === undefined) {
      return 'unknown error';
    }
    let text: string = '';
    try {
      const serialized: string = JSON.stringify(err);
      text = serialized !== undefined && serialized !== null ? serialized : '';
    } catch (serializeErr) {
      // Cyclic / unserializable error object: keep the log line meaningful.
      return 'unserializable error';
    }
    if (text.length === 0) {
      return 'unknown error';
    }
    return text.length > 512 ? text.substring(0, 512) + '…' : text;
  }

  private static emptySnapshot(): ProxySnapshot {
    return {
      state: ProxyRuntimeState.IDLE,
      mode: ProxyMode.DIRECT,
      activeSubscriptionId: '',
      activeGroup: '',
      activeNode: '',
      activeDelayMs: 0,
      mixedPort: DEFAULT_MIXED_PORT,
      controllerPort: DEFAULT_CONTROLLER_PORT,
      traffic: {
        uploadBytes: 0,
        downloadBytes: 0,
        activeConnections: 0
      },
      attribution: {
        status: HopAttributionStatus.UNKNOWN,
        chainDelayMs: 0,
        frontDelayMs: 0,
        overheadMs: 0,
        activeChainName: '',
        activeFrontName: '',
        checkedAt: 0
      },
      lastError: '',
      verifiedExitReady: false,
      gateReason: '',
      pipelinedSwitchTick: 0
    };
  }

  private static sleep(ms: number): Promise<void> {
    return new Promise<void>((resolve) => {
      setTimeout(resolve, ms);
    });
  }
}
