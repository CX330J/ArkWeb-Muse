/**
 * ProxyRecoveryPolicy.ets — pure, zero-Kit kernel recovery policy helpers.
 *
 * These functions are deliberately free of any HarmonyOS Kit import (no
 * @kit.ArkWeb / @kit.NetworkKit / libmihomo.so) so the local JSVM unit test
 * runner can import them directly. ProxyManager.ets owns the side effects
 * (HTTP probes, kernel stop/start, ArkWeb proxy override); this file owns the
 * decisions, which keeps them deterministic and 100% unit-testable.
 */

import {
  HopAttributionStatus,
  ProxyMode,
  ProxyNode,
  ProxyRuntimeState,
  ProxySnapshot
} from '../../contracts/ProxyContracts';
import { poolFingerprint } from './ValidatedPoolCache';
import { ParsedSubscriptionData } from '../subscription/SubscriptionLoader';

/**
 * UI projection of the fail-closed proxy gate.
 *
 * `ready` is the ONLY value ArkWeb is allowed to consult before issuing a
 * network request: while false every http(s) load is hard-blocked. The two
 * text fields are pre-localized for the native overlay.
 */
export interface ProxyGateView {
  ready: boolean;
  statusText: string;
  errorText: string;
}

/**
 * Fail-closed startup / network-handoff gate decision (pure).
 *
 * Rules:
 *  - before the coordinator finished loading settings the gate is CLOSED with
 *    an initialization message (never a silent direct connection);
 *  - intentional DIRECT opens only after the kernel is confirmed IDLE;
 *  - otherwise the gate opens ONLY for a RUNNING runtime whose exit was
 *    verified reachable (`verifiedExitReady === true`);
 *  - ERROR surfaces `lastError` (with a leak-prevention fallback);
 *  - every other state (IDLE / STARTING / STOPPING / RUNNING-but-unverified)
 *    keeps the gate closed with a mode-aware progress line.
 */
export function computeProxyGateView(initialized: boolean, proxyRequired: boolean,
  snapshot: ProxySnapshot, targetMode: ProxyMode): ProxyGateView {
  if (!initialized) {
    const booting: ProxyGateView = {
      ready: false,
      statusText: '正在初始化安全代理环境…',
      errorText: ''
    };
    return booting;
  }
  if (snapshot.networkTransitionPending === true) {
    const switching: ProxyGateView = {
      ready: false,
      statusText: '网络切换中，已暂时阻断旧出口…',
      errorText: snapshot.state === ProxyRuntimeState.ERROR ? snapshot.lastError : ''
    };
    return switching;
  }
  if (!proxyRequired && snapshot.state === ProxyRuntimeState.IDLE) {
    const id: number | undefined = snapshot.approvedDirectNetworkId;
    if (id === undefined || !Number.isInteger(id) || id <= 0) {
      return { ready: false, statusText: snapshot.lastError || '等待确认当前网络…', errorText: '' };
    }
    return { ready: true, statusText: '', errorText: '' };
  }
  if (proxyRequired && snapshot.state === ProxyRuntimeState.RUNNING && snapshot.verifiedExitReady === true) {
    return { ready: true, statusText: '', errorText: '' };
  }
  if (snapshot.state === ProxyRuntimeState.ERROR) {
    const failed: ProxyGateView = {
      ready: false,
      statusText: '安全代理连接失败',
      errorText: snapshot.lastError.length > 0
        ? snapshot.lastError : '代理启动或出口验证失败，已拦截直连防止 IP 泄露'
    };
    return failed;
  }
  const waiting: ProxyGateView = {
    ready: false,
    statusText: targetMode === ProxyMode.CHAINED
      ? '正在建立链式代理并验证出口…' : '正在建立安全代理并验证节点…',
    errorText: ''
  };
  return waiting;
}

