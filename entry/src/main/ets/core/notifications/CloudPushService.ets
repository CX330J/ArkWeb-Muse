import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { connection, http } from '@kit.NetworkKit';
import mihomoNative from 'libmihomo.so';
import { WebEgressGate } from '../../proxy/core/WebEgressGate';
import { notificationManager } from '@kit.NotificationKit';
import { pushCommon, pushService } from '@kit.PushKit';
import { CoreServices } from '../CoreServices';
import { CLOUD_SERVICES_ENABLED } from '../constants/AppConfig';
import { sanitizeNotificationTargetUrl } from './NotificationModels';
import { NotifyPresencePatch, NotifyPresenceState } from './NotifyPresencePolicy';
import { readDevicePushToken } from './PushTokenStore';
import { PushConversationRoute, PushHandledReply, PushLocalClaimUpdate, PushPresenceUpdate,
  PUSH_LOCAL_CLAIM_TTL_SECONDS, PUSH_PRESENCE_TTL_SECONDS,
  pushConversationRoute } from './PushPresenceModels';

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

const INSTALLATION_KEY: string = 'cloud_push_installation';
const NOTIFY_INSTALLATION_KEY: string = 'cloud_push_notify_installation';
const SYSTEM_BINDING_KEY: string = 'cloud_push_system_binding';
const NOTIFY_INSTALL_CREDENTIAL_KEY: string = 'cloud_push_notify_install_credential';
/** Locally bound account for the single device-scoped notify pairing. */
export const NOTIFY_PAIRED_PROFILE_KEY: string = 'cloud_push_notify_profile_id';
const ID_PATTERN: RegExp = /^[0-9a-f]{32}$/;
const PAIRED_PROFILE_PATTERN: RegExp = /^[A-Za-z0-9_-]{1,128}$/;
const CODE_PATTERN: RegExp = /^[A-Za-z0-9_-]{32}$/;
const CREDENTIAL_PATTERN: RegExp = /^[A-Za-z0-9_-]{43}$/;
const INSTALL_CREDENTIAL_PATTERN: RegExp = /^[0-9a-f]{64}$/;
const NOTIFY_CODE_PATTERN: RegExp = /^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$/;
const ENDPOINT_PATTERN: RegExp = /^https:\/\/[a-z0-9][a-z0-9.-]+\.[a-z0-9]+(?::[0-9]{1,5})?(?:\/[A-Za-z0-9_-]+)*$/;
const MAX_PENDING_RECEIPTS: number = 64;
const LOCAL_CLAIM_MINIMUM_WINDOW_MS: number = 5000;
const PRESENCE_RELEASE_WAIT_MS: number = 250;
const NOTIFY_STATUS_CACHE_MS: number = 5000;
const NOTIFY_FORCE_SYNC_WINDOW_MS: number = 60000;
const NOTIFY_FULL_SYNC_WINDOW_MS: number = 21600000;
const SAFE_ERROR_CODE_PATTERN: RegExp = /^[a-z0-9_:-]{1,64}$/;

interface CloudPushConfig {
  endpoint?: string;
  authorizationUrl?: string;
  consoleTrial?: boolean;
}

interface CloudPushStoredBinding {
  credential: string;
  pushProfileId: string;
  preview: boolean;
  state: string;
  scope: string;
  replyEnabled: boolean;
}

interface CloudPushGatewayReply {
  credential?: string;
  pushProfileId?: string;
  state?: string;
  scope?: string;
  replyEnabled?: boolean;
  test?: boolean;
  url?: string;
  sessionId?: string;
  localAllowed?: boolean;
  leaseExpiresAt?: number;
  leaseRemainingSeconds?: number;
  code?: string;
  expiresAt?: number;
  registered?: boolean;
  paired?: boolean;
  error?: string;
  enabled?: boolean;
  showBody?: boolean;
  lastNotificationAt?: number;
  tokenValid?: boolean;
  lastFailureCode?: string;
}

interface CloudPushClaim {
  code: string;
  installationId: string;
}

interface CloudPushBindingUpdate {
  enabled: boolean;
  token: string;
  previewEnabled: boolean;
}

export interface CloudPushView {
  supported: boolean;
  configured: boolean;
  authorizationUrl: string;
  consoleTrial: boolean;
  registered: boolean;
  state: string;
  scope: string;
  preview: boolean;
  replyEnabled: boolean;
  notifyRegistered: boolean;
  notifyPaired: boolean;
  /** Account profile bound to this device's notify pairing ('' when unbound). */
  notifyPairedProfileId: string;
  notifyEnabled: boolean;
  notifyShowBody: boolean;
  lastNotificationAt: number;
}

export interface CloudNotifyPairing {
  code: string;
  expiresAt: number;
  prompt: string;
}

export interface CloudNotifyStatus {
  registered: boolean;
  paired: boolean;
  enabled: boolean;
  showBody: boolean;
  lastNotificationAt: number;
  /** True only when a real gateway response supplied these fields. */
  confirmed?: boolean;
  /** Locally bound account profile for this notifier ('' when unbound). */
  pairedProfileId?: string;
}

/** Accepts only a bounded, non-incognito profile id for the notify binding. */
export function validNotifyPairedProfileId(value: string): string {
  const trimmed: string = typeof value === 'string' ? value.trim() : '';
  if (trimmed.length === 0 || trimmed.startsWith('incognito-') ||
    !PAIRED_PROFILE_PATTERN.test(trimmed)) {
    return '';
  }
  return trimmed;
}

export interface OpenCloudPushLink {
  profileId: string;
  sessionId: string;
  url: string;
  test: boolean;
}

class CloudPushHttpError extends Error {
  status: number;
  code: string;

  constructor(status: number, code: string = '') {
    super('后台推送服务请求失败');
    this.status = status;
    this.code = code;
  }
}

class PendingPushReceipt {
  profileId: string;
  handled: PushHandledReply;

  constructor(profileId: string, handled: PushHandledReply) {
    this.profileId = profileId;
    this.handled = handled;
  }
}

export function getCloudPushDeliveryId(uri: string): string {
  if (!CLOUD_SERVICES_ENABLED) { return ''; }
  const match: RegExpMatchArray | null = uri.match(/^musearkweb:\/\/push\/([0-9a-f]{32})$/);
  return match === null ? '' : match[1];
}

export function cloudPushSupported(): boolean {
  return CLOUD_SERVICES_ENABLED && canIUse('SystemCapability.Push.PushService');
}

export function emptyCloudPushView(): CloudPushView {
  const view: CloudPushView = {
    supported: false, configured: false, authorizationUrl: '', consoleTrial: false,
    registered: false, state: 'off', scope: '', preview: false, replyEnabled: false,
    notifyRegistered: false, notifyPaired: false, notifyPairedProfileId: '',
    notifyEnabled: true, notifyShowBody: true, lastNotificationAt: 0
  };
  return view;
}

