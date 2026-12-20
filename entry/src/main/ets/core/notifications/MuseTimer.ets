import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { connection, http } from '@kit.NetworkKit';
import mihomoNative from 'libmihomo.so';
import { WebEgressGate } from '../../proxy/core/WebEgressGate';
import { asset } from '@kit.AssetStoreKit';
import { pushService } from '@kit.PushKit';
import { notificationManager } from '@kit.NotificationKit';
import { cryptoFramework as crypto } from '@kit.CryptoArchitectureKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { CoreServices } from '../CoreServices';
import { PERSONAL_PROFILE, PERSONAL_SINCE } from './PersonalRoute';
import { DIRECT_PUSH_PENDING_KEY, DIRECT_PUSH_STATE_KEY, parseDirectPushState } from './DirectPushPolicy';
import { changeNotificationMode } from './NotificationModeLock';

// Native HTTP must enter the same barrier as ArkWeb, including intentional DIRECT.
// The ingress has no bypass list and native route invalidation closes live sockets.
function notificationProxy(): connection.HttpProxy {
  if (!WebEgressGate.isProtected() || !WebEgressGate.isOpen() || WebEgressGate.isWaitingForRoute()) {
    throw new Error('network-gate');
  }
  const port: number = mihomoNative.webEgressPort();
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    throw new Error('network-gate');
  }
  const proxy: connection.HttpProxy = { host: '127.0.0.1', port: port, exclusionList: [] };
  return proxy;
}

const HOST: string = 'functiongraph.ap-southeast-1.myhuaweicloud.com';
const SIGNED: string = 'content-type;host;x-sdk-date';
const ALG: string = 'SDK-HMAC-SHA256';
const RENEW_AFTER: number = 3 * 86400;
const STORE_KEY: string = 'muse.timer.v2.';
const CAP_FILE: string = '/muse-control.setup';
const LAST_CHECK: string = 'muse.timer.lastCheck.v2';
const CHAT_MODE: string = 'muse.timer.chatMode.v1';
const ENC = util.TextEncoder.create();
const B64 = new util.Base64Helper();

interface Grant {
  ak: string;
  sk: string;
  project: string;
  seat: string;
  secret: string;
  grant: string;
  expires?: number;
  revision?: string;
}
interface Deposit { grant: string; phone: string; }
interface Marker { version: string; chunks: number; hash: string; }
interface Command { operation: string; seat: string; at: string; revision: string; sealed: string; mac: string; }
export interface TimerReport {
  state: string;
  enabled: boolean;
  scheduled: boolean;
  configured: boolean;
  clean: boolean;
  revision: string;
  renewed: number;
  serverTime: number;
}

function hex(bytes: Uint8Array): string {
  let s = '';
  for (let i = 0; i < bytes.length; i++) { s += bytes[i].toString(16).padStart(2, '0'); }
  return s;
}

async function hash(s: string): Promise<Uint8Array> {
  try {
    const md = crypto.createMd('SHA256');
    if (s.length > 0) { await md.update({ data: ENC.encodeInto(s) }); }
    return (await md.digest()).data;
  } catch (_err) {
    throw new Error('hash');
  }
}

async function sha(s: string): Promise<string> { return hex(await hash(s)); }

async function mac(key: string, input: string): Promise<string> {
  try {
    const generated = await crypto.createSymKeyGenerator('HMAC').convertKey({ data: ENC.encodeInto(key) });
    const h = crypto.createMac('SHA256');
    await h.init(generated);
    await h.update({ data: ENC.encodeInto(input) });
    return hex((await h.doFinal()).data);
  } catch (_err) {
    throw new Error('signature');
  }
}

function base64url(bytes: Uint8Array): string {
  return B64.encodeToStringSync(bytes).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
}

function selector(name: string): asset.AssetMap {
  const map: asset.AssetMap = new Map();
  map.set(asset.Tag.ALIAS, ENC.encodeInto(STORE_KEY + name));
  return map;
}

async function savePart(name: string, value: string): Promise<void> {
  try {
    const record = selector(name);
    record.set(asset.Tag.SECRET, ENC.encodeInto(value));
    record.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_UNLOCKED);
    record.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
    await asset.add(record);
  } catch (_err) {
    throw new Error('vault');
  }
}

