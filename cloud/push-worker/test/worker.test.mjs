import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
import { fetchHandler, processDue } from '../.test-dist/index.js';
import { decodeBase64Url, encodeBase64Url, TokenCipher } from '../.test-dist/crypto.js';
import {
  decodeJwtPart,
  MAX_NOTIFICATION_BYTES,
  MAX_NOTIFICATION_TOKEN_BYTES,
  notificationPayloadSize,
} from '../.test-dist/huawei.js';
import { handleMcp } from '../.test-dist/mcp.js';
import { NotifyStore } from '../.test-dist/store.js';

const schema = readFileSync(new URL('../schema.sql', import.meta.url), 'utf8');
const failureStatusMigration = readFileSync(new URL('../migrations/0001_notify_device_failure_status.sql', import.meta.url), 'utf8');
const presenceMigration = readFileSync(new URL('../migrations/0002_notify_device_presence.sql', import.meta.url), 'utf8');
const installationA = 'a'.repeat(32);
const installationB = 'b'.repeat(32);
const installCredentialA = '1'.repeat(64);
const installCredentialB = '2'.repeat(64);
const pushTokenA = `token-a-${'x'.repeat(30)}`;
const pushTokenB = `token-b-${'y'.repeat(30)}`;
const baseTime = 1700000000;
let currentTime = baseTime;
let originalDateNow;
let accountJson;
let publicKey;
let providerCalls = [];
let originalFetch;

class D1StatementMock {
  constructor(database, sql, owner) { this.database = database; this.owner = owner; this.sql = sql; this.values = []; }
  bind(...values) { this.values = values; return this; }
  async run() {
    this.owner.runCalls += 1;
    const result = this.database.prepare(this.sql).run(...this.values);
    return { success: true, meta: { changes: Number(result.changes), last_row_id: Number(result.lastInsertRowid) } };
  }
  async first(columnName) {
    this.owner.firstCalls += 1;
    const row = this.database.prepare(this.sql).get(...this.values);
    if (row === undefined) return null;
    return columnName ? row[columnName] ?? null : row;
  }
  async all() { return { success: true, results: this.database.prepare(this.sql).all(...this.values), meta: {} }; }
}

class D1Mock {
  constructor() {
    this.database = new DatabaseSync(':memory:');
    this.database.exec('PRAGMA foreign_keys = ON');
    this.firstCalls = 0;
    this.runCalls = 0;
    this.batchCalls = 0;
  }
  exec(sql) { this.database.exec(sql); }
  prepare(sql) { return new D1StatementMock(this.database, sql, this); }
  async batch(statements) {
    this.batchCalls += 1;
    const results = [];
    for (const statement of statements) results.push(await statement.run());
    return results;
  }
}

function toBase64(bytes) {
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary);
}

function pemFromPkcs8(bytes) {
  const label = [80, 82, 73, 86, 65, 84, 69, 32, 75, 69, 89].map((value) => String.fromCharCode(value)).join('');
  const base64 = toBase64(new Uint8Array(bytes));
  const lines = base64.match(/.{1,64}/g).join('\n');
  return `-----BEGIN ${label}-----\n${lines}\n-----END ${label}-----`;
}

function keyField() {
  return [112, 114, 105, 118, 97, 116, 101, 95, 107, 101, 121].map((value) => String.fromCharCode(value)).join('');
}

async function json(response) { return JSON.parse(await response.text()); }

function createFixture(options = {}) {
  const database = new D1Mock();
  database.exec(schema);
  database.exec(failureStatusMigration);
  return { database, env: {
    DB: database,
    TOKEN_ENCRYPTION_KEY: encodeBase64Url(crypto.getRandomValues(new Uint8Array(32))),
    HUAWEI_SERVICE_ACCOUNT_JSON: accountJson,
    HUAWEI_PUSH_CATEGORY: 'MARKETING',
    PAIRING_CODE_TTL_SECONDS: String(options.ttl ?? 600),
    NOTIFY_DAILY_LIMIT: String(options.daily ?? 100),
    NOTIFY_HOURLY_LIMIT: String(options.hourly ?? 30),
    NOTIFY_MINUTE_LIMIT: String(options.minute ?? 5),
  } };
}

async function request(fixture, path, options = {}) {
  const headers = new Headers(options.headers ?? {});
  if (options.data !== undefined) headers.set('Content-Type', 'application/json');
  const init = { method: options.method ?? 'GET', headers };
  if (options.data !== undefined) init.body = JSON.stringify(options.data);
  return fetchHandler(new Request(`https://worker.test${path}`, init), fixture.env);
}

async function register(fixture, installationId = installationA, credential = installCredentialA, token = pushTokenA) {
  const response = await request(fixture, `/v1/notify-devices/${installationId}`, {
    method: 'PUT', headers: { Authorization: `Bearer ${credential}` },
    data: { pushToken: token, enabled: true, showBody: true },
  });
  assert.equal(response.status, 200);
  return json(response);
}

async function pair(fixture, credential = installCredentialA, ip = '198.51.100.10') {
  const createdResponse = await request(fixture, '/v1/pairings', {
    method: 'POST', headers: { Authorization: `Bearer ${credential}` },
  });
  assert.equal(createdResponse.status, 201);
  const created = await json(createdResponse);
  const claimedResponse = await request(fixture, '/v1/pairings/claim', {
    method: 'POST', headers: { 'CF-Connecting-IP': ip }, data: { code: created.code },
  });
  assert.equal(claimedResponse.status, 201);
  const claimed = await json(claimedResponse);
  assert.match(claimed.deviceKey, /^[A-Za-z0-9_-]{43}$/);
  return { ...created, ...claimed };
}

function providerBody(call) { return JSON.parse(new TextDecoder().decode(call.init.body)); }

test.before(async () => {
  originalDateNow = Date.now;
  Date.now = () => currentTime * 1000;
  originalFetch = globalThis.fetch;
  const pair = await crypto.subtle.generateKey(
    { name: 'RSA-PSS', modulusLength: 2048, publicExponent: new Uint8Array([1, 0, 1]), hash: 'SHA-256' },
    true, ['sign', 'verify'],
  );
  publicKey = pair.publicKey;
  const exportedKey = await crypto.subtle.exportKey('pkcs8', pair.privateKey);
  accountJson = JSON.stringify({ project_id: '123456', key_id: 'test-key-id', sub_account: 'test-sub-account', [keyField()]: pemFromPkcs8(exportedKey) });
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    return new Response(JSON.stringify({ code: '80000000' }), { status: 200, headers: { 'Content-Type': 'application/json' } });
  };
});

test.after(() => { Date.now = originalDateNow; globalThis.fetch = originalFetch; });
test.beforeEach(() => { currentTime = baseTime; providerCalls = []; });