export class CloudPushService {
  private endpoint: string = '';
  private authorizationUrl: string = '';
  private consoleTrial: boolean = false;
  private installedProfile: string = '';
  private systemProfileId: string = '';
  private pending: Promise<void> = Promise.resolve();
  private refreshQueued: boolean = false;
  private pendingRefreshToken: boolean = false;
  private pendingProfileId: string = '';
  private installationIdFlight: Promise<string> | null = null;
  private notifyInstallationIdFlight: Promise<string> | null = null;
  private presenceProfile: string = '';
  private presenceLeaseId: string = '';
  private readonly pendingPresenceReleases: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  private readonly processLeaseId: string = util.generateRandomUUID(true).replace(/-/g, '');
  private receiverReady: boolean = false;
  private notifyPresenceState: NotifyPresenceState | null = null;
  private receipts: Array<PendingPushReceipt> = [];
  private lastTrackedRoute: string = '';
  private lastNotifyToken: string = '';
  private lastNotifySyncAt: number = 0;
  private notifyRegisterFlight: Promise<void> | null = null;
  private notifyForcePending: boolean = false;
  private notifyStatusFlight: Promise<CloudNotifyStatus> | null = null;
  private notifyStateGeneration: number = 0;
  private notifyStatusCache: CloudNotifyStatus | null = null;
  private notifyStatusCachedAt: number = 0;

  configure(context: common.UIAbilityContext): void {
    if (!CLOUD_SERVICES_ENABLED) { return; }
    this.installedProfile = CoreServices.prefs.getString(SYSTEM_BINDING_KEY, '');
    try {
      const bytes: Uint8Array = context.resourceManager.getRawFileContentSync('remote_push.json');
      const config: CloudPushConfig = JSON.parse(util.TextDecoder.create('utf-8').decodeToString(bytes));
      if (typeof config.endpoint === 'string' && ENDPOINT_PATTERN.test(config.endpoint)) {
        this.endpoint = config.endpoint;
        if (typeof config.authorizationUrl === 'string' &&
          config.authorizationUrl.startsWith(this.endpoint + '/')) {
          this.authorizationUrl = config.authorizationUrl;
        }
      }
      this.consoleTrial = config.consoleTrial === true;
    } catch (err) {
      CoreServices.logger.warn('CloudPush', 'remote push configuration unavailable');
    }
  }

  isConfigured(): boolean {
    return CLOUD_SERVICES_ENABLED && this.endpoint.length > 0 && cloudPushSupported();
  }

  /** Cheap preference markers let cold launch skip an unpaired service entirely. */
  hasSavedBinding(profileId: string): boolean {
    return profileId.length > 0 && CoreServices.prefs.getString(this.key(profileId), '').length > 0;
  }

  hasSavedSystemBinding(): boolean {
    return CoreServices.prefs.getString(SYSTEM_BINDING_KEY, '').length > 0 || this.hasSavedNotifyCredential();
  }

  hasSavedNotifyCredential(): boolean {
    return CoreServices.prefs.getString(NOTIFY_INSTALL_CREDENTIAL_KEY, '').length > 0;
  }

  private serialize<T>(operation: () => Promise<T>): Promise<T> {
    const result: Promise<T> = this.pending.then(operation);
    this.pending = result.then((): void => {}, (): void => {});
    return result;
  }

