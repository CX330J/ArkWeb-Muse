import { randomBytes, randomHex, sha256Hex, TokenCipher, encodeBase64Url } from './crypto.js';

export const PAIRING_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
export const PAIRING_ATTEMPT_WINDOW = 60;
export const PAIRING_ATTEMPT_LIMIT = 60;
export const NOTIFY_TTL = 600;
export const NOTIFY_DAILY_LIMIT = 100;
export const NOTIFY_HOURLY_LIMIT = 30;
export const NOTIFY_MINUTE_LIMIT = 5;
export const NOTIFY_LOG_RETENTION = 7 * 86400;
export const GENERIC_BODY = '你有一条新的 Muse 通知。';
export const FOREGROUND_TTL_MAX = 300;
export const LOCAL_READY_TTL_MAX = 180;
export const MAX_NOTIFY_ATTEMPTS = 4;
export const NOTIFY_LEASE_SECONDS = 60;
export type NotifySuppressionReason = 'foreground' | 'local_active';

export function retryDelaySeconds(attempt: number): number {
  return Math.min(300, 2 ** attempt);
}

type D1Record = Record<string, unknown>;

interface DeviceRow extends D1Record {
  installation_id: string;
  credential_hash: string;
  push_token: string;
  enabled: number;
  show_body: number;
  foreground_until: number;
  local_ready_until: number;
  created_at: number;
  token_updated_at: number;
  last_active_at: number;
  token_invalid_at: number | null;
  last_failure_code: string | null;
}

interface PairingRow extends D1Record {
  installation_id: string;
  expires_at: number;
  used_at: number | null;
}

interface PairingAttemptRow extends D1Record {
  window_started_at: number;
  attempts: number;
  locked_until: number;
}

interface CountRow extends D1Record {
  daily: number | null;
  hourly: number | null;
  minute: number | null;
  daily_oldest: number | null;
  hourly_oldest: number | null;
  minute_oldest: number | null;
}

export interface NotifyStatus {
  registered: true;
  paired: boolean;
  enabled: boolean;
  showBody: boolean;
  foregroundUntil: number;
  localReadyUntil: number;
  lastNotificationAt: number;
  createdAt: number;
  tokenUpdatedAt: number;
  lastActiveAt: number;
  tokenValid: boolean;
  lastFailureCode: string | null;
}

export interface NotificationJob {
  deliveryId: string;
  installationId: string;
  token: string;
  title: string;
  body: string;
  threadId: string;
  attempts: number;
  expiresAt: number;
}

export type PairingClaim = { outcome: 'ok'; deviceKey: string } | {
  outcome: 'invalid_pairing';
  deviceKey: '';
} | {
  outcome: 'rate_limited';
  deviceKey: '';
  retryAfterSeconds: number;
};

function clampPresenceTtl(value: number | null | undefined, maximum: number): number | null {
  if (value === undefined || value === null) {
    return null;
  }
  if (!Number.isInteger(value)) {
    throw new Error('invalid presence ttl');
  }
  return Math.max(0, Math.min(maximum, value));
}

export class NotifyStore {
  private readonly cipher: TokenCipher;

  public constructor(
    private readonly db: D1Database,
    encryptionKey: string,
  ) {
    this.cipher = new TokenCipher(encryptionKey);
  }

  public async hash(value: string): Promise<string> {
    return sha256Hex(value);
  }

  private async seal(field: string, key: string, value: string): Promise<string> {
    return this.cipher.encrypt(`notify_${field}`, key, value);
  }

  private async unseal(field: string, key: string, value: string): Promise<string> {
    return this.cipher.decrypt(`notify_${field}`, key, value);
  }

  private async credentialHash(credential: string): Promise<string> {
    return this.hash(credential);
  }

  private async clientHash(clientKey: string): Promise<string> {
    return this.hash((clientKey || 'unknown').slice(0, 256));
  }

  public async installationForCredential(credential: string): Promise<string | null> {
    const credentialHash = await this.credentialHash(credential);
    const row = await this.db.prepare(
      'SELECT installation_id FROM notify_devices WHERE credential_hash = ?',
    ).bind(credentialHash).first<{ installation_id: string }>();
    return row?.installation_id ?? null;
  }

