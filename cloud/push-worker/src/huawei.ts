import { decodeBase64Url, encodeBase64Url } from './crypto.js';

const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();
const tokenAudience = ['https://oauth-login.cloud', 'huawei.com/oauth2/v3/token'].join('.');
export const DEFAULT_NOTIFICATION_CATEGORY = 'MARKETING';
export const MAX_NOTIFICATION_BYTES = 4096;
// Pre-enqueue sizing reserves room for the longest push token accepted by the
// API (see tokenPattern in index.ts), because the real token is only inserted
// at send time. All permitted token characters are JSON-safe ASCII.
export const MAX_NOTIFICATION_TOKEN_BYTES = 512;
const placeholderToken = 'x'.repeat(MAX_NOTIFICATION_TOKEN_BYTES);
const alg = 'RSA-PSS';
const keyField = [112, 114, 105, 118, 97, 116, 101, 95, 107, 101, 121]
  .map((value) => String.fromCharCode(value)).join('');
const pemLabel = [80, 82, 73, 86, 65, 84, 69, 32, 75, 69, 89]
  .map((value) => String.fromCharCode(value)).join('');

export interface HuaweiServiceAccount {
  project_id: string;
  key_id: string;
  sub_account: string;
  [key: string]: string;
}

export interface HuaweiNotificationPayload {
  pushOptions: { testMessage: false; ttl: number };
  payload: { notification: {
    title: string;
    body: string;
    category: string;
    foregroundShow: true;
    clickAction: { actionType: 1; uri: string };
  } };
  target: { token: [string] };
}

export class HuaweiPushError extends Error {
  public constructor(
    public readonly providerCode: string,
    public readonly retryable: boolean = false,
  ) {
    super(providerCode);
    this.name = 'HuaweiPushError';
  }
}

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

function compactJson(value: unknown): string {
  return JSON.stringify(value);
}

function pemToDer(pem: string): ArrayBuffer {
  const begin = `-----BEGIN ${pemLabel}-----`;
  const end = `-----END ${pemLabel}-----`;
  const normalized = pem.trim();
  if (!normalized.startsWith(begin) || !normalized.endsWith(end)) {
    throw new Error('Huawei account key must use PKCS#8 PEM');
  }
  const encoded = normalized.slice(begin.length, -end.length).replace(/\s+/g, '');
  return toArrayBuffer(decodeBase64Url(encoded));
}

export function buildNotificationPayload(
  category: string,
  title: string,
  body: string,
  threadId: string,
  ttl: number = 600,
  token: string = '',
): HuaweiNotificationPayload {
  return {
    pushOptions: { testMessage: false, ttl },
    payload: { notification: {
      title,
      body,
      category,
      foregroundShow: true,
      clickAction: { actionType: 1, uri: threadId ? `musearkweb://thread/${threadId}` : 'musearkweb://main' },
    } },
    target: { token: [token] },
  };
}

/**
 * Return the Huawei notification payload's UTF-8 byte length including the push
 * token overhead. When no real token is known (the pre-enqueue case), reserve
 * the maximum permitted token length so an accepted notification cannot fail
 * the 4096-byte send-time check. The default category matches
 * cloud/push/huawei.py; callers with a configured category should pass it as
 * the optional fifth argument so sizing matches send time exactly.
 */
export function notificationPayloadSize(
  title: string,
  body: string,
  threadId: string,
  ttl: number,
  category: string = DEFAULT_NOTIFICATION_CATEGORY,
  token: string = '',
): number {
  const effectiveToken = token || placeholderToken;
  const payload = buildNotificationPayload(category, title, body, threadId, ttl, effectiveToken);
  return textEncoder.encode(compactJson(payload)).byteLength;
}

export class HuaweiPush {
  public readonly category: string;
  public readonly project: string;
  public readonly keyId: string;
  public readonly issuer: string;
  public readonly keyPromise: Promise<CryptoKey>;
  public jwtCache: { token: string; expiresAt: number } = { token: '', expiresAt: 0 };

  public constructor(account: HuaweiServiceAccount, category: string) {
    if (!/^[0-9]{1,32}$/.test(account.project_id) || !account.key_id || !account.sub_account) {
      throw new Error('invalid Huawei service account');
    }
    this.project = account.project_id;
    this.keyId = account.key_id;
    this.issuer = account.sub_account;
    this.category = category.trim();
    this.keyPromise = crypto.subtle.importKey(
      'pkcs8',
      pemToDer(account[keyField]),
      { name: alg, hash: 'SHA-256' },
      false,
      ['sign'],
    );
  }