async function part(name: string): Promise<string> {
  try {
    const q = selector(name);
    q.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    const rows = await asset.query(q);
    if (rows.length !== 1) { throw new Error('vault'); }
    return util.TextDecoder.create('utf-8').decodeToString(rows[0].get(asset.Tag.SECRET) as Uint8Array);
  } catch (_err) {
    throw new Error('vault');
  }
}

function parseGrant(text: string): Grant {
  const g: Grant = JSON.parse(text) as Grant;
  if (!g || !/^[A-Za-z0-9]{16,32}$/.test(g.ak) || !/^[A-Za-z0-9_+\/=\-]{24,80}$/.test(g.sk) ||
    !/^[0-9a-f]{32}$/.test(g.project) || !/^[0-9a-f]{24}$/.test(g.seat) ||
    !/^[A-Za-z0-9_-]{43}$/.test(g.secret) || !/^z1\.[A-Za-z0-9_=-]{20,2200}$/.test(g.grant)) {
    throw new Error('grant');
  }
  return g;
}

async function readGrant(): Promise<Grant> {
  const meta: Marker = JSON.parse(await part('active')) as Marker;
  if (!/^[0-9a-f]{32}$/.test(meta.version) || !(meta.chunks >= 1 && meta.chunks <= 6)) {
    throw new Error('vault');
  }
  let joined: string = '';
  for (let i = 0; i < meta.chunks; i++) { joined += await part(meta.version + '.' + i.toString()); }
  if (await sha(joined) !== meta.hash) { throw new Error('vault'); }
  return parseGrant(joined);
}

async function storeGrant(raw: string): Promise<Grant> {
  parseGrant(raw);
  let old: Marker | undefined = undefined;
  try { old = JSON.parse(await part('active')) as Marker; } catch (e) {}
  const version = util.generateRandomUUID(true).replace(/-/g, '');
  const chunks = Math.ceil(raw.length / 640);
  if (chunks > 6) { throw new Error('length'); }
  for (let i = 0; i < chunks; i++) {
    const k = version + '.' + i.toString();
    const slice = raw.substring(i * 640, (i + 1) * 640);
    await savePart(k, slice);
    if (await part(k) !== slice) { throw new Error('vault'); }
  }
  const meta: Marker = { version: version, chunks: chunks, hash: await sha(raw) };
  await savePart('active', JSON.stringify(meta));
  const newGrant = await readGrant();
  if (old && /^[0-9a-f]{32}$/.test(old.version) && old.chunks <= 6) {
    for (let j = 0; j < old.chunks; j++) {
      try { await asset.remove(selector(old.version + '.' + j.toString())); } catch (e) {}
    }
  }
  return newGrant;
}

async function decodeSetup(packet: string): Promise<string> {
  try {
    if (!/^MC2\.[A-Za-z0-9_-]{170,5800}$/.test(packet)) { throw new Error('activation'); }
    const code = packet.slice(4).replace(/-/g, '+').replace(/_/g, '/');
    const blob = B64.decodeSync(code + '='.repeat((4-code.length%4)%4));
    const token = await pushService.getToken();
    if (!token || token.length < 24) { throw new Error('token'); }
    const sym = await crypto.createSymKeyGenerator('AES256').convertKey({
      data: await hash('MuseCloud.Enroll.v2|' + token)
    });
    const opts: crypto.GcmParamsSpec = { algName: 'GcmParamsSpec',
      iv: { data: blob.slice(0, 12) }, aad: { data: ENC.encodeInto('com.muse.arkweb/bootstrap/v2') },
      authTag: { data: blob.slice(blob.length - 16) } };
    const decoder = crypto.createCipher('AES256|GCM');
    await decoder.init(crypto.CryptoMode.DECRYPT_MODE, sym, opts);
    const plain = await decoder.update({ data: blob.slice(12, blob.length-16) });
    await decoder.doFinal(null);
    return util.TextDecoder.create('utf-8').decodeToString(plain.data);
  } catch (_err) {
    throw new Error('activation');
  }
}

async function ensureGrant(ctx: common.UIAbilityContext): Promise<Grant> {
  try {
    const file = ctx.cacheDir + CAP_FILE;
    if (fs.accessSync(file)) {
      remember(ctx,'setup');
      const raw = await decodeSetup(fs.readTextSync(file).trim());
      const g = await installGrant(raw);
      remember(ctx,'stored');
      try { fs.unlinkSync(file); } catch (e) {}
      return g;
    }
    return await readGrant();
  } catch (_err) {
    throw new Error('grant');
  }
}