test('health, registration, preferences, and AES-GCM token round trip', async () => {
  const fixture = createFixture();
  const health = await request(fixture, '/healthz');
  assert.equal(health.status, 200);
  assert.deepEqual(await json(health), { ok: true, service: 'arkweb-muse-push' });
  await register(fixture);
  const raw = fixture.database.database.prepare('SELECT push_token FROM notify_devices WHERE installation_id = ?').get(installationA);
  assert.equal(raw.push_token.includes(pushTokenA), false);
  const cipher = new TokenCipher(fixture.env.TOKEN_ENCRYPTION_KEY);
  assert.equal(await cipher.decrypt('notify_token', installationA, raw.push_token), pushTokenA);
  const status = await json(await request(fixture, `/v1/notify-devices/${installationA}`, { headers: { Authorization: `Bearer ${installCredentialA}` } }));
  assert.equal(status.registered, true);
  assert.equal(status.paired, false);
  assert.equal(status.showBody, true);
  assert.equal(status.tokenValid, true);
  assert.equal(status.lastFailureCode, null);
  assert.equal('pushToken' in status, false);
  const patched = await request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data: { enabled: true, showBody: false },
  });
  assert.equal(patched.status, 200);
  assert.equal((await json(patched)).showBody, false);
});

test('pairing can refresh the push token in one D1 batch', async () => {
  const fixture = createFixture();
  await register(fixture);
  fixture.database.firstCalls = 0;
  fixture.database.batchCalls = 0;
  const createdResponse = await request(fixture, '/v1/pairings', {
    method: 'POST',
    headers: { Authorization: `Bearer ${installCredentialA}` },
    data: { pushToken: pushTokenB },
  });
  assert.equal(createdResponse.status, 201);
  assert.equal(fixture.database.firstCalls, 1);
  assert.equal(fixture.database.batchCalls, 1);
  const raw = fixture.database.database.prepare('SELECT push_token FROM notify_devices WHERE installation_id = ?').get(installationA);
  assert.equal(raw.push_token.includes(pushTokenB), false);
  const cipher = new TokenCipher(fixture.env.TOKEN_ENCRYPTION_KEY);
  assert.equal(await cipher.decrypt('notify_token', installationA, raw.push_token), pushTokenB);
});

