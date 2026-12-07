/**
 * BackgroundKeeper.ets — DATA_TRANSFER continuous (long-running) task keeper.
 *
 * Problem it solves: after the app goes to background the system may freeze
 * the process and tear down the local kernel's 127.0.0.1 listener; coming
 * back to foreground then shows "connected but no traffic". A DATA_TRANSFER
 * continuous task keeps CPU quota and the listener alive while backgrounded.
 *
 * Why DATA_TRANSFER: it maps to "sustained network data transfer", which is
 * exactly what an app-scoped proxy tunnel does. AUDIO and LOCATION modes
 * require the corresponding real behavior and get revoked otherwise.
 *
 * Required engineering config (both present in module.json5, verified):
 *  - ohos.permission.KEEP_BACKGROUND_RUNNING in requestPermissions
 *  - abilities[].backgroundModes: ["dataTransfer"]
 *
 * DATA_TRANSFER progress constraint (API 26 SDK note): a DATA_TRANSFER task
 * that is not updated for over 10 minutes is canceled by the system. This
 * keeper renews via updateBackgroundRunning every 4 minutes as a heartbeat.
 *
 * API surface verified against the API 26 SDK d.ts:
 *  - startBackgroundRunning(context, bgMode: BackgroundMode, wantAgent): Promise<void>
 *  - updateBackgroundRunning(context, bgModes: string[]): Promise<ContinuousTaskNotification>
 *  - stopBackgroundRunning(context): Promise<void>
 *  - getAllContinuousTasks(context): Promise<ContinuousTaskInfo[]>
 */

import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';

export interface KeepResult {
  ok: boolean;
  error?: string;
}

const REQUEST_CODE: number = 0x2001;
/** Renewal interval: system revokes after 10min without update; 4min is safe. */
const RENEW_INTERVAL_MS: number = 4 * 60 * 1000;

export class BackgroundKeeper {
  private static active: boolean = false;
  private static cachedAgent: WantAgent | null = null;
  private static renewTimer: number = 0;
  /** Serializes acquire/release: both await system calls; interleaving would
   *  double-request or miss renewals. */
  private static pending: Promise<void> = Promise.resolve();

  static isActive(): boolean {
    return BackgroundKeeper.active;
  }

  /** Acquire the continuous task; returns success when already held. */
  static acquire(ctx: common.UIAbilityContext): Promise<KeepResult> {
    return BackgroundKeeper.serialize(() => BackgroundKeeper.acquireInner(ctx));
  }

  /** Release the continuous task; returns success when not held. */
  static release(ctx: common.UIAbilityContext): Promise<KeepResult> {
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
    if (BackgroundKeeper.active) {
      // Already held, but the renew timer may have been stopped by a failed
      // release; restarting it is idempotent.
      BackgroundKeeper.startRenew(ctx);
      return { ok: true };
    }
    try {
      const agent: WantAgent = await BackgroundKeeper.buildAgent(ctx);
      await backgroundTaskManager.startBackgroundRunning(ctx,
        backgroundTaskManager.BackgroundMode.DATA_TRANSFER, agent);
      BackgroundKeeper.active = true;
      BackgroundKeeper.startRenew(ctx);
      console.info('BackgroundKeeper: continuous task started');
      return { ok: true };
    } catch (err) {
      // Missing permission / missing backgroundModes / system policy refusal
      // all land here. Non-fatal: background keep-alive is best-effort.
      const text: string = BackgroundKeeper.errText(err);
      // One failure cause is "task already exists" (the process was recycled
      // while a system-side task was still registered). The desired state IS
      // "task exists", so treat it as acquired — authoritative check below.
      if (await BackgroundKeeper.hasSystemTask(ctx)) {
        BackgroundKeeper.active = true;
        BackgroundKeeper.startRenew(ctx);
        console.info('BackgroundKeeper: system-side task exists, treating as active');
        return { ok: true };
      }
      console.warn('BackgroundKeeper: start failed ' + text);
      return { ok: false, error: text };
    }
  }

  /** Ask the system whether this app currently holds a continuous task. */
  private static async hasSystemTask(ctx: common.UIAbilityContext): Promise<boolean> {
    try {
      const tasks: backgroundTaskManager.ContinuousTaskInfo[] =
        await backgroundTaskManager.getAllContinuousTasks(ctx);
      return tasks !== undefined && tasks !== null && tasks.length > 0;
    } catch (err) {
      return false;
    }
  }

  private static async releaseInner(ctx: common.UIAbilityContext): Promise<KeepResult> {
    if (!BackgroundKeeper.active) {
      BackgroundKeeper.stopRenew();
      return { ok: true };
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(ctx);
      BackgroundKeeper.active = false;
      // Only stop renewing after a successful release: when the system call
      // fails the task may still exist and must keep being renewed.
      BackgroundKeeper.stopRenew();
      console.info('BackgroundKeeper: continuous task stopped');
      return { ok: true };
    } catch (err) {
      const text: string = BackgroundKeeper.errText(err);
      console.warn('BackgroundKeeper: stop failed ' + text);
      return { ok: false, error: text };
    }
  }

  /**
   * Periodic renewal so DATA_TRANSFER is not revoked for "no progress".
   * On update failure, ask the system whether the task still exists:
   *  - gone  -> clear active, wait for the next acquire;
   *  - alive -> keep renewing (avoids "task exists but we think it doesn't",
   *    which would double-request on next acquire and skip release).
   */
  private static startRenew(ctx: common.UIAbilityContext): void {
    BackgroundKeeper.stopRenew();
    BackgroundKeeper.renewTimer = setInterval(() => {
      if (!BackgroundKeeper.active) {
        BackgroundKeeper.stopRenew();
        return;
      }
      // The string form of the mode (module.json5 backgroundModes entry).
      backgroundTaskManager.updateBackgroundRunning(ctx, ['dataTransfer'])
        .catch((err: Object) => {
          const text: string = BackgroundKeeper.errText(err);
          console.warn('BackgroundKeeper: renew failed ' + text);
          BackgroundKeeper.hasSystemTask(ctx).then((exists: boolean) => {
            if (!exists) {
              BackgroundKeeper.active = false;
              BackgroundKeeper.stopRenew();
              console.info('BackgroundKeeper: system task gone, waiting for next acquire');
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
  private static async buildAgent(ctx: common.UIAbilityContext): Promise<WantAgent> {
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
    const agent: WantAgent = await wantAgent.getWantAgent(info);
    BackgroundKeeper.cachedAgent = agent;
    return agent;
  }

  private static errText(err: Object | null | undefined): string {
    return err instanceof Error ? err.message : JSON.stringify(err);
  }
}