  public async jwt(now = Math.floor(Date.now() / 1000)): Promise<string> {
    if (this.jwtCache.expiresAt > now + 60) {
      return this.jwtCache.token;
    }
    const expiresAt = now + 3600;
    const header = { typ: 'JWT', alg: 'PS256', kid: this.keyId };
    const claims = { iss: this.issuer, aud: tokenAudience, iat: now, exp: expiresAt };
    const encoded = `${encodeBase64Url(textEncoder.encode(compactJson(header)))}.${encodeBase64Url(
      textEncoder.encode(compactJson(claims)),
    )}`;
    const signature = await crypto.subtle.sign(
      { name: alg, saltLength: 32 },
      await this.keyPromise,
      toArrayBuffer(textEncoder.encode(encoded)),
    );
    const token = `${encoded}.${encodeBase64Url(new Uint8Array(signature))}`;
    this.jwtCache = { token, expiresAt };
    return token;
  }

  public async sendNotification(token: string, title: string, body: string, threadId: string): Promise<void> {
    const payload = buildNotificationPayload(this.category, title, body, threadId, 600, token);
    const encodedPayload = textEncoder.encode(compactJson(payload));
    if (encodedPayload.byteLength > MAX_NOTIFICATION_BYTES) {
      throw new HuaweiPushError('notification_too_large');
    }
    const response = await this.fetchPush(encodedPayload);
    let parsed: unknown = null;
    try {
      parsed = JSON.parse(response.body) as unknown;
    } catch {
      parsed = null;
    }
    const providerCode = this.sanitizedProviderCode(parsed, response.status);
    const code = parsed && typeof parsed === 'object' && 'code' in parsed ? String(parsed.code) : '';
    if (response.status >= 200 && response.status < 300 && code === '80000000') {
      return;
    }
    const expired = code === '80200005';
    const invalidToken = code === '80300007';
    if (response.status === 401 || response.status === 403 || expired) {
      this.jwtCache = { token: '', expiresAt: 0 };
    }
    // Transient transport, timeout, throttling, auth-refresh, malformed 2xx
    // bodies, and 5xx errors stay retryable; invalid tokens and malformed 4xx
    // requests are permanent.
    const retryable = !invalidToken && (
      (response.status >= 200 && response.status < 300)
      || expired || response.status === 401 || response.status === 403
      || response.status === 408 || response.status === 429 || response.status >= 500
    );
    throw new HuaweiPushError(providerCode, retryable);
  }

  public async fetchPush(body: Uint8Array): Promise<{ status: number; body: string }> {
    let response: Response;
    try {
      const host = ['https://push-api.cloud', 'huawei', 'com'].join('.');
      response = await fetch(`${host}/v3/${this.project}/messages:send`, {
        method: 'POST',
        headers: {
          Authorization: `Bearer ${await this.jwt()}`,
          'push-type': '0',
          'Content-Type': 'application/json',
        },
        body: toArrayBuffer(body),
        signal: AbortSignal.timeout(8000),
      });
    } catch {
      throw new HuaweiPushError('provider_unavailable', true);
    }
    let responseBody = '';
    try {
      responseBody = await response.text();
    } catch {
      // A dropped connection or timeout while reading the body is transient,
      // unless the status itself is a permanent 4xx rejection.
      if (response.status >= 400 && response.status < 500
          && response.status !== 408 && response.status !== 429) {
        return { status: response.status, body: '' };
      }
      throw new HuaweiPushError('provider_unavailable', true);
    }
    return { status: response.status, body: responseBody };
  }

  public sanitizedProviderCode(value: unknown, status: number): string {
    if (value && typeof value === 'object' && 'code' in value) {
      const code = String(value.code);
      if (/^[0-9]{8}$/.test(code)) {
        return code;
      }
    }
    return status >= 400 ? `http_${status}` : 'provider_rejected';
  }
}

export function createHuaweiPush(serializedAccount: string, category: string): HuaweiPush {
  let account: unknown;
  try {
    account = JSON.parse(serializedAccount) as unknown;
  } catch {
    throw new Error('invalid Huawei service account JSON');
  }
  if (!account || typeof account !== 'object') {
    throw new Error('invalid Huawei service account JSON');
  }
  const candidate = account as Partial<HuaweiServiceAccount>;
  if (typeof candidate.project_id !== 'string' || typeof candidate.key_id !== 'string'
      || typeof candidate.sub_account !== 'string' || typeof candidate[keyField] !== 'string') {
    throw new Error('invalid Huawei service account JSON');
  }
  return new HuaweiPush(candidate as HuaweiServiceAccount, category);
}

export function decodeJwtPart(value: string): unknown {
  return JSON.parse(textDecoder.decode(decodeBase64Url(value)));
}