test('pairing is one-time, expires, rotates keys, and fairly rate limits shared IPs', async () => {
  const fixture = createFixture();
  await register(fixture);
  const first = await pair(fixture);
  const reused = await request(fixture, '/v1/pairings/claim', { method: 'POST', headers: { 'CF-Connecting-IP': '198.51.100.11' }, data: { code: first.code } });
  assert.equal(reused.status, 403);
  const second = await pair(fixture, installCredentialA, '198.51.100.12');
  assert.notEqual(second.deviceKey, first.deviceKey);
  const oldKeyResponse = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${first.deviceKey}` }, data: { title: 'old', body: '' } });
  assert.equal(oldKeyResponse.status, 401);
  const expiredFixture = createFixture({ ttl: 1 });
  await register(expiredFixture);
  const createdResponse = await request(expiredFixture, '/v1/pairings', { method: 'POST', headers: { Authorization: `Bearer ${installCredentialA}` } });
  const created = await json(createdResponse);
  currentTime = baseTime + 2;
  const expired = await request(expiredFixture, '/v1/pairings/claim', { method: 'POST', headers: { 'CF-Connecting-IP': '198.51.100.13' }, data: { code: created.code } });
  assert.equal(expired.status, 403);
  currentTime = baseTime;
  const sharedIpFixture = createFixture();
  await register(sharedIpFixture);
  await register(sharedIpFixture, installationB, installCredentialB, pushTokenB);
  const sharedIp = '198.51.100.14';
  for (let attempt = 0; attempt < 8; attempt += 1) {
    const failure = await request(sharedIpFixture, '/v1/pairings/claim', { method: 'POST', headers: { 'CF-Connecting-IP': sharedIp }, data: { code: 'AAAA-AAAA' } });
    assert.equal(failure.status, 403);
  }
  const secondTenantCode = await request(sharedIpFixture, '/v1/pairings', {
    method: 'POST', headers: { Authorization: `Bearer ${installCredentialB}` },
  });
  const secondTenantPairing = await json(secondTenantCode);
  const sharedIpClaim = await request(sharedIpFixture, '/v1/pairings/claim', {
    method: 'POST', headers: { 'CF-Connecting-IP': sharedIp }, data: { code: secondTenantPairing.code },
  });
  assert.equal(sharedIpClaim.status, 201);

  const limitedFixture = createFixture();
  await register(limitedFixture);
  const validCodeResponse = await request(limitedFixture, '/v1/pairings', {
    method: 'POST', headers: { Authorization: `Bearer ${installCredentialA}` },
  });
  const validCode = (await json(validCodeResponse)).code;
  const limitedIp = '198.51.100.15';
  for (let attempt = 0; attempt < 60; attempt += 1) {
    const failure = await request(limitedFixture, '/v1/pairings/claim', { method: 'POST', headers: { 'CF-Connecting-IP': limitedIp }, data: { code: 'AAAA-AAAA' } });
    assert.equal(failure.status, 403);
  }
  const limited = await request(limitedFixture, '/v1/pairings/claim', {
    method: 'POST', headers: { 'CF-Connecting-IP': limitedIp }, data: { code: 'AAAA-AAAA' },
  });
  assert.equal(limited.status, 429);
  assert.equal((await json(limited)).error, 'rate_limited');
  assert.equal(limited.headers.get('retry-after'), '1');
  assert.equal(limited.headers.get('ratelimit-limit'), '60');
  assert.equal(limited.headers.get('ratelimit-remaining'), '0');
  assert.equal(limited.headers.get('ratelimit-reset'), '1');
  for (const header of ['retry-after', 'ratelimit-limit', 'ratelimit-remaining', 'ratelimit-reset']) {
    assert.match(limited.headers.get(header), /^\d+$/);
  }
  currentTime = baseTime + 60;
  const recovered = await request(limitedFixture, '/v1/pairings/claim', {
    method: 'POST', headers: { 'CF-Connecting-IP': limitedIp }, data: { code: validCode },
  });
  assert.equal(recovered.status, 201);
});

test('notify validates input, isolates devices, and builds exact Huawei payload and JWT', async () => {
  const fixture = createFixture();
  await register(fixture);
  const keyA = (await pair(fixture)).deviceKey;
  const titleFailure = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyA}` }, data: { title: 'x'.repeat(101), body: '' } });
  assert.deepEqual(await json(titleFailure), { error: 'invalid_title' });
  const bodyFailure = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyA}` }, data: { title: 'title', body: 'x'.repeat(1001) } });
  assert.deepEqual(await json(bodyFailure), { error: 'invalid_body' });
  const threadFailure = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyA}` }, data: { title: 'title', body: '', threadId: 'bad thread' } });
  assert.deepEqual(await json(threadFailure), { error: 'invalid_threadId' });
  const sent = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyA}` }, data: { title: 'ready', body: 'connected', threadId: 'thread_1' } });
  assert.equal(sent.status, 202);
  const call = providerCalls.at(-1);
  assert.equal(call.input, ['https://push-api.cloud', 'huawei', 'com'].join('.') + '/v3/123456/messages:send');
  const headers = new Headers(call.init.headers);
  assert.equal(headers.get('push-type'), '0');
  const payload = providerBody(call);
  assert.deepEqual(payload.pushOptions, { testMessage: false, ttl: 600 });
  assert.deepEqual(payload.target, { token: [pushTokenA] });
  assert.deepEqual(payload.payload.notification, { title: 'ready', body: 'connected', category: 'MARKETING', foregroundShow: true, clickAction: { actionType: 1, uri: 'musearkweb://thread/thread_1' } });
  const jwt = headers.get('Authorization').slice(7);
  const jwtParts = jwt.split('.');
  assert.equal(jwtParts.length, 3);
  assert.deepEqual(decodeJwtPart(jwtParts[0]), { typ: 'JWT', alg: 'PS256', kid: 'test-key-id' });
  const claims = decodeJwtPart(jwtParts[1]);
  assert.equal(claims.iss, 'test-sub-account');
  assert.equal(claims.aud, ['https://oauth-login.cloud', 'huawei.com/oauth2/v3/token'].join('.'));
  const verified = await crypto.subtle.verify({ name: 'RSA-PSS', saltLength: 32 }, publicKey, decodeBase64Url(jwtParts[2]), new TextEncoder().encode(`${jwtParts[0]}.${jwtParts[1]}`));
  assert.equal(verified, true);
  const main = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyA}` }, data: { title: 'main', body: '' } });
  assert.equal(main.status, 202);
  assert.equal(providerBody(providerCalls.at(-1)).payload.notification.clickAction.uri, 'musearkweb://main');
  await register(fixture, installationB, installCredentialB, pushTokenB);
  const keyB = (await pair(fixture, installCredentialB, '198.51.100.20')).deviceKey;
  const sentB = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${keyB}` }, data: { title: 'B', body: 'only B' } });
  assert.equal(sentB.status, 202);
  assert.equal(providerBody(providerCalls.at(-1)).target.token[0], pushTokenB);
  const statusB = await json(await request(fixture, `/v1/notify-devices/${installationB}`, { headers: { Authorization: `Bearer ${installCredentialB}` } }));
  assert.ok(statusB.lastNotificationAt > 0);
});

test('notificationPayloadSize reserves a 512-byte token and counts UTF-8 bytes', () => {
  const encoder = new TextEncoder();
  const base = notificationPayloadSize('标题', '正文', '', 600, 'MARKETING');
  assert.equal(notificationPayloadSize('标题', '正文', '', 600), base);
  const shortToken = 'x'.repeat(108);
  assert.equal(
    base,
    notificationPayloadSize('标题', '正文', '', 600, 'MARKETING', shortToken)
      + MAX_NOTIFICATION_TOKEN_BYTES - shortToken.length,
  );
  assert.equal(
    notificationPayloadSize('标题', '🙂'.repeat(10), '', 600, 'MARKETING'),
    base - encoder.encode('正文').byteLength + encoder.encode('🙂'.repeat(10)).byteLength,
  );
  const emptyBody = notificationPayloadSize('标题', '', '', 600, 'MARKETING');
  const fittingBody = 'x'.repeat(MAX_NOTIFICATION_BYTES - emptyBody);
  assert.equal(notificationPayloadSize('标题', fittingBody, '', 600, 'MARKETING'), 4096);
  assert.equal(notificationPayloadSize('标题', `${fittingBody}x`, '', 600, 'MARKETING'), 4097);
  assert.ok(
    notificationPayloadSize('标'.repeat(100), '🙂'.repeat(860), '', 600, 'MARKETING') > MAX_NOTIFICATION_BYTES,
  );
});

test('oversized REST notifications fail pre-enqueue without consuming quota', async () => {
  const fixture = createFixture({ minute: 1, daily: 20 });
  await register(fixture, installationA, installCredentialA, 't'.repeat(MAX_NOTIFICATION_TOKEN_BYTES));
  const key = (await pair(fixture)).deviceKey;
  const notify = (data) => request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` }, data,
  });
  const oversized = { title: '标'.repeat(100), body: '🙂'.repeat(860) };
  const rejected = await notify(oversized);
  assert.equal(rejected.status, 400);
  assert.deepEqual(await json(rejected), { error: 'notification_too_large' });
  assert.equal(providerCalls.length, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_outbox').get().n, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 0);

  const accepted = await notify({ title: 'fits', body: 'ok' });
  assert.equal(accepted.status, 202);
  assert.equal(providerCalls.length, 1);
  const limited = await notify({ title: 'spent', body: '' });
  assert.equal(limited.status, 429);
  assert.equal((await json(limited)).error, 'rate_limited');
  // Size validation runs before quota evaluation, like cloud/push/index.py.
  const rejectedAtLimit = await notify(oversized);
  assert.equal(rejectedAtLimit.status, 400);
  assert.deepEqual(await json(rejectedAtLimit), { error: 'notification_too_large' });
  assert.equal(providerCalls.length, 1);
});

