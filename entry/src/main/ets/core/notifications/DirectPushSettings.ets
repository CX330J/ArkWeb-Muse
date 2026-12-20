import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { notificationManager } from '@kit.NotificationKit';
import { pushCommon, pushService } from '@kit.PushKit';
import { CoreServices } from '../CoreServices';
import { cloudOwnsChat } from './MuseTimer';
import { copyPushPayload, initializeDevicePushToken, readDevicePushToken } from './PushTokenStore';
import { changeNotificationMode } from './NotificationModeLock';
import {
  DIRECT_PUSH_CHANNEL_PREFIX, DIRECT_PUSH_PENDING_KEY, DIRECT_PUSH_REVISION, DIRECT_PUSH_STATE_KEY,
  DirectPushState, emptyDirectPushState, parseDirectPushState, validDirectPushProfile
} from './DirectPushPolicy';

interface DirectDeviceConfiguration {
  version: number;
  app: string;
  token: string;
  pushProfileId: string;
  profileId: string;
  serviceId: string;
}

interface DirectPushJournal {
  previous: DirectPushState;
  next: DirectPushState;
  rollback: boolean;
}

let settingsFlight: Promise<void> = Promise.resolve();

export function directPushState(): DirectPushState {
  if (!CoreServices.isInitialized) { return emptyDirectPushState(); }
  return parseDirectPushState(CoreServices.prefs.getString(DIRECT_PUSH_STATE_KEY, ''));
}

export function directPushNeedsRecovery(): boolean {
  return CoreServices.isInitialized && CoreServices.prefs.getString(DIRECT_PUSH_PENDING_KEY, '').length > 0;
}

export function directPushOwnsChat(profileId: string): boolean {
  const state: DirectPushState = directPushState();
  if (state.profileId === profileId && profileId.length > 0) { return true; }
  if (!directPushNeedsRecovery()) { return false; }
  const pending: DirectPushJournal | null = readJournal();
  return pending !== null && profileId.length > 0 &&
    (pending.previous.profileId === profileId || pending.next.profileId === profileId);
}

export function directPushCanOpen(profileId: string): boolean {
  const state: DirectPushState = directPushState();
  return !directPushNeedsRecovery() && profileId.length > 0 &&
    state.profileId === profileId && state.pushProfileId.length > 0;
}

function publishRevision(): void {
  const revision: number = AppStorage.get<number>(DIRECT_PUSH_REVISION) ?? 0;
  AppStorage.setOrCreate(DIRECT_PUSH_REVISION, revision + 1);
}

async function applySystemState(previous: DirectPushState, next: DirectPushState): Promise<void> {
  if (previous.pushProfileId.length > 0 && previous.pushProfileId !== next.pushProfileId) {
    await pushService.unbindAppProfileId(previous.pushProfileId);
  }
  if (next.pushProfileId.length > 0) {
    await pushService.bindAppProfileId(pushCommon.AppProfileType.PROFILE_TYPE_APPLICATION_ACCOUNT, next.pushProfileId);
  }
}

function serializeState(state: DirectPushState): string {
  return JSON.stringify(state);
}

function validJournalState(state: DirectPushState | null | undefined): boolean {
  if (state === null || state === undefined || typeof state.profileId !== 'string' ||
    typeof state.pushProfileId !== 'string') { return false; }
  if (state.profileId === '' && state.pushProfileId === '') { return true; }
  const validated: DirectPushState = parseDirectPushState(serializeState(state));
  return validated.profileId === state.profileId && validated.pushProfileId === state.pushProfileId &&
    validated.profileId.length > 0;
}

function readJournal(): DirectPushJournal | null {
  const raw: string = CoreServices.prefs.getString(DIRECT_PUSH_PENDING_KEY, '');
  if (raw.length === 0 || raw.length > 4096) { return null; }
  try {
    const journal: DirectPushJournal = JSON.parse(raw);
    if (journal !== null && validJournalState(journal.previous) && validJournalState(journal.next) &&
      typeof journal.rollback === 'boolean') { return journal; }
  } catch (err) {}
  return null;
}