/**
 * Transport action for a CLOSED fail-closed gate.
 *
 * A live network handoff (or a boot that is still STARTING) must NOT hard-block
 * the native ingress: `beginHandoff()` pauses NEW sockets behind the local
 * loopback barrier while keeping the route barrier armed, so an already-loaded
 * document survives the bearer switch and ArkWeb never shows the full-screen
 * `正在连接代理…` mask. Every other closed state (ERROR without a transition,
 * an intentional IDLE runtime that still requires a proxy, …) keeps the
 * destructive `block()` that wipes the route and kills pending sockets.
 */
export enum ClosedGateTransportAction {
  /** Pause sockets, keep the barrier armed, retain the loaded document. */
  HANDOFF = 'handoff',
  /** Hard block: invalidate the route and terminate pending sockets. */
  BLOCK = 'block'
}

/**
 * Resolve the transport action for a gate that is NOT ready.
 *
 * `networkTransitionPending` is the authoritative live-handoff flag (set by
 * `beginNetworkChange()` BEFORE the snapshot publish). `STARTING` covers the
 * automation enable that follows an intentional DIRECT network: the runtime is
 * booting a fresh exit, so the gate must stay paused rather than hard-block.
 */
export function resolveClosedGateTransportAction(snapshot: ProxySnapshot): ClosedGateTransportAction {
  if (snapshot.networkTransitionPending === true || snapshot.state === ProxyRuntimeState.STARTING) {
    return ClosedGateTransportAction.HANDOFF;
  }
  return ClosedGateTransportAction.BLOCK;
}

/**
 * True ONLY for an emergency dead-node failover. Proactive latency upgrades,
 * fast upgrades, far->near promotions, auto-select and manual node switches
 * must keep live connections alive (`无感切换`), so they return false.
 */
export function shouldCloseConnectionsOnSwitch(reason: string, isEmergencyFailover: boolean): boolean {
  return isEmergencyFailover || reason.startsWith('failover');
}

/**
 * Recognises the exact reason strings `StickyHealthController.performFailover`
 * emits (it cannot pass an explicit flag through `StickySwitchFn`):
 *  - `active failed 3 consecutive rounds; verified nearby replacement`
 *  - `nearby checks failed; verified remote replacement`
 * Proactive/promotion reasons (`sustained composite score advantage`,
 * `stable nearby connection recovered`, `significantly faster proven
 * candidate`) deliberately return false so they never drop a live stream.
 */
export function isEmergencyFailoverReason(reason: string): boolean {
  if (reason.startsWith('failover')) {
    return true;
  }
  return reason.indexOf('consecutive rounds') >= 0 ||
    reason.indexOf('nearby checks failed') >= 0;
}

/**
 * Deterministic FNV-1a hash of a node's verbatim YAML lines.
 *
 * Rotated passwords / UUIDs / SNIs keep the same `name|server|port|type`
 * tuple, so without the line hash a provider credential rotation looked like
 * a no-op refresh and the kernel kept serving the OLD credentials until the
 * next cold start.
 */
function hashNodeLines(lines: Array<string>): string {
  let hash: number = 2166136261;
  for (let i = 0; i < lines.length; i++) {
    const line: string = lines[i];
    for (let k = 0; k < line.length; k++) {
      hash = hash ^ line.charCodeAt(k);
      hash = Math.imul(hash, 16777619);
    }
    // Line separator so ["ab","c"] and ["a","bc"] differ.
    hash = hash ^ 10;
    hash = Math.imul(hash, 16777619);
  }
  return (hash >>> 0).toString(16);
}

/**
 * Deterministic signature of the real candidate pool
 * (`name|server|port|type|linesHash`).
 * Node history and chained pools are independent of STANDARD routing rules.
 * The line hash makes rotated passwords/UUIDs/SNIs trigger the reload.
 */
export function computePoolSignature(nodes: Array<ProxyNode>): string {
  const rows: Array<string> = [];
  for (let i = 0; i < nodes.length; i++) {
    const node: ProxyNode = nodes[i];
    rows.push(node.name + '|' + node.server + '|' + node.port.toString() + '|' + node.type +
      '|' + hashNodeLines(node.lines));
  }
  rows.sort();
  return rows.join('\n');
}