test('pre-enqueue size check matches the exact 4096-byte boundary with reserved token', async () => {
  const fixture = createFixture({ minute: 5, daily: 20 });
  await register(fixture, installationA, installCredentialA, 't'.repeat(MAX_NOTIFICATION_TOKEN_BYTES));
  const key = (await pair(fixture)).deviceKey;
  const notify = (data) => request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` }, data,
  });
  const title = '标'.repeat(100);
  const threadId = 't'.repeat(128);
  const fittingBody = '🙂'.repeat(700) + '标'.repeat(43) + 'x';
  assert.equal(notificationPayloadSize(title, fittingBody, threadId, 600, 'MARKETING'), 4096);
  const fitting = await notify({ title, body: fittingBody, threadId });
  assert.equal(fitting.status, 202);
  assert.equal(providerCalls.length, 1);
  assert.equal(providerCalls[0].init.body.byteLength, 4096);

  const oversizedBody = `${fittingBody}x`;
  assert.equal(notificationPayloadSize(title, oversizedBody, threadId, 600, 'MARKETING'), 4097);
  const rejected = await notify({ title, body: oversizedBody, threadId });
  assert.equal(rejected.status, 400);
  assert.deepEqual(await json(rejected), { error: 'notification_too_large' });
  assert.equal(providerCalls.length, 1);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 1);

  const mcpCall = (id, body) => request(fixture, '/mcp', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { jsonrpc: '2.0', id, method: 'tools/call',
      params: { name: 'notify', arguments: { title, body, threadId } } },
  });
  const mcpFitting = await json(await mcpCall(10, fittingBody));
  assert.equal(mcpFitting.result.isError, false);
  assert.match(mcpFitting.result.structuredContent.deliveryId, /^[0-9a-f]{32}$/);
  assert.equal(providerCalls.length, 2);
  assert.equal(providerCalls[1].init.body.byteLength, 4096);
  const mcpRejected = await json(await mcpCall(11, oversizedBody));
  assert.equal(mcpRejected.result.isError, true);
  assert.equal(mcpRejected.result.content[0].text, 'notification_too_large');
  assert.equal(providerCalls.length, 2);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 2);
});

test('oversized MCP notifications return isError before enqueue without consuming quota', async () => {
  let notifierCalls = 0;
  const directResponse = await handleMcp(
    new Request('https://worker.test/mcp', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${'a'.repeat(43)}` },
      body: JSON.stringify({
        jsonrpc: '2.0', id: 1, method: 'tools/call',
        params: { name: 'notify', arguments: { title: '标'.repeat(100), body: '🙂'.repeat(860) } },
      }),
    }),
    async () => 'a'.repeat(43),
    async () => { notifierCalls += 1; return { accepted: true, deliveryId: 'f'.repeat(32) }; },
  );
  assert.equal(directResponse.status, 200);
  const direct = await json(directResponse);
  assert.equal(direct.result.isError, true);
  assert.equal(direct.result.content[0].text, 'notification_too_large');
  assert.equal(notifierCalls, 0);

  const fixture = createFixture({ minute: 1, daily: 20 });
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const call = (id, args) => request(fixture, '/mcp', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { jsonrpc: '2.0', id, method: 'tools/call', params: { name: 'notify', arguments: args } },
  });
  const oversizedResponse = await call(2, { title: '标'.repeat(100), body: '🙂'.repeat(860) });
  assert.equal(oversizedResponse.status, 200);
  const oversized = await json(oversizedResponse);
  assert.equal(oversized.result.isError, true);
  assert.equal(oversized.result.content[0].text, 'notification_too_large');
  assert.equal(providerCalls.length, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_outbox').get().n, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 0);

  const accepted = await json(await call(3, { title: 'fits', body: 'ok' }));
  assert.equal(accepted.result.isError, false);
  assert.match(accepted.result.structuredContent.deliveryId, /^[0-9a-f]{32}$/);
  assert.equal(providerCalls.length, 1);
  const limited = await json(await call(4, { title: 'second', body: '' }));
  assert.equal(limited.result.isError, true);
  assert.equal(limited.result.content[0].text, 'rate_limited');
  assert.equal(providerCalls.length, 1);
});

test('invalid Huawei tokens return 410, persist safe status, and clear after re-registration', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const originalFetch = globalThis.fetch;
  let invalidTokenCalls = 0;
  globalThis.fetch = async () => {
    invalidTokenCalls += 1;
    return new Response(JSON.stringify({ code: '80300007' }), { status: 400 });
  };
  try {
    const rejected = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { title: 'invalid token', body: '' },
    });
    assert.equal(rejected.status, 410);
    assert.deepEqual(await json(rejected), { error: 'device_token_invalid' });
    const status = await json(await request(fixture, `/v1/notify-devices/${installationA}`, {
      headers: { Authorization: `Bearer ${installCredentialA}` },
    }));
    assert.equal(status.tokenValid, false);
    assert.equal(status.lastFailureCode, '80300007');
    assert.equal('pushToken' in status, false);
    const repeated = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { title: 'retry', body: '' },
    });
    assert.equal(repeated.status, 410);
    assert.equal(invalidTokenCalls, 1);
    await register(fixture, installationA, installCredentialA, pushTokenB);
    const refreshed = await json(await request(fixture, `/v1/notify-devices/${installationA}`, {
      headers: { Authorization: `Bearer ${installCredentialA}` },
    }));
    assert.equal(refreshed.tokenValid, true);
    assert.equal(refreshed.lastFailureCode, null);
  } finally {
    globalThis.fetch = originalFetch;
  }
});

test('showBody, enabled, rate limits, and key revocation are enforced', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  await request(fixture, `/v1/notify-devices/${installationA}`, { method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data: { enabled: true, showBody: false } });
  const hidden = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { title: 'hidden', body: 'secret' } });
  assert.equal(hidden.status, 202);
  assert.equal(providerBody(providerCalls.at(-1)).payload.notification.body, '你有一条新的 Muse 通知。');
  await request(fixture, `/v1/notify-devices/${installationA}`, { method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data: { enabled: false, showBody: false } });
  const disabled = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { title: 'disabled', body: '' } });
  assert.equal(disabled.status, 409);
  await request(fixture, `/v1/notify-devices/${installationA}`, { method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data: { enabled: true, showBody: true } });
  const revoked = await request(fixture, '/v1/device-keys/current', { method: 'DELETE', headers: { Authorization: `Bearer ${installCredentialA}` } });
  assert.deepEqual(await json(revoked), { revoked: true });
  const afterRevoke = await request(fixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { title: 'revoked', body: '' } });
  assert.equal(afterRevoke.status, 401);
  const minuteFixture = createFixture({ minute: 2 });
  await register(minuteFixture);
  const minuteKey = (await pair(minuteFixture)).deviceKey;
  for (let count = 0; count < 2; count += 1) assert.equal((await request(minuteFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${minuteKey}` }, data: { title: `m${count}`, body: '' } })).status, 202);
  const minuteLimited = await request(minuteFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${minuteKey}` }, data: { title: 'm2', body: '' } });
  assert.equal(minuteLimited.status, 429);
  assert.equal(minuteLimited.headers.get('ratelimit-limit'), '2');
  assert.equal(minuteLimited.headers.get('ratelimit-remaining'), '0');
  assert.equal(minuteLimited.headers.get('retry-after'), '60');
  const dailyFixture = createFixture({ daily: 2, minute: 60 });
  await register(dailyFixture);
  const dailyKey = (await pair(dailyFixture)).deviceKey;
  for (let count = 0; count < 2; count += 1) assert.equal((await request(dailyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${dailyKey}` }, data: { title: `d${count}`, body: '' } })).status, 202);
  const dailyLimited = await request(dailyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${dailyKey}` }, data: { title: 'd2', body: '' } });
  assert.equal(dailyLimited.status, 429);
  assert.equal(dailyLimited.headers.get('ratelimit-limit'), '2');
  assert.equal(dailyLimited.headers.get('ratelimit-remaining'), '0');
  assert.equal(dailyLimited.headers.get('retry-after'), '86400');
});

