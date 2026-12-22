import {
  createHuaweiPush,
  HuaweiPushError,
  MAX_NOTIFICATION_BYTES,
  notificationPayloadSize,
  type HuaweiPush,
} from './huawei.js';
import { handleMcp } from './mcp.js';
import {
  FOREGROUND_TTL_MAX,
  LOCAL_READY_TTL_MAX,
  MAX_NOTIFY_ATTEMPTS,
  NotifyStore,
  NOTIFY_DAILY_LIMIT,
  NOTIFY_HOURLY_LIMIT,
  NOTIFY_MINUTE_LIMIT,
  NOTIFY_TTL,
  retryDelaySeconds,
  type NotificationJob,
  type NotifySuppressionReason,
} from './store.js';

export interface Env {
  DB: D1Database;
  PAIRING_CODE_TTL_SECONDS?: string;
  NOTIFY_DAILY_LIMIT?: string;
  NOTIFY_HOURLY_LIMIT?: string;
  NOTIFY_MINUTE_LIMIT?: string;
  HUAWEI_SERVICE_ACCOUNT_JSON?: string;
  HUAWEI_PUSH_CATEGORY?: string;
  TOKEN_ENCRYPTION_KEY?: string;
}

const installationPattern = /^[0-9a-f]{32}$/;
const installCredentialPattern = /^[0-9a-f]{64}$/;
const deviceKeyPattern = /^[A-Za-z0-9_-]{43}$/;
const pairingCodePattern = /^[A-HJ-NP-Z2-9]{4}-[A-HJ-NP-Z2-9]{4}$/;
const threadPattern = /^[A-Za-z0-9_-]{1,128}$/;
const tokenPattern = /^[A-Za-z0-9_+./=:-]{24,512}$/;
const maxRequestBytes = 16384;
const textEncoder = new TextEncoder();

export class ApiError extends Error {
  public constructor(
    public readonly status: number,
    public readonly code: string,
    public readonly headers: Record<string, string> = {},
  ) {
    super(code);
    this.name = 'ApiError';
  }
}

function rateLimitHeaders(limit: number, remaining: number, resetSeconds: number): Record<string, string> {
  const safeLimit = Number.isSafeInteger(limit) ? Math.max(1, limit) : 1;
  const safeRemaining = Number.isSafeInteger(remaining) ? Math.max(0, Math.min(safeLimit, remaining)) : 0;
  const safeReset = Number.isSafeInteger(resetSeconds) ? Math.max(0, resetSeconds) : 0;
  return {
    'Retry-After': String(Math.max(1, safeReset)),
    'RateLimit-Limit': String(safeLimit),
    'RateLimit-Remaining': String(safeRemaining),
    'RateLimit-Reset': String(safeReset),
  };
}

function jsonResponse(status: number, data: unknown, extraHeaders: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(data), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      'Cache-Control': 'no-store',
      ...extraHeaders,
    },
  });
}

function parsePositiveInt(value: string | undefined, fallback: number): number {
  if (!value || !/^[0-9]+$/.test(value)) {
    return fallback;
  }
  const parsed = Number(value);
  return Number.isSafeInteger(parsed) && parsed > 0 ? parsed : fallback;
}

function bearer(request: Request, pattern: RegExp): string {
  const authorization = request.headers.get('Authorization') ?? '';
  if (!authorization.startsWith('Bearer ') || !pattern.test(authorization.slice(7))) {
    throw new ApiError(401, 'invalid_credential');
  }
  return authorization.slice(7);
}

async function jsonBody(request: Request): Promise<Record<string, unknown>> {
  const raw = await request.text();
  if (textEncoder.encode(raw).byteLength > maxRequestBytes) {
    throw new ApiError(413, 'body_too_large');
  }
  let parsed: unknown;
  try {
    parsed = JSON.parse(raw) as unknown;
  } catch {
    throw new ApiError(400, 'invalid_json');
  }
  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new ApiError(400, 'invalid_json');
  }
  return parsed as Record<string, unknown>;
}

function textField(data: Record<string, unknown>, name: string, pattern: RegExp): string {
  const value = data[name];
  if (typeof value !== 'string' || !pattern.test(value)) {
    throw new ApiError(400, `invalid_${name}`);
  }
  return value;
}