  public async registerDevice(
    installationId: string,
    credential: string,
    token: string,
    enabled: boolean,
    showBody: boolean,
    now: number,
  ): Promise<boolean> {
    const credentialHash = await this.credentialHash(credential);
    const [current, credentialOwner] = await Promise.all([
      this.db.prepare(
        'SELECT credential_hash FROM notify_devices WHERE installation_id = ?',
      ).bind(installationId).first<{ credential_hash: string }>(),
      this.db.prepare(
        'SELECT installation_id FROM notify_devices WHERE credential_hash = ?',
      ).bind(credentialHash).first<{ installation_id: string }>(),
    ]);
    if (current && current.credential_hash !== credentialHash) {
      return false;
    }
    if (credentialOwner && credentialOwner.installation_id !== installationId) {
      return false;
    }
    const encryptedToken = await this.seal('token', installationId, token);
    if (!current) {
      await this.db.prepare(
        `INSERT INTO notify_devices
          (installation_id, credential_hash, push_token, enabled, show_body,
           created_at, token_updated_at, last_active_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
      ).bind(
        installationId,
        credentialHash,
        encryptedToken,
        enabled ? 1 : 0,
        showBody ? 1 : 0,
        now,
        now,
        now,
      ).run();
      return true;
    }
    await this.db.prepare(
      `UPDATE notify_devices SET push_token = ?, enabled = ?, show_body = ?,
        token_updated_at = ?, last_active_at = ?, token_invalid_at = NULL, last_failure_code = NULL
       WHERE installation_id = ? AND credential_hash = ?`,
    ).bind(
      encryptedToken,
      enabled ? 1 : 0,
      showBody ? 1 : 0,
      now,
      now,
      installationId,
      credentialHash,
    ).run();
    return true;
  }

  public async deviceStatus(
    installationId: string,
    credential: string,
  ): Promise<NotifyStatus | null> {
    const credentialHash = await this.credentialHash(credential);
    const row = await this.db.prepare(
      `SELECT d.enabled, d.show_body, d.foreground_until, d.local_ready_until,
        d.created_at, d.token_updated_at, d.last_active_at,
        d.token_invalid_at, d.last_failure_code,
        EXISTS (
          SELECT 1 FROM notify_device_keys k
          WHERE k.installation_id = d.installation_id AND k.revoked_at IS NULL
        ) AS paired,
        COALESCE((
          SELECT MAX(l.created_at) FROM notify_log l
          WHERE l.installation_id = d.installation_id AND l.result_code = 'sent'
        ), 0) AS last_notification_at
       FROM notify_devices d
       WHERE d.installation_id = ? AND d.credential_hash = ?`,
    ).bind(installationId, credentialHash).first<Pick<DeviceRow,
      'enabled' | 'show_body' | 'foreground_until' | 'local_ready_until'
      | 'created_at' | 'token_updated_at' | 'last_active_at'
      | 'token_invalid_at' | 'last_failure_code'> & {
        paired: number;
        last_notification_at: number;
      }>();
    if (!row) {
      return null;
    }
    return {
      registered: true,
      paired: row.paired === 1,
      enabled: row.enabled === 1,
      showBody: row.show_body === 1,
      foregroundUntil: row.foreground_until,
      localReadyUntil: row.local_ready_until,
      lastNotificationAt: row.last_notification_at,
      createdAt: row.created_at,
      tokenUpdatedAt: row.token_updated_at,
      lastActiveAt: row.last_active_at,
      tokenValid: row.token_invalid_at === null,
      lastFailureCode: row.last_failure_code,
    };
  }

  public async setPreferences(
    installationId: string,
    credential: string,
    enabled: boolean | null,
    showBody: boolean | null,
    now: number,
    foregroundTtlSeconds?: number | null,
    localReadyTtlSeconds?: number | null,
  ): Promise<boolean> {
    const credentialHash = await this.credentialHash(credential);
    const foregroundTtl = clampPresenceTtl(foregroundTtlSeconds, FOREGROUND_TTL_MAX);
    const localReadyTtl = clampPresenceTtl(localReadyTtlSeconds, LOCAL_READY_TTL_MAX);
    const nextForeground = foregroundTtl !== null && foregroundTtl > 0 ? now + foregroundTtl : 0;
    const nextLocalReady = localReadyTtl !== null && localReadyTtl > 0 ? now + localReadyTtl : 0;
    // Each supplied field is merged in one UPDATE so overlapping partial PATCHes
    // cannot overwrite each other with a stale read-modify-write snapshot.
    const result = await this.db.prepare(
      `UPDATE notify_devices SET
         enabled = CASE WHEN ? = 1 THEN ? ELSE enabled END,
         show_body = CASE WHEN ? = 1 THEN ? ELSE show_body END,
         foreground_until = CASE WHEN ? = 1 THEN ? ELSE foreground_until END,
         local_ready_until = CASE WHEN ? = 1 THEN ? ELSE local_ready_until END,
         last_active_at = ?
       WHERE installation_id = ? AND credential_hash = ?`,
    ).bind(
      enabled === null ? 0 : 1,
      enabled === true ? 1 : 0,
      showBody === null ? 0 : 1,
      showBody === true ? 1 : 0,
      foregroundTtl === null ? 0 : 1,
      nextForeground,
      localReadyTtl === null ? 0 : 1,
      nextLocalReady,
      now,
      installationId,
      credentialHash,
    ).run();
    if (result.meta.changes < 1) {
      return false;
    }
    if (enabled !== true) {
      await this.db.prepare(
        `UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = ''
         WHERE installation_id = ? AND state IN ('queued', 'sending')
           AND EXISTS (
             SELECT 1 FROM notify_devices
             WHERE installation_id = ? AND enabled = 0
           )`,
      ).bind(installationId, installationId).run();
    }
    return true;
  }

  private newPairingCode(): string {
    const bytes = randomBytes(8);
    let raw = '';
    for (const byte of bytes) {
      raw += PAIRING_ALPHABET[byte % PAIRING_ALPHABET.length];
    }
    return `${raw.slice(0, 4)}-${raw.slice(4)}`;
  }

  public async createPairing(
    credential: string,
    now: number,
    ttl: number,
    token?: string,
  ): Promise<{ code: string; expiresAt: number } | null> {
    const credentialHash = await this.credentialHash(credential);
    const device = await this.db.prepare(
      'SELECT installation_id FROM notify_devices WHERE credential_hash = ?',
    ).bind(credentialHash).first<{ installation_id: string }>();
    if (!device) {
      return null;
    }
    const installationId = device.installation_id;
    const code = this.newPairingCode();
    const codeHash = await this.hash(code);
    const expiresAt = now + ttl;
    const statements: D1PreparedStatement[] = [];
    if (token !== undefined) {
      statements.push(this.db.prepare(
        `UPDATE notify_devices SET push_token = ?, token_updated_at = ?, last_active_at = ?,
           token_invalid_at = NULL, last_failure_code = NULL
         WHERE installation_id = ? AND credential_hash = ?`,
      ).bind(await this.seal('token', installationId, token), now, now, installationId, credentialHash));
    }
    statements.push(this.db.prepare(
      `UPDATE notify_pairings SET used_at = ?
       WHERE installation_id = ? AND used_at IS NULL`,
    ).bind(now, installationId));
    statements.push(this.db.prepare(
      `INSERT INTO notify_pairings (code_hash, installation_id, created_at, expires_at)
       VALUES (?, ?, ?, ?)`,
    ).bind(codeHash, installationId, now, expiresAt));
    await this.db.batch(statements);
    return { code, expiresAt };
  }

  private async pairingRateLimited(
    clientHash: string,
    now: number,
  ): Promise<{ limited: boolean; retryAfterSeconds: number }> {
    const row = await this.db.prepare(
      `SELECT window_started_at, attempts, locked_until
       FROM notify_pairing_attempts WHERE client_hash = ?`,
    ).bind(clientHash).first<PairingAttemptRow>();
    let tokens = PAIRING_ATTEMPT_LIMIT;
    if (row && row.window_started_at > now - PAIRING_ATTEMPT_WINDOW) {
      if (row.locked_until > 0 && row.locked_until <= now) {
        tokens = Math.min(PAIRING_ATTEMPT_LIMIT, row.attempts + Math.max(0, now - row.locked_until));
      } else if (row.locked_until === 0) {
        tokens = Math.min(
          PAIRING_ATTEMPT_LIMIT,
          PAIRING_ATTEMPT_LIMIT - row.attempts + Math.max(0, now - row.window_started_at),
        );
      }
    }
    const limited = tokens < 1;
    return {
      limited,
      retryAfterSeconds: limited ? Math.max(1, Math.ceil(1 - tokens)) : 0,
    };
  }

  private async recordPairingFailure(clientHash: string, now: number): Promise<void> {
    await this.db.prepare(
      `INSERT INTO notify_pairing_attempts
       (client_hash, window_started_at, attempts, locked_until)
       VALUES (?, ?, ?, ?)
       ON CONFLICT (client_hash) DO UPDATE SET
         attempts = MAX(0, MIN(?, CASE
           WHEN notify_pairing_attempts.window_started_at <= excluded.window_started_at - ? THEN ?
           WHEN notify_pairing_attempts.locked_until > excluded.window_started_at THEN ?
           WHEN notify_pairing_attempts.locked_until > 0 THEN
             notify_pairing_attempts.attempts + MAX(0, excluded.window_started_at - notify_pairing_attempts.locked_until)
           ELSE
             ? - notify_pairing_attempts.attempts
             + MAX(0, excluded.window_started_at - notify_pairing_attempts.window_started_at)
         END) - 1),
         window_started_at = excluded.window_started_at,
         locked_until = excluded.locked_until`,
    ).bind(
      clientHash,
      now,
      PAIRING_ATTEMPT_LIMIT - 1,
      now,
      PAIRING_ATTEMPT_LIMIT,
      PAIRING_ATTEMPT_WINDOW,
      PAIRING_ATTEMPT_LIMIT,
      PAIRING_ATTEMPT_LIMIT,
      PAIRING_ATTEMPT_LIMIT,
    ).run();
  }

  public async claimPairing(code: string, now: number, clientKey: string): Promise<PairingClaim> {
    const clientHash = await this.clientHash(clientKey);
    const rateLimit = await this.pairingRateLimited(clientHash, now);
    if (rateLimit.limited) {
      return { outcome: 'rate_limited', deviceKey: '', retryAfterSeconds: rateLimit.retryAfterSeconds };
    }
    const codeHash = await this.hash(code);
    const pairing = await this.db.prepare(
      `SELECT installation_id, expires_at, used_at FROM notify_pairings
       WHERE code_hash = ?`,
    ).bind(codeHash).first<PairingRow>();
    if (!pairing || pairing.used_at !== null || pairing.expires_at < now) {
      await this.recordPairingFailure(clientHash, now);
      return { outcome: 'invalid_pairing', deviceKey: '' };
    }
    const marked = await this.db.prepare(
      `UPDATE notify_pairings SET used_at = ?
       WHERE code_hash = ? AND used_at IS NULL AND expires_at >= ?`,
    ).bind(now, codeHash, now).run();
    if (marked.meta.changes < 1) {
      await this.recordPairingFailure(clientHash, now);
      return { outcome: 'invalid_pairing', deviceKey: '' };
    }
    const deviceKey = encodeBase64Url(randomBytes(32));
    const keyHash = await this.hash(deviceKey);
    await this.db.batch([
      this.db.prepare(
        `UPDATE notify_device_keys SET revoked_at = ?
         WHERE installation_id = ? AND revoked_at IS NULL`,
      ).bind(now, pairing.installation_id),
      this.db.prepare(
        `INSERT INTO notify_device_keys
         (key_hash, installation_id, scope, created_at, last_used_at, revoked_at)
         VALUES (?, ?, 'notify', ?, 0, NULL)`,
      ).bind(keyHash, pairing.installation_id, now),
      this.db.prepare('DELETE FROM notify_pairing_attempts WHERE client_hash = ?').bind(clientHash),
    ]);
    return { outcome: 'ok', deviceKey };
  }

  public async revokeCurrentKey(
    installationId: string,
    credential: string,
    now: number,
  ): Promise<boolean> {
    const credentialHash = await this.credentialHash(credential);
    const device = await this.db.prepare(
      `SELECT installation_id FROM notify_devices
       WHERE installation_id = ? AND credential_hash = ?`,
    ).bind(installationId, credentialHash).first<{ installation_id: string }>();
    if (!device) {
      return false;
    }
    await this.db.prepare(
      `UPDATE notify_device_keys SET revoked_at = ?
       WHERE installation_id = ? AND revoked_at IS NULL`,
    ).bind(now, installationId).run();
    await this.db.prepare(
      `UPDATE notify_pairings SET used_at = ?
       WHERE installation_id = ? AND used_at IS NULL`,
    ).bind(now, installationId).run();
    await this.db.prepare(
      `UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = ''
       WHERE installation_id = ? AND state IN ('queued', 'sending')`,
    ).bind(installationId).run();
    return true;
  }

  public async enqueue(
    deviceKey: string,
    title: string,
    body: string,
    threadId: string,
    now: number,
    dailyLimit: number,
    minuteLimit: number,
    hourlyLimit: number = NOTIFY_HOURLY_LIMIT,
  ): Promise<{
    status: 'ok' | 'invalid_credential' | 'notifications_disabled' | 'device_token_invalid';
    job?: NotificationJob;
  } | {
    status: 'rate_limited';
    limit: number;
    retryAfterSeconds: number;
  } | {
    status: 'suppressed';
    reason: NotifySuppressionReason;
  }> {
    const keyHash = await this.hash(deviceKey);
    const key = await this.db.prepare(
      `SELECT installation_id FROM notify_device_keys
       WHERE key_hash = ? AND scope = 'notify' AND revoked_at IS NULL`,
    ).bind(keyHash).first<{ installation_id: string }>();
    if (!key) {
      return { status: 'invalid_credential' };
    }
    const device = await this.db.prepare(
      `SELECT push_token, enabled, show_body, token_invalid_at, foreground_until, local_ready_until
       FROM notify_devices WHERE installation_id = ?`,
    ).bind(key.installation_id).first<Pick<DeviceRow,
      'push_token' | 'enabled' | 'show_body' | 'token_invalid_at'
      | 'foreground_until' | 'local_ready_until'>>();
    if (!device) {
      return { status: 'invalid_credential' };
    }
    if (device.token_invalid_at !== null) {
      return { status: 'device_token_invalid' };
    }
    await this.db.prepare(
      'UPDATE notify_device_keys SET last_used_at = ? WHERE key_hash = ?',
    ).bind(now, keyHash).run();
    await this.db.prepare(
      'UPDATE notify_devices SET last_active_at = ? WHERE installation_id = ?',
    ).bind(now, key.installation_id).run();
    if (device.enabled !== 1) {
      return { status: 'notifications_disabled' };
    }
    // Presence suppression happens before quota accounting so a phone that
    // already showed the update locally never loses push budget.
    if (device.foreground_until > now) {
      return { status: 'suppressed', reason: 'foreground' };
    }
    if (device.local_ready_until > now) {
      return { status: 'suppressed', reason: 'local_active' };
    }
    const counts = await this.db.prepare(
      `SELECT
         SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS daily,
         SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS hourly,
         SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS minute,
         MIN(CASE WHEN created_at > ? THEN created_at END) AS daily_oldest,
         MIN(CASE WHEN created_at > ? THEN created_at END) AS hourly_oldest,
         MIN(CASE WHEN created_at > ? THEN created_at END) AS minute_oldest
       FROM notify_log WHERE installation_id = ?`,
    ).bind(
      now - 86400,
      now - 3600,
      now - 60,
      now - 86400,
      now - 3600,
      now - 60,
      key.installation_id,
    ).first<CountRow>();
    const daily = counts?.daily ?? 0;
    const hourly = counts?.hourly ?? 0;
    const minute = counts?.minute ?? 0;
    const dailyReset = daily >= dailyLimit
      ? Math.max(1, (counts?.daily_oldest ?? now) + 86400 - now)
      : 0;
    const hourlyReset = hourly >= hourlyLimit
      ? Math.max(1, (counts?.hourly_oldest ?? now) + 3600 - now)
      : 0;
    const minuteReset = minute >= minuteLimit
      ? Math.max(1, (counts?.minute_oldest ?? now) + 60 - now)
      : 0;
    let retryAfterSeconds = dailyReset;
    let limitedBy = dailyLimit;
    if (hourlyReset > retryAfterSeconds) {
      retryAfterSeconds = hourlyReset;
      limitedBy = hourlyLimit;
    }
    if (minuteReset > retryAfterSeconds) {
      retryAfterSeconds = minuteReset;
      limitedBy = minuteLimit;
    }
    if (retryAfterSeconds > 0) {
      return { status: 'rate_limited', limit: limitedBy, retryAfterSeconds };
    }
    const deliveryId = randomHex(16);
    const safeBody = device.show_body === 1 ? body : GENERIC_BODY;
    await this.db.prepare(
      `INSERT INTO notify_outbox
       (id, installation_id, title, body, thread_id, state, created_at, expires_at, next_at)
       VALUES (?, ?, ?, ?, ?, 'queued', ?, ?, ?)`,
    ).bind(
      deliveryId,
      key.installation_id,
      await this.seal('title', deliveryId, title),
      await this.seal('body', deliveryId, safeBody),
      threadId,
      now,
      now + NOTIFY_TTL,
      now,
    ).run();
    await this.db.prepare(
      `INSERT INTO notify_log
       (id, installation_id, title_hash, thread_id, result_code, created_at)
       VALUES (?, ?, ?, ?, 'queued', ?)`,
    ).bind(deliveryId, key.installation_id, await this.hash(title), threadId, now).run();
    await this.db.prepare(
      'DELETE FROM notify_log WHERE created_at <= ?',
    ).bind(now - NOTIFY_LOG_RETENTION).run();
    return {
      status: 'ok',
      job: {
        deliveryId,
        installationId: key.installation_id,
        token: await this.unseal('token', key.installation_id, device.push_token),
        title,
        body: safeBody,
        threadId,
        attempts: 0,
        expiresAt: now + NOTIFY_TTL,
      },
    };
  }

  public async dueNotifications(now: number, limit = 10): Promise<NotificationJob[]> {
    await this.db.batch([
      this.db.prepare(
        `UPDATE notify_log SET result_code = 'expired'
         WHERE id IN (SELECT id FROM notify_outbox
                      WHERE state = 'queued' AND expires_at <= ? AND next_at <= ?)`,
      ).bind(now, now),
      this.db.prepare(
        `UPDATE notify_outbox SET state = 'failed', title = '', body = '', thread_id = ''
         WHERE state = 'queued' AND expires_at <= ? AND next_at <= ?`,
      ).bind(now, now),
      this.db.prepare(
        `UPDATE notify_log SET result_code = 'send_failed'
         WHERE id IN (SELECT id FROM notify_outbox
                      WHERE state = 'queued' AND attempts >= ? AND next_at <= ?)`,
      ).bind(MAX_NOTIFY_ATTEMPTS, now),
      this.db.prepare(
        `UPDATE notify_outbox SET state = 'failed', title = '', body = '', thread_id = ''
         WHERE state = 'queued' AND attempts >= ? AND next_at <= ?`,
      ).bind(MAX_NOTIFY_ATTEMPTS, now),
    ]);
    const result = await this.db.prepare(
      `SELECT o.id, o.installation_id, o.title, o.body, o.thread_id, o.attempts, o.expires_at,
              d.push_token
       FROM notify_outbox o
       JOIN notify_devices d ON d.installation_id = o.installation_id
       WHERE o.state = 'queued' AND o.next_at <= ? AND o.expires_at > ?
         AND o.attempts < ? AND d.enabled = 1
         AND d.foreground_until <= ? AND d.local_ready_until <= ?
       ORDER BY o.next_at, o.created_at LIMIT ?`,
    ).bind(now, now, MAX_NOTIFY_ATTEMPTS, now, now, limit).all<{
      id: string;
      installation_id: string;
      title: string;
      body: string;
      thread_id: string;
      attempts: number;
      expires_at: number;
      push_token: string;
    }>();
    const jobs: NotificationJob[] = [];
    for (const row of result.results ?? []) {
      jobs.push({
        deliveryId: row.id,
        installationId: row.installation_id,
        token: await this.unseal('token', row.installation_id, row.push_token),
        title: await this.unseal('title', row.id, row.title),
        body: await this.unseal('body', row.id, row.body),
        threadId: row.thread_id,
        attempts: row.attempts,
        expiresAt: row.expires_at,
      });
    }
    return jobs;
  }

  public async claimNotification(
    deliveryId: string,
    expectedAttempts: number,
    now: number,
  ): Promise<boolean> {
    const result = await this.db.prepare(
      `UPDATE notify_outbox SET attempts = attempts + 1, next_at = ?
       WHERE id = ? AND state = 'queued' AND attempts = ? AND next_at <= ? AND expires_at > ?`,
    ).bind(now + NOTIFY_LEASE_SECONDS, deliveryId, expectedAttempts, now, now).run();
    return result.meta.changes > 0;
  }

  public async markSent(deliveryId: string, attempt?: number): Promise<void> {
    const outbox = this.db.prepare(
      `UPDATE notify_outbox SET state = 'sent', title = '', body = '', thread_id = ''
       WHERE id = ? AND state = 'queued'${attempt === undefined ? '' : ' AND attempts = ?'}`,
    );
    const log = attempt === undefined
      ? this.db.prepare('UPDATE notify_log SET result_code = \'sent\' WHERE id = ?').bind(deliveryId)
      : this.db.prepare(
        `UPDATE notify_log SET result_code = 'sent'
         WHERE id = ? AND EXISTS (
           SELECT 1 FROM notify_outbox WHERE id = ? AND state = 'sent' AND attempts = ?
         )`,
      ).bind(deliveryId, deliveryId, attempt);
    const device = attempt === undefined
      ? this.db.prepare(
        `UPDATE notify_devices SET token_invalid_at = NULL, last_failure_code = NULL
         WHERE installation_id = (SELECT installation_id FROM notify_outbox WHERE id = ?)`,
      ).bind(deliveryId)
      : this.db.prepare(
        `UPDATE notify_devices SET token_invalid_at = NULL, last_failure_code = NULL
         WHERE installation_id = (
           SELECT installation_id FROM notify_outbox WHERE id = ? AND state = 'sent' AND attempts = ?
         )`,
      ).bind(deliveryId, attempt);
    await this.db.batch([
      attempt === undefined ? outbox.bind(deliveryId) : outbox.bind(deliveryId, attempt),
      log,
      device,
    ]);
  }

  public async markRetry(
    deliveryId: string,
    providerCode: string,
    attempt: number,
    now: number): Promise<void> {
    const safeCode = /^[0-9]{8}$/.test(providerCode) || /^[a-z0-9_]{1,64}$/.test(providerCode)
      ? providerCode
      : 'retrying';
    await this.db.batch([
      this.db.prepare(
        `UPDATE notify_outbox SET state = 'queued', next_at = ?
         WHERE id = ? AND state = 'queued' AND attempts = ?`,
      ).bind(now + retryDelaySeconds(attempt), deliveryId, attempt),
      this.db.prepare(
        `UPDATE notify_log SET result_code = ?
         WHERE id = ? AND EXISTS (
           SELECT 1 FROM notify_outbox WHERE id = ? AND state = 'queued' AND attempts = ?
         )`,
      ).bind(safeCode, deliveryId, deliveryId, attempt),
    ]);
  }

  public async markFailed(
    deliveryId: string,
    providerCode: string,
    now: number,
    attempt?: number,
  ): Promise<void> {
    const safeCode = /^[0-9]{8}$/.test(providerCode) ? providerCode : 'send_failed';
    const outbox = this.db.prepare(
      `UPDATE notify_outbox SET state = 'failed', title = '', body = '', thread_id = ''
       WHERE id = ? AND state = 'queued'${attempt === undefined ? '' : ' AND attempts = ?'}`,
    );
    const log = attempt === undefined
      ? this.db.prepare('UPDATE notify_log SET result_code = ? WHERE id = ?').bind(safeCode, deliveryId)
      : this.db.prepare(
        `UPDATE notify_log SET result_code = ?
         WHERE id = ? AND EXISTS (
           SELECT 1 FROM notify_outbox WHERE id = ? AND state = 'failed' AND attempts = ?
         )`,
      ).bind(safeCode, deliveryId, deliveryId, attempt);
    const device = attempt === undefined
      ? this.db.prepare(
        `UPDATE notify_devices SET last_failure_code = ?,
           token_invalid_at = CASE WHEN ? = '80300007' THEN ? ELSE token_invalid_at END
         WHERE installation_id = (SELECT installation_id FROM notify_outbox WHERE id = ?)`,
      ).bind(safeCode, safeCode, now, deliveryId)
      : this.db.prepare(
        `UPDATE notify_devices SET last_failure_code = ?,
           token_invalid_at = CASE WHEN ? = '80300007' THEN ? ELSE token_invalid_at END
         WHERE installation_id = (
           SELECT installation_id FROM notify_outbox WHERE id = ? AND state = 'failed' AND attempts = ?
         )`,
      ).bind(safeCode, safeCode, now, deliveryId, attempt);
    await this.db.batch([
      attempt === undefined ? outbox.bind(deliveryId) : outbox.bind(deliveryId, attempt),
      log,
      device,
    ]);
  }
}