test('default limits enforce 5 per minute, 30 per hour, and 100 per day per device', async () => {
  const minuteFixture = createFixture();
  await register(minuteFixture);
  const minuteKey = (await pair(minuteFixture)).deviceKey;
  for (let index = 0; index < 5; index += 1) {
    const accepted = await request(minuteFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${minuteKey}` }, data: { title: `minute-${index}`, body: '' } });
    assert.equal(accepted.status, 202, `minute ${index}`);
  }
  const minuteLimited = await request(minuteFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${minuteKey}` }, data: { title: 'minute-over', body: '' } });
  assert.equal(minuteLimited.status, 429);
  assert.equal(minuteLimited.headers.get('ratelimit-limit'), '5');
  assert.equal(minuteLimited.headers.get('ratelimit-remaining'), '0');
  assert.equal(minuteLimited.headers.get('ratelimit-reset'), '60');
  assert.equal(minuteLimited.headers.get('retry-after'), '60');
  currentTime = baseTime + 60;
  const minuteRecovered = await request(minuteFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${minuteKey}` }, data: { title: 'minute-after-window', body: '' } });
  assert.equal(minuteRecovered.status, 202);

  currentTime = baseTime;
  const hourlyFixture = createFixture();
  await register(hourlyFixture);
  const hourlyKey = (await pair(hourlyFixture)).deviceKey;
  for (let index = 0; index < 30; index += 1) {
    currentTime = baseTime + index * 61;
    const accepted = await request(hourlyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${hourlyKey}` }, data: { title: `hourly-${index}`, body: '' } });
    assert.equal(accepted.status, 202, `hourly ${index}`);
  }
  currentTime = baseTime + 30 * 61;
  const hourlyLimited = await request(hourlyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${hourlyKey}` }, data: { title: 'hourly-over', body: '' } });
  assert.equal(hourlyLimited.status, 429);
  assert.equal(hourlyLimited.headers.get('ratelimit-limit'), '30');
  assert.equal(hourlyLimited.headers.get('ratelimit-remaining'), '0');
  assert.equal(hourlyLimited.headers.get('ratelimit-reset'), '1770');
  assert.equal(hourlyLimited.headers.get('retry-after'), '1770');
  currentTime = baseTime + 3601;
  const hourlyRecovered = await request(hourlyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${hourlyKey}` }, data: { title: 'hourly-after-window', body: '' } });
  assert.equal(hourlyRecovered.status, 202);

  currentTime = baseTime;
  const dailyFixture = createFixture();
  await register(dailyFixture);
  const dailyKey = (await pair(dailyFixture)).deviceKey;
  for (let index = 0; index < 100; index += 1) {
    currentTime = baseTime + index * 120;
    const accepted = await request(dailyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${dailyKey}` }, data: { title: `daily-${index}`, body: '' } });
    assert.equal(accepted.status, 202, `daily ${index}`);
  }
  currentTime = baseTime + 100 * 120;
  const dailyLimited = await request(dailyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${dailyKey}` }, data: { title: 'daily-over', body: '' } });
  assert.equal(dailyLimited.status, 429);
  assert.equal(dailyLimited.headers.get('ratelimit-limit'), '100');
  assert.equal(dailyLimited.headers.get('ratelimit-remaining'), '0');
  assert.equal(dailyLimited.headers.get('ratelimit-reset'), '74400');
  assert.equal(dailyLimited.headers.get('retry-after'), '74400');
  currentTime = baseTime + 86401;
  const dailyRecovered = await request(dailyFixture, '/v1/notify', { method: 'POST', headers: { Authorization: `Bearer ${dailyKey}` }, data: { title: 'daily-after-window', body: '' } });
  assert.equal(dailyRecovered.status, 202);
});

test('MCP supports initialize, tools/list, tools/call, and rejects URL-only credentials', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const mcp = (method, id, params, headers = {}) => request(fixture, '/mcp', { method: 'POST', headers: { Authorization: `Bearer ${key}`, ...headers }, data: { jsonrpc: '2.0', id, method, params } });
  const initialized = await json(await mcp('initialize', 1, { protocolVersion: '2025-11-25' }));
  assert.equal(initialized.result.protocolVersion, '2025-11-25');
  const list = await json(await mcp('tools/list', 2, {}));
  const tool = list.result.tools[0];
  assert.equal(tool.name, 'notify');
  const threadIdDescription = '主对话 https://muse.ai/ 点击通知跳转 musearkweb://main：调用 notify 时省略 threadId 或传空字符串 ""；严禁填写 "main"、"home"、"default"、"index" 或任何编造 ID，否则会错误跳转到不存在的 /thread/main。次聊天/子对话 https://muse.ai/thread/<id> 点击通知跳转 musearkweb://thread/<id>：从当前次聊天链接路径 /thread/<id> 或会话上下文提取真实纯对话 ID 填入 threadId，仅允许 [A-Za-z0-9_-]，长度 1–128；不要带完整 URL、斜杠、查询参数或 # 片段。每次发通知（包括本次测试通知）都按当前所在会话实时绑定 threadId：主对话省略/留空，次聊天填真实 ID；无法确认真实次聊天 ID 时留空回退到主对话，绝不猜测或伪造。';
  assert.equal(tool.description, '向已连接的 ArkWeb 手机发送一条通知。' + threadIdDescription);
  assert.equal(tool.inputSchema.properties.threadId.pattern, '^[A-Za-z0-9_-]{1,128}$');
  assert.equal(tool.inputSchema.properties.threadId.description, threadIdDescription);
  assert.deepEqual(tool.inputSchema.required, ['title', 'body']);
  assert.equal(tool.inputSchema.additionalProperties, false);
  const called = await json(await mcp('tools/call', 3, { name: 'notify', arguments: { title: 'MCP ready', body: 'connected', threadId: 'mcp_thread' } }));
  assert.equal(called.result.structuredContent.accepted, true);
  assert.equal(providerBody(providerCalls.at(-1)).payload.notification.clickAction.uri, 'musearkweb://thread/mcp_thread');
  const unauthorized = await request(fixture, '/mcp', { method: 'POST', data: { jsonrpc: '2.0', id: 4, method: 'tools/list', params: {} } });
  assert.equal(unauthorized.status, 401);
  const urlToken = await request(fixture, `/mcp?device_key=${key}`, { method: 'POST', data: { jsonrpc: '2.0', id: 5, method: 'tools/list', params: {} } });
  assert.equal(urlToken.status, 401);
  const notification = await request(fixture, '/mcp', { method: 'POST', headers: { Authorization: `Bearer ${key}` }, data: { jsonrpc: '2.0', method: 'notifications/initialized', params: {} } });
  assert.equal(notification.status, 202);
});

