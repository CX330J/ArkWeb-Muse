import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { notificationManager } from '@kit.NotificationKit';
import { refreshEnabled } from './MuseTimer';
import { pushService } from '@kit.PushKit';
import { copyPushPayload } from './PushTokenStore';

const STATUS_KEY: string = 'musePersonalPushStatus';
let inFlight: boolean = false;
let foregroundChecked: boolean = false;
let pendingRenewed: string = '';
let pendingRequest: boolean = false;
let foregroundTimers: Array<number> = [];

function writePrivate(path: string, text: string): void {
  try {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    try {
      fs.writeSync(file.fd, text);
    } finally {
      fs.closeSync(file);
    }
  } catch (_err) {
    throw new Error('storage');
  }
}

function status(context: common.UIAbilityContext, message: string, code: string): void {
  AppStorage.setOrCreate(STATUS_KEY, message);
  try { writePrivate(context.cacheDir + '/muse-phone.state', code); } catch (e) {}
}

async function encryptedAddress(context: common.UIAbilityContext, token: string): Promise<string> {
  try {
    const b64 = new util.Base64Helper();
    const keyFile: Uint8Array = context.resourceManager.getRawFileContentSync('phone-registration.der');
    const rsa = cryptoFramework.createAsyKeyGenerator('RSA2048');
    const keyPair = await rsa.convertKey({ data: keyFile }, null);
    const encoder = util.TextEncoder.create();
    const chunks: string[] = [];
    const group = util.generateRandomUUID(true).replace(/-/g, '');
    const length = Math.ceil(token.length / 135);
    for (let i = 0; i < length; i++) {
      const part = group + ':' + i.toString() + ':' + length.toString() + ':' + token.slice(i * 135, (i + 1) * 135);
      const cipher = cryptoFramework.createCipher('RSA2048|PKCS1_OAEP|SHA256|MGF1_SHA256');
      await cipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, keyPair.pubKey, null);
      const data = await cipher.doFinal({ data: encoder.encodeInto(part) });
      chunks.push(b64.encodeToStringSync(data.data));
    }
    return 'V1.' + chunks.join('.');
  } catch (_err) {
    throw new Error('seal');
  }
}

export async function refreshPersonalPush(context: common.UIAbilityContext, request: boolean = false,
  renewed: string = ''): Promise<void> {
  if (inFlight) {
    if (renewed.length > 0) { pendingRenewed = renewed; }
    pendingRequest = pendingRequest || request;
    return;
  }
  inFlight = true;
  let stage: string = 'permission';
  try {
    if (!canIUse('SystemCapability.Push.PushService')) {
      status(context, '当前系统不支持华为推送', 'unsupported');
      return;
    }
    if (!await notificationManager.isNotificationEnabled() && request) {
      await notificationManager.requestEnableNotification(context);
    }
    if (!await notificationManager.isNotificationEnabled()) {
      status(context, '请允许系统通知', 'permission');
      return;
    }
    stage = 'push';
    const token = renewed.length > 0 ? renewed : await pushService.getToken();
    if (!/^[A-Za-z0-9_+.\/=:-]{24,512}$/.test(token)) {
      status(context, '请重新获取本机推送地址', 'token_format');
      return;
    }
    if (renewed.length > 0) {
      refreshEnabled(context, true).catch((): void => {});
    }
    stage = 'seal';
    const packet = await encryptedAddress(context, token);
    stage = 'write';
    const path = context.cacheDir + '/muse-phone.enrolled';
    const digest = cryptoFramework.createMd('SHA256');
    await digest.update({ data: util.TextEncoder.create().encodeInto(token) });
    const mark = new util.Base64Helper().encodeToStringSync((await digest.digest()).data);
    writePrivate(context.cacheDir + '/muse-phone.sealed', packet);
    let enrolled: boolean = false;
    try { enrolled = fs.readTextSync(path).trim() === mark; } catch (e) {}
    if (enrolled) {
      status(context, '已登记本机推送地址', 'enrolled');
    } else {
      status(context, '本机已就绪，等待云端登记', 'sealed');
    }
  } catch (e) {
    const err: BusinessError = e as BusinessError;
    const id = typeof err.code === 'number' ? err.code.toString() : 'unknown';
    const text = stage === 'permission' ? '请在系统设置中允许通知' : '登记未完成，请重试';
    status(context, text, stage + '_' + id);
  } finally {
    inFlight = false;
    if (pendingRenewed.length > 0 || pendingRequest) {
      const nextRenewed: string = pendingRenewed;
      const nextRequest: boolean = pendingRequest;
      pendingRenewed = '';
      pendingRequest = false;
      refreshPersonalPush(context, nextRequest, nextRenewed).catch((): void => {});
    }
  }
}

export function onPersonalForeground(context: common.UIAbilityContext): void {
  onPersonalBackground();
  foregroundTimers.push(setTimeout((): void => {
    if (AppStorage.get<boolean>('muse_app_foreground') === false) { return; }
    refreshEnabled(context).catch((): void => {});
  }, 2100));
  if (foregroundChecked) { return; }
  foregroundChecked = true;
  let firstRun: boolean = false;
  try { firstRun = !fs.accessSync(context.cacheDir + '/muse-phone.state'); } catch (e) {}
  foregroundTimers.push(setTimeout((): void => {
    if (AppStorage.get<boolean>('muse_app_foreground') === false) { return; }
    refreshPersonalPush(context, firstRun).catch((): void => {});
  }, 1400));
}

export function onPersonalBackground(): void {
  for (let i = 0; i < foregroundTimers.length; i++) { clearTimeout(foregroundTimers[i]); }
  foregroundTimers = [];
}

export async function copyRegistration(context: common.UIAbilityContext,
  isCurrent: () => boolean = (): boolean => true): Promise<void> {
  try {
    await copyPushPayload(async (): Promise<string> => {
      const permitted: boolean = await notificationManager.isNotificationEnabled();
      if (!isCurrent()) { throw new Error('registration'); }
      if (!permitted) {
        await notificationManager.requestEnableNotification(context);
        if (!isCurrent()) { throw new Error('registration'); }
        const permittedNow: boolean = await notificationManager.isNotificationEnabled();
        if (!isCurrent() || !permittedNow) { throw new Error('permission'); }
      }
      const token: string = await pushService.getToken();
      if (!isCurrent()) { throw new Error('registration'); }
      if (!/^[A-Za-z0-9_+.\/=:-]{24,512}$/.test(token)) { throw new Error('token'); }
      return encryptedAddress(context, token);
    }, isCurrent);
  } catch (_err) {
    throw new Error('registration');
  }
}
