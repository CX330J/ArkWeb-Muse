import { randomBytes, randomHex, sha256Hex, TokenCipher, encodeBase64Url } from './crypto.js';

export const PAIRING_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
export const PAIRING_ATTEMPT_WINDOW = 60;
export const PAIRING_ATTEMPT_LIMIT = 8;
export const PAIRING_LOCK_SECONDS = 300;
export const NOTIFY_TTL = 600;
export const NOTIFY_LOG_RETENTION = 7 * 86400;
export const GENERIC_BODY = '你有一条新的 Muse 通知。';

type D1Record = Record<string, unknown>;

interface DeviceRow extends D1Record {
  installation_id: string;
  credential_hash: string;
  push_token: string;
  enabled: number;
  show_body: number;
  created_at: number;
  token_updated_at: number;
  last_active_at: number;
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
  minute: number | null;
}

export interface NotifyStatus {
  registered: true;
  paired: boolean;
  enabled: boolean;
  showBody: boolean;
  lastNotificationAt: number;
  createdAt: number;
  tokenUpdatedAt: number;
  lastActiveAt: number;
}

export interface NotificationJob {
  deliveryId: string;
  installationId: string;
  token: string;
  title: string;
  body: string;
  threadId: string;
}

export type PairingClaim = { outcome: 'ok'; deviceKey: string } | {
  outcome: 'invalid_pairing' | 'rate_limited';
  deviceKey: '';
};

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
        token_updated_at = ?, last_active_at = ?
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
      `SELECT d.enabled, d.show_body, d.created_at, d.token_updated_at, d.last_active_at,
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
      'enabled' | 'show_body' | 'created_at' | 'token_updated_at' | 'last_active_at'> & {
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
      lastNotificationAt: row.last_notification_at,
      createdAt: row.created_at,
      tokenUpdatedAt: row.token_updated_at,
      lastActiveAt: row.last_active_at,
    };
  }

  public async setPreferences(
    installationId: string,
    credential: string,
    enabled: boolean,
    showBody: boolean,
    now: number,
  ): Promise<boolean> {
    const credentialHash = await this.credentialHash(credential);
    const result = await this.db.prepare(
      `UPDATE notify_devices SET enabled = ?, show_body = ?, last_active_at = ?
       WHERE installation_id = ? AND credential_hash = ?`,
    ).bind(enabled ? 1 : 0, showBody ? 1 : 0, now, installationId, credentialHash).run();
    if (result.meta.changes < 1) {
      return false;
    }
    if (!enabled) {
      await this.db.prepare(
        `UPDATE notify_outbox SET state = 'cancelled', title = '', body = '', thread_id = ''
         WHERE installation_id = ? AND state IN ('queued', 'sending')`,
      ).bind(installationId).run();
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
        `UPDATE notify_devices SET push_token = ?, token_updated_at = ?, last_active_at = ?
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

  private async pairingRateLimited(clientHash: string, now: number): Promise<boolean> {
    const row = await this.db.prepare(
      `SELECT window_started_at, attempts, locked_until
       FROM notify_pairing_attempts WHERE client_hash = ?`,
    ).bind(clientHash).first<PairingAttemptRow>();
    if (!row) {
      return false;
    }
    if (row.locked_until > now) {
      return true;
    }
    return row.window_started_at > now - PAIRING_ATTEMPT_WINDOW
      && row.attempts >= PAIRING_ATTEMPT_LIMIT;
  }

  private async recordPairingFailure(clientHash: string, now: number): Promise<void> {
    const row = await this.db.prepare(
      `SELECT window_started_at, attempts FROM notify_pairing_attempts
       WHERE client_hash = ?`,
    ).bind(clientHash).first<Pick<PairingAttemptRow, 'window_started_at' | 'attempts'>>();
    if (!row || row.window_started_at <= now - PAIRING_ATTEMPT_WINDOW) {
      await this.db.prepare(
        `INSERT INTO notify_pairing_attempts
         (client_hash, window_started_at, attempts, locked_until)
         VALUES (?, ?, 1, 0)
         ON CONFLICT (client_hash) DO UPDATE SET
           window_started_at = excluded.window_started_at,
           attempts = 1,
           locked_until = 0`,
      ).bind(clientHash, now).run();
      return;
    }
    const attempts = row.attempts + 1;
    const lockedUntil = attempts >= PAIRING_ATTEMPT_LIMIT ? now + PAIRING_LOCK_SECONDS : 0;
    await this.db.prepare(
      `UPDATE notify_pairing_attempts SET attempts = ?, locked_until = ?
       WHERE client_hash = ?`,
    ).bind(attempts, lockedUntil, clientHash).run();
  }

  public async claimPairing(code: string, now: number, clientKey: string): Promise<PairingClaim> {
    const clientHash = await this.clientHash(clientKey);
    if (await this.pairingRateLimited(clientHash, now)) {
      return { outcome: 'rate_limited', deviceKey: '' };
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
  ): Promise<{ status: 'ok' | 'invalid_credential' | 'notifications_disabled' | 'rate_limited'; job?: NotificationJob }> {
    const keyHash = await this.hash(deviceKey);
    const key = await this.db.prepare(
      `SELECT installation_id FROM notify_device_keys
       WHERE key_hash = ? AND scope = 'notify' AND revoked_at IS NULL`,
    ).bind(keyHash).first<{ installation_id: string }>();
    if (!key) {
      return { status: 'invalid_credential' };
    }
    const device = await this.db.prepare(
      `SELECT push_token, enabled, show_body FROM notify_devices WHERE installation_id = ?`,
    ).bind(key.installation_id).first<Pick<DeviceRow, 'push_token' | 'enabled' | 'show_body'>>();
    if (!device) {
      return { status: 'invalid_credential' };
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
    const counts = await this.db.prepare(
      `SELECT
         SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS daily,
         SUM(CASE WHEN created_at > ? THEN 1 ELSE 0 END) AS minute
       FROM notify_log WHERE installation_id = ?`,
    ).bind(now - 86400, now - 60, key.installation_id).first<CountRow>();
    if ((counts?.daily ?? 0) >= dailyLimit || (counts?.minute ?? 0) >= minuteLimit) {
      return { status: 'rate_limited' };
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
      },
    };
  }

  public async markSent(deliveryId: string): Promise<void> {
    await this.db.prepare(
      `UPDATE notify_outbox SET state = 'sent', title = '', body = '', thread_id = ''
       WHERE id = ? AND state = 'queued'`,
    ).bind(deliveryId).run();
    await this.db.prepare(
      `UPDATE notify_log SET result_code = 'sent' WHERE id = ?`,
    ).bind(deliveryId).run();
  }

  public async markFailed(deliveryId: string, providerCode = 'send_failed'): Promise<void> {
    const safeCode = /^[0-9]{8}$/.test(providerCode) ? providerCode : 'send_failed';
    await this.db.prepare(
      `UPDATE notify_outbox SET state = 'failed', title = '', body = '', thread_id = ''
       WHERE id = ? AND state = 'queued'`,
    ).bind(deliveryId).run();
    await this.db.prepare(
      'UPDATE notify_log SET result_code = ? WHERE id = ?',
    ).bind(safeCode, deliveryId).run();
  }
}