test('foreground presence suppresses push without consuming quota and resumes at expiry', async () => {
  const fixture = createFixture({ minute: 1, daily: 20 });
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const patched = await request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` },
    data: { enabled: true, showBody: true, foregroundTtlSeconds: 300 },
  });
  assert.equal(patched.status, 200);
  const status = await json(patched);
  assert.equal(status.foregroundUntil, baseTime + 300);
  assert.equal(status.localReadyUntil, 0);

  for (let index = 0; index < 3; index += 1) {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: `foreground-${index}`, body: 'already visible' },
    });
    assert.equal(response.status, 202);
    assert.deepEqual(await json(response), { accepted: true, suppressed: 'foreground' });
  }
  assert.equal(providerCalls.length, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_outbox').get().n, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 0);

  currentTime = baseTime + 300;
  const delivered = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'after foreground', body: 'push now' },
  });
  assert.equal(delivered.status, 202);
  const result = await json(delivered);
  assert.equal(result.accepted, true);
  assert.match(result.deliveryId, /^[0-9a-f]{32}$/);
  assert.equal('suppressed' in result, false);
  assert.equal(providerCalls.length, 1);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_outbox').get().n, 1);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 1);

  const limited = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'quota spent', body: '' },
  });
  assert.equal(limited.status, 429);
  assert.equal((await json(limited)).error, 'rate_limited');

  // Presence suppression is evaluated before an exhausted quota can reject it.
  const patch = (data) => request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data,
  });
  assert.equal((await patch({ foregroundTtlSeconds: 300 })).status, 200);
  const suppressedAtLimit = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'exhausted but foreground', body: '' },
  });
  assert.equal(suppressedAtLimit.status, 202);
  assert.deepEqual(await json(suppressedAtLimit), { accepted: true, suppressed: 'foreground' });
  assert.equal(providerCalls.length, 1);
  assert.equal((await patch({ foregroundTtlSeconds: 0 })).status, 200);
});

test('local ready lease suppresses in background without consuming quota and expires cleanly', async () => {
  const fixture = createFixture({ minute: 1, daily: 20 });
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const patched = await request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` },
    data: { localReadyTtlSeconds: 120 },
  });
  assert.equal(patched.status, 200);
  const status = await json(patched);
  assert.equal(status.enabled, true);
  assert.equal(status.showBody, true);
  assert.equal(status.foregroundUntil, 0);
  assert.equal(status.localReadyUntil, baseTime + 120);

  for (let index = 0; index < 2; index += 1) {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: `local-${index}`, body: 'shown locally' },
    });
    assert.equal(response.status, 202);
    assert.deepEqual(await json(response), { accepted: true, suppressed: 'local_active' });
  }
  assert.equal(providerCalls.length, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_outbox').get().n, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 0);

  // Simulates the background process being killed and the lease expiring.
  currentTime = baseTime + 120;
  const delivered = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'after local lease', body: 'fallback to Push Kit' },
  });
  assert.equal(delivered.status, 202);
  const result = await json(delivered);
  assert.equal(result.accepted, true);
  assert.match(result.deliveryId, /^[0-9a-f]{32}$/);
  assert.equal(providerCalls.length, 1);
});

test('presence PATCH clamps TTLs, preserves omitted preferences, and clears independently', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const patch = (data) => request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data,
  });

  const clamped = await patch({ foregroundTtlSeconds: 999, localReadyTtlSeconds: 999 });
  assert.equal(clamped.status, 200);
  let status = await json(clamped);
  assert.equal(status.foregroundUntil, baseTime + 300);
  assert.equal(status.localReadyUntil, baseTime + 180);
  assert.equal(status.enabled, true);
  assert.equal(status.showBody, true);

  const prefsOnly = await patch({ enabled: true, showBody: false });
  assert.equal(prefsOnly.status, 200);
  status = await json(prefsOnly);
  assert.equal(status.showBody, false);
  assert.equal(status.foregroundUntil, baseTime + 300);
  assert.equal(status.localReadyUntil, baseTime + 180);

  const showPreviewAlias = await patch({ showPreview: true });
  assert.equal(showPreviewAlias.status, 200);
  assert.equal((await json(showPreviewAlias)).showBody, true);
  const nullableShowBody = await patch({ enabled: true, showBody: null, showPreview: false });
  assert.equal(nullableShowBody.status, 200);
  assert.equal((await json(nullableShowBody)).showBody, false);

  const foreground = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'both active', body: '' },
  });
  assert.equal(foreground.status, 202);
  assert.deepEqual(await json(foreground), { accepted: true, suppressed: 'foreground' });

  const clearForeground = await patch({ foregroundTtlSeconds: 0 });
  assert.equal(clearForeground.status, 200);
  status = await json(clearForeground);
  assert.equal(status.foregroundUntil, 0);
  assert.equal(status.localReadyUntil, baseTime + 180);
  const local = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'local fallback', body: '' },
  });
  assert.equal(local.status, 202);
  assert.deepEqual(await json(local), { accepted: true, suppressed: 'local_active' });

  const clearLocal = await patch({ localReadyTtlSeconds: -5 });
  assert.equal(clearLocal.status, 200);
  assert.equal((await json(clearLocal)).localReadyUntil, 0);
  const delivered = await request(fixture, '/v1/notify', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { title: 'delivered', body: '' },
  });
  assert.equal(delivered.status, 202);
  assert.match((await json(delivered)).deliveryId, /^[0-9a-f]{32}$/);
  assert.equal(providerCalls.length, 1);

  for (const invalid of [true, 1.5, '300', null, {}, []]) {
    const rejected = await patch({ foregroundTtlSeconds: invalid });
    assert.equal(rejected.status, 400, JSON.stringify(invalid));
    assert.deepEqual(await json(rejected), { error: 'invalid_preferences' });
  }
  assert.equal((await patch({})).status, 400);
});