/** STANDARD embeds ordered subscription policy. Live selections and probe
 * samples are runtime observations and must not cause a config reload. */
export function computeLoadedPolicyDigest(mode: ProxyMode, poolSignature: string,
  data: ParsedSubscriptionData | null): string {
  if (mode !== ProxyMode.STANDARD || data === null) {
    return mode + '|' + poolSignature;
  }
  const policy: Array<string> = [];
  for (const group of data.groups) {
    policy.push(JSON.stringify([group.name, group.type].concat(group.members)));
  }
  policy.push(JSON.stringify(data.rules), JSON.stringify(data.ruleProviders));
  return mode + '|' + hashNodeLines(policy) + '|' + poolSignature;
}

/** Hash the emitted STANDARD config after filtering, group resolution and rule rewriting. */
export function computeEffectiveConfigDigest(yaml: string): string {
  return poolFingerprint(yaml);
}

/**
 * True when a kernel start failure message describes a port bind conflict
 * (`address already in use`, `bind: ...`, `EADDRINUSE`, `port in use`).
 * Case-insensitive: the Go kernel and the NAPI bridge word it differently.
 */
export function isPortConflictError(message: string): boolean {
  if (message.length === 0) {
    return false;
  }
  const lower: string = message.toLowerCase();
  return lower.indexOf('address already in use') >= 0 ||
    lower.indexOf('bind:') >= 0 ||
    lower.indexOf('eaddrinuse') >= 0 ||
    lower.indexOf('port in use') >= 0;
}

/**
 * Rapid stop() -> start() hardening (MihomoCore): a kernel start issued within
 * this window after a stop waits for the OS to release the mixed/controller
 * sockets instead of racing the dying listener into EADDRINUSE.
 */
export const KERNEL_STOP_START_GRACE_MS: number = 120;

/** One clean retry delay for a start that lost the port to a dying kernel. */
export const KERNEL_START_RETRY_DELAY_MS: number = 200;

/**
 * True when a failed kernel start deserves exactly ONE clean retry.
 * Only transient port-bind conflicts qualify (the previous kernel may still be
 * releasing the socket); config / credential / load failures must surface
 * immediately instead of doubling the boot latency.
 */
export function shouldRetryKernelStart(error: string, retriesSoFar: number): boolean {
  if (retriesSoFar >= 1) {
    return false;
  }
  return isPortConflictError(error);
}

/**
 * ERROR/IDLE self-healing decision for a config apply (chain save, filter
 * save, subscription switch) or an explicit enable:
 *  - a RUNNING runtime only needs a restart to pick the new config up;
 *  - an ERROR or IDLE runtime must be actively booted when the effective
 *    policy still demands a proxy — skipping the restart because
 *    `state !== RUNNING` is exactly what used to leave the proxy stuck in
 *    `代理启动失败`;
 *  - an intentional DIRECT (manual off / policy off) is never overridden.
 */
export function shouldRecoverRuntimeOnDemand(state: ProxyRuntimeState,
  proxyRequired: boolean, manualDirectIntent: boolean): boolean {
  if (!proxyRequired || manualDirectIntent) {
    return false;
  }
  return state === ProxyRuntimeState.ERROR || state === ProxyRuntimeState.IDLE;
}

/** Lifecycle call a config apply must issue after persisting its payload. */
export enum ConfigApplyAction {
  /** Runtime is transitional / intentionally off: persist only. */
  NONE = 'none',
  /** Runtime is RUNNING: reload it so the new config takes effect. */
  RESTART = 'restart',
  /** Runtime is ERROR/IDLE but a proxy is still required: boot it. */
  ENABLE = 'enable'
}

/** Resolve the post-persist lifecycle call for a config apply. */
export function resolveConfigApplyAction(state: ProxyRuntimeState,
  proxyRequired: boolean, manualDirectIntent: boolean): ConfigApplyAction {
  if (state === ProxyRuntimeState.RUNNING) {
    return ConfigApplyAction.RESTART;
  }
  if (shouldRecoverRuntimeOnDemand(state, proxyRequired, manualDirectIntent)) {
    return ConfigApplyAction.ENABLE;
  }
  return ConfigApplyAction.NONE;
}