async function makeDeposit(g: Grant): Promise<string> {
  try {
    const phone = await pushService.getToken();
    if (!/^[A-Za-z0-9_+.\/=:-]{24,512}$/.test(phone)) { throw new Error('token'); }
    const payload: Deposit = { grant:g.grant, phone:phone };
    const iv = crypto.createRandom().generateRandomSync(12).data;
    const sym = await crypto.createSymKeyGenerator('AES256').convertKey({
      data: await hash('MuseCloud.Profile.v1|' + g.secret)
    });
    const param: crypto.GcmParamsSpec = { algName: 'GcmParamsSpec',
      iv: { data: iv }, aad: { data: ENC.encodeInto('com.muse.arkweb/profile/v1') },
      authTag: { data: new Uint8Array(16) } };
    const cipher = crypto.createCipher('AES256|GCM');
    await cipher.init(crypto.CryptoMode.ENCRYPT_MODE,sym,param);
    const ciphertext = await cipher.update({data:ENC.encodeInto(JSON.stringify(payload))});
    const tag = await cipher.doFinal(null);
    const joined = new Uint8Array(12 + ciphertext.data.length + tag.data.length);
    joined.set(iv); joined.set(ciphertext.data,12); joined.set(tag.data,12+ciphertext.data.length);
    return base64url(joined);
  } catch (_err) {
    throw new Error('token');
  }
}

async function invoke(g: Grant, operation: string, revision: string = ''): Promise<TimerReport> {
  if (['status','enable','disable','renew'].indexOf(operation) < 0) { throw new Error('command'); }
  const sealed = (operation==='enable' || operation==='renew') ? await makeDeposit(g) : '';
  const at = Math.floor(Date.now()/1000).toString();
  const proof = await mac(g.secret,['MuseControl1',g.seat,operation,at,revision,await sha(sealed)].join('|'));
  const cmd: Command = { operation: operation,seat: g.seat,at: at,revision:revision,sealed:sealed,mac:proof };
  const data = JSON.stringify(cmd);
  const stamp = new Date().toISOString().slice(0,19).replace(/[:-]/g,'') + 'Z';
  const urn = 'urn:fss:ap-southeast-1:' + g.project + ':function:default:muse-cloud-api:latest';
  const path = '/v2/' + g.project + '/fgs/functions/' + encodeURIComponent(urn) + '/invocations';
  const canonical = ['POST',path+'/','','content-type:application/json','host:'+HOST,'x-sdk-date:'+stamp,
    '',SIGNED,await sha(data)].join('\n');
  const signature = await mac(g.sk,[ALG,stamp,await sha(canonical)].join('\n'));
  const headers: Record<string,string> = {
    'Content-Type':'application/json','X-Sdk-Date':stamp,
    'Authorization':ALG + ' Access=' + g.ak + ', SignedHeaders=' + SIGNED + ', Signature=' + signature
  };
  const proxy: connection.HttpProxy = notificationProxy();
  const generation: number = WebEgressGate.generation();
  const h = http.createHttp();
  try {
    const options: http.HttpRequestOptions = { method:http.RequestMethod.POST,header:headers,extraData:data,
      connectTimeout:6000,readTimeout:30000,usingCache:false,maxLimit:16384,maxRedirects:0,
      expectDataType:http.HttpDataType.STRING,usingProxy:proxy,reuseConnections:false };
    notificationProxy();
    const res = await h.request('https://' + HOST + path,options);
    notificationProxy();
    if (generation !== WebEgressGate.generation()) { throw new Error('network-gate'); }
    if (res.responseCode!==200 || typeof res.result!=='string') { throw new Error('http'); }
    const report = JSON.parse(res.result) as TimerReport;
    if (!report || report.state!=='confirmed' || typeof report.enabled!=='boolean' ||
      typeof report.scheduled!=='boolean' || typeof report.clean!=='boolean' ||
      !/^[0-9a-f]{24}$/.test(report.revision)) { throw new Error('unconfirmed'); }
    return report;
  } catch (err) {
    if ((err as Error).message === 'unconfirmed') { throw new Error('unconfirmed'); }
    throw new Error('http');
  } finally { h.destroy(); }
}

