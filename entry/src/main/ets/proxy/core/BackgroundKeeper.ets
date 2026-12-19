/**
 * BackgroundKeeper.ets — DATA_TRANSFER continuous (long-running) task keeper.
 *
 * Gives an actual user download a sanctioned, best-effort background task.
 * The OS may still revoke the task or terminate the process under pressure.
 *
 * SCOPE (Phase A notification hardening): this keeper is ONLY legitimate for
 *   - an in-flight, user-visible file download while the Ability is hidden.
 * It must NEVER be acquired for an idle proxy tunnel or chat page just to
 * retain a process or keep WebSocket notifications alive. AppCoordinator
 * arbitrates this based on the actual download state.
 *
 * Required engineering config (both present in module.json5, verified):
 *  - ohos.permission.KEEP_BACKGROUND_RUNNING in requestPermissions
 *  - abilities[].backgroundModes: ["dataTransfer"]
 *
 * DATA_TRANSFER progress constraint (API 26 SDK note): the task is best
 * effort and is held only while a real user-visible download is active.
 * Renewal does not claim that an idle proxy tunnel is transfer progress.
 *
 * API surface verified against the API 26 SDK d.ts:
 *  - startBackgroundRunning(context, bgMode: BackgroundMode, wantAgent): Promise<void>
 *  - updateBackgroundRunning(context, bgModes: string[]): Promise<ContinuousTaskNotification>
 *  - stopBackgroundRunning(context): Promise<void>
 *  - getAllContinuousTasks(context): Promise<ContinuousTaskInfo[]>
 *    (ContinuousTaskInfo: abilityName, bundleName?, backgroundModes,
 *     continuousTaskId)
 *  - on('continuousTaskCancel', Callback<ContinuousTaskCancelInfo>)
 *    (ContinuousTaskCancelInfo: reason, id)
 */

import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { appLogger } from '../../core/logging/SafeLogger';

export interface KeepResult {
  ok: boolean;
  error?: string;
}

const REQUEST_CODE: number = 0x2001;
/** Mode maintenance interval while the coordinator still owns a real transfer. */
const RENEW_INTERVAL_MS: number = 4 * 60 * 1000;
/** backgroundModes string used by module.json5 and updateBackgroundRunning. */
const DATA_TRANSFER_MODE: string = 'dataTransfer';

export class BackgroundKeeper {
  private static active: boolean = false;
  private static cachedAgent: WantAgent | null = null;
  private static renewTimer: number = 0;
  /** Continuous task id reported by the system (0 = not yet resolved). */
  private static continuousTaskId: number = 0;
  /** Guards one-time registration of the system cancel listener. */
  private static cancelListenerBound: boolean = false;
  /** True while an acquire is waiting for the system task to be created. */
  private static acquiring: boolean = false;
  /** True after startBackgroundRunning has been requested for this acquire. */
  private static acquireStarted: boolean = false;
  /** A cancel callback observed before our task id was resolved. */
  private static acquireCancelPending: boolean = false;
  private static acquireCancelId: number = 0;
  /** Invalidates pending acquisition and renewal results when ownership changes. */
  private static stateEpoch: number = 0;
  /** Serializes acquire/release: both await system calls; interleaving would
   *  double-request or miss renewals. */
  private static pending: Promise<void> = Promise.resolve();
  /** Optional transfer evidence; legacy acquire(ctx) remains ungated. */
  private static transferGateEnabled: boolean = false;
  private static hasUserVisibleTransfer: boolean = false;
  private static transferProgress: number = -1;
  private static renewedProgress: number = -1;

  /**
   * System-initiated cancellation (low speed, no progress, user action, ...).
   * Flip our state immediately so the next acquire() re-requests instead of
   * assuming the task still exists.
   */
  private static readonly onContinuousTaskCancel:
    (info: backgroundTaskManager.ContinuousTaskCancelInfo) => void =
    (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      if (!BackgroundKeeper.active && !BackgroundKeeper.acquiring) {
        return;
      }
      // Ignore cancellations of other tasks owned by this ability.
      if (BackgroundKeeper.continuousTaskId !== 0
        && info.id !== BackgroundKeeper.continuousTaskId) {
        return;
      }
      // Until getAllContinuousTasks resolves, the task id is unknown. Keep
      // the callback pending and attribute it after the authoritative lookup;
      // otherwise an unrelated task cancellation would abort our acquire.
      if (BackgroundKeeper.acquiring && BackgroundKeeper.continuousTaskId === 0) {
        if (BackgroundKeeper.acquireStarted || BackgroundKeeper.active) {
          BackgroundKeeper.acquireCancelPending = true;
          BackgroundKeeper.acquireCancelId = info.id;
        }
        return;
      }
      BackgroundKeeper.active = false;
      BackgroundKeeper.continuousTaskId = 0;
      BackgroundKeeper.stateEpoch++;
      BackgroundKeeper.stopRenew();
      appLogger.info('BackgroundKeeper', 'continuous task canceled by system, reason='
        + info.reason.toString());
    };