async function transition(previous: DirectPushState, next: DirectPushState): Promise<void> {
  // The journal survives process death between the SDK call and the preference flush.
  const journal: DirectPushJournal = { previous: previous, next: next, rollback: false };
  await CoreServices.prefs.putStringDurable(DIRECT_PUSH_PENDING_KEY, JSON.stringify(journal));
  let committed: boolean = false;
  try {
    await applySystemState(previous, next);
    await CoreServices.prefs.putStringDurable(DIRECT_PUSH_STATE_KEY, serializeState(next));
    committed = true;
    await CoreServices.prefs.putStringDurable(DIRECT_PUSH_PENDING_KEY, '');
  } catch (err) {
    if (committed) {
      // A failed journal cleanup cannot reactivate a successfully revoked channel.
      throw new Error('推送状态已更新，清理待确认，请重试同步');
    }
    try {
      // Retain a rollback journal when the SDK or storage cannot confirm recovery.
      journal.rollback = true;
      await CoreServices.prefs.putStringDurable(DIRECT_PUSH_PENDING_KEY, JSON.stringify(journal));
      await applySystemState(next, previous);
      await CoreServices.prefs.putStringDurable(DIRECT_PUSH_STATE_KEY, serializeState(previous));
      await CoreServices.prefs.putStringDurable(DIRECT_PUSH_PENDING_KEY, '');
    } catch (rollbackError) {}
    throw new Error('云端推送状态未确认，请联网重试');
  } finally {
    publishRevision();
  }
}

async function recover(): Promise<void> {
  const raw: string = CoreServices.prefs.getString(DIRECT_PUSH_PENDING_KEY, '');
  if (raw.length === 0) { return; }
  const journal: DirectPushJournal | null = readJournal();
  if (journal === null) { throw new Error('推送配置待恢复，请重试'); }
  const previous: DirectPushState = journal.rollback ? journal.next : journal.previous;
  const target: DirectPushState = journal.rollback ? journal.previous : journal.next;
  const committed: DirectPushState = directPushState();
  if (journal.rollback || committed.profileId !== target.profileId ||
    committed.pushProfileId !== target.pushProfileId) {
    await applySystemState(previous, target);
  }
  await CoreServices.prefs.putStringDurable(DIRECT_PUSH_STATE_KEY, serializeState(target));
  await CoreServices.prefs.putStringDurable(DIRECT_PUSH_PENDING_KEY, '');
  publishRevision();
}

function serializeOperation(operation: () => Promise<void>): Promise<void> {
  const result: Promise<void> = settingsFlight.then(operation);
  settingsFlight = result.catch((): void => {});
  return result;
}

/** Restore a confirmed binding, including a change interrupted by process death. */
export function reconcileDirectPush(context: common.UIAbilityContext): Promise<void> {
  return serializeOperation((): Promise<void> => changeNotificationMode(async (): Promise<void> => {
    await CoreServices.init(context);
    await recover();
    const state: DirectPushState = directPushState();
    if (state.pushProfileId.length > 0) { await applySystemState(state, state); }
    publishRevision();
  }));
}

export function changeDirectPush(context: common.UIAbilityContext, profileId: string,
  enabled: boolean): Promise<void> {
  return serializeOperation((): Promise<void> => changeNotificationMode(async (): Promise<void> => {
    await CoreServices.init(context);
    if (!validDirectPushProfile(profileId)) { throw new Error('请使用普通账号'); }
    await recover();
    const previous: DirectPushState = directPushState();
    if (previous.profileId.length > 0 && previous.profileId !== profileId) {
      throw new Error('请先切回原账号关闭云端直推');
    }
    if (enabled && cloudOwnsChat(profileId)) { throw new Error('请先关闭此账号的云端定时检查'); }
    if (enabled && previous.profileId === profileId) {
      await applySystemState(previous, previous);
      return;
    }
    if (!enabled && previous.profileId.length === 0) { return; }
    let next: DirectPushState = emptyDirectPushState();
    if (enabled) {
      await initializeDevicePushToken(context);
      if (!await notificationManager.isNotificationEnabled()) {
        throw new Error('请先允许系统通知');
      }
      const channel: string = DIRECT_PUSH_CHANNEL_PREFIX + util.generateRandomUUID(true).replace(/-/g, '');
      next = { profileId: profileId, pushProfileId: channel };
    }
    await transition(previous, next);
  }));
}

export function copyDirectPushConfiguration(profileId: string): Promise<void> {
  const priorSettings: Promise<void> = settingsFlight;
  const copying: Promise<void> = copyPushPayload(async (): Promise<string> => {
    await priorSettings;
    const state: DirectPushState = directPushState();
    if (directPushNeedsRecovery() || state.profileId !== profileId || state.pushProfileId.length === 0) {
      throw new Error('请先为当前账号开启云端直推');
    }
    const token: string = await readDevicePushToken();
    if (token.length === 0) { throw new Error('请先获取设备令牌'); }
    const config: DirectDeviceConfiguration = {
      version: 1, app: 'muse', token: token, pushProfileId: state.pushProfileId,
      profileId: profileId, serviceId: 'muse'
    };
    return JSON.stringify(config);
  });
  return serializeOperation((): Promise<void> => copying);
}