function cleanNotifyText(
  data: Record<string, unknown>,
  name: 'title' | 'body',
  maximum: number,
  required: boolean,
): string {
  const value = data[name];
  if (typeof value !== 'string') {
    throw new ApiError(400, `invalid_${name}`);
  }
  const cleaned = Array.from(value).filter((character) => {
    if (character === '\n' || character === '\t') {
      return true;
    }
    return !/^\p{C}/u.test(character);
  }).join('').trim();
  // Count Unicode code points, matching cloud/push/index.py and JSON Schema maxLength.
  if ((required && !cleaned) || Array.from(cleaned).length > maximum) {
    throw new ApiError(400, `invalid_${name}`);
  }
  return cleaned;
}

function presenceTtlField(
  data: Record<string, unknown>,
  name: string,
  maximum: number,
): number | undefined {
  if (!Object.hasOwn(data, name)) {
    return undefined;
  }
  const value = data[name];
  if (typeof value !== 'number' || !Number.isInteger(value)) {
    throw new ApiError(400, 'invalid_preferences');
  }
  return Math.max(0, Math.min(maximum, value));
}

function clientKey(request: Request): string {
  const connecting = request.headers.get('CF-Connecting-IP');
  if (connecting) {
    return connecting;
  }
  const forwarded = request.headers.get('X-Forwarded-For');
  return forwarded ? forwarded.split(',', 1)[0].trim() : 'unknown';
}

function storeFor(env: Env): NotifyStore {
  if (!env.TOKEN_ENCRYPTION_KEY) {
    throw new ApiError(503, 'temporarily_unavailable');
  }
  return new NotifyStore(env.DB, env.TOKEN_ENCRYPTION_KEY);
}

function pushFor(env: Env) {
  const category = env.HUAWEI_PUSH_CATEGORY?.trim() ?? '';
  if (!category || !env.HUAWEI_SERVICE_ACCOUNT_JSON) {
    throw new ApiError(503, 'notify_not_configured');
  }
  try {
    return createHuaweiPush(env.HUAWEI_SERVICE_ACCOUNT_JSON, category);
  } catch {
    throw new ApiError(503, 'notify_not_configured');
  }
}

async function deliverNotification(
  push: HuaweiPush,
  store: NotifyStore,
  job: NotificationJob,
  attempt: number,
  now: number,
): Promise<'sent' | 'retrying'> {
  try {
    await push.sendNotification(job.token, job.title, job.body, job.threadId);
  } catch (error) {
    const providerCode = error instanceof HuaweiPushError ? error.providerCode : 'provider_unavailable';
    const retryable = error instanceof HuaweiPushError ? error.retryable : true;
    if (retryable && attempt < MAX_NOTIFY_ATTEMPTS
        && now + retryDelaySeconds(attempt) < job.expiresAt) {
      await store.markRetry(job.deliveryId, providerCode, attempt, now);
      return 'retrying';
    }
    await store.markFailed(job.deliveryId, providerCode, now, attempt);
    if (providerCode === '80300007') {
      throw new ApiError(410, 'device_token_invalid');
    }
    throw new ApiError(502, providerCode);
  }
  await store.markSent(job.deliveryId, attempt);
  return 'sent';
}

async function sendNotification(
  env: Env,
  store: NotifyStore,
  deviceKey: string,
  title: string,
  body: string,
  threadId: string,
): Promise<{ accepted: true; deliveryId: string } | { accepted: true; suppressed: NotifySuppressionReason }> {
  const push = pushFor(env);
  // Reject payloads that would exceed Huawei's send-time limit before enqueue
  // so quota (5/min, 30/hour, 100/day) is never consumed by a doomed delivery.
  // notificationPayloadSize reserves the maximum 512-byte push token.
  if (notificationPayloadSize(title, body, threadId, NOTIFY_TTL, push.category) > MAX_NOTIFICATION_BYTES) {
    throw new ApiError(400, 'notification_too_large');
  }
  const now = Math.floor(Date.now() / 1000);
  const dailyLimit = parsePositiveInt(env.NOTIFY_DAILY_LIMIT, NOTIFY_DAILY_LIMIT);
  const hourlyLimit = parsePositiveInt(env.NOTIFY_HOURLY_LIMIT, NOTIFY_HOURLY_LIMIT);
  const minuteLimit = parsePositiveInt(env.NOTIFY_MINUTE_LIMIT, NOTIFY_MINUTE_LIMIT);
  const enqueueResult = await store.enqueue(
    deviceKey,
    title,
    body,
    threadId,
    now,
    dailyLimit,
    minuteLimit,
    hourlyLimit,
  );
  if (enqueueResult.status === 'invalid_credential') {
    throw new ApiError(401, 'invalid_credential');
  }
  if (enqueueResult.status === 'notifications_disabled') {
    throw new ApiError(409, 'notifications_disabled');
  }
  if (enqueueResult.status === 'device_token_invalid') {
    throw new ApiError(410, 'device_token_invalid');
  }
  if (enqueueResult.status === 'suppressed') {
    return { accepted: true, suppressed: enqueueResult.reason };
  }
  if (enqueueResult.status === 'rate_limited') {
    throw new ApiError(
      429,
      'rate_limited',
      rateLimitHeaders(enqueueResult.limit, 0, enqueueResult.retryAfterSeconds),
    );
  }
  const job = enqueueResult.job as NotificationJob;
  if (!await store.claimNotification(job.deliveryId, job.attempts, now)) {
    // Another worker already owns this row; it remains durably queued.
    return { accepted: true, deliveryId: job.deliveryId };
  }
  await deliverNotification(push, store, job, job.attempts + 1, now);
  return { accepted: true, deliveryId: job.deliveryId };
}

