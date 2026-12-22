/* Execute the real ArkTS push service with an in-memory HTTP/provider fixture. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
}).outputText, filename);
let gateOpen = true, gateProtected = true, gateWaiting = false, gatePort = 16789, gateGeneration = 0;
const prefs = new Map();
const requests = [];
let failReceipt = false, nextId = 1, localAllowed = true, failClaim = false, leaseRemainingSeconds = 15,
  sourceEnabled = true, sdkToken = 'T'.repeat(108), installationWriteGate = null,
  failDecrypt = false, notificationGate = null, notificationGateReached = null,
  unbindGate = null, unbindGateReached = null, systemBindingGate = null, systemBindingGateReached = null;
const receiptStatuses = new Map();
const claimIdentities = [];
let holdPresenceRelease = null;
const unbinds = [];
const serverPresence = new Map();
function applyPresence(credential, body) {
  const row = serverPresence.get(credential);
  if (body.ttlSeconds === 0) {
    if (row && row.leaseId === body.leaseId) { serverPresence.delete(credential); }
    return;
  }
  if (body.ttlSeconds > 0 && (!row || row.leaseId === body.leaseId || row.expiresAt <= Date.now())) {
    serverPresence.set(credential, { leaseId: body.leaseId,
      expiresAt: Date.now() + body.ttlSeconds * 1000 });
  }
}
const bindingId = 'b'.repeat(32), credential = 'c'.repeat(43);
const logger = { warn() {} };
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  // This suite exercises the optional cloud integration with the feature enabled.
  if (name === '../constants/AppConfig') return {
    ...originalLoad.call(this, name, parent, main), CLOUD_SERVICES_ENABLED: true
  };
  if (name === 'libmihomo.so') return { default: { webEgressPort: () => gatePort } };
  if (name === '../../proxy/core/WebEgressGate') return { WebEgressGate: {
    isOpen: () => gateOpen, isProtected: () => gateProtected, isWaitingForRoute: () => gateWaiting,
    generation: () => gateGeneration
  } };
  if (name === '@kit.AbilityKit') return {};
  if (name === '@kit.ArkTS') return { util: { generateRandomUUID: () => (nextId++).toString(16).padStart(32, '0'),
    TextDecoder: { create: () => ({ decodeToString: bytes => Buffer.from(bytes).toString() }) } } };
  if (name === '@kit.PushKit') return { pushCommon: { AppProfileType: { PROFILE_TYPE_APPLICATION_ACCOUNT: 1 } },
    pushService: { getToken: async () => sdkToken, bindAppProfileId: async () => {},
      unbindAppProfileId: async pushProfileId => {
        unbinds.push(pushProfileId);
        if (unbindGate !== null) {
          const gate = unbindGate;
          unbindGate = null;
          unbindGateReached?.();
          await gate;
        }
      } } };
  if (name === '@kit.NotificationKit') return { notificationManager: { isNotificationEnabled: async () => {
    if (notificationGate !== null) {
      const gate = notificationGate;
      notificationGate = null;
      notificationGateReached?.();
      await gate;
    }
    return true;
  } } };
  if (name === './PushTokenStore') return { readDevicePushToken: async () => '' };
  if (name === '@kit.NetworkKit') return { http: { RequestMethod: { POST: 'POST', PUT: 'PUT', DELETE: 'DELETE', GET: 'GET' },
    HttpDataType: { STRING: 1 }, createHttp: () => ({ destroy() {}, request: async (url, options) => {
      const body = options.extraData ? JSON.parse(options.extraData) : {};
      requests.push({ url, method: options.method, body, authorization: options.header.Authorization,
        usingProxy: options.usingProxy, usingCache: options.usingCache,
        reuseConnections: options.reuseConnections });
      if (url.endsWith('/presence') && body.ttlSeconds === 0 && holdPresenceRelease !== null &&
        options.header.Authorization === 'Bearer ' + holdPresenceRelease.credential) {
        const held = holdPresenceRelease;
        holdPresenceRelease = null;
        held.reached?.();
        await held.gate;
        if (held.reject) {
          held.finished?.();
          throw new Error('fixture release offline');
        }
        held.finished?.();
      }
      if (failReceipt && body.handled) { failReceipt = false; throw new Error('fixture offline'); }
      if (body.handled && receiptStatuses.has(body.handled.replyId)) {
        return { responseCode: receiptStatuses.get(body.handled.replyId), result: '{}' };
      }
      if (failClaim && url.endsWith('/local-claims')) { throw new Error('fixture claim offline'); }
      let data = {};
      if (url.endsWith('/claim')) data = claimIdentities.shift() || { credential, pushProfileId: bindingId };
      else if (options.method === 'PUT') data = { state: body.enabled ? 'active' : 'off', scope: 'account', replyEnabled: body.enabled };
      else if (options.method === 'GET') data = { state: 'active', scope: 'account', replyEnabled: sourceEnabled };
      else if (url.endsWith('/local-claims')) data = { localAllowed, leaseExpiresAt: Math.floor(Date.now() / 1000) + leaseRemainingSeconds,
        leaseRemainingSeconds };
      else if (url.includes('/push-links/')) data = { url: 'https://muse.ai/chat/s1', sessionId: 's1', state: 'active', scope: 'account', replyEnabled: true };
      if (url.endsWith('/presence') && options.method === 'POST') {
        applyPresence(options.header.Authorization, body);
      }
      return { responseCode: 200, result: JSON.stringify(data) };
    } }) } };
  if (name === '../CoreServices') return { CoreServices: { logger, prefs: {
    getString: (key, fallback) => prefs.get(key) ?? fallback,
    getBoolean: (key, fallback) => prefs.get(key) ?? fallback,
    putStringDurable: async (key, value) => {
      if (key === 'cloud_push_installation' && installationWriteGate !== null) {
        const gate = installationWriteGate;
        installationWriteGate = null;
        await gate;
      }
      if (key === 'cloud_push_system_binding' && value === '' && systemBindingGate !== null) {
        const gate = systemBindingGate;
        systemBindingGate = null;
        systemBindingGateReached?.();
        await gate;
      }
      prefs.set(key, value);
    },
    putBoolean: async (key, value) => { prefs.set(key, value); }
  }, vault: { encryptString: async text => text,
    decryptString: async text => { if (failDecrypt) { throw new Error('keystore unavailable'); } return text; } } } };
  return originalLoad.call(this, name, parent, main);
};
global.canIUse = () => true;
const root = path.resolve(__dirname, '../entry/src/main/ets');
const models = require(path.join(root, 'core/notifications/NotificationModels.ets'));
const presence = require(path.join(root, 'core/notifications/PushPresenceModels.ets'));
const { CloudPushService, getCloudPushDeliveryId } = require(path.join(root, 'core/notifications/CloudPushService.ets'));
const { fixture, done } = require('./test-notification-content.cjs');
let count = 0;
async function test(name, run) { await run(); count++; console.log('PASS ' + name); }
const payload = overrides => ({ eventId: 'ws:delta.message_done:s1:m1:completed', kind: 'chat', source: 'websocket',
  sessionId: 's1', messageId: 'm1', contentStage: 'final', ...overrides });
function deferred() {
  let resolve;
  const promise = new Promise(yes => { resolve = yes; });
  return { promise, resolve };
}
async function waitFor(predicate, label) {
  for (let index = 0; index < 30 && !predicate(); index++) {
    await new Promise(resolve => setImmediate(resolve));
  }
  assert.ok(predicate(), label);
}
async function within(promise, milliseconds, label) {
  let timer = null;
  try {
    return await Promise.race([
      promise,
      new Promise((resolve, reject) => {
        timer = setTimeout(() => reject(new Error(label + ' timed out')), milliseconds);
      })
    ]);
  } finally {
    if (timer !== null) { clearTimeout(timer); }
  }
}
(async () => {
  await test('receipts preserve real ids and reject tags, delta previews and non-chat events', () => {
    assert.deepEqual(presence.handledReplyForPayload(payload()), { conversationId: 's1', replyId: 'm1' });
    for (const patch of [{ source: 'web-notification' }, { source: 'title' }, { kind: 'task' },
      { contentStage: 'preview' }, { messageId: '' }, { sessionId: '' }, { eventId: 'legacy:s1' }]) {
      assert.equal(presence.handledReplyForPayload(payload(patch)), null);
    }
  });
  await test('route tracking never rewrites a different conversation or includes credentials', () => {
    assert.deepEqual(presence.pushConversationRoute('https://muse.ai/'), { conversationId: 'main', url: 'https://muse.ai/' });
    assert.equal(presence.pushConversationRoute('https://muse.ai/chat/s1', 's2'), null);
    assert.equal(presence.pushConversationRoute('https://muse.ai/settings'), null);
    assert.equal(presence.pushConversationRoute('https://auth.muse.ai/chat/s1'), null);
    assert.deepEqual(presence.pushConversationRoute('https://muse.ai/chat?session_id=s1&token=secret'),
      { conversationId: 's1', url: 'https://muse.ai/chat?session_id=s1' });
    assert.deepEqual(presence.pushConversationRoute('https://muse.ai/?sessionId=s1&token=secret'),
      { conversationId: 's1', url: 'https://muse.ai/?sessionId=s1' });
    assert.equal(presence.pushConversationRoute('https://muse.ai/chat/s1?sessionId=s2'), null);
    assert.equal(presence.pushConversationRoute('https://muse.ai.evil/chat/s1'), null);
  });
  await test('renderer probe recognizes only sockets that carried chat and expires closed sockets', () => {
    const f = fixture(); f.ws.readyState = 1;
    assert.equal(f.win.__musePushReceiverReady(), 0);
    f.ws.frame({ event: 'task.status', payload: { status: 'completed' } });
    assert.equal(f.win.__musePushReceiverReady(), 0);
    f.ws.frame({ event: 'delta.text_append', payload: { session_id: 's1', message_id: 'm1', text_append: 'x' } });
    assert.equal(f.win.__musePushReceiverReady(), 1);
    f.ws.readyState = 3;
    assert.equal(f.win.__musePushReceiverReady(), 0);
  });
  await test('foreground receipt carries no preview and cancelled replies never acknowledge', () => {
    const f = fixture({ hidden: false, foreground: true });
    f.ws.frame(done('m1', { summary: 'private message body' }));
    assert.equal(f.emitted.length, 1);
    const received = models.parseBridgePayload(JSON.stringify(f.emitted[0]), '', '', 'p1');
    assert.equal(received.cloudReceipt, true);
    assert.equal(received.body, '');
    assert.deepEqual(presence.handledReplyForPayload(received), { conversationId: 's1', replyId: 'm1' });
    f.ws.frame(done('m2', { status: 'cancelled' }));
    assert.equal(f.emitted.length, 1);
    assert.equal(f.reads.dom, 0);
  });
  await test('assistant completion without done ACKs while unready, user and failed frames never ACK', () => {
    const foreground = fixture({ hidden: false, foreground: true });
    const frame = patch => ({ event: 'message.assistant', payload: { session_id: 's1', message_id: 'assistant-only',
      display_text_ready: true, content: 'reply', ...patch } });
    for (const patch of [{ display_text_ready: false }, { role: 'user' }, { status: 'failed' },
      { status: 'cancelled' }, { error: 'unavailable' }]) foreground.ws.frame(frame(patch));
    assert.equal(foreground.emitted.length, 0);
    foreground.ws.frame(frame({}));
    assert.equal(foreground.emitted.length, 1);
    assert.equal(foreground.emitted[0].cloudReceipt, true);
    const background = fixture();
    background.ws.frame(frame({}));
    const completed = models.parseBridgePayload(JSON.stringify(background.emitted[0]), '', '', 'p1');
    assert.equal(completed.contentStage, 'preview');
    assert.equal(completed.replyComplete, true);
    assert.deepEqual(presence.handledReplyForPayload(completed), { conversationId: 's1', replyId: 'assistant-only' });
    background.ws.frame(frame({ message_id: 'unready', display_text_ready: false }));
    const unready = models.parseBridgePayload(JSON.stringify(background.emitted.at(-1)), '', '', 'p1');
    assert.equal(presence.handledReplyForPayload(unready), null);
    assert.equal(presence.handledReplyForPayload(payload({ replyComplete: false })), null);
  });
  const service = new CloudPushService();
  service.configure({ resourceManager: { getRawFileContentSync: () => Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
  await service.enable({}, 'p1', 'x'.repeat(32), false);
  await test('cloud HTTP fails closed before creating any request for blocked or invalid ingress', async () => {
    for (const state of [{ gateOpen: false }, { gateProtected: false }, { gateWaiting: true },
      { gatePort: 0 }, { gatePort: 65536 }, { gatePort: NaN }]) {
      gateOpen = state.gateOpen ?? true; gateProtected = state.gateProtected ?? true;
      gateWaiting = state.gateWaiting ?? false; gatePort = state.gatePort ?? 16789;
      const before = requests.length;
      await assert.rejects(service.request('/test', 'POST', 'fixture'));
      assert.equal(requests.length, before);
    }
    gateOpen = gateProtected = true; gateWaiting = false; gatePort = 16789;
  });
  await test('heartbeat renews one lease and receipt failures retry without losing completion', async () => {
    await service.setLocalReceiver('p1', true);
    await service.setLocalReceiver('p1', true);
    const heartbeats = requests.filter(item => item.url.endsWith('/presence'));
    assert.equal(heartbeats.length, 2);
    assert.equal(heartbeats[0].body.ttlSeconds, 90);
    assert.equal(heartbeats[0].body.leaseId, heartbeats[1].body.leaseId);
    assert.equal(heartbeats[0].authorization, 'Bearer ' + credential);
    assert.deepEqual(heartbeats[0].usingProxy, { host: '127.0.0.1', port: gatePort, exclusionList: [] });
    assert.equal(heartbeats[0].usingCache, false);
    assert.equal(heartbeats[0].reuseConnections, false);
    failReceipt = true;
    await assert.rejects(service.acknowledgeReply('p1', { conversationId: 's1', replyId: 'm1' }));
    await service.setLocalReceiver('p1', true);
    const receipts = requests.filter(item => item.body.handled);
    assert.equal(receipts.length, 2);
    assert.deepEqual(receipts[1].body.handled, { conversationId: 's1', replyId: 'm1' });
  });
  await test('release uses the same lease and does not renew another account', async () => {
    const prior = requests.filter(item => item.url.endsWith('/presence')).at(-1);
    await service.setLocalReceiver('p2', false);
    const released = requests.filter(item => item.url.endsWith('/presence')).at(-1);
    assert.equal(released.body.ttlSeconds, 0);
    assert.equal(released.body.leaseId, prior.body.leaseId);
    const size = requests.length;
    await service.setLocalReceiver('p2', true);
    assert.equal(requests.length, size);
  });
  await test('cloud send already started prevents native publication', async () => {
    localAllowed = false;
    let publications = 0, releases = 0;
    const handled = { conversationId: 's1', replyId: 'race' };
    const published = await presence.publishClaimedReply(() => service.claimLocalReply('p1', handled), () => true,
      async () => { publications++; return true; }, async () => { releases++; });
    assert.equal(published, false);
    assert.equal(publications, 0);
    assert.equal(releases, 0);
  });
  await test('failed native publication releases its reservation and success uses same process owner for ACK', async () => {
    localAllowed = true;
    const handled = { conversationId: 's1', replyId: 'failed-publication' };
    assert.equal(await presence.publishClaimedReply(() => service.claimLocalReply('p1', handled), () => true,
      async () => false, () => service.releaseLocalReply('p1', handled)), false);
    const claims = requests.filter(item => item.url.endsWith('/local-claims') && item.body.replyId === handled.replyId);
    assert.deepEqual(claims.map(item => item.body.ttlSeconds), [15, 0]);
    assert.equal(claims[0].body.leaseId, claims[1].body.leaseId);
    assert.equal(await presence.publishClaimedReply(() => service.claimLocalReply('p1', handled), () => true,
      async () => true, () => service.releaseLocalReply('p1', handled)), true);
    await service.acknowledgeReply('p1', handled);
    const acknowledgement = requests.filter(item => item.body.handled?.replyId === handled.replyId).at(-1);
    assert.equal(acknowledgement.body.leaseId, claims[0].body.leaseId);
    await assert.rejects(presence.publishClaimedReply(async () => true, () => true,
      async () => { throw new Error('provider failed'); }, () => service.releaseLocalReply('p1', handled)));
    assert.equal(requests.at(-1).body.ttlSeconds, 0);
  });
  await test('short remaining reservation or failed claim leaves delivery to cloud; local-only installs remain local', async () => {
    const handled = { conversationId: 's1', replyId: 'expiry' };
    leaseRemainingSeconds = 1;
    assert.equal(await service.claimLocalReply('p1', handled), false);
    leaseRemainingSeconds = 15;
    failClaim = true;
    assert.equal(await service.claimLocalReply('p1', handled), false);
    failClaim = false;
    assert.equal(await service.shouldPublishUnidentifiedReply('p1'), false);
    assert.equal(await service.shouldPublishUnidentifiedReply('no-cloud-binding'), true);
    assert.equal(await service.claimLocalReply('no-cloud-binding', handled), true);
    const unconfigured = new CloudPushService();
    assert.equal(await unconfigured.shouldPublishUnidentifiedReply('p1'), true);
    assert.equal(await unconfigured.claimLocalReply('p1', handled), true);
  });
  await test('unconfirmed cloud reply status falls back to local publication', async () => {
    gateOpen = false;
    try {
      assert.equal(await service.shouldPublishUnidentifiedReply('p1'), true);
    } finally {
      gateOpen = true;
    }
    const before = requests.length;
    assert.equal(await service.shouldPublishUnidentifiedReply('p1'), false);
    assert.equal(requests.length, before + 1);
    failDecrypt = true;
    try {
      assert.equal(await service.shouldPublishUnidentifiedReply('p1'), true);
    } finally {
      failDecrypt = false;
    }
    assert.equal(requests.length, before + 1);
  });
  await test('a later enabled account source cannot bypass claims or lose the successful local ACK', async () => {
    sourceEnabled = false;
    await service.refreshStatus('p1');
    assert.equal((await service.view('p1')).replyEnabled, false);
    assert.equal(await service.shouldPublishUnidentifiedReply('p1'), true);
    sourceEnabled = true;
    localAllowed = false;
    assert.equal(await service.claimLocalReply('p1', { conversationId: 's1', replyId: 'late-source' }), false);
    assert.equal(await service.shouldPublishUnidentifiedReply('p1'), false);
    const before = requests.filter(item => item.body.handled?.replyId === 'late-source').length;
    await service.acknowledgeReply('p1', { conversationId: 's1', replyId: 'late-source' });
    assert.equal(requests.filter(item => item.body.handled?.replyId === 'late-source').length, before + 1);
    await service.refreshStatus('p1');
    assert.equal((await service.view('p1')).replyEnabled, true);
  });
  await test('conversation tracking deduplicates exact route and cloud click resolves its bound profile', async () => {
    await service.trackConversation('p1', 'https://muse.ai/chat/s1', 's1');
    await service.trackConversation('p1', 'https://muse.ai/chat/s1', 's1');
    await service.trackConversation('p1', 'https://muse.ai/chat/s1', 'other');
    assert.equal(requests.filter(item => item.url.endsWith('/conversations')).length, 1);
    assert.deepEqual(await service.openLink('a'.repeat(32), ['p1']),
      { profileId: 'p1', sessionId: 's1', url: 'https://muse.ai/chat/s1', test: false });
    assert.equal(getCloudPushDeliveryId('musearkweb://push/' + 'a'.repeat(32)), 'a'.repeat(32));
    assert.equal(getCloudPushDeliveryId('musearkweb://push/' + 'a'.repeat(32) + '?url=evil'), '');
  });
  await test('first-run installation id creation and durable write are single-flight', async () => {
    prefs.delete('cloud_push_installation');
    const gate = deferred();
    installationWriteGate = gate.promise;
    const beforeUuid = nextId;
    const first = service.installationId();
    const second = service.installationId();
    await Promise.resolve();
    gate.resolve();
    const ids = await Promise.all([first, second]);
    assert.equal(ids[0], ids[1]);
    assert.equal(nextId, beforeUuid + 1, 'concurrent callers generate only one installation UUID');
    assert.equal(prefs.get('cloud_push_installation'), ids[0]);
  });
  await test('busy profile restore merges a concurrent PushKit token refresh', async () => {
    const gate = deferred(), reached = deferred();
    notificationGate = gate.promise;
    notificationGateReached = reached.resolve;
    const before = requests.filter(item => item.method === 'PUT' && item.url.includes('/push-bindings/')).length;
    const initialRefresh = service.restoreProfile('p1', false);
    await reached.promise;
    sdkToken = 'U'.repeat(108);
    await service.restoreProfile('p1', true);
    gate.resolve();
    await initialRefresh;
    await waitFor(() => requests.filter(item => item.method === 'PUT' &&
      item.url.includes('/push-bindings/')).length > before, 'merged token refresh should register');
    const updates = requests.filter(item => item.method === 'PUT' && item.url.includes('/push-bindings/'));
    assert.equal(updates.at(-1).body.token, sdkToken, 'rerun registers the latest PushKit token');
    notificationGateReached = null;
  });
  await test('permanent receipt 4xx is dropped per item while later receipts drain', async () => {
    receiptStatuses.set('permanent-bad', 400);
    service.receipts.push(
      { profileId: 'p1', handled: { conversationId: 's1', replyId: 'permanent-bad' } },
      { profileId: 'p1', handled: { conversationId: 's1', replyId: 'after-bad' } });
    const before = requests.length;
    await service.flushReceipts();
    const handled = requests.slice(before).filter(item => item.body.handled).map(item => item.body.handled.replyId);
    assert.deepEqual(handled, ['permanent-bad', 'after-bad']);
    assert.equal(service.receipts.length, 0);
    receiptStatuses.delete('permanent-bad');
  });
  await test('receipt 408 and 429 remain queued for retry', async () => {
    for (const status of [408, 429]) {
      const replyId = 'retry-' + status;
      receiptStatuses.set(replyId, status);
      service.receipts.push({ profileId: 'p1', handled: { conversationId: 's1', replyId } });
      await assert.rejects(service.flushReceipts());
      assert.equal(service.receipts.length, 1, status.toString() + ' is transient');
      receiptStatuses.delete(replyId);
      await service.flushReceipts();
      assert.equal(service.receipts.length, 0);
    }
  });
  await test('receipt 404 parks the installed binding and clears its saved credentials', async () => {
    receiptStatuses.set('revoked-binding', 404);
    service.receipts.push({ profileId: 'p1',
      handled: { conversationId: 's1', replyId: 'revoked-binding' } });
    await service.flushReceipts();
    assert.equal(prefs.get('cloud_push_p1'), '');
    assert.equal(prefs.get('cloud_push_system_binding'), '');
    assert.equal(service.receipts.length, 0);
    receiptStatuses.delete('revoked-binding');
  });
  await test('parkProfile returns without awaiting a hung presence release and unbinds locally', async () => {
    prefs.delete('cloud_push_system_binding');
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push({ credential: 'd'.repeat(43), pushProfileId: 'd'.repeat(32) });
    await isolated.enable({}, 'wave4-park', 'k'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-park', true);
    assert.equal(isolated.presenceProfile, 'wave4-park');
    assert.ok(serverPresence.has('Bearer ' + 'd'.repeat(43)), 'park test starts with an active server lease');
    const gate = deferred(), reached = deferred(), finished = deferred();
    let releaseFinished = false;
    holdPresenceRelease = { credential: 'd'.repeat(43), gate: gate.promise,
      reached: reached.resolve, finished: () => { releaseFinished = true; finished.resolve(); } };
    const unbindBlock = deferred(), unbindReached = deferred();
    unbindGate = unbindBlock.promise;
    unbindGateReached = unbindReached.resolve;
    const bindingBlock = deferred(), bindingReached = deferred();
    const unbindsBefore = unbinds.length;
    let parkResolved = false;
    const parking = isolated.parkProfile('wave4-park');
    parking.then(() => { parkResolved = true; }, () => {});
    await within(unbindReached.promise, 500, 'local PushKit unbind');
    assert.equal(isolated.presenceProfile, '', 'presence ownership clears before local awaits');
    assert.equal(isolated.receiverReady, false, 'receiver readiness clears before local awaits');
    assert.equal(parkResolved, false, 'parkProfile must await local PushKit unbind');
    assert.equal(unbinds.length, unbindsBefore + 1);
    assert.equal(unbinds.at(-1), 'd'.repeat(32));
    systemBindingGate = bindingBlock.promise;
    systemBindingGateReached = bindingReached.resolve;
    unbindBlock.resolve();
    await within(bindingReached.promise, 500, 'durable system binding clear');
    assert.equal(parkResolved, false, 'parkProfile must await the durable pref clear');
    assert.equal(prefs.get('cloud_push_system_binding'), 'wave4-park');
    bindingBlock.resolve();
    await within(parking, 500, 'parkProfile');
    assert.equal(parkResolved, true);
    assert.equal(isolated.installedProfile, '');
    assert.equal(prefs.get('cloud_push_system_binding'), '');
    await within(reached.promise, 500, 'background release start');
    assert.equal(releaseFinished, false, 'release remains paused while parkProfile has returned');
    gate.resolve();
    await within(finished.promise, 500, 'background release completion');
    const release = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'd'.repeat(43) && item.body.ttlSeconds === 0).at(-1);
    assert.ok(release, 'release used the captured binding credential');
    assert.ok(release.url.endsWith('/v1/push-bindings/' + prefs.get('cloud_push_installation') + '/presence'),
      'release used the captured installation id');
    assert.equal(serverPresence.has('Bearer ' + 'd'.repeat(43)), false,
      'parked profile leaves no server presence lease behind');
  });
  await test('a delayed release from profile A cannot clobber profile B active presence', async () => {
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push(
      { credential: 'e'.repeat(43), pushProfileId: 'e'.repeat(32) },
      { credential: 'f'.repeat(43), pushProfileId: 'f'.repeat(32) });
    await isolated.enable({}, 'wave4-race-b', 'b'.repeat(32), false);
    await isolated.enable({}, 'wave4-race-a', 'a'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-race-a', true);
    assert.equal(isolated.presenceProfile, 'wave4-race-a');
    const gate = deferred(), reached = deferred(), finished = deferred();
    holdPresenceRelease = { credential: 'f'.repeat(43), gate: gate.promise,
      reached: reached.resolve, finished: finished.resolve };
    const unbindsBefore = unbinds.length;
    await within(isolated.parkProfile('wave4-race-a'), 500, 'parkProfile while switching A to B');
    assert.equal(unbinds.length, unbindsBefore + 1);
    await within(reached.promise, 500, 'delayed A release start');
    await isolated.restoreProfile('wave4-race-b');
    await isolated.setLocalReceiver('wave4-race-b', true);
    assert.equal(isolated.presenceProfile, 'wave4-race-b');
    assert.equal(isolated.receiverReady, true);
    const bLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'e'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    assert.equal(serverPresence.get('Bearer ' + 'e'.repeat(43))?.leaseId, bLease);
    gate.resolve();
    await within(finished.promise, 500, 'delayed A release completion');
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(isolated.presenceProfile, 'wave4-race-b',
      'late A release must not clear B presence ownership');
    assert.equal(isolated.receiverReady, true);
    assert.equal(serverPresence.get('Bearer ' + 'e'.repeat(43))?.leaseId, bLease,
      'late A release must not touch B server presence');
    const beforeAck = requests.length;
    await isolated.acknowledgeReply('wave4-race-b', { conversationId: 's1', replyId: 'race-b' });
    const ack = requests.slice(beforeAck).find(item => item.url.endsWith('/presence') &&
      item.body.handled?.replyId === 'race-b');
    assert.ok(ack, 'B acknowledged its local reply');
    assert.equal(ack.body.ttlSeconds, 90, 'B still advertises an active local receiver');
    assert.equal(ack.body.leaseId, bLease);
    assert.equal(ack.authorization, 'Bearer ' + 'e'.repeat(43));
    assert.equal(serverPresence.get('Bearer ' + 'e'.repeat(43))?.leaseId, bLease);
    const releaseA = requests.find(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'f'.repeat(43) && item.body.ttlSeconds === 0);
    assert.ok(releaseA, 'A released its captured lease in the background');
  });
  await test('rapid A -> B -> A switching keeps the returning profile presence active', async () => {
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push(
      { credential: 'g'.repeat(43), pushProfileId: '9'.repeat(32) },
      { credential: 'h'.repeat(43), pushProfileId: '8'.repeat(32) });
    await isolated.enable({}, 'wave4-round-b', 'm'.repeat(32), false);
    await isolated.enable({}, 'wave4-round-a', 'n'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-round-a', true);
    const firstLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'h'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    assert.equal(serverPresence.get('Bearer ' + 'h'.repeat(43))?.leaseId, firstLease);
    const gate = deferred(), reached = deferred(), finished = deferred();
    holdPresenceRelease = { credential: 'h'.repeat(43), gate: gate.promise,
      reached: reached.resolve, finished: finished.resolve };
    await within(isolated.parkProfile('wave4-round-a'), 500, 'first A park');
    await within(reached.promise, 500, 'delayed first A release start');
    await isolated.restoreProfile('wave4-round-b');
    await isolated.setLocalReceiver('wave4-round-b', true);
    assert.equal(isolated.presenceProfile, 'wave4-round-b');
    await isolated.parkProfile('wave4-round-b');
    await isolated.restoreProfile('wave4-round-a');
    await isolated.setLocalReceiver('wave4-round-a', true);
    assert.equal(isolated.presenceProfile, 'wave4-round-a');
    const returningLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'h'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    assert.notEqual(returningLease, firstLease, 'returning activation uses a fresh presence generation');
    gate.resolve();
    await within(finished.promise, 500, 'delayed first A release completion');
    await waitFor(() => serverPresence.get('Bearer ' + 'h'.repeat(43))?.leaseId === returningLease,
      'returning A presence reasserted after the delayed release');
    assert.equal(isolated.presenceProfile, 'wave4-round-a',
      'late first A release must not clear the returning A presence');
    assert.equal(isolated.receiverReady, true);
    const beforeAck = requests.length;
    await isolated.acknowledgeReply('wave4-round-a', { conversationId: 's1', replyId: 'round-a' });
    const ack = requests.slice(beforeAck).find(item => item.body.handled?.replyId === 'round-a');
    assert.ok(ack, 'returning A acknowledged its local reply');
    assert.equal(ack.body.ttlSeconds, 90);
    assert.equal(ack.body.leaseId, returningLease);
    assert.equal(serverPresence.get('Bearer ' + 'h'.repeat(43))?.leaseId, returningLease);
  });
  await test('a stale release arriving after a returning activation keeps the new lease', async () => {
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push({ credential: 'j'.repeat(43), pushProfileId: '7'.repeat(32) });
    await isolated.enable({}, 'wave4-stale-a', 'q'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-stale-a', true);
    const firstLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'j'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    assert.equal(serverPresence.get('Bearer ' + 'j'.repeat(43))?.leaseId, firstLease);
    const gate = deferred(), reached = deferred(), finished = deferred();
    holdPresenceRelease = { credential: 'j'.repeat(43), gate: gate.promise,
      reached: reached.resolve, finished: finished.resolve };
    await within(isolated.parkProfile('wave4-stale-a'), 500, 'stale A park');
    await within(reached.promise, 500, 'delayed stale A release start');
    // The previous generation expired while its release was still in transit.
    serverPresence.delete('Bearer ' + 'j'.repeat(43));
    await isolated.restoreProfile('wave4-stale-a');
    await isolated.setLocalReceiver('wave4-stale-a', true);
    const secondLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'j'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    assert.notEqual(secondLease, firstLease);
    assert.equal(serverPresence.get('Bearer ' + 'j'.repeat(43))?.leaseId, secondLease);
    gate.resolve();
    await within(finished.promise, 500, 'delayed stale A release completion');
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(serverPresence.get('Bearer ' + 'j'.repeat(43))?.leaseId, secondLease,
      'stale release must not delete the newer generation lease');
    assert.equal(isolated.presenceProfile, 'wave4-stale-a');
    assert.equal(isolated.receiverReady, true);
    const beforeAck = requests.length;
    await isolated.acknowledgeReply('wave4-stale-a', { conversationId: 's1', replyId: 'stale-a' });
    const ack = requests.slice(beforeAck).find(item => item.body.handled?.replyId === 'stale-a');
    assert.ok(ack);
    assert.equal(ack.body.leaseId, secondLease);
    assert.equal(serverPresence.get('Bearer ' + 'j'.repeat(43))?.leaseId, secondLease);
  });
  await test('a failed background release stays contained and still reasserts the active receiver', async () => {
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push({ credential: 'l'.repeat(43), pushProfileId: '5'.repeat(32) });
    await isolated.enable({}, 'wave4-offline', 's'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-offline', true);
    const gate = deferred(), reached = deferred(), finished = deferred();
    holdPresenceRelease = { credential: 'l'.repeat(43), gate: gate.promise,
      reached: reached.resolve, finished: finished.resolve, reject: true };
    await within(isolated.parkProfile('wave4-offline'), 500, 'offline park');
    await within(reached.promise, 500, 'delayed offline release start');
    await isolated.restoreProfile('wave4-offline');
    await isolated.setLocalReceiver('wave4-offline', true);
    const returningLease = requests.filter(item => item.url.endsWith('/presence') &&
      item.authorization === 'Bearer ' + 'l'.repeat(43) && item.body.ttlSeconds === 90).at(-1).body.leaseId;
    serverPresence.delete('Bearer ' + 'l'.repeat(43));
    gate.resolve();
    await within(finished.promise, 500, 'failed offline release completion');
    await waitFor(() => serverPresence.get('Bearer ' + 'l'.repeat(43))?.leaseId === returningLease,
      'active receiver reasserted after failed background release');
    assert.equal(isolated.presenceProfile, 'wave4-offline');
    assert.equal(isolated.receiverReady, true);
  });
  await test('a transient binding read failure keeps presence ownership for retry', async () => {
    const isolated = new CloudPushService();
    isolated.configure({ resourceManager: { getRawFileContentSync: () =>
      Buffer.from(JSON.stringify({ endpoint: 'https://push.example.test' })) } });
    claimIdentities.push({ credential: 'k'.repeat(43), pushProfileId: '6'.repeat(32) });
    await isolated.enable({}, 'wave4-vault', 'r'.repeat(32), false);
    await isolated.setLocalReceiver('wave4-vault', true);
    assert.ok(serverPresence.has('Bearer ' + 'k'.repeat(43)));
    failDecrypt = true;
    try {
      await assert.rejects(isolated.setLocalReceiver('wave4-vault', false));
    } finally {
      failDecrypt = false;
    }
    assert.equal(isolated.presenceProfile, 'wave4-vault');
    assert.equal(isolated.receiverReady, false);
    assert.ok(serverPresence.has('Bearer ' + 'k'.repeat(43)));
    await isolated.setLocalReceiver('wave4-vault', false);
    assert.equal(isolated.presenceProfile, '');
    assert.equal(serverPresence.has('Bearer ' + 'k'.repeat(43)), false);
  });
  console.log('Passed ' + count + ' cloud presence checks.');
})().catch(error => { console.error(error); process.exitCode = 1; });
