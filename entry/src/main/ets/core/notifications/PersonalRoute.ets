import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { pushService } from '@kit.PushKit';
import { NotificationRoute, serializeNotificationRoute } from './NotificationModels';

import { CoreServices } from '../CoreServices';

export const PERSONAL_SINCE: string = 'museCloud.boundSince.v1';
const PREFIX: string = 'musearkweb://conversation/v1/';
const AGE_LIMIT_SECONDS: number = 7 * 86400;
export const PERSONAL_PROFILE: string = 'museCloud.registeredProfile.v1';
export const PERSONAL_TARGET: string = '_personal_phone_';

function record(context: common.UIAbilityContext, state: string): void {
  // Only a fixed, non-sensitive diagnostic code. No URL, message, token or identifiers.
  try {
    const file = fs.openSync(context.cacheDir + '/muse-route.state',
      fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    try { fs.writeSync(file.fd, state); } finally { fs.closeSync(file); }
  } catch (err) {}
}

export function isPersonalTap(uri: string): boolean {
  return uri.startsWith(PREFIX);
}

export function conversationRoute(value: string, now: number): string {
  const chunks = value.split('|');
  if (chunks.length !== 3 || !/^\d{10}$/.test(chunks[0])) { return ''; }
  const delta = now - Number(chunks[0]);
  if (delta < -120 || delta > AGE_LIMIT_SECONDS) { return ''; }
  const main = chunks[1] === 'm';
  const sid = chunks[2];
  if (main ? sid !== '' : (chunks[1] !== 's' || sid === 'main' ||
    !/^[A-Za-z0-9_-][A-Za-z0-9._~-]{0,127}$/.test(sid))) { return ''; }
  const route: NotificationRoute = {
    profileId: PERSONAL_TARGET,
    sessionId: main ? 'main' : sid,
    mainConversation: main,
    url: main ? 'https://muse.ai/' : 'https://muse.ai/thread/' + encodeURIComponent(sid),
    notificationId: 0,
    action: 'open'
  };
  return serializeNotificationRoute(route);
}

async function decryptTap(uri: string): Promise<string> {
  try {
    const encoded = uri.substring(PREFIX.length);
    if (!/^[a-zA-Z0-9_-]{52,320}$/.test(encoded)) { return ''; }
    const canonical = encoded.replace(/-/g, '+').replace(/_/g, '/');
    const padded = canonical + '='.repeat((4 - canonical.length % 4) % 4);
    const bytes = new util.Base64Helper().decodeSync(padded);
    if (bytes.length < 41 || bytes.length > 200) { return ''; }
    const enc = util.TextEncoder.create();
    const token = await pushService.getToken();
    if (!/^[A-Za-z0-9_+.\/=:-]{24,512}$/.test(token)) { return ''; }
    const md = cryptoFramework.createMd('SHA256');
    await md.update({ data: enc.encodeInto('MuseCloud.Route.v1|' + token) });
    const key = await cryptoFramework.createSymKeyGenerator('AES256').convertKey(await md.digest());
    const params: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec',
      iv: { data: bytes.slice(0, 12) },
      aad: { data: enc.encodeInto('com.muse.arkweb/notification/v1') },
      authTag: { data: bytes.slice(bytes.length - 16) }
    };
    const cipher = cryptoFramework.createCipher('AES256|GCM');
    await cipher.init(cryptoFramework.CryptoMode.DECRYPT_MODE, key, params);
    const fragment = await cipher.update({ data: bytes.slice(12, bytes.length - 16) });
    await cipher.doFinal(null);
    return util.TextDecoder.create('utf-8').decodeToString(fragment.data);
  } catch (_err) {
    throw new Error('tap');
  }
}

export async function openPersonalTap(context: common.UIAbilityContext, uri: string,
  cold: boolean, isCurrent: () => boolean, queue: (route: string) => void): Promise<void> {
  try {
    const decoded = await decryptTap(uri);
    if (!isCurrent()) { return; }
    await CoreServices.init(context);
    if (!isCurrent()) { return; }
    const earliest = Number(CoreServices.prefs.getString(PERSONAL_SINCE, '0'));
    if (!CoreServices.prefs.getString(PERSONAL_PROFILE, '') || Number(decoded.split('|')[0]) < earliest) {
      record(context, 'invalid_or_expired');
      return;
    }
    const route = conversationRoute(decoded, Math.floor(Date.now()/1000));
    if (!route) {
      record(context, 'invalid_or_expired');
      return;
    }
    if (isCurrent()) { queue(route); }
    record(context, (cold ? 'cold_' : 'warm_') + (decoded.includes('|m|') ? 'main' : 'side'));
  } catch (err) {
    record(context, 'invalid_or_unavailable');
  }
}