/**
 * After an explicit enable() failed, retry the boot exactly when the runtime
 * landed in ERROR. A fail-closed refusal that leaves the runtime IDLE (zero
 * enabled subscriptions, unwired settings) is deterministic and must not be
 * retried; a STARTING/STOPPING runtime belongs to another owner.
 */
export function shouldRetryEnableAfterFailure(stateAfterFailure: ProxyRuntimeState): boolean {
  return stateAfterFailure === ProxyRuntimeState.ERROR;
}

/**
 * Foreground liveness decision: recover ONLY when the runtime claims RUNNING,
 * no lifecycle op owns the kernel, and either the controller `/version` probe
 * failed or the native kernel reports it is not running.
 *
 * A busy manager is never fought: enable/disable/restart/select own the
 * lifecycle and will surface their own result.
 */
export function shouldAutoRecoverKernel(state: ProxyRuntimeState, busy: boolean,
  versionProbeOk: boolean, coreRunning: boolean): boolean {
  return state === ProxyRuntimeState.RUNNING && !busy && (!versionProbeOk || !coreRunning);
}

/**
 * True when a pool-change notification must be DEFERRED instead of reloading
 * the kernel out from under its current owner.
 *
 * Besides a lifecycle op (`busy`), a manual auto-select race and a dead-slot
 * replenish, the silent 30-minute timed pool refresh ALSO rewrites the config
 * and hot-reloads the kernel. A subscription change that lands while that
 * refresh is mid-build/mid-reload used to restart the kernel concurrently with
 * it (two writers, one kernel), so it is now deferred and drained from the
 * refresh's `finally` via `schedulePendingLifecycleDrain()`.
 */
export function shouldDeferPoolChangedNotification(busy: boolean, autoSelecting: boolean,
  replenishingPool: boolean, timedRefreshRunning: boolean): boolean {
  return busy || autoSelecting || replenishingPool || timedRefreshRunning;
}

/**
 * True while ANY manager-owned operation still owns the live kernel/config.
 *
 * The deferred-work drain must keep its pending flags while one of these is
 * running; every owner's `finally` schedules the drain again, so nothing is
 * lost. The silent screening pass is included because it issues controller
 * probes against the live pool (a concurrent restart would turn its samples
 * into controller-offline noise).
 */
export function isLifecycleKernelOwned(busy: boolean, autoSelecting: boolean,
  replenishingPool: boolean, timedRefreshRunning: boolean,
  silentScreenRunning: boolean, probeAdmissionRunning: boolean = false): boolean {
  return busy || autoSelecting || replenishingPool || timedRefreshRunning ||
    silentScreenRunning || probeAdmissionRunning;
}

/**
 * Clear every route-projection field that belongs to a PREVIOUS kernel/config.
 *
 * Called at the START of `startCore()` — before the config build — so a boot
 * that fails closed (e.g. the last subscription was deleted while RUNNING)
 * never publishes a stale `activeNode` / latency / attribution from a pool
 * that no longer exists. The verified race repopulates these fields on every
 * successful boot.
 */
export function resetRouteProjection(snapshot: ProxySnapshot): void {
  snapshot.activeNode = '';
  snapshot.activeDelayMs = 0;
  snapshot.attribution.status = HopAttributionStatus.UNKNOWN;
  snapshot.attribution.chainDelayMs = 0;
  snapshot.attribution.frontDelayMs = 0;
  snapshot.attribution.overheadMs = 0;
  snapshot.attribution.activeChainName = '';
  snapshot.attribution.activeFrontName = '';
  snapshot.attribution.checkedAt = 0;
}

/**
 * Concise Chinese toast for a batch subscription refresh round:
 *  - every provider refreshed -> `已刷新全部 N 个订阅`
 *  - partial success           -> `已刷新 X/N 个订阅`
 *  - nothing refreshed         -> `订阅刷新失败`
 * A zero/negative total counts as failure (nothing was refreshed).
 */