  static isActive(): boolean {
    return BackgroundKeeper.active;
  }

  /** Acquire the continuous task; returns success when already held. */
  static reportTransferProgress(progress: number): void {
    if (BackgroundKeeper.transferGateEnabled && Number.isFinite(progress)) {
      BackgroundKeeper.transferProgress = Math.max(BackgroundKeeper.transferProgress, progress);
    }
  }

  static acquire(ctx: common.UIAbilityContext, hasUserVisibleTransfer?: boolean,
    progress: number = 0): Promise<KeepResult> {
    if (hasUserVisibleTransfer !== undefined) {
      BackgroundKeeper.transferGateEnabled = true;
      BackgroundKeeper.hasUserVisibleTransfer = hasUserVisibleTransfer;
      if (Number.isFinite(progress)) {
        BackgroundKeeper.transferProgress = Math.max(BackgroundKeeper.transferProgress, progress);
      }
    }
    return BackgroundKeeper.serialize(() => BackgroundKeeper.acquireInner(ctx));
  }

  /** Release the continuous task; returns success when not held. */
  static release(ctx: common.UIAbilityContext): Promise<KeepResult> {
    BackgroundKeeper.transferGateEnabled = false;
    BackgroundKeeper.hasUserVisibleTransfer = false;
    BackgroundKeeper.transferProgress = -1;
    BackgroundKeeper.renewedProgress = -1;
    BackgroundKeeper.stopRenew();
    return BackgroundKeeper.serialize(() => BackgroundKeeper.releaseInner(ctx));
  }

  /** Queue acquire/release so overlapping calls cannot interleave. */
  private static serialize(task: () => Promise<KeepResult>): Promise<KeepResult> {
    const run: Promise<KeepResult> = BackgroundKeeper.pending.then(task, task);
    // The queue tail only cares that the previous op finished, not that it
    // succeeded — otherwise one failure would stall the whole queue.
    BackgroundKeeper.pending = run.then(() => {}, () => {});
    return run;
  }

