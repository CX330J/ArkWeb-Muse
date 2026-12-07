/**
 * AppNotificationService.ets — native HarmonyOS notification bridge.
 *
 * Two jobs:
 *  1. Ask once per session for notification permission (best-effort — a
 *     denial never breaks the app).
 *  2. Publish notifications that deep-link back into EntryAbility when
 *     tapped. Web `window.Notification` calls (via WEB_NOTIFICATION_BRIDGE_JS
 *     → museNotifyBridge → AppCoordinator.handleWebNotification) and
 *     background task completions both land here.
 *
 * Deterministic ids: a non-empty tag hashes to a stable positive 32-bit id,
 * so repeated alerts from the same page/tag update the existing notification
 * instead of spamming the shade. Untagged notifications use a rolling
 * counter.
 *
 * API verified against the API 26 SDK:
 *  - notificationManager.isNotificationEnabled(): Promise<boolean>
 *  - notificationManager.requestEnableNotification(context): Promise<void>
 *  - notificationManager.publish(request): Promise<void>
 *  - NotificationRequest.notificationSlotType: notificationManager.SlotType
 *  - ContentType.NOTIFICATION_CONTENT_BASIC_TEXT + normal: { title, text }
 */
import { common, wantAgent, WantAgent, Want } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';

/** Request code for the notification-tap WantAgent. */
const WANT_AGENT_REQUEST_CODE: number = 0x3001;
/** First id used for untagged (rolling-counter) notifications. */
const ROLLING_ID_START: number = 1000;
/** Upper bound so ids stay in the positive signed 32-bit range. */
const MAX_NOTIFICATION_ID: number = 2147483647;

/**
 * Stable positive 32-bit notification id for a tag (pure, unit-tested).
 * Empty tags return 0 — callers must then use the rolling counter instead.
 */
export function notificationIdForTag(tag: string): number {
  if (tag.length === 0) {
    return 0;
  }
  let hash: number = 7;
  for (let i = 0; i < tag.length; i++) {
    hash = (hash * 31 + tag.charCodeAt(i)) % MAX_NOTIFICATION_ID;
  }
  return hash === 0 ? 1 : hash;
}

export class AppNotificationService {
  private permissionPrompted: boolean = false;
  private nextRollingId: number = ROLLING_ID_START;
  private cachedAgent: WantAgent | null = null;

  /**
   * Ensures notification permission. Prompts the user at most once per
   * session; a denial is non-fatal and simply returns false.
   */
  async ensurePermission(context: common.UIAbilityContext): Promise<boolean> {
    try {
      if (await notificationManager.isNotificationEnabled()) {
        return true;
      }
    } catch (err) {
      return false;
    }
    if (this.permissionPrompted) {
      return false;
    }
    this.permissionPrompted = true;
    try {
      await notificationManager.requestEnableNotification(context);
      return await notificationManager.isNotificationEnabled();
    } catch (err) {
      // User denied or the system dialog is unavailable — best-effort only.
      return false;
    }
  }

  /**
   * Publishes a native notification that opens EntryAbility when tapped.
   * Returns false when permission is missing or publish fails.
   */
  async publishNotification(context: common.UIAbilityContext, title: string,
    text: string, tag?: string): Promise<boolean> {
    const safeTitle: string = title.trim().length > 0 ? title.trim() : 'Muse';
    const safeText: string = text.trim().length > 0 ? text.trim() : 'Muse Web';
    try {
      const agent: WantAgent = await this.resolveWantAgent(context);
      const request: notificationManager.NotificationRequest = {
        id: this.resolveId(tag),
        notificationSlotType: notificationManager.SlotType.SOCIAL_COMMUNICATION,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
          normal: {
            title: safeTitle,
            text: safeText,
            additionalText: 'Muse Web'
          }
        },
        wantAgent: agent
      };
      await notificationManager.publish(request);
      return true;
    } catch (err) {
      // Missing permission / publish rejection: never propagate to the UI.
      return false;
    }
  }

  /** Tagged notifications update in place; untagged ones roll forward. */
  private resolveId(tag?: string): number {
    if (tag !== undefined && tag.length > 0) {
      const id: number = notificationIdForTag(tag);
      if (id > 0) {
        return id;
      }
    }
    const id: number = this.nextRollingId;
    this.nextRollingId = this.nextRollingId >= MAX_NOTIFICATION_ID ? ROLLING_ID_START : this.nextRollingId + 1;
    return id;
  }

  /** Build (and cache) the WantAgent that reopens EntryAbility on tap. */
  private async resolveWantAgent(context: common.UIAbilityContext): Promise<WantAgent> {
    if (this.cachedAgent !== null) {
      return this.cachedAgent;
    }
    const want: Want = {
      bundleName: context.abilityInfo.bundleName,
      abilityName: context.abilityInfo.name
    };
    const info: wantAgent.WantAgentInfo = {
      wants: [want],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: WANT_AGENT_REQUEST_CODE,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    const agent: WantAgent = await wantAgent.getWantAgent(info);
    this.cachedAgent = agent;
    return agent;
  }
}