export function formatBatchRefreshSummary(succeeded: number, total: number): string {
  if (!(total > 0) || !(succeeded > 0)) {
    return '订阅刷新失败';
  }
  if (succeeded >= total) {
    return '已刷新全部 ' + total.toString() + ' 个订阅';
  }
  return '已刷新 ' + succeeded.toString() + '/' + total.toString() + ' 个订阅';
}

/**
 * Structured classification for startup / network-handoff failures.
 *
 * Existing call sites still compare human-readable error strings, so the
 * classifier is additive and never changes the emitted messages. Transient
 * failures (exit verification, post-handoff startup, port-bind races) remain
 * recoverable while the gate stays fail-closed; deterministic config errors,
 * cancelled starts and unknown failures are never retried blindly.
 */
export enum HandoffFailureKind {
  /** Empty message: no failure. */
  NONE = 'none',
  /** New network's exit could not be verified yet (transient, retryable). */
  EXIT_VERIFICATION = 'exit-verification',
  /** Kernel boot after a network switch failed (transient, retryable). */
  STARTUP = 'startup',
  /** Kernel boot lost its socket to a dying previous kernel (retryable). */
  PORT_CONFLICT = 'port-conflict',
  /** Deterministic config / subscription / parse failure (not retryable). */
  CONFIG = 'config',
  /** Start was superseded by a stop or a newer attempt (not retryable). */
  CANCELLED = 'cancelled',
  /** Unrecognised failure: fail closed and do not auto-retry. */
  UNKNOWN = 'unknown'
}

/**
 * Classify a handoff / startup failure message. The Chinese strings match the
 * exact reasons emitted by ProxyManager's handoff path; English variants cover
 * the NAPI bridge and future callers.
 */
export function classifyHandoffFailure(message: string): HandoffFailureKind {
  if (message.length === 0) {
    return HandoffFailureKind.NONE;
  }
  const lower: string = message.toLowerCase();
  if (message.indexOf('新网络的代理出口验证失败') >= 0 ||
    message.indexOf('网络切换后的出口') >= 0 ||
    lower.indexOf('exit verification') >= 0 ||
    lower.indexOf('exit-verification') >= 0 ||
    lower.indexOf('egress verification') >= 0) {
    return HandoffFailureKind.EXIT_VERIFICATION;
  }
  if (message.indexOf('网络切换后的代理启动失败') >= 0 ||
    lower.indexOf('handoff startup') >= 0 ||
    lower.indexOf('startup after network') >= 0) {
    return HandoffFailureKind.STARTUP;
  }
  if (isPortConflictError(message)) {
    return HandoffFailureKind.PORT_CONFLICT;
  }
  if (lower.indexOf('canceled') >= 0 || lower.indexOf('cancelled') >= 0 ||
    message.indexOf('取消') >= 0) {
    return HandoffFailureKind.CANCELLED;
  }
  if (lower.indexOf('config') >= 0 || lower.indexOf('subscription') >= 0 ||
    lower.indexOf('yaml') >= 0 || lower.indexOf('parse') >= 0 ||
    message.indexOf('配置') >= 0 || message.indexOf('订阅') >= 0) {
    return HandoffFailureKind.CONFIG;
  }
  return HandoffFailureKind.UNKNOWN;
}

/** True when a handoff failure is transient and may be retried fail-closed. */
export function isRecoverableHandoffFailure(message: string): boolean {
  const kind: HandoffFailureKind = classifyHandoffFailure(message);
  return kind === HandoffFailureKind.EXIT_VERIFICATION ||
    kind === HandoffFailureKind.STARTUP ||
    kind === HandoffFailureKind.PORT_CONFLICT;
}

/**
 * True when a startup failure is transient (post-handoff boot failure, port
 * race, or exit verification) and a later start attempt may succeed. Config,
 * cancellation and unknown failures return false so callers fail closed.
 */
export function isRecoverableStartupFailure(message: string): boolean {
  return isRecoverableHandoffFailure(message);
}