  private static async acquireInner(ctx: common.UIAbilityContext): Promise<KeepResult> {
    if (BackgroundKeeper.transferGateEnabled && !BackgroundKeeper.hasUserVisibleTransfer) {
      return { ok: false, error: 'no user-visible transfer' };
    }
    BackgroundKeeper.stateEpoch++;
    const acquireEpoch: number = BackgroundKeeper.stateEpoch;
    BackgroundKeeper.acquiring = true;
    BackgroundKeeper.acquireStarted = false;
    BackgroundKeeper.acquireCancelPending = false;
    BackgroundKeeper.acquireCancelId = 0;
    BackgroundKeeper.ensureCancelListener();
    if (BackgroundKeeper.active) {
      // Already held, but the renew timer may have been stopped by a failed
      // release; restarting it is idempotent.
      BackgroundKeeper.startRenew(ctx);
      BackgroundKeeper.acquiring = false;
      return { ok: true };
    }
    try {
      const agent: WantAgent | null = await BackgroundKeeper.buildAgent(ctx);
      if (agent === null) {
        // No tap target available: background keep-alive is best-effort.
        return { ok: false, error: 'want agent unavailable' };
      }
      BackgroundKeeper.acquireStarted = true;
      await backgroundTaskManager.startBackgroundRunning(ctx,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      BackgroundKeeper.acquireStarted = false;
      if (acquireEpoch !== BackgroundKeeper.stateEpoch) {
        return { ok: false, error: 'continuous task canceled by system' };
      }
      BackgroundKeeper.active = true;
      // Resolve our task id so a system cancel of an unrelated task cannot
      // clear our state (and vice versa).
      const task: backgroundTaskManager.ContinuousTaskInfo | null =
        await BackgroundKeeper.findSystemTask(ctx);
      if (BackgroundKeeper.acquireCancelPending
        && (task === null || task.continuousTaskId === BackgroundKeeper.acquireCancelId)) {
        BackgroundKeeper.stateEpoch++;
        BackgroundKeeper.active = false;
        BackgroundKeeper.continuousTaskId = 0;
        BackgroundKeeper.stopRenew();
        return { ok: false, error: 'continuous task canceled by system' };
      }
      BackgroundKeeper.acquireCancelPending = false;
      BackgroundKeeper.acquireCancelId = 0;
      if (acquireEpoch !== BackgroundKeeper.stateEpoch) {
        BackgroundKeeper.active = false;
        BackgroundKeeper.continuousTaskId = 0;
        BackgroundKeeper.stopRenew();
        return { ok: false, error: 'continuous task canceled by system' };
      }
      BackgroundKeeper.continuousTaskId = task !== null ? task.continuousTaskId : 0;
      BackgroundKeeper.startRenew(ctx);
      appLogger.info('BackgroundKeeper', 'continuous task started');
      return { ok: true };
    } catch (err) {
      // Missing permission / missing backgroundModes / system policy refusal
      // all land here. Non-fatal: background keep-alive is best-effort.
      const text: string = BackgroundKeeper.errText(err);
      // One failure cause is "task already exists" (the process was recycled
      // while a system-side task was still registered). The desired state IS
      // "task exists", so treat it as acquired — authoritative check below.
      const existing: backgroundTaskManager.ContinuousTaskInfo | null =
        await BackgroundKeeper.findSystemTask(ctx);
      if (BackgroundKeeper.acquireCancelPending &&
        (existing === null || existing.continuousTaskId === BackgroundKeeper.acquireCancelId)) {
        BackgroundKeeper.stateEpoch++;
      }
      if (acquireEpoch !== BackgroundKeeper.stateEpoch) {
        return { ok: false, error: 'continuous task canceled by system' };
      }
      if (existing !== null) {
        BackgroundKeeper.active = true;
        BackgroundKeeper.continuousTaskId = existing.continuousTaskId;
        BackgroundKeeper.startRenew(ctx);
        appLogger.info('BackgroundKeeper', 'system-side task exists, treating as active');
        return { ok: true };
      }
      appLogger.warn('BackgroundKeeper', 'start failed ' + text);
      return { ok: false, error: text };
    } finally {
      BackgroundKeeper.acquiring = false;
      BackgroundKeeper.acquireStarted = false;
      BackgroundKeeper.acquireCancelPending = false;
      BackgroundKeeper.acquireCancelId = 0;
    }
  }

  /**
   * Finds OUR continuous task: same UIAbility name, same dataTransfer mode
   * (and the same bundle when the system reports one). Never treats an
   * unrelated continuous task as ours.
   */
  private static async findSystemTask(ctx: common.UIAbilityContext):
    Promise<backgroundTaskManager.ContinuousTaskInfo | null> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(ctx);
      if (tasks === undefined || tasks === null) {
        return null;
      }
      const abilityName: string = ctx.abilityInfo.name;
      const bundleName: string = ctx.abilityInfo.bundleName;
      for (let i = 0; i < tasks.length; i++) {
        const task: backgroundTaskManager.ContinuousTaskInfo = tasks[i];
        if (task.abilityName !== abilityName) {
          continue;
        }
        if (task.backgroundModes.indexOf(DATA_TRANSFER_MODE) < 0) {
          continue;
        }
        if (task.bundleName !== undefined && task.bundleName.length > 0
          && task.bundleName !== bundleName) {
          continue;
        }
        return task;
      }
      return null;
    } catch (err) {
      return null;
    }
  }

  /** Register the system-cancel listener exactly once per process. */
  private static ensureCancelListener(): void {
    if (BackgroundKeeper.cancelListenerBound) {
      return;
    }
    try {
      backgroundTaskManager.on('continuousTaskCancel',
        BackgroundKeeper.onContinuousTaskCancel);
      BackgroundKeeper.cancelListenerBound = true;
    } catch (err) {
      // Missing permission or unsupported device: state stays best-effort.
    }
  }

  private static async releaseInner(ctx: common.UIAbilityContext): Promise<KeepResult> {
    BackgroundKeeper.stateEpoch++;
    if (!BackgroundKeeper.active) {
      BackgroundKeeper.stopRenew();
      return { ok: true };
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      BackgroundKeeper.active = false;
      BackgroundKeeper.continuousTaskId = 0;
      appLogger.info('BackgroundKeeper', 'continuous task stopped');
      return { ok: true };
    } catch (err) {
      const text: string = BackgroundKeeper.errText(err);
      appLogger.warn('BackgroundKeeper', 'stop failed ' + text);
      return { ok: false, error: text };
    } finally {
      // A failed OS release must never leave the four-minute renewal interval
      // alive indefinitely after ownership has been relinquished.
      BackgroundKeeper.stopRenew();
    }
  }

  /**
   * Periodic mode maintenance while a genuine transfer remains active.
   * This API does not report bytes or substitute for real transfer progress.
   * On update failure, ask the system whether OUR task still exists:
   *  - gone  -> clear active, wait for the next acquire;
   *  - alive -> keep renewing (avoids "task exists but we think it doesn't",
   *    which would double-request on next acquire and skip release).
   */
  private static startRenew(ctx: common.UIAbilityContext): void {
    BackgroundKeeper.stopRenew();
    BackgroundKeeper.renewedProgress = BackgroundKeeper.transferProgress;
    BackgroundKeeper.renewTimer = setInterval(() => {
      if (!BackgroundKeeper.active) {
        BackgroundKeeper.stopRenew();
        return;
      }
      if (BackgroundKeeper.transferGateEnabled && (!BackgroundKeeper.hasUserVisibleTransfer ||
        BackgroundKeeper.transferProgress <= BackgroundKeeper.renewedProgress)) {
        BackgroundKeeper.release(ctx).catch((): void => {});
        return;
      }
      if (BackgroundKeeper.transferGateEnabled) {
        BackgroundKeeper.renewedProgress = BackgroundKeeper.transferProgress;
      }
      // The string form of the mode (module.json5 backgroundModes entry).
      const epoch: number = BackgroundKeeper.stateEpoch;
      backgroundTaskManager.updateBackgroundRunning(ctx, [DATA_TRANSFER_MODE])
        .catch((err: Object) => {
          if (!BackgroundKeeper.active || epoch !== BackgroundKeeper.stateEpoch) { return; }
          const text: string = BackgroundKeeper.errText(err);
          appLogger.warn('BackgroundKeeper', 'renew failed ' + text);
          BackgroundKeeper.findSystemTask(ctx).then((task:
            backgroundTaskManager.ContinuousTaskInfo | null) => {
            if (!BackgroundKeeper.active || epoch !== BackgroundKeeper.stateEpoch) { return; }
            if (task === null) {
              BackgroundKeeper.stateEpoch++;
              BackgroundKeeper.active = false;
              BackgroundKeeper.continuousTaskId = 0;
              BackgroundKeeper.stopRenew();
              appLogger.info('BackgroundKeeper', 'system task gone, waiting for next acquire');
            }
          }).catch(() => {});
        });
    }, RENEW_INTERVAL_MS);
  }

  private static stopRenew(): void {
    if (BackgroundKeeper.renewTimer !== 0) {
      clearInterval(BackgroundKeeper.renewTimer);
      BackgroundKeeper.renewTimer = 0;
    }
  }

  /** Build (and cache) the notification-tap WantAgent back into the app. */
  private static async buildAgent(ctx: common.UIAbilityContext): Promise<WantAgent | null> {
    if (BackgroundKeeper.cachedAgent !== null) {
      return BackgroundKeeper.cachedAgent;
    }
    const want: Want = {
      bundleName: ctx.abilityInfo.bundleName,
      abilityName: ctx.abilityInfo.name
    };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: REQUEST_CODE,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    // getWantAgent can reject on unsupported builds / invalid ability info.
    // A missing tap target must not crash the keeper: callers handle null.
    let agent: WantAgent | null = null;
    try {
      agent = await wantAgent.getWantAgent(info);
    } catch (err) {
      BackgroundKeeper.cachedAgent = null;
      return null;
    }
    BackgroundKeeper.cachedAgent = agent;
    return agent;
  }

  private static errText(err: Object | null | undefined): string {
    return err instanceof Error ? err.message : JSON.stringify(err);
  }
}