function remember(ctx: common.UIAbilityContext, stage: string): void {
  // Fixed diagnostic labels only. No event, credentials or error strings are persisted.
  if (!/^(setup|stored|saved|read|upload|enabled|clean|inactive|unconfirmed|status|renew|pending|http|error|vault|activation|token|grant|command|profile|permission|unbound|length|previous)$/.test(stage)) {
    stage = 'error';
  }
  try {
    const out = fs.openSync(ctx.cacheDir + '/muse-timer.state',
      fs.OpenMode.CREATE | fs.OpenMode.TRUNC | fs.OpenMode.WRITE_ONLY);
    try { fs.writeSync(out.fd, stage); } finally { fs.closeSync(out); }
  } catch (e) {}
}

let serial: Promise<void> = Promise.resolve();
function single<T>(work: () => Promise<T>): Promise<T> {
  const pending = serial.then(work);
  serial = pending.then(():void=>{},():void=>{});
  return pending;
}

async function installGrant(raw: string): Promise<Grant> {
  const next = parseGrant(raw);
  let active: Grant | undefined = undefined;
  try { active = await readGrant(); } catch (e) {
    if (await hasRegistration()) { throw new Error('vault'); }
  }
  if (active && (active.seat !== next.seat || active.grant !== next.grant)) {
    const before = await invoke(active, 'status');
    if (!before.clean || before.scheduled) { throw new Error('previous'); }
  }
  await invoke(next, 'status');
  return await storeGrant(raw);
}

async function hasRegistration(): Promise<boolean> {
  try { await part('active'); return true; } catch (e) { return false; }
}

export function bindInvitation(ctx: common.UIAbilityContext, code: string, profile: string): Promise<TimerReport> {
  return single(async (): Promise<TimerReport> => {
    if (!profile || !CoreServices.isInitialized) { throw new Error('profile'); }
    const prior = boundProfile();
    if (prior && prior !== profile) { throw new Error('profile'); }
    const raw = await decodeSetup(code.trim());
    const pending = parseGrant(raw);
    const state = await invoke(pending, 'status');
    if (!state.clean || state.scheduled || pending.revision !== state.revision ||
      typeof pending.expires !== 'number' || pending.expires <= state.serverTime ||
      pending.expires > state.serverTime + 86400) { throw new Error('activation'); }
    const g = await installGrant(raw);
    await CoreServices.prefs.putStringDurable(PERSONAL_SINCE, (state.serverTime + 1).toString());
    await CoreServices.prefs.putStringDurable(PERSONAL_PROFILE,profile);
    return await recordMode(profile, await invoke(g,'status'));
  });
}

export function boundProfile(): string {
  return CoreServices.isInitialized ? CoreServices.prefs.getString(PERSONAL_PROFILE, '') : '';
}

// Older installations already have cloud delivery active. Switch back to local
// only once this profile has a confirmed, stopped timer. Other profiles stay local.
export function cloudOwnsChat(profile: string): boolean {
  if (!profile || profile !== boundProfile()) { return false; }
  return CoreServices.prefs.getString(CHAT_MODE, '') !== 'local:' + profile;
}

async function recordMode(profile: string, report: TimerReport): Promise<TimerReport> {
  requireOwner(profile);
  if (report.state !== 'confirmed') { throw new Error('unconfirmed'); }
  const mode = (report.scheduled ? 'cloud:' : 'local:') + profile;
  if (CoreServices.prefs.getString(CHAT_MODE, '') !== mode) {
    await CoreServices.prefs.putStringDurable(CHAT_MODE, mode);
  }
  return report;
}

function requireOwner(profile: string): void {
  if (!profile || !CoreServices.isInitialized || profile !== boundProfile()) { throw new Error('profile'); }
}