  async view(profileId: string): Promise<CloudPushView> {
    const result: CloudPushView = emptyCloudPushView();
    if (!CLOUD_SERVICES_ENABLED) { return result; }
    result.supported = cloudPushSupported();
    result.configured = this.isConfigured();
    result.authorizationUrl = this.authorizationUrl;
    result.consoleTrial = this.consoleTrial;
    result.notifyEnabled = true;
    result.notifyShowBody = true;
    if (!result.supported || profileId.length === 0) {
      return result;
    }
    const boundProfileId: string = this.getNotifyPairedProfileId();
    result.notifyPairedProfileId = boundProfileId;
    result.notifyPaired = boundProfileId.length > 0 && boundProfileId === profileId &&
      this.notifyStatusCache !== null && this.notifyStatusCache.paired === true;
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding !== null) {
      result.registered = true;
      result.preview = binding.preview;
      result.state = binding.state;
      result.scope = binding.scope;
      result.replyEnabled = binding.replyEnabled;
    }
    return result;
  }

  /** Persisted account bound to this device's notify pairing ('' when invalid/unbound). */
  getNotifyPairedProfileId(): string {
    const stored: string = validNotifyPairedProfileId(
      CoreServices.prefs.getString(NOTIFY_PAIRED_PROFILE_KEY, ''));
    if (stored.length === 0) { return ''; }
    if (this.notifyStatusCache !== null && this.notifyStatusCache.paired !== true) {
      return '';
    }
    return stored;
  }

  /**
   * Reconcile the stored account with an authoritative notify status:
   *  - paired: adopt the caller's account once when an older install has no
   *    local binding yet;
   *  - confirmed unpaired: drop the stale binding;
   *  - unknown/offline status: keep whatever was already stored.
   */
  private async reconcileNotifyPairedProfile(profileId: string,
    status: CloudNotifyStatus): Promise<string> {
    const stored: string = validNotifyPairedProfileId(
      CoreServices.prefs.getString(NOTIFY_PAIRED_PROFILE_KEY, ''));
    if (status.paired === true) {
      if (stored.length > 0) { return stored; }
      const candidate: string = validNotifyPairedProfileId(profileId);
      if (candidate.length > 0) {
        await CoreServices.prefs.putStringDurable(NOTIFY_PAIRED_PROFILE_KEY, candidate);
        return candidate;
      }
      return '';
    }
    if (status.confirmed === true) {
      if (stored.length > 0) {
        await CoreServices.prefs.putStringDurable(NOTIFY_PAIRED_PROFILE_KEY, '');
      }
      return '';
    }
    return stored;
  }

  private async clearNotifyPairedProfile(): Promise<void> {
    const stored: string = CoreServices.prefs.getString(NOTIFY_PAIRED_PROFILE_KEY, '');
    if (stored.length > 0) {
      await CoreServices.prefs.putStringDurable(NOTIFY_PAIRED_PROFILE_KEY, '');
    }
  }

  async refreshStatus(profileId: string): Promise<CloudPushView> {
    if (!this.isConfigured()) { return this.view(profileId); }
    await this.serialize(async (): Promise<void> => {
      const binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null || binding.state === 'off') { return; }
      try {
        const status: CloudPushGatewayReply = await this.request('/v1/push-bindings/' + await this.installationId(),
          http.RequestMethod.GET, binding.credential);
        this.applyStatus(binding, status);
      } catch (err) {
        CoreServices.logger.warn('CloudPush', 'push binding status refresh deferred');
      }
      await this.write(profileId, binding);
    });
    return this.view(profileId);
  }

  async refreshNotifyStatus(profileId: string = ''): Promise<CloudNotifyStatus> {
    const local: CloudNotifyStatus = {
      registered: false, paired: false,
      enabled: true,
      showBody: true,
      lastNotificationAt: 0,
      confirmed: false,
      pairedProfileId: ''
    };
    if (!this.isConfigured()) {
      local.pairedProfileId = this.getNotifyPairedProfileId();
      return local;
    }
    if (this.notifyStatusCache !== null &&
      Date.now() - this.notifyStatusCachedAt < NOTIFY_STATUS_CACHE_MS) {
      const cached: CloudNotifyStatus = this.copyNotifyStatus(this.notifyStatusCache);
      cached.pairedProfileId = await this.reconcileNotifyPairedProfile(profileId, cached);
      return cached;
    }
    const active: Promise<CloudNotifyStatus> | null = this.notifyStatusFlight;
    if (active !== null) {
      const shared: CloudNotifyStatus = this.copyNotifyStatus(await active);
      shared.pairedProfileId = await this.reconcileNotifyPairedProfile(profileId, shared);
      return shared;
    }
    const operation: Promise<CloudNotifyStatus> = this.readNotifyStatus(local);
    this.notifyStatusFlight = operation;
    try {
      const status: CloudNotifyStatus = await operation;
      status.pairedProfileId = await this.reconcileNotifyPairedProfile(profileId, status);
      return status;
    } finally {
      if (this.notifyStatusFlight === operation) { this.notifyStatusFlight = null; }
    }
  }

  private async readNotifyStatus(local: CloudNotifyStatus): Promise<CloudNotifyStatus> {
    if (this.notifyStatusCache !== null &&
      Date.now() - this.notifyStatusCachedAt < NOTIFY_STATUS_CACHE_MS) {
      return this.copyNotifyStatus(this.notifyStatusCache);
    }
    const credential: string = await this.notifyInstallCredential(false);
    if (credential.length === 0) { return local; }
    const generation: number = this.notifyStateGeneration;
    try {
      const status: CloudPushGatewayReply = await this.request(
        '/v1/notify-devices/' + await this.notifyInstallationId(), http.RequestMethod.GET, credential);
      if (generation !== this.notifyStateGeneration) {
        return this.notifyStatusCache === null ? local : this.copyNotifyStatus(this.notifyStatusCache);
      }
      local.registered = status.registered === true;
      local.paired = status.paired === true;
      local.enabled = true;
      local.showBody = true;
      local.lastNotificationAt = status.lastNotificationAt ?? 0;
      local.confirmed = true;
      if (status.tokenValid === false || status.lastFailureCode === '80300007') {
        local.registered = false;
        local.paired = false;
        this.resetNotifyTokenState();
        try {
          await this.syncNotifyDevice(true);
        } catch (recoveryError) {
          CoreServices.logger.warn('CloudPush', 'invalid notify token recovery deferred');
        }
        if (this.notifyStatusCache !== null) {
          return this.copyNotifyStatus(this.notifyStatusCache);
        }
      }
      this.cacheNotifyStatus(local, true);
    } catch (err) {
      if (generation !== this.notifyStateGeneration) {
        return this.notifyStatusCache === null ? local : this.copyNotifyStatus(this.notifyStatusCache);
      }
      if (this.notifyRegisterFlight !== null) {
        return this.notifyStatusCache === null ? local : this.copyNotifyStatus(this.notifyStatusCache);
      }
      if (err instanceof CloudPushHttpError &&
        (err.status === 410 || err.code === 'device_token_invalid')) {
        local.registered = false;
        local.paired = false;
        this.resetNotifyTokenState();
        try {
          await this.syncNotifyDevice(true);
        } catch (recoveryError) {
          CoreServices.logger.warn('CloudPush', 'invalid notify token recovery deferred');
        }
        if (this.notifyStatusCache !== null) {
          return this.copyNotifyStatus(this.notifyStatusCache);
        }
      } else if (err instanceof CloudPushHttpError && (err.status === 401 || err.status === 404)) {
        try {
          await this.resetNotifyRegistrationState(true);
          await this.notifyInstallCredential(true);
        } catch (resetError) {
          CoreServices.logger.warn('CloudPush', 'notify registration reset deferred');
        }
      } else if (this.notifyStatusCache !== null) {
        return this.copyNotifyStatus(this.notifyStatusCache);
      }
    }
    return local;
  }

  async syncNotifyDevice(force: boolean = false): Promise<void> {
    if (!this.isConfigured()) { return; }
    const active: Promise<void> | null = this.notifyRegisterFlight;
    if (active !== null) {
      if (force) { this.notifyForcePending = true; }
      let activeError: Error | null = null;
      try {
        await active;
      } catch (err) {
        activeError = err instanceof Error ? err : new Error('通知设备注册失败');
      }
      if (force && this.notifyForcePending) {
        this.notifyForcePending = false;
        await this.syncNotifyDevice(true);
        return;
      }
      const followUp: Promise<void> | null = this.notifyRegisterFlight;
      if (force && followUp !== null && followUp !== active) {
        await followUp;
        return;
      }
      if (activeError !== null) { throw activeError; }
      return;
    }
    const operation: Promise<void> = this.serialize((): Promise<void> =>
      this.registerNotifyDeviceIfNeeded(force));
    this.notifyRegisterFlight = operation;
    try {
      await operation;
    } finally {
      if (this.notifyRegisterFlight === operation) { this.notifyRegisterFlight = null; }
    }
  }

  /**
   * Publish the device-scoped foreground / local-receiver lease for cloud
   * notify. Best effort: failures mark the policy unsynced for the next call
   * and never reject into the UI lifecycle.
   */
  async syncNotifyPresence(foreground: boolean, localReady: boolean,
    force: boolean = false): Promise<void> {
    if (!this.isConfigured()) { return; }
    try {
      await this.serialize(async (): Promise<void> => {
        const credential: string = await this.notifyInstallCredential(false);
        if (credential.length === 0) { return; }
        if (this.notifyPresenceState === null) {
          this.notifyPresenceState = new NotifyPresenceState();
        }
        const state: NotifyPresenceState = this.notifyPresenceState;
        if (force) { state.markUnsynced(); }
        const patch: NotifyPresencePatch | null = state.next(foreground, localReady);
        if (patch === null) { return; }
        try {
          await this.request('/v1/notify-devices/' + await this.notifyInstallationId(),
            http.RequestMethod.PATCH, credential, JSON.stringify(patch));
        } catch (err) {
          state.markUnsynced();
          CoreServices.logger.warn('CloudPush', 'notify presence sync deferred');
        }
      });
    } catch (err) {
      if (this.notifyPresenceState !== null) {
        this.notifyPresenceState.markUnsynced();
      }
      CoreServices.logger.warn('CloudPush', 'notify presence sync deferred');
    }
  }

  async createNotifyPairing(context: common.UIAbilityContext,
    profileId: string = ''): Promise<CloudNotifyPairing> {
    if (!this.isConfigured()) { throw new Error('后台推送暂不可用'); }
    await this.requirePermission(context);
    const credential: string = await this.notifyInstallCredential(true);
    const token: string = await this.currentNotifyToken();
    const pairing: CloudPushGatewayReply = await this.requestNotifyPairing(credential, token);
    const code: string = pairing.code ?? '';
    const expiresAt: number = pairing.expiresAt ?? 0;
    if (!NOTIFY_CODE_PATTERN.test(code) || !Number.isFinite(expiresAt) || expiresAt <= Date.now() / 1000) {
      throw new Error('连接码返回格式无效');
    }
    const boundProfileId: string = validNotifyPairedProfileId(profileId);
    if (boundProfileId.length > 0) {
      const stored: string = validNotifyPairedProfileId(
        CoreServices.prefs.getString(NOTIFY_PAIRED_PROFILE_KEY, ''));
      if (stored !== boundProfileId) {
        await CoreServices.prefs.putStringDurable(NOTIFY_PAIRED_PROFILE_KEY, boundProfileId);
      }
    }
    const prompt: string = this.buildNotifyPrompt(code);
    return { code: code, expiresAt: expiresAt, prompt: prompt };
  }

  async revokeNotifyDeviceKey(): Promise<void> {
    if (!this.isConfigured()) { throw new Error('后台推送暂不可用'); }
    await this.serialize(async (): Promise<void> => {
      const credential: string = await this.notifyInstallCredential(false);
      if (credential.length === 0) {
        await this.clearNotifyPairedProfile();
        return;
      }
      await this.request('/v1/device-keys/current', http.RequestMethod.DELETE, credential);
      this.notifyStatusCache = null;
      this.notifyStatusCachedAt = 0;
      if (this.notifyPresenceState !== null) {
        this.notifyPresenceState.reset();
      }
      await this.clearNotifyPairedProfile();
    });
  }

  private async notifyInstallCredential(create: boolean): Promise<string> {
    const stored: string = CoreServices.prefs.getString(NOTIFY_INSTALL_CREDENTIAL_KEY, '');
    if (stored.length > 0) {
      let validCredential: string = '';
      try {
        validCredential = await CoreServices.vault.decryptString(stored);
      } catch (err) {
        validCredential = '';
      }
      if (INSTALL_CREDENTIAL_PATTERN.test(validCredential)) { return validCredential; }
      await this.resetNotifyRegistrationState(true);
    } else if (!create) {
      return '';
    }
    const credential: string = util.generateRandomUUID(true).replace(/-/g, '') +
      util.generateRandomUUID(true).replace(/-/g, '');
    const encrypted: string = await CoreServices.vault.encryptString(credential);
    await CoreServices.prefs.putStringDurable(NOTIFY_INSTALL_CREDENTIAL_KEY, encrypted);
    return credential;
  }

  private async registerNotifyDeviceIfNeeded(force: boolean): Promise<void> {
    const credential: string = await this.notifyInstallCredential(true);
    if (!await notificationManager.isNotificationEnabled()) { return; }
    const token: string = await this.currentNotifyToken();
    const elapsed: number = Date.now() - this.lastNotifySyncAt;
    const withinFullSyncWindow: boolean = token === this.lastNotifyToken && elapsed < NOTIFY_FULL_SYNC_WINDOW_MS;
    const withinForceSyncWindow: boolean = token === this.lastNotifyToken && elapsed < NOTIFY_FORCE_SYNC_WINDOW_MS;
    if (withinFullSyncWindow && (!force || withinForceSyncWindow)) {
      return;
    }
    try {
      await this.registerNotifyDevice(credential, token);
    } catch (err) {
      if (!(err instanceof CloudPushHttpError) || err.status !== 401) {
        if (err instanceof Error) { throw err; }
        throw new Error('通知设备注册失败');
      }
      await this.resetNotifyRegistrationState(true);
      const rotatedCredential: string = await this.notifyInstallCredential(true);
      await this.registerNotifyDevice(rotatedCredential, token);
    }
  }

  private async currentNotifyToken(): Promise<string> {
    try {
      const liveToken: string = await pushService.getToken();
      if (liveToken.length > 0) { return liveToken; }
    } catch (err) {
    }
    try {
      const storedToken: string = await readDevicePushToken();
      if (storedToken.length > 0) { return storedToken; }
    } catch (err) {
    }
    throw new Error('华为推送令牌获取失败');
  }

  private async requestNotifyPairing(credential: string, token: string): Promise<CloudPushGatewayReply> {
    const body: string = JSON.stringify({ pushToken: token });
    try {
      return await this.request('/v1/pairings', http.RequestMethod.POST, credential, body);
    } catch (err) {
      if (!(err instanceof CloudPushHttpError) || err.status !== 401) {
        if (err instanceof Error) { throw err; }
        throw new Error('连接码请求失败');
      }
    }

    let activeCredential: string = credential;
    try {
      await this.registerNotifyDevice(activeCredential, token);
    } catch (err) {
      if (!(err instanceof CloudPushHttpError) || err.status !== 401) {
        if (err instanceof Error) { throw err; }
        throw new Error('通知设备注册失败');
      }
      await this.resetNotifyRegistrationState(true);
      activeCredential = await this.notifyInstallCredential(true);
      await this.registerNotifyDevice(activeCredential, token);
    }
    return await this.request('/v1/pairings', http.RequestMethod.POST, activeCredential, body);
  }

  private async registerNotifyDevice(credential: string, token: string): Promise<void> {
    const installation: string = await this.notifyInstallationId();
    const status: CloudPushGatewayReply = await this.request('/v1/notify-devices/' + installation,
      http.RequestMethod.PUT, credential,
      JSON.stringify({ pushToken: token, enabled: true, showBody: true }));
    this.lastNotifyToken = token;
    this.lastNotifySyncAt = Date.now();
    this.notifyStateGeneration++;
    this.cacheNotifyStatus({
      registered: status.registered === true,
      paired: status.paired === true,
      enabled: true,
      showBody: true,
      lastNotificationAt: status.lastNotificationAt ?? 0
    });
  }

  private cacheNotifyStatus(status: CloudNotifyStatus, confirmed: boolean = false): void {
    const cached: CloudNotifyStatus = this.copyNotifyStatus(status);
    cached.confirmed = confirmed;
    this.notifyStatusCache = cached;
    this.notifyStatusCachedAt = Date.now();
  }

  private async resetNotifyRegistrationState(rotateInstallation: boolean): Promise<void> {
    this.notifyStateGeneration++;
    this.lastNotifyToken = '';
    this.lastNotifySyncAt = 0;
    this.notifyStatusCache = null;
    this.notifyStatusCachedAt = 0;
    await CoreServices.prefs.putStringDurable(NOTIFY_INSTALL_CREDENTIAL_KEY, '');
    if (rotateInstallation) {
      const replacement: string = util.generateRandomUUID(true).replace(/-/g, '');
      await CoreServices.prefs.putStringDurable(NOTIFY_INSTALLATION_KEY, replacement);
    }
  }

  private resetNotifyTokenState(): void {
    this.notifyStateGeneration++;
    this.lastNotifyToken = '';
    this.lastNotifySyncAt = 0;
    this.notifyStatusCache = null;
    this.notifyStatusCachedAt = 0;
  }

  private copyNotifyStatus(status: CloudNotifyStatus): CloudNotifyStatus {
    return {
      registered: status.registered,
      paired: status.paired,
      enabled: status.enabled,
      showBody: status.showBody,
      lastNotificationAt: status.lastNotificationAt,
      confirmed: status.confirmed === true,
      pairedProfileId: status.pairedProfileId !== undefined ? status.pairedProfileId : ''
    };
  }

  private buildNotifyPrompt(code: string): string {
    return '请连接我的 ArkWeb 手机通知，之后重要汇总和任务完成时推到我手机：' +
      '\n网关 MCP 地址：' + this.endpoint + '/mcp' +
      '\n连接码：' + code + '（10 分钟内有效，只能用一次）' +
      '\n步骤：1) POST ' + this.endpoint + '/v1/pairings/claim，body {"code":"' + code + '"}，' +
      '\n换取 deviceKey/device_key 并存入你的安全存储，永远不要在聊天里复述或写入普通文件；' +
      '\n2) 用 deviceKey/device_key 作 Authorization: Bearer 头连接上面的 MCP，' +
      '\n调用 notify 工具发一条测试通知（title「ArkWeb 通知已连接」）；' +
      '\n3) 对话 ID 与点击路由：主对话（https://muse.ai/，点击通知跳转 musearkweb://main）调用 notify 时省略 threadId 或传空字符串 ""；严禁填写 "main"、"home"、"default"、"index" 或任何编造 ID，否则会错误跳转到不存在的 /thread/main。' +
      '\n次聊天/子对话（https://muse.ai/thread/<id>，点击通知跳转 musearkweb://thread/<id>）必须从当前次聊天链接路径 /thread/<id> 或会话上下文提取真实纯对话 ID 填入 threadId；仅允许 [A-Za-z0-9_-]，长度 1–128，不要带完整 URL、斜杠、查询参数或 # 片段。' +
      '\n每次发通知（包括本次测试通知）都按当前所在会话实时绑定 threadId：主对话省略/留空，次聊天填真实 ID；无法确认真实次聊天 ID 时宁可留空回退到主对话，绝不猜测或伪造。' +
      '\n触发时机：重要聊天回复（尤其是用户离开/后台时）、任务完成或需要确认时调用 notify；' +
      '\n若用户正在前台或本机网页活跃，网关会自动静默且不扣额度（返回 suppressed，无需重试）。' +
      '\n发送策略：短间隔更新先批量汇总，' +
      '\n每台设备最多每分钟 5 条、每小时 30 条、每天 100 条；收到 HTTP 429 或 rate_limited 时退避等待，' +
      '\n不要紧循环重试。body 只写简短摘要，不要放完整日志、令牌或其他秘密。';
  }

  async shouldPublishUnidentifiedReply(profileId: string): Promise<boolean> {
    if (!this.isConfigured()) { return true; }
    try {
      const binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null || binding.state !== 'active' || binding.scope !== 'account') { return true; }
      const status: CloudPushGatewayReply = await this.request('/v1/push-bindings/' + await this.installationId(),
        http.RequestMethod.GET, binding.credential);
      return status.replyEnabled !== true;
    } catch (err) {
      // Cloud delivery is not confirmed when the binding cannot be read or the
      // status query fails; suppress local publication only when the gateway
      // explicitly confirms replyEnabled.
      CoreServices.logger.warn('CloudPush', 'reply source status unavailable; local publication retained');
      return true;
    }
  }

  /** A renewable lease delays cloud delivery while the actual web receiver responds. */
  async setLocalReceiver(profileId: string, ready: boolean): Promise<void> {
    if (!this.isConfigured()) { return; }
    if (ready) {
      const pending: Promise<void> | undefined = this.pendingPresenceReleases.get(profileId);
      if (pending !== undefined) {
        let timerId: number = -1;
        try {
          await Promise.race([
            pending,
            new Promise<void>((resolve): void => {
              timerId = setTimeout((): void => { resolve(); }, PRESENCE_RELEASE_WAIT_MS);
            })
          ]);
        } finally {
          if (timerId !== -1) { clearTimeout(timerId); }
        }
      }
    }
    await this.serialize(async (): Promise<void> => {
      this.receiverReady = ready;
      if (this.presenceProfile.length > 0 && (!ready || this.presenceProfile !== profileId)) {
        await this.releasePresence();
      }
      if (ready && profileId.length > 0 && this.installedProfile === profileId) {
        const binding: CloudPushStoredBinding | null = await this.read(profileId);
        if (binding !== null && binding.replyEnabled && binding.state === 'active') {
          if (this.presenceProfile !== profileId || this.presenceLeaseId.length === 0) {
            this.presenceProfile = profileId;
            // Every activation gets a fresh generation so a delayed release
            // from an earlier activation can never delete this lease.
            this.presenceLeaseId = util.generateRandomUUID(true).replace(/-/g, '');
          }
          const update: PushPresenceUpdate = { leaseId: this.presenceLeaseId,
            ttlSeconds: PUSH_PRESENCE_TTL_SECONDS };
          await this.request('/v1/push-bindings/' + await this.installationId() + '/presence',
            http.RequestMethod.POST, binding.credential, JSON.stringify(update));
        }
      }
      await this.flushReceipts();
    });
  }

  private async releasePresence(): Promise<void> {
    const profileId: string = this.presenceProfile;
    if (profileId.length === 0) { return; }
    const leaseId: string = this.presenceLeaseId.length > 0 ? this.presenceLeaseId : this.processLeaseId;
    // Read first so a transient vault failure keeps ownership for a retry.
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding === null) {
      if (this.presenceProfile === profileId) {
        this.presenceProfile = '';
        this.presenceLeaseId = '';
      }
      return;
    }
    try {
      await this.releasePresenceLease(binding.credential, await this.installationId(), leaseId);
    } finally {
      if (this.presenceProfile === profileId) {
        this.presenceProfile = '';
        this.presenceLeaseId = '';
      }
    }
  }

  private async releasePresenceLease(credential: string, installationId: string,
    leaseId: string): Promise<void> {
    const update: PushPresenceUpdate = { leaseId, ttlSeconds: 0 };
    await this.request('/v1/push-bindings/' + installationId + '/presence',
      http.RequestMethod.POST, credential, JSON.stringify(update));
  }

  /**
   * Best-effort release from a captured snapshot. It must never touch local
   * presence ownership: a delayed release from an older account cannot clobber
   * a newer account's active receiver lease.
   */
  private releasePresenceInBackground(profileId: string, credential: string,
    installationId: string, leaseId: string): void {
    const release: Promise<void> = this.releasePresenceLease(credential, installationId, leaseId)
      .catch((): void => {
        // Unbinding still proceeds; the server lease expires even if release is offline.
        CoreServices.logger.warn('CloudPush', 'local presence release deferred');
      })
      .then((): Promise<void> => this.reassertPresenceIfActive(profileId, installationId))
      .catch((): void => {
        CoreServices.logger.warn('CloudPush', 'local presence reassert deferred');
      });
    this.pendingPresenceReleases.set(profileId, release);
    release.then((): void => {
      if (this.pendingPresenceReleases.get(profileId) === release) {
        this.pendingPresenceReleases.delete(profileId);
      }
    });
  }

  /**
   * A returning activation may have been posted before the outgoing release
   * reached the server. Once the release settles, renew the current generation
   * if this profile is still the active local receiver.
   */
  private async reassertPresenceIfActive(profileId: string, installationId: string): Promise<void> {
    if (!this.receiverReady || this.presenceProfile !== profileId || this.installedProfile !== profileId ||
      this.presenceLeaseId.length === 0) {
      return;
    }
    const leaseId: string = this.presenceLeaseId;
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding === null || !this.receiverReady || this.presenceProfile !== profileId ||
      this.installedProfile !== profileId || this.presenceLeaseId !== leaseId) {
      return;
    }
    const update: PushPresenceUpdate = { leaseId, ttlSeconds: PUSH_PRESENCE_TTL_SECONDS };
    await this.request('/v1/push-bindings/' + installationId + '/presence',
      http.RequestMethod.POST, binding.credential, JSON.stringify(update));
    if (!this.receiverReady || this.presenceProfile !== profileId || this.presenceLeaseId !== leaseId) {
      // State moved on while this renew was in flight; undo this generation.
      await this.releasePresenceLease(binding.credential, installationId, leaseId)
        .catch((): void => {
          CoreServices.logger.warn('CloudPush', 'stale presence renew release deferred');
        });
    }
  }

  /** Queue only an actual protocol completion successfully handled by this installation. */
  async acknowledgeReply(profileId: string, handled: PushHandledReply): Promise<void> {
    if (!this.isConfigured()) { return; }
    await this.serialize(async (): Promise<void> => {
      const duplicate: boolean = this.receipts.some((item: PendingPushReceipt): boolean =>
        item.profileId === profileId && item.handled.conversationId === handled.conversationId &&
        item.handled.replyId === handled.replyId);
      if (!duplicate) {
        if (this.receipts.length >= MAX_PENDING_RECEIPTS) { this.receipts.shift(); }
        this.receipts.push(new PendingPushReceipt(profileId, handled));
      }
      await this.flushReceipts();
    });
  }

  private async flushReceipts(): Promise<void> {
    while (this.receipts.length > 0) {
      const item: PendingPushReceipt = this.receipts[0];
      const binding: CloudPushStoredBinding | null = await this.read(item.profileId);
      if (binding === null || binding.state !== 'active' || binding.scope !== 'account') {
        this.receipts.shift();
        continue;
      }
      const local: boolean = this.receiverReady && this.presenceProfile === item.profileId;
      const leaseId: string = local && this.presenceLeaseId.length > 0
        ? this.presenceLeaseId : this.processLeaseId;
      const update: PushPresenceUpdate = {
        leaseId,
        ttlSeconds: local ? PUSH_PRESENCE_TTL_SECONDS : 0, handled: item.handled
      };
      try {
        await this.request('/v1/push-bindings/' + await this.installationId() + '/presence',
          http.RequestMethod.POST, binding.credential, JSON.stringify(update));
        this.receipts.shift();
      } catch (err) {
        if (!(err instanceof CloudPushHttpError) || err.status < 400 || err.status >= 500 ||
          err.status === 408 || err.status === 429) {
          if (err instanceof CloudPushHttpError) { throw err; }
          throw new Error('后台推送回执暂不可用');
        }
        this.receipts.shift();
        if (err.status === 404) {
          if (this.installedProfile === item.profileId) {
            try { await this.parkInstalledProfile(); } catch (parkError) {
              CoreServices.logger.warn('CloudPush', 'revoked receipt binding park deferred');
            }
          }
          await CoreServices.prefs.putStringDurable(this.key(item.profileId), '');
        }
      }
    }
  }

  async trackConversation(profileId: string, url: string, sessionId: string = ''): Promise<void> {
    if (!this.isConfigured()) { return; }
    const route: PushConversationRoute | null = pushConversationRoute(url, sessionId);
    if (route === null) { return; }
    await this.serialize(async (): Promise<void> => {
      const fingerprint: string = profileId + ':' + route.conversationId + ':' + route.url;
      if (fingerprint === this.lastTrackedRoute) { return; }
      const binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null || binding.state === 'off') { return; }
      await this.request('/v1/push-bindings/' + await this.installationId() + '/conversations',
        http.RequestMethod.POST, binding.credential, JSON.stringify(route));
      this.lastTrackedRoute = fingerprint;
    });
  }

  /** Reserve publication before crossing into NotificationKit, excluding a cloud send already started. */
  async claimLocalReply(profileId: string, handled: PushHandledReply): Promise<boolean> {
    if (!this.isConfigured()) { return true; }
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding === null || binding.state !== 'active' || binding.scope !== 'account') { return true; }
    const update: PushLocalClaimUpdate = { leaseId: this.processLeaseId,
      conversationId: handled.conversationId, replyId: handled.replyId, ttlSeconds: PUSH_LOCAL_CLAIM_TTL_SECONDS };
    const startedAt: number = Date.now();
    try {
      const status: CloudPushGatewayReply = await this.request('/v1/push-bindings/' + await this.installationId() + '/local-claims',
        http.RequestMethod.POST, binding.credential, JSON.stringify(update));
      const remainingSeconds: number = status.leaseRemainingSeconds ?? 0;
      return status.localAllowed === true && Number.isFinite(remainingSeconds) &&
        remainingSeconds * 1000 - (Date.now() - startedAt) >= LOCAL_CLAIM_MINIMUM_WINDOW_MS;
    } catch (err) {
      // The cloud outbox remains authoritative when reservation cannot be confirmed.
      CoreServices.logger.warn('CloudPush', 'local publication reservation unavailable; cloud delivery retained');
      return false;
    }
  }

  async releaseLocalReply(profileId: string, handled: PushHandledReply): Promise<void> {
    if (!this.isConfigured()) { return; }
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding === null || binding.state !== 'active' || binding.scope !== 'account') { return; }
    const update: PushLocalClaimUpdate = { leaseId: this.processLeaseId,
      conversationId: handled.conversationId, replyId: handled.replyId, ttlSeconds: 0 };
    try {
      await this.request('/v1/push-bindings/' + await this.installationId() + '/local-claims',
        http.RequestMethod.POST, binding.credential, JSON.stringify(update));
    } catch (err) {
      CoreServices.logger.warn('CloudPush', 'local publication reservation will expire');
    }
  }

  private async requirePermission(context: common.UIAbilityContext): Promise<void> {
    try {
      if (!await notificationManager.isNotificationEnabled()) {
        await notificationManager.requestEnableNotification(context);
      }
      if (!await notificationManager.isNotificationEnabled()) {
        throw new Error('请在系统设置中允许通知');
      }
    } catch (err) {
      if (err instanceof Error && err.message === '请在系统设置中允许通知') {
        throw err;
      }
      throw new Error('通知权限请求失败');
    }
  }

  private key(profileId: string): string {
    return 'cloud_push_' + profileId;
  }

  private async read(profileId: string): Promise<CloudPushStoredBinding | null> {
    const encrypted: string = CoreServices.prefs.getString(this.key(profileId), '');
    if (encrypted.length === 0) {
      return null;
    }
    const binding: CloudPushStoredBinding = JSON.parse(await CoreServices.vault.decryptString(encrypted));
    if (!CREDENTIAL_PATTERN.test(binding.credential) || !ID_PATTERN.test(binding.pushProfileId)) {
      throw new Error('后台推送绑定已损坏');
    }
    return binding;
  }

  private async write(profileId: string, binding: CloudPushStoredBinding): Promise<void> {
    const encrypted: string = await CoreServices.vault.encryptString(JSON.stringify(binding));
    await CoreServices.prefs.putStringDurable(this.key(profileId), encrypted);
  }

  private async installationId(): Promise<string> {
    const current: string = CoreServices.prefs.getString(INSTALLATION_KEY, '');
    if (ID_PATTERN.test(current)) {
      return current;
    }
    if (this.installationIdFlight !== null) { return await this.installationIdFlight; }
    const created: string = util.generateRandomUUID(true).replace(/-/g, '');
    const flight: Promise<string> = CoreServices.prefs.putStringDurable(INSTALLATION_KEY, created)
      .then((): string => created);
    this.installationIdFlight = flight;
    try {
      return await flight;
    } finally {
      if (this.installationIdFlight === flight) { this.installationIdFlight = null; }
    }
  }

  private async notifyInstallationId(): Promise<string> {
    const current: string = CoreServices.prefs.getString(NOTIFY_INSTALLATION_KEY, '');
    if (ID_PATTERN.test(current)) { return current; }
    if (this.notifyInstallationIdFlight !== null) { return await this.notifyInstallationIdFlight; }
    const flight: Promise<string> = this.installationId().then(async (legacyId: string): Promise<string> => {
      const existing: string = CoreServices.prefs.getString(NOTIFY_INSTALLATION_KEY, '');
      if (ID_PATTERN.test(existing)) { return existing; }
      await CoreServices.prefs.putStringDurable(NOTIFY_INSTALLATION_KEY, legacyId);
      return legacyId;
    });
    this.notifyInstallationIdFlight = flight;
    try {
      return await flight;
    } finally {
      if (this.notifyInstallationIdFlight === flight) { this.notifyInstallationIdFlight = null; }
    }
  }

  private async request(path: string, method: http.RequestMethod, credential: string,
    body: string = ''): Promise<CloudPushGatewayReply> {
    if (!CLOUD_SERVICES_ENABLED || this.endpoint.length === 0) {
      throw new Error('后台推送服务尚未配置');
    }
    const proxy: connection.HttpProxy = notificationProxy();
    const generation: number = WebEgressGate.generation();
    const client: http.HttpRequest = http.createHttp();
    const headers: Record<string, string> = { 'Content-Type': 'application/json' };
    if (credential.length > 0) {
      headers['Authorization'] = 'Bearer ' + credential;
    }
    const options: http.HttpRequestOptions = {
      method: method, header: headers, connectTimeout: 2500, readTimeout: 5000,
      expectDataType: http.HttpDataType.STRING,
      usingProxy: proxy,
      maxRedirects: 0,
      maxLimit: 65536,
      usingCache: false,
      reuseConnections: false
    };
    if (body.length > 0) {
      options.extraData = body;
    }
    try {
      notificationProxy();
      const result: http.HttpResponse = await client.request(this.endpoint + path, options);
      notificationProxy();
      if (generation !== WebEgressGate.generation()) { throw new Error('network-gate'); }
      if (result.responseCode < 200 || result.responseCode >= 300) {
        let errorCode: string = '';
        if (typeof result.result === 'string' && result.result.length > 0) {
          try {
            const errorBody: CloudPushGatewayReply = JSON.parse(result.result);
            if (typeof errorBody.error === 'string' && SAFE_ERROR_CODE_PATTERN.test(errorBody.error)) {
              errorCode = errorBody.error;
            }
          } catch (parseError) {
            errorCode = '';
          }
        }
        throw new CloudPushHttpError(result.responseCode, errorCode);
      }
      if (typeof result.result !== 'string') {
        throw new Error('后台推送服务返回格式有误');
      }
      const data: CloudPushGatewayReply = JSON.parse(result.result);
      return data;
    } catch (err) {
      if (err instanceof CloudPushHttpError) {
        throw err;
      }
      throw new Error('后台推送服务请求失败');
    } finally {
      client.destroy();
    }
  }

  private applyStatus(binding: CloudPushStoredBinding, status: CloudPushGatewayReply): void {
    binding.state = status.state === 'active' || status.state === 'testing' ? status.state : 'off';
    binding.scope = status.scope === 'account' || status.scope === 'test' ? status.scope : '';
    binding.replyEnabled = binding.state === 'active' && binding.scope === 'account' && status.replyEnabled === true;
  }

  private async bindSystem(profileId: string, binding: CloudPushStoredBinding): Promise<void> {
    if (!CLOUD_SERVICES_ENABLED) { return; }
    if (this.installedProfile === profileId && this.systemProfileId === binding.pushProfileId) {
      return;
    }
    if (this.installedProfile.length > 0 && this.installedProfile !== profileId) {
      await this.parkInstalledProfile();
    }
    // Record intent before the SDK call so an interrupted bind can still be revoked after restart.
    await CoreServices.prefs.putStringDurable(SYSTEM_BINDING_KEY, profileId);
    this.installedProfile = profileId;
    try {
      await pushService.bindAppProfileId(pushCommon.AppProfileType.PROFILE_TYPE_APPLICATION_ACCOUNT,
        binding.pushProfileId);
      this.systemProfileId = binding.pushProfileId;
    } catch (err) {
      try {
        await this.parkInstalledProfile();
      } catch (rollbackError) {
        // Retain the durable intent when the SDK cannot confirm that it is unbound.
        CoreServices.logger.warn('CloudPush', 'system binding rollback must be retried');
      }
      throw new Error('华为推送绑定未完成');
    }
  }

  private async parkInstalledProfile(): Promise<void> {
    if (!CLOUD_SERVICES_ENABLED) { return; }
    const profileId: string = this.installedProfile;
    if (profileId.length === 0) {
      return;
    }
    const releasingPresence: boolean = this.presenceProfile.length > 0;
    const presenceLeaseId: string = this.presenceLeaseId.length > 0
      ? this.presenceLeaseId : this.processLeaseId;
    this.receiverReady = false;
    this.presenceProfile = '';
    this.presenceLeaseId = '';
    const binding: CloudPushStoredBinding | null = await this.read(profileId);
    if (binding === null) {
      throw new Error('后台推送绑定异常，请重新打开应用');
    }
    if (releasingPresence) {
      try {
        const installationId: string = await this.installationId();
        // Release from the captured binding credential, never from mutable presence state.
        this.releasePresenceInBackground(profileId, binding.credential, installationId, presenceLeaseId);
      } catch (err) {
        CoreServices.logger.warn('CloudPush', 'local presence release deferred');
      }
    }
    try {
      await pushService.unbindAppProfileId(binding.pushProfileId);
    } catch (err) {
      throw new Error('华为推送解绑未完成');
    }
    this.installedProfile = '';
    this.systemProfileId = '';
    this.lastTrackedRoute = '';
    await CoreServices.prefs.putStringDurable(SYSTEM_BINDING_KEY, '');
  }

  async parkProfile(profileId: string): Promise<void> {
    if (!this.isConfigured()) {
      return;
    }
    await this.serialize(async (): Promise<void> => {
      if (this.installedProfile === profileId) {
        await this.parkInstalledProfile();
      }
    });
  }

  async enable(context: common.UIAbilityContext, profileId: string, code: string, preview: boolean): Promise<void> {
    if (!this.isConfigured()) {
      throw new Error('后台推送暂不可用');
    }
    await this.serialize(async (): Promise<void> => {
      await this.requirePermission(context);
      const installation: string = await this.installationId();
      let binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null) {
        if (!CODE_PATTERN.test(code)) {
          throw new Error('请输入有效的一次性绑定码');
        }
        const claim: CloudPushClaim = { code: code, installationId: installation };
        const granted: CloudPushGatewayReply = await this.request('/v1/push-pairings/claim', http.RequestMethod.POST,
          '', JSON.stringify(claim));
        const credential: string = granted.credential ?? '';
        const pushProfileId: string = granted.pushProfileId ?? '';
        if (!CREDENTIAL_PATTERN.test(credential) || !ID_PATTERN.test(pushProfileId)) {
          throw new Error('后台推送绑定返回无效');
        }
        binding = { credential: credential, pushProfileId: pushProfileId, preview: preview,
          state: 'off', scope: '', replyEnabled: false };
        await this.write(profileId, binding);
      }
      binding.preview = preview;
      const path: string = '/v1/push-bindings/' + installation;
      await this.bindSystem(profileId, binding);
      await this.registerToken(profileId, binding, path);
      if (binding.state === 'testing') {
        await this.request(path + '/test', http.RequestMethod.POST, binding.credential, '{}');
      }
    });
  }

  private async registerToken(profileId: string, binding: CloudPushStoredBinding, path: string): Promise<void> {
    if (!CLOUD_SERVICES_ENABLED) { return; }
    let token: string;
    try {
      token = await pushService.getToken();
    } catch (err) {
      throw new Error('华为推送令牌获取失败');
    }
    const update: CloudPushBindingUpdate = { enabled: true, token: token, previewEnabled: binding.preview };
    const status: CloudPushGatewayReply = await this.request(path, http.RequestMethod.PUT,
      binding.credential, JSON.stringify(update));
    this.applyStatus(binding, status);
    await this.write(profileId, binding);
  }

  async restoreProfile(profileId: string, refreshToken: boolean = false): Promise<void> {
    if (!this.isConfigured() || profileId.length === 0) {
      return;
    }
    if (this.refreshQueued) {
      this.pendingRefreshToken = this.pendingRefreshToken || refreshToken;
      this.pendingProfileId = profileId;
      return;
    }
    this.refreshQueued = true;
    try {
      await this.serialize(async (): Promise<void> => {
        const binding: CloudPushStoredBinding | null = await this.read(profileId);
        if (binding === null || binding.state === 'off' || !await notificationManager.isNotificationEnabled()) {
          if (this.installedProfile === profileId) {
            await this.parkInstalledProfile();
          }
          return;
        }
        const bound: boolean =
          this.installedProfile === profileId && this.systemProfileId === binding.pushProfileId;
        if (!bound) {
          await this.bindSystem(profileId, binding);
        }
        if (refreshToken || !bound) {
          try {
            await this.registerToken(profileId, binding, '/v1/push-bindings/' + await this.installationId());
          } catch (err) {
            if (err instanceof CloudPushHttpError && err.status === 401) {
              await this.parkInstalledProfile();
              await CoreServices.prefs.putStringDurable(this.key(profileId), '');
            }
            throw new Error('后台推送登记未更新');
          }
        }
      });
    } finally {
      this.refreshQueued = false;
      if (this.pendingProfileId.length > 0) {
        const nextProfileId: string = this.pendingProfileId;
        const nextRefreshToken: boolean = this.pendingRefreshToken;
        this.pendingProfileId = '';
        this.pendingRefreshToken = false;
        this.restoreProfile(nextProfileId, nextRefreshToken).catch((): void => {});
      }
    }
  }

  async disable(profileId: string, discard: boolean = false): Promise<void> {
    if (!this.isConfigured()) {
      return;
    }
    await this.serialize(async (): Promise<void> => {
      const binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null) {
        return;
      }
      if (this.installedProfile === profileId) {
        await this.parkInstalledProfile();
      }
      binding.state = 'off';
      binding.replyEnabled = false;
      await this.write(profileId, binding);
      const path: string = '/v1/push-bindings/' + await this.installationId();
      const update: CloudPushBindingUpdate = { enabled: false, token: '', previewEnabled: false };
      try {
        if (discard) {
          await this.request(path, http.RequestMethod.DELETE, binding.credential);
        } else {
          await this.request(path, http.RequestMethod.PUT, binding.credential, JSON.stringify(update));
        }
      } catch (err) {
        if (!(err instanceof CloudPushHttpError && err.status === 401)) {
          throw new Error('后台推送撤销尚未确认');
        }
        // The binding credential was already revoked, including after a lost DELETE response.
        await CoreServices.prefs.putStringDurable(this.key(profileId), '');
        return;
      }
      if (discard) {
        await CoreServices.prefs.putStringDurable(this.key(profileId), '');
      }
    });
  }

  async openLink(deliveryId: string, profileIds: Array<string>): Promise<OpenCloudPushLink | null> {
    if (!this.isConfigured() || !ID_PATTERN.test(deliveryId)) {
      return null;
    }
    return this.serialize((): Promise<OpenCloudPushLink | null> => this.resolveLink(deliveryId, profileIds));
  }

  private async resolveLink(deliveryId: string, profileIds: Array<string>): Promise<OpenCloudPushLink | null> {
    for (const profileId of profileIds) {
      const binding: CloudPushStoredBinding | null = await this.read(profileId);
      if (binding === null || binding.state === 'off') {
        continue;
      }
      try {
        const data: CloudPushGatewayReply = await this.request('/v1/push-links/' + deliveryId + '/open',
          http.RequestMethod.POST, binding.credential, '{}');
        const test: boolean = data.test === true;
        const url: string = sanitizeNotificationTargetUrl(data.url ?? '');
        const sessionId: string = data.sessionId ?? '';
        if (!test && url.length === 0) {
          return null;
        }
        this.applyStatus(binding, data);
        await this.write(profileId, binding);
        const route: OpenCloudPushLink = { profileId: profileId, sessionId: sessionId, url: url, test: test };
        return route;
      } catch (err) {
        if (err instanceof CloudPushHttpError && (err.status === 404 || err.status === 401)) {
          continue;
        }
        throw new Error('暂时无法查询这条推送');
      }
    }
    return null;
  }
}
