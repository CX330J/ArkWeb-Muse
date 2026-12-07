/**
 * ProxyRecoveryPolicy.ets — pure, zero-Kit kernel recovery policy helpers.
 *
 * These functions are deliberately free of any HarmonyOS Kit import (no
 * @kit.ArkWeb / @kit.NetworkKit / libmihomo.so) so the local JSVM unit test
 * runner can import them directly. ProxyManager.ets owns the side effects
 * (HTTP probes, kernel stop/start, ArkWeb proxy override); this file owns the
 * decisions, which keeps them deterministic and 100% unit-testable.
 */

import { ProxyRuntimeState } from '../../contracts/ProxyContracts';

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
 * Concise Chinese toast for a batch subscription refresh round:
 *  - every provider refreshed -> `已刷新全部 N 个订阅`
 *  - partial success           -> `已刷新 X/N 个订阅`
 *  - nothing refreshed         -> `订阅刷新失败`
 * A zero/negative total counts as failure (nothing was refreshed).
 */
export function formatBatchRefreshSummary(succeeded: number, total: number): string {
  if (total > 0 && succeeded >= total) {
    return '已刷新全部 ' + total.toString() + ' 个订阅';
  }
  if (succeeded > 0 && total > 0) {
    return '已刷新 ' + succeeded.toString() + '/' + total.toString() + ' 个订阅';
  }
  return '订阅刷新失败';
}