export function forgetBinding(ctx: common.UIAbilityContext, profile: string): Promise<void> {
  return single(async (): Promise<void> => {
    requireOwner(profile);
    const current = await invoke(await readGrant(), 'status');
    if (!current.clean || current.scheduled) { throw new Error('previous'); }
    const meta: Marker = JSON.parse(await part('active')) as Marker;
    if (!/^[0-9a-f]{32}$/.test(meta.version) || !(meta.chunks >= 1 && meta.chunks <= 6)) {
      throw new Error('vault');
    }
    const file = ctx.cacheDir + CAP_FILE;
    if (fs.accessSync(file)) { fs.unlinkSync(file); }
    await CoreServices.prefs.putStringDurable(PERSONAL_SINCE, (current.serverTime + 1).toString());
    await asset.remove(selector('active'));
    for (let i = 0; i < meta.chunks; i++) {
      try { await asset.remove(selector(meta.version + '.' + i.toString())); } catch (ignored) {}
    }
    await CoreServices.prefs.putStringDurable(PERSONAL_PROFILE, '');
    await CoreServices.prefs.putStringDurable(CHAT_MODE, '');
    await CoreServices.prefs.putStringDurable(LAST_CHECK, '0');
    remember(ctx, 'unbound');
  });
}

export function readTimer(ctx: common.UIAbilityContext, profile: string): Promise<TimerReport> {
  return single(async (): Promise<TimerReport> => {
    if (!boundProfile()) { throw new Error('unbound'); }
    requireOwner(profile);
    if (!fs.accessSync(ctx.cacheDir + CAP_FILE) && !await hasRegistration()) { throw new Error('unbound'); }
    return await recordMode(profile, await invoke(await ensureGrant(ctx),'status'));
  });
}

export function changeTimer(ctx: common.UIAbilityContext, enabled: boolean, profile: string): Promise<TimerReport> {
  return single((): Promise<TimerReport> => changeNotificationMode(async (): Promise<TimerReport> => {
    requireOwner(profile);
    if (enabled && (CoreServices.prefs.getString(DIRECT_PUSH_PENDING_KEY, '').length > 0 ||
      parseDirectPushState(CoreServices.prefs.getString(DIRECT_PUSH_STATE_KEY, '')).profileId === profile)) {
      throw new Error('direct-push-active');
    }
    const g = await ensureGrant(ctx);
    if (enabled) {
      if (!await notificationManager.isNotificationEnabled()) {
        await notificationManager.requestEnableNotification(ctx);
        if (!await notificationManager.isNotificationEnabled()) { throw new Error('permission'); }
      }
    }
    const current = await invoke(g,'status');
    if (enabled ? current.enabled : current.clean) { return await recordMode(profile, current); }
    const next = await invoke(g,enabled?'enable':'disable',current.revision);
    await recordMode(profile, next);
    if (enabled ? !next.enabled : !next.clean || next.scheduled) { throw new Error('pending'); }
    return next;
  }));
}

export function refreshEnabled(ctx: common.UIAbilityContext, tokenChanged: boolean = false): Promise<void> {
  return single((): Promise<void> => changeNotificationMode(async (): Promise<void> => {
    if (!CoreServices.isInitialized || !boundProfile()) { return; }
    if (CoreServices.prefs.getString(DIRECT_PUSH_PENDING_KEY, '').length > 0 ||
      parseDirectPushState(CoreServices.prefs.getString(DIRECT_PUSH_STATE_KEY, '')).profileId === boundProfile()) {
      return;
    }
    const last = Number(CoreServices.prefs.getString(LAST_CHECK,'0'));
    const now = Math.floor(Date.now()/1000);
    if (!tokenChanged && now >= last && now-last < 6*3600 && !fs.accessSync(ctx.cacheDir+CAP_FILE) &&
      CoreServices.prefs.getString(CHAT_MODE, '').length > 0) { return; }
    let stage = 'read';
    try {
      const g = await ensureGrant(ctx);
      stage = 'status';
      const r = await recordMode(boundProfile(), await invoke(g,'status'));
      if (r.enabled && (tokenChanged || r.serverTime - r.renewed >= RENEW_AFTER)) {
        stage = 'renew';
        const result = await invoke(g,'renew',r.revision);
        if (!result.enabled) { throw new Error('pending'); }
        await recordMode(boundProfile(), result);
        remember(ctx, result.enabled ? 'enabled' : (result.clean ? 'clean' : 'inactive'));
      } else {
        remember(ctx,r.enabled ? 'enabled' : (r.clean ? 'clean' : 'inactive'));
      }
      await CoreServices.prefs.putString(LAST_CHECK,now.toString());
    } catch (e) {
      const reason = (e as Error).message;
      remember(ctx, /^(unconfirmed|pending|http|vault|activation|token|grant|command|length|previous)$/.test(reason) ? reason : stage);
    }
  }));
}