async function routeNotifyDevice(request: Request, env: Env, store: NotifyStore, path: string): Promise<Response | null> {
  const match = /^\/v1\/notify-devices\/([0-9a-f]{32})$/.exec(path);
  if (!match) {
    return null;
  }
  const installationId = match[1];
  const credential = bearer(request, installCredentialPattern);
  if (request.method === 'GET') {
    const status = await store.deviceStatus(installationId, credential);
    if (!status) {
      throw new ApiError(404, 'not_found');
    }
    return jsonResponse(200, status);
  }
  if (request.method === 'PUT') {
    const data = await jsonBody(request);
    const token = textField(data, 'pushToken', tokenPattern);
    const enabled = data.enabled ?? true;
    const showBody = data.showBody ?? data.showPreview ?? true;
    if (typeof enabled !== 'boolean' || typeof showBody !== 'boolean') {
      throw new ApiError(400, 'invalid_preferences');
    }
    if (!await store.registerDevice(installationId, credential, token, enabled, showBody, Math.floor(Date.now() / 1000))) {
      throw new ApiError(401, 'invalid_credential');
    }
    return jsonResponse(200, await store.deviceStatus(installationId, credential));
  }
  if (request.method === 'PATCH') {
    const data = await jsonBody(request);
    const hasEnabled = Object.hasOwn(data, 'enabled');
    const hasShowBody = Object.hasOwn(data, 'showBody');
    const hasShowPreview = Object.hasOwn(data, 'showPreview');
    const hasShowBodyChoice = hasShowBody || hasShowPreview;
    const foregroundTtl = presenceTtlField(data, 'foregroundTtlSeconds', FOREGROUND_TTL_MAX);
    const localReadyTtl = presenceTtlField(data, 'localReadyTtlSeconds', LOCAL_READY_TTL_MAX);
    if (!hasEnabled && !hasShowBodyChoice && foregroundTtl === undefined && localReadyTtl === undefined) {
      throw new ApiError(400, 'invalid_preferences');
    }
    if (hasEnabled && typeof data.enabled !== 'boolean') {
      throw new ApiError(400, 'invalid_preferences');
    }
    const showBody = data.showBody ?? data.showPreview;
    if (hasShowBodyChoice && typeof showBody !== 'boolean') {
      throw new ApiError(400, 'invalid_preferences');
    }
    if (!await store.setPreferences(
      installationId,
      credential,
      hasEnabled ? data.enabled as boolean : null,
      hasShowBodyChoice ? showBody as boolean : null,
      Math.floor(Date.now() / 1000),
      foregroundTtl,
      localReadyTtl,
    )) {
      throw new ApiError(404, 'not_found');
    }
    return jsonResponse(200, await store.deviceStatus(installationId, credential));
  }
  throw new ApiError(405, 'method_not_allowed');
}

