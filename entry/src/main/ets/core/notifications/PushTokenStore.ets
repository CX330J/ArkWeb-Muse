import { common } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { notificationManager } from '@kit.NotificationKit';
import { pushService } from '@kit.PushKit';
import { CoreServices } from '../CoreServices';
import { maskPushToken } from './PushTokenPolicy';

const DEVICE_PUSH_TOKEN_KEY: string = 'cloud_push_device_token';
export const PUSH_TOKEN_STATUS: string = 'cloud_push_token_status';
export const PUSH_TOKEN_MASK: string = 'cloud_push_token_mask';
let tokenGeneration: number = 0;
let saveFlight: Promise<void> = Promise.resolve();
let tokenContext: common.UIAbilityContext | null = null;
let initFlight: Promise<void> | null = null;

export function initializeDevicePushToken(context: common.UIAbilityContext): Promise<void> {
  if (initFlight !== null && tokenContext === context) { return initFlight; }
  tokenContext = context;
  const operation: Promise<void> = runDevicePushTokenInitialization(context);
  initFlight = operation;
  operation.then((): void => {
    if (initFlight === operation) { initFlight = null; }
  }, (): void => {
    if (initFlight === operation) { initFlight = null; }
  });
  return operation;
}

export function releaseDevicePushTokenContext(context: common.UIAbilityContext): void {
  if (tokenContext === context) {
    tokenContext = null;
    initFlight = null;
  }
}

export function refreshDevicePushToken(): Promise<void> {
  if (tokenContext === null) { return Promise.reject(new Error('Push Kit is not initialized')); }
  return initializeDevicePushToken(tokenContext);
}

async function runDevicePushTokenInitialization(context: common.UIAbilityContext): Promise<void> {
  const generation: number = tokenGeneration;
  AppStorage.setOrCreate(PUSH_TOKEN_STATUS, '正在获取设备令牌');
  try {
    await CoreServices.init(context);
    const token: string = await pushService.getToken();
    if (tokenContext !== context) { return; }
    // A tokenUpdate received during getToken owns the newer device identity.
    if (generation === tokenGeneration) { await saveDevicePushToken(context, token); }
  } catch (err) {
    AppStorage.setOrCreate(PUSH_TOKEN_STATUS, '获取失败，请检查 AGC 配置后重试');
    throw new Error('Push Kit token unavailable');
  }
  if (tokenContext !== context) { return; }
  try {
    if (!await notificationManager.isNotificationEnabled()) {
      await notificationManager.requestEnableNotification(context);
    }
    if (!await notificationManager.isNotificationEnabled()) {
      AppStorage.setOrCreate(PUSH_TOKEN_STATUS, '设备令牌已保存，请允许系统通知');
    }
  } catch (err) {
    AppStorage.setOrCreate(PUSH_TOKEN_STATUS, '设备令牌已保存，通知权限暂不可用');
  }
}

export function saveDevicePushToken(context: common.UIAbilityContext, token: string): Promise<void> {
  if (token.trim() !== token || !/^[A-Za-z0-9_+.\/=:-]{24,4096}$/.test(token)) {
    return Promise.reject(new Error('Push Kit token is invalid'));
  }
  const generation: number = ++tokenGeneration;
  const operation: Promise<void> = saveFlight.then(async (): Promise<void> => {
    await CoreServices.init(context);
    if (generation !== tokenGeneration) { return; }
    const encrypted: string = await CoreServices.vault.encryptString(token);
    if (generation !== tokenGeneration) { return; }
    await CoreServices.prefs.putStringDurable(DEVICE_PUSH_TOKEN_KEY, encrypted);
    if (generation !== tokenGeneration) { return; }
    AppStorage.setOrCreate(PUSH_TOKEN_MASK, maskPushToken(token));
    AppStorage.setOrCreate(PUSH_TOKEN_STATUS, '设备令牌已保存');
  });
  saveFlight = operation.catch((): void => {});
  return operation;
}

export async function readDevicePushToken(): Promise<string> {
  await saveFlight;
  const encrypted: string = CoreServices.prefs.getString(DEVICE_PUSH_TOKEN_KEY, '');
  if (encrypted.length === 0) { return ''; }
  return CoreServices.vault.decryptString(encrypted);
}

export async function copyDevicePushToken(): Promise<void> {
  const token: string = await readDevicePushToken();
  if (token.length === 0) { throw new Error('No device token'); }
  const data: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, token);
  await pasteboard.getSystemPasteboard().setData(data);
}