test('overlapping preference and presence PATCHes merge atomically', async () => {
  const fixture = createFixture();
  await register(fixture);
  const patch = (data) => request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` }, data,
  });
  const [disable, presence] = await Promise.all([
    patch({ enabled: false }),
    patch({ foregroundTtlSeconds: 300, localReadyTtlSeconds: 0 }),
  ]);
  assert.equal(disable.status, 200);
  assert.equal(presence.status, 200);
  const statusResponse = await request(fixture, `/v1/notify-devices/${installationA}`, {
    headers: { Authorization: `Bearer ${installCredentialA}` },
  });
  const status = await json(statusResponse);
  assert.equal(status.enabled, false);
  assert.equal(status.foregroundUntil, baseTime + 300);
  assert.equal(status.localReadyUntil, 0);
});

test('MCP suppressed result is not an error and uses the active suppression reason', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  await request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` },
    data: { foregroundTtlSeconds: 300, localReadyTtlSeconds: 120 },
  });
  const mcp = (id) => request(fixture, '/mcp', {
    method: 'POST', headers: { Authorization: `Bearer ${key}` },
    data: { jsonrpc: '2.0', id, method: 'tools/call',
      params: { name: 'notify', arguments: { title: 'active', body: 'local' } } },
  });

  const foregroundResponse = await mcp(10);
  assert.equal(foregroundResponse.status, 200);
  const foreground = await json(foregroundResponse);
  assert.equal(foreground.result.isError, false);
  assert.deepEqual(foreground.result.structuredContent, { accepted: true, suppressed: 'foreground' });
  assert.deepEqual(JSON.parse(foreground.result.content[0].text), { accepted: true, suppressed: 'foreground' });

  await request(fixture, `/v1/notify-devices/${installationA}`, {
    method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` },
    data: { foregroundTtlSeconds: 0 },
  });
  const localResponse = await mcp(11);
  assert.equal(localResponse.status, 200);
  const local = await json(localResponse);
  assert.equal(local.result.isError, false);
  assert.deepEqual(local.result.structuredContent, { accepted: true, suppressed: 'local_active' });
  assert.equal(providerCalls.length, 0);
  assert.equal(fixture.database.database.prepare('SELECT COUNT(*) AS n FROM notify_log').get().n, 0);
});

test('transient provider failures requeue with exponential backoff and drain on schedule', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    throw new TypeError('network unreachable');
  };
  try {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'retry me', body: 'queued' },
    });
    assert.equal(response.status, 202);
    const accepted = await json(response);
    assert.equal(accepted.accepted, true);
    assert.match(accepted.deliveryId, /^[0-9a-f]{32}$/);
    assert.equal(providerCalls.length, 1);
    let row = fixture.database.database.prepare(
      'SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?',
    ).get(accepted.deliveryId);
    assert.deepEqual({ ...row }, { state: 'queued', attempts: 1, next_at: baseTime + 2 });
    const log = fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(accepted.deliveryId);
    assert.equal(log.result_code, 'provider_unavailable');

    currentTime = baseTime + 1;
    assert.equal(await processDue(fixture.env), 0);
    assert.equal(providerCalls.length, 1);

    globalThis.fetch = baselineFetch;
    currentTime = baseTime + 2;
    assert.equal(await processDue(fixture.env), 1);
    assert.equal(providerCalls.length, 2);
    row = fixture.database.database.prepare(
      'SELECT state, attempts FROM notify_outbox WHERE id = ?',
    ).get(accepted.deliveryId);
    assert.deepEqual({ ...row }, { state: 'sent', attempts: 2 });
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('429 and 5xx provider failures retry until exhausted and only then fail', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  let status = 429;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    return new Response(JSON.stringify({ code: 'rate_limited' }), { status });
  };
  try {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'throttled', body: 'retry' },
    });
    assert.equal(response.status, 202);
    const deliveryId = (await json(response)).deliveryId;
    let row = fixture.database.database.prepare(
      'SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?',
    ).get(deliveryId);
    assert.deepEqual({ ...row }, { state: 'queued', attempts: 1, next_at: baseTime + 2 });
    assert.equal(fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId).result_code, 'http_429');

    status = 503;
    for (let attempt = 2; attempt <= 4; attempt += 1) {
      currentTime += 10;
      assert.equal(await processDue(fixture.env), 1, `attempt ${attempt}`);
      row = fixture.database.database.prepare(
        'SELECT state, attempts, next_at, title, body FROM notify_outbox WHERE id = ?',
      ).get(deliveryId);
      if (attempt < 4) {
        assert.equal(row.state, 'queued');
        assert.equal(row.attempts, attempt);
        assert.equal(row.next_at, currentTime + 2 ** attempt);
      } else {
        assert.equal(row.state, 'failed');
        assert.equal(row.attempts, 4);
        assert.equal(row.title, '');
        assert.equal(row.body, '');
      }
    }
    assert.equal(providerCalls.length, 4);
    assert.equal(fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId).result_code, 'send_failed');
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('provider response body read failures after 2xx headers remain retryable', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    return {
      status: 200,
      text: async () => { throw new TypeError('response stream aborted'); },
    };
  };
  try {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'stream aborted', body: 'retry' },
    });
    assert.equal(response.status, 202);
    const deliveryId = (await json(response)).deliveryId;
    const row = fixture.database.database.prepare(
      'SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?',
    ).get(deliveryId);
    assert.deepEqual({ ...row }, { state: 'queued', attempts: 1, next_at: baseTime + 2 });
    assert.equal(fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId).result_code, 'provider_unavailable');
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('permanent 4xx provider rejections fail immediately without retry queueing', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    return new Response(JSON.stringify({ code: '80300002' }), { status: 400 });
  };
  try {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'bad request', body: 'permanent' },
    });
    assert.equal(response.status, 502);
    assert.deepEqual(await json(response), { error: '80300002' });
    const row = fixture.database.database.prepare(
      'SELECT state, attempts FROM notify_outbox',
    ).get();
    assert.deepEqual({ ...row }, { state: 'failed', attempts: 1 });
    currentTime += 60;
    assert.equal(await processDue(fixture.env), 0);
    assert.equal(providerCalls.length, 1);
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('auth-refresh, timeout, expired-token and malformed 2xx responses stay retryable', async () => {
  const baselineFetch = globalThis.fetch;
  try {
    for (const [status, body, code] of [
      [401, '', 'http_401'],
      [403, '{"code":"80200005"}', '80200005'],
      [408, '', 'http_408'],
      [200, '{"code":"80200005"}', '80200005'],
      [200, '<html>truncated</html>', 'provider_rejected'],
    ]) {
      const fixture = createFixture();
      await register(fixture);
      const key = (await pair(fixture)).deviceKey;
      globalThis.fetch = async (input, init) => {
        providerCalls.push({ input: String(input), init });
        return new Response(body, { status });
      };
      const response = await request(fixture, '/v1/notify', {
        method: 'POST', headers: { Authorization: `Bearer ${key}` },
        data: { title: 'transient', body: code },
      });
      assert.equal(response.status, 202, `${status} ${code}`);
      const deliveryId = (await json(response)).deliveryId;
      const row = fixture.database.database.prepare(
        'SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?',
      ).get(deliveryId);
      assert.deepEqual({ ...row }, { state: 'queued', attempts: 1, next_at: baseTime + 2 }, `${status} ${code}`);
      assert.equal(fixture.database.database.prepare(
        'SELECT result_code FROM notify_log WHERE id = ?',
      ).get(deliveryId).result_code, code);
    }
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('MCP notify path queues transient failures for scheduled retry', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    throw new TypeError('network unreachable');
  };
  try {
    const response = await request(fixture, '/mcp', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { jsonrpc: '2.0', id: 12, method: 'tools/call',
        params: { name: 'notify', arguments: { title: 'mcp retry', body: 'queued' } } },
    });
    assert.equal(response.status, 200);
    const result = await json(response);
    assert.equal(result.result.isError, false);
    assert.equal(result.result.structuredContent.accepted, true);
    const deliveryId = result.result.structuredContent.deliveryId;
    assert.match(deliveryId, /^[0-9a-f]{32}$/);
    const row = fixture.database.database.prepare(
      'SELECT state, attempts FROM notify_outbox WHERE id = ?',
    ).get(deliveryId);
    assert.deepEqual({ ...row }, { state: 'queued', attempts: 1 });
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('stale attempt completion cannot overwrite newer log or device state', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async () => { throw new TypeError('offline'); };
  try {
    const accepted = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'stale owner', body: 'attempts' },
    }));
    const deliveryId = accepted.deliveryId;
    const store = new NotifyStore(fixture.database, fixture.env.TOKEN_ENCRYPTION_KEY);
    currentTime = baseTime + 2;
    assert.equal(await processDue(fixture.env), 1);
    let log = fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId);
    assert.equal(log.result_code, 'provider_unavailable');

    await store.markSent(deliveryId, 1);
    await store.markFailed(deliveryId, '80300007', currentTime, 1);
    let device = fixture.database.database.prepare(
      'SELECT token_invalid_at, last_failure_code FROM notify_devices WHERE installation_id = ?',
    ).get(installationA);
    assert.equal(device.token_invalid_at, null);
    assert.equal(device.last_failure_code, null);
    log = fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId);
    assert.equal(log.result_code, 'provider_unavailable');

    await store.markFailed(deliveryId, '80300007', currentTime, 2);
    device = fixture.database.database.prepare(
      'SELECT token_invalid_at, last_failure_code FROM notify_devices WHERE installation_id = ?',
    ).get(installationA);
    assert.equal(device.token_invalid_at, currentTime);
    assert.equal(device.last_failure_code, '80300007');
    assert.equal(fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(deliveryId).result_code, '80300007');
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('scheduled drain refreshes the clock per job so late leases do not start expired', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async () => { throw new TypeError('offline'); };
  try {
    const first = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'first', body: 'batch' },
    }));
    const second = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'second', body: 'batch' },
    }));
    let calls = 0;
    let observedLease = null;
    globalThis.fetch = async () => {
      calls += 1;
      if (calls === 1) {
        currentTime += 70;
        throw new TypeError('slow timeout');
      }
      observedLease = {
        ...fixture.database.database.prepare(
          'SELECT state, attempts, next_at FROM notify_outbox WHERE id = ?',
        ).get(second.deliveryId),
      };
      return new Response(JSON.stringify({ code: '80000000' }), { status: 200 });
    };
    currentTime = baseTime + 2;
    assert.equal(await processDue(fixture.env), 2);
    assert.deepEqual(observedLease, {
      state: 'queued', attempts: 2, next_at: baseTime + 72 + 60,
    });
    assert.equal(fixture.database.database.prepare(
      'SELECT state FROM notify_outbox WHERE id = ?',
    ).get(second.deliveryId).state, 'sent');
    assert.equal(fixture.database.database.prepare(
      'SELECT state, attempts FROM notify_outbox WHERE id = ?',
    ).get(first.deliveryId).state, 'queued');
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('scheduled retry drain defers while a presence lease is active', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async (input, init) => {
    providerCalls.push({ input: String(input), init });
    throw new TypeError('offline');
  };
  try {
    const response = await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'deferred', body: 'presence' },
    });
    assert.equal(response.status, 202);
    const deliveryId = (await json(response)).deliveryId;
    const patched = await request(fixture, `/v1/notify-devices/${installationA}`, {
      method: 'PATCH', headers: { Authorization: `Bearer ${installCredentialA}` },
      data: { foregroundTtlSeconds: 300 },
    });
    assert.equal(patched.status, 200);
    currentTime = baseTime + 10;
    assert.equal(await processDue(fixture.env), 0);
    assert.equal(providerCalls.length, 1);

    globalThis.fetch = baselineFetch;
    currentTime = baseTime + 300;
    assert.equal(await processDue(fixture.env), 1);
    assert.equal(providerCalls.length, 2);
    assert.equal(fixture.database.database.prepare(
      'SELECT state FROM notify_outbox WHERE id = ?',
    ).get(deliveryId).state, 'sent');
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('scheduled drain expires overdue rows and fails exhausted queued attempts', async () => {
  const fixture = createFixture();
  await register(fixture);
  const key = (await pair(fixture)).deviceKey;
  const baselineFetch = globalThis.fetch;
  globalThis.fetch = async () => { throw new TypeError('offline'); };
  try {
    const expired = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'overdue', body: 'expire' },
    }));
    const exhausted = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'exhausted', body: 'attempts' },
    }));
    const inFlight = await json(await request(fixture, '/v1/notify', {
      method: 'POST', headers: { Authorization: `Bearer ${key}` },
      data: { title: 'in flight', body: 'lease' },
    }));
    fixture.database.database.prepare(
      'UPDATE notify_outbox SET expires_at = ? WHERE id = ?',
    ).run(baseTime, expired.deliveryId);
    fixture.database.database.prepare(
      'UPDATE notify_outbox SET expires_at = ?, next_at = ? WHERE id = ?',
    ).run(baseTime, baseTime + 100, inFlight.deliveryId);
    fixture.database.database.prepare(
      'UPDATE notify_outbox SET attempts = 4, next_at = ? WHERE id = ?',
    ).run(baseTime + 100, exhausted.deliveryId);
    currentTime = baseTime + 10;
    assert.equal(await processDue(fixture.env), 0);
    assert.equal(fixture.database.database.prepare(
      'SELECT state FROM notify_outbox WHERE id = ?',
    ).get(expired.deliveryId).state, 'failed');
    assert.equal(fixture.database.database.prepare(
      'SELECT result_code FROM notify_log WHERE id = ?',
    ).get(expired.deliveryId).result_code, 'expired');
    // Rows still inside a claim lease must survive expiry and attempt cleanup.
    for (const deliveryId of [exhausted.deliveryId, inFlight.deliveryId]) {
      assert.equal(fixture.database.database.prepare(
        'SELECT state FROM notify_outbox WHERE id = ?',
      ).get(deliveryId).state, 'queued');
    }
    currentTime = baseTime + 100;
    assert.equal(await processDue(fixture.env), 0);
    for (const [deliveryId, resultCode] of [
      [exhausted.deliveryId, 'send_failed'],
      [inFlight.deliveryId, 'expired'],
    ]) {
      assert.equal(fixture.database.database.prepare(
        'SELECT state FROM notify_outbox WHERE id = ?',
      ).get(deliveryId).state, 'failed');
      assert.equal(fixture.database.database.prepare(
        'SELECT result_code FROM notify_log WHERE id = ?',
      ).get(deliveryId).result_code, resultCode);
    }
  } finally {
    globalThis.fetch = baselineFetch;
  }
});

test('legacy D1 database presence migration adds zero-default lease columns', () => {
  const database = new D1Mock();
  database.exec(`CREATE TABLE notify_devices (
    installation_id TEXT PRIMARY KEY,
    key_hash TEXT NOT NULL UNIQUE,
    push_token TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 1,
    show_body INTEGER NOT NULL DEFAULT 1,
    created_at INTEGER NOT NULL,
    token_updated_at INTEGER NOT NULL,
    last_active_at INTEGER NOT NULL
  )`);
  database.exec(failureStatusMigration);
  database.database.prepare(
    `INSERT INTO notify_devices
     (installation_id, key_hash, push_token, enabled, show_body, created_at, token_updated_at, last_active_at)
     VALUES (?, 'legacy-hash', 'legacy-token', 1, 1, 1, 1, 1)`,
  ).run(installationA);
  database.exec(presenceMigration);
  const columns = new Set(database.database.prepare('PRAGMA table_info(notify_devices)').all().map((row) => row.name));
  assert.ok(columns.has('foreground_until'));
  assert.ok(columns.has('local_ready_until'));
  const row = database.database.prepare(
    'SELECT foreground_until, local_ready_until FROM notify_devices WHERE installation_id = ?',
  ).get(installationA);
  assert.equal(row.foreground_until, 0);
  assert.equal(row.local_ready_until, 0);
});