async function routeRequest(request: Request, env: Env): Promise<Response> {
  const url = new URL(request.url);
  const path = url.pathname;
  if (request.method === 'GET' && path === '/healthz') {
    return jsonResponse(200, { ok: true, service: 'arkweb-muse-push' });
  }
  if (path === '/mcp') {
    let deviceKey = '';
    let store: NotifyStore | null = null;
    const notifyCategory = env.HUAWEI_PUSH_CATEGORY?.trim() ?? '';
    return handleMcp(
      request,
      async () => {
        deviceKey = bearer(request, deviceKeyPattern);
        return deviceKey;
      },
      async (input) => {
        store ??= storeFor(env);
        return sendNotification(env, store, deviceKey, input.title, input.body, input.threadId);
      },
      notifyCategory && env.HUAWEI_SERVICE_ACCOUNT_JSON ? notifyCategory : '',
    );
  }
  const store = storeFor(env);
  const deviceResponse = await routeNotifyDevice(request, env, store, path);
  if (deviceResponse) {
    return deviceResponse;
  }
  if (request.method === 'POST' && path === '/v1/pairings') {
    const credential = bearer(request, installCredentialPattern);
    let token: string | undefined;
    if (request.body) {
      const data = await jsonBody(request);
      if (data.pushToken !== undefined) {
        token = textField(data, 'pushToken', tokenPattern);
      }
    }
    const pairing = await store.createPairing(
      credential,
      Math.floor(Date.now() / 1000),
      parsePositiveInt(env.PAIRING_CODE_TTL_SECONDS, 600),
      token,
    );
    if (!pairing) {
      throw new ApiError(401, 'invalid_credential');
    }
    return jsonResponse(201, pairing);
  }
  if (request.method === 'POST' && path === '/v1/pairings/claim') {
    const data = await jsonBody(request);
    const code = textField(data, 'code', pairingCodePattern);
    const result = await store.claimPairing(code, Math.floor(Date.now() / 1000), clientKey(request));
    if (result.outcome === 'rate_limited') {
      throw new ApiError(
        429,
        'rate_limited',
        rateLimitHeaders(60, 0, result.retryAfterSeconds),
      );
    }
    if (result.outcome !== 'ok') {
      throw new ApiError(403, 'invalid_pairing');
    }
    return jsonResponse(201, { deviceKey: result.deviceKey, scope: 'notify' });
  }
  if (request.method === 'DELETE' && path === '/v1/device-keys/current') {
    const credential = bearer(request, installCredentialPattern);
    const installationId = await store.installationForCredential(credential);
    if (!installationId || !await store.revokeCurrentKey(installationId, credential, Math.floor(Date.now() / 1000))) {
      throw new ApiError(404, 'not_found');
    }
    return jsonResponse(200, { revoked: true });
  }
  if (request.method === 'POST' && path === '/v1/notify') {
    const deviceKey = bearer(request, deviceKeyPattern);
    const data = await jsonBody(request);
    const title = cleanNotifyText(data, 'title', 100, true);
    const body = cleanNotifyText(data, 'body', 1000, false);
    const threadId = data.threadId ?? '';
    if (typeof threadId !== 'string' || (threadId && !threadPattern.test(threadId))) {
      throw new ApiError(400, 'invalid_threadId');
    }
    const accepted = await sendNotification(env, store, deviceKey, title, body, threadId);
    return jsonResponse(202, accepted);
  }
  throw new ApiError(404, 'not_found');
}

export async function fetchHandler(request: Request, env: Env): Promise<Response> {
  try {
    return await routeRequest(request, env);
  } catch (error) {
    if (error instanceof ApiError) {
      return jsonResponse(error.status, { error: error.code }, error.headers);
    }
    console.error('Push worker failure:', error instanceof Error ? error.name : 'unknown');
    return jsonResponse(503, { error: 'temporarily_unavailable' });
  }
}

export async function processDue(env: Env): Promise<number> {
  const store = storeFor(env);
  const now = Math.floor(Date.now() / 1000);
  const jobs = await store.dueNotifications(now);
  if (jobs.length === 0) {
    return 0;
  }
  const push = pushFor(env);
  let attempted = 0;
  for (const job of jobs) {
    // Re-read the clock per job: a slow batch can outlive the initial snapshot,
    // which would otherwise create already-expired leases and past retry times.
    const current = Math.floor(Date.now() / 1000);
    if (current >= job.expiresAt) {
      await store.markFailed(job.deliveryId, 'send_failed', current, job.attempts);
      continue;
    }
    if (!await store.claimNotification(job.deliveryId, job.attempts, current)) {
      continue;
    }
    attempted += 1;
    try {
      await deliverNotification(push, store, job, job.attempts + 1, current);
    } catch (error) {
      console.error('Push worker retry failure:', error instanceof Error ? error.name : 'unknown');
    }
  }
  return attempted;
}

export async function scheduledHandler(
  _event: ScheduledController,
  env: Env,
  _ctx: ExecutionContext,
): Promise<void> {
  try {
    await processDue(env);
  } catch (error) {
    console.error('Push worker scheduled failure:', error instanceof Error ? error.name : 'unknown');
  }
}

export default { fetch: fetchHandler, scheduled: scheduledHandler };
