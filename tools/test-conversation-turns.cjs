/* Run the real ArkTS turn model and actual coordinator notification branch. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
require.extensions['.ets'] = (module, filename) => module._compile(ts.transpileModule(
  fs.readFileSync(filename, 'utf8'), { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText, filename);
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { ConversationReplies } = require(path.join(root, 'core/notifications/ConversationReplies.ets'));
const models = require(path.join(root, 'core/notifications/NotificationModels.ets'));
const now = Date.now(), day = 86400000;
const reply = overrides => ({ eventId: 'done:m1', source: 'websocket', profileId: 'p1',
  sessionId: 's1', messageId: 'm1', title: 'Muse', body: 'Completed reply',
  contentStage: 'final', replyComplete: true, url: 'https://muse.ai/thread/s1',
  kind: 'chat', silent: false, unreadCount: 1, timestamp: now, ...overrides });
const submit = (inbox, request, profile = 'p1', session = 's1', at = now) =>
  inbox.submitted(profile, session, request, at);
const ids = (inbox, profile = 'p1', at = now) => inbox.awaiting(profile, at).map(turn => turn.requestId);
let passed = 0;
function test(name, run) { run(); passed++; console.log('PASS ' + name); }
test('two queued turns survive duplicate message and event completions', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'r1'); submit(inbox, 'r2');
  inbox.remember(reply(), now);
  assert.deepEqual(ids(inbox), ['r2']);
  inbox.remember(reply({ eventId: 'canonical:m1' }), now);
  inbox.replyCompleted(reply({ messageId: '' }), now);
  assert.deepEqual(ids(inbox), ['r2']);
  for (let n = 0; n < 200; n++) inbox.replyCompleted(reply({ eventId: 'replay:' + n }), now);
  assert.deepEqual(ids(inbox), ['r2'], 'alias replays cannot evict their own message identity');
  inbox.remember(reply({ messageId: 'm2', eventId: 'done:m2' }), now);
  assert.deepEqual(ids(inbox), []);
});
test('a replay after a later submission cannot consume the next round', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'r1'); inbox.replyCompleted(reply(), now);
  submit(inbox, 'r2');
  inbox.remember(reply(), now);
  assert.deepEqual(ids(inbox), ['r2']);
  inbox.replyCompleted(reply({ messageId: 'm2', eventId: 'done:m2' }), now);
  assert.deepEqual(ids(inbox), []);
});
test('a completed send registration replay cannot occupy the next reply turn', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'r1'); inbox.replyCompleted(reply(), now + 1000);
  submit(inbox, 'r1', 'p1', 's1', now + 30000);
  assert.deepEqual(ids(inbox, 'p1', now + 30000), [],
    'reopening a document must not register its completed send again');
  submit(inbox, 'r2', 'p1', 's1', now + 40000);
  inbox.replyCompleted(reply({ messageId: 'm2', eventId: 'done:m2' }), now + 41000);
  assert.deepEqual(ids(inbox, 'p1', now + 41000), [], 'the new reply must finish the new turn');
});
test('submission registration is idempotent before completion without extending its age', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'r1'); submit(inbox, 'r1', 'p1', 's1', now + 1000);
  const turns = inbox.awaiting('p1', now + 1000);
  assert.equal(turns.length, 1);
  assert.equal(turns[0].sentAt, now);
});
test('completed submissions isolate accounts and chats with bounded expiry and reset', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'r1'); inbox.replyCompleted(reply(), now);
  submit(inbox, 'r1', 'p2'); submit(inbox, 'r1', 'p1', 's2');
  assert.deepEqual(ids(inbox, 'p2'), ['r1']);
  assert.deepEqual(inbox.awaiting('p1', now).map(turn => turn.sessionId), ['s2']);
  inbox.clear();
  for (let n = 0; n < 600; n++) {
    submit(inbox, 'r' + n);
    inbox.replyCompleted(reply({ messageId: 'm' + n, eventId: 'done:' + n }), now);
  }
  assert.equal(inbox.completedSubmissions.size, 512);
  submit(inbox, 'r599'); assert.deepEqual(ids(inbox), []);
  submit(inbox, 'r0'); assert.deepEqual(ids(inbox), ['r0']);
  inbox.awaiting('p1', now + day);
  assert.equal(inbox.completedSubmissions.size, 0);
  submit(inbox, 'fresh', 'p1', 's1', now + day);
  inbox.replyCompleted(reply({ messageId: 'fresh', eventId: 'fresh' }), now + day);
  inbox.awaiting('p1', now);
  assert.equal(inbox.completedSubmissions.size, 0, 'clock rollback prunes future completions');
  submit(inbox, 'reset'); inbox.replyCompleted(reply(), now); inbox.clear();
  assert.equal(inbox.completedSubmissions.size, 0);
  submit(inbox, 'reset'); assert.deepEqual(ids(inbox), ['reset']);
});
test('completion identities are isolated by profile and session', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'a'); submit(inbox, 'b', 'p2'); submit(inbox, 'c', 'p1', 's2');
  inbox.replyCompleted(reply({ profileId: 'p2' }), now);
  assert.deepEqual(ids(inbox, 'p2'), []);
  assert.deepEqual(ids(inbox), ['a', 'c']);
  inbox.replyCompleted(reply({ sessionId: 's2' }), now);
  assert.deepEqual(ids(inbox), ['a']);
  inbox.replyCompleted(reply(), now); assert.deepEqual(ids(inbox), []);
});
test('previews and unidentified events do not finish turns; clear resets identities', () => {
  const inbox = new ConversationReplies(); submit(inbox, 'a');
  for (const patch of [{ replyComplete: false }, { messageId: '', eventId: '' },
    { kind: 'task' }, { sessionId: '' }]) inbox.replyCompleted(reply(patch), now);
  assert.deepEqual(ids(inbox), ['a']);
  inbox.replyCompleted(reply(), now); inbox.clear(); submit(inbox, 'b');
  inbox.replyCompleted(reply(), now); assert.deepEqual(ids(inbox), []);
});
test('awaiting prunes expiry, backward clocks and nonfinite timestamps with a fixed bound', () => {
  const inbox = new ConversationReplies();
  submit(inbox, 'expired', 'p1', 's1', now - day);
  assert.deepEqual(ids(inbox), []);
  submit(inbox, 'future', 'p1', 's1', now + 1);
  assert.deepEqual(ids(inbox), []);
  submit(inbox, 'invalid', 'p1', 's1', NaN); assert.deepEqual(ids(inbox), []);
  for (let n = 0; n < 100; n++) submit(inbox, 'r' + n);
  assert.equal(ids(inbox).length, 64); assert.equal(ids(inbox)[0], 'r36');
  for (let n = 0; n < 200; n++) inbox.replyCompleted(reply({ messageId: 'm' + n, eventId: 'e' + n }), now);
  assert.ok(inbox.completedIdentities.size <= 128);
  inbox.awaiting('p1', now + day);
  assert.equal(inbox.completedIdentities.size, 0);
});
test('clock rollback prunes completion identities and pending notifications together', () => {
  const inbox = new ConversationReplies();
  inbox.remember(reply({ timestamp: now + 100 }), now + 100);
  inbox.awaiting('p1', now);
  assert.equal(inbox.completedIdentities.size, 0);
  assert.equal(inbox.forProfile('p1', now).length, 0);
  submit(inbox, 'fresh'); inbox.replyCompleted(reply(), now);
  assert.deepEqual(ids(inbox), []);
});
test('read identities isolate profiles and conversations and remain bounded and expiring', () => {
  const inbox = new ConversationReplies();
  inbox.markRead(reply(), now);
  assert.equal(inbox.wasRead(reply(), now + 1000), true);
  assert.equal(inbox.wasRead(reply({ eventId: 'other-channel', contentStage: 'replacement' }), now + 1000), true);
  assert.equal(inbox.wasRead(reply({ profileId: 'p2' }), now + 1000), false);
  assert.equal(inbox.wasRead(reply({ sessionId: 's2' }), now + 1000), false);
  assert.equal(inbox.wasRead(reply({ messageId: 'm2' }), now + 1000), false);
  inbox.markRead(reply({ messageId: '' }), now);
  assert.equal(inbox.wasRead(reply({ messageId: '' }), now), false);
  assert.equal(inbox.wasRead(reply(), now + day), false);
  inbox.markRead(reply(), now + 100);
  assert.equal(inbox.wasRead(reply(), now), false, 'clock rollback does not retain future records');
  for (let n = 0; n < 600; n++) inbox.markRead(reply({ messageId: 'm' + n }), now);
  assert.equal(inbox.readReplies.size, 512);
  assert.equal(inbox.wasRead(reply({ messageId: 'm0' }), now), false);
  assert.equal(inbox.wasRead(reply({ messageId: 'm599' }), now), true);
  inbox.clear(); assert.equal(inbox.readReplies.size, 0);
});
test('viewing a queued reply retains its read identity when the user later leaves', () => {
  const inbox = new ConversationReplies(); inbox.remember(reply(), now);
  assert.equal(inbox.viewed('p1', 'https://muse.ai/thread/s1').length, 1);
  assert.equal(inbox.forProfile('p1').length, 0);
  assert.equal(inbox.wasRead(reply()), true);
  assert.equal(inbox.wasRead(reply({ sessionId: 'other' })), false);
});

test('reading a successfully published reply keeps its identity after pending delivery is removed', () => {
  const inbox = new ConversationReplies(), delivered = reply();
  inbox.remember(delivered, now);
  inbox.complete(delivered, now);
  assert.equal(inbox.forProfile('p1', now).length, 0);
  inbox.viewed('p1', 'https://muse.ai/thread/s1');
  assert.equal(inbox.wasRead(reply({ eventId: 'late-dom', source: 'dom' })), true,
    'published replies must remain identifiable when their conversation becomes visible');
  assert.equal(inbox.wasRead(reply({ messageId: 'fresh' })), false);
});

test('delivered identity tracking is bounded, contains no reply body and keeps other chats unread', () => {
  const inbox = new ConversationReplies(), main = reply({ sessionId: 'main', mainConversation: true });
  inbox.remember(main); inbox.complete(main);
  const side = reply({ messageId: 'side', sessionId: 'side' });
  inbox.remember(side); inbox.complete(side);
  inbox.viewed('p2', 'https://muse.ai/');
  assert.equal(inbox.wasRead(main), false);
  inbox.viewed('p1', 'https://muse.ai/');
  assert.equal(inbox.wasRead(main), true);
  assert.equal(inbox.wasRead(side), false);
  inbox.viewed('p1', 'https://muse.ai/thread/side');
  assert.equal(inbox.wasRead(side), true);
  for (let n = 0; n < 600; n++) inbox.complete(reply({ messageId: 'delivery-' + n }), now);
  assert.equal(inbox.deliveredReplies.size, 512);
  assert.equal([...inbox.deliveredReplies.values()].some(item => 'body' in item || 'title' in item), false);
  inbox.forProfile('p1', now + day);
  assert.equal(inbox.deliveredReplies.size, 0);
  inbox.complete(reply(), now + 100);
  inbox.forProfile('p1', now);
  assert.equal(inbox.deliveredReplies.size, 0);
  inbox.complete(reply()); inbox.clear();
  assert.equal(inbox.deliveredReplies.size, 0);
});

// Compile the exact production method, stubbing only its external service boundaries.
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('AppCoordinator.ts', source, ts.ScriptTarget.Latest, true);
const methods = [];
const methodNames = [
  'handleWebNotification', 'flushPendingReplies', 'shouldSuppressWebNotification', 'canPublishLocalNotification'
];
for (const statement of ast.statements) {
  if (!ts.isClassDeclaration(statement)) continue;
  for (const name of methodNames) {
    const method = statement.members.find(member => member.name?.getText(ast) === name);
    if (method) methods.push(method.getText(ast));
  }
}
assert.equal(methods.length, methodNames.length, 'the production notification methods must exist');
const compiled = ts.transpileModule('class Harness {' + methods.join('\n') +
  '} module.exports = Harness;', { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText;
const timers = new Map();
let nextTimer = 1;
const sandbox = { module: { exports: {} }, PERSONAL_PUSH_MODE: false, parseBridgePayload: models.parseBridgePayload,
  NotificationHostScope: models.NotificationHostScope,
  resolveNotificationThrottleTag: models.resolveNotificationThrottleTag,
  isViewingReplySession: require(path.join(root, 'core/notifications/ConversationReplies.ets')).isViewingReplySession,
  setTimeout: (callback, delay) => { const id = nextTimer++; timers.set(id, { callback, delay }); return id; },
  formatNotificationDisplay: payload => ({ suppress: payload.body === 'suppress-fixture' }),
  chatNotificationMode: () => 'local',
  CoreServices: { logger: { info() {} } }, TAG: 'test' };
vm.runInNewContext(compiled, sandbox);
const Harness = sandbox.module.exports;
function coordinator(suppress = false) {
  const value = new Harness();
  Object.assign(value, { context: {}, activeProfile: { id: 'p1' },
    conversationReplies: new ConversationReplies(), isCurrentNotificationScope: () => true,
    shouldSuppressWebNotification: () => suppress, acknowledgeLocalReply() {},
    isAppForeground: () => true, flushPendingReplies() {} });
  return value;
}
for (const [name, suppress, patch] of [
  ['foreground completion', true, {}],
  ['foreground cloud receipt', true, { cloudReceipt: true }],
  ['background cloud receipt', false, { cloudReceipt: true }],
  ['display-suppressed completion', false, { body: 'suppress-fixture' }]
]) test(name + ' ends a submission without notification pending or losing the next round', () => {
  const value = coordinator(suppress), inbox = value.conversationReplies;
  submit(inbox, 'r1'); submit(inbox, 'r2');
  const serialized = JSON.stringify(reply(patch));
  value.handleWebNotification(serialized, '', '__payload__', {});
  value.handleWebNotification(serialized, '', '__payload__', {});
  assert.deepEqual(ids(inbox, 'p1', Date.now()), ['r2']);
  assert.equal(inbox.forProfile('p1').length, 0);
});
test('ordinary coordinator remember shares completion dedup and preview does not end a turn', () => {
  const value = coordinator(), inbox = value.conversationReplies;
  submit(inbox, 'r1'); submit(inbox, 'r2');
  value.handleWebNotification(JSON.stringify(reply({ replyComplete: false, contentStage: 'preview' })), '', '', {});
  assert.deepEqual(ids(inbox, 'p1', Date.now()), ['r1', 'r2']);
  value.handleWebNotification(JSON.stringify(reply()), '', '', {});
  value.handleWebNotification(JSON.stringify(reply()), '', '', {});
  assert.deepEqual(ids(inbox, 'p1', Date.now()), ['r2']);
  assert.equal(inbox.forProfile('p1').length, 1);
});
function deliveryCoordinator(foreground = true) {
  timers.clear();
  const value = new Harness();
  const queued = [];
  Object.assign(value, { context: {}, activeProfile: { id: 'p1' }, webMountKey: 'host-1',
    currentUrl: 'https://muse.ai/chat/main', disposed: false, switching: false,
    notificationRetryTimer: -1, notificationRetryAttempt: 0,
    conversationReplies: new ConversationReplies(), isCurrentNotificationScope: () => true,
    isAppForeground: () => foreground, acknowledgeLocalReply() {},
    queueWebNotification(candidate, tag, scope) {
      queued.push({ candidate, tag, scope });
      if (!value.failPublish) value.conversationReplies.complete(candidate);
    } });
  return { value, queued };
}
test('five foreground side completions publish immediately while main stays visible', () => {
  const { value, queued } = deliveryCoordinator();
  for (let n = 0; n < 5; n++) {
    value.handleWebNotification(JSON.stringify(reply({ eventId: 'side:' + n,
      messageId: 'side:' + n })), '', '__payload__', {});
    assert.equal(queued.length, n + 1, 'an offscreen reply must not wait for Home');
  }
  assert.equal(value.conversationReplies.forProfile('p1').length, 0);
  assert.equal(queued[0].scope.profileId, 'p1');
  assert.equal(queued[0].scope.mountKey, 'host-1');
});
test('five visible-chat replies remain suppressed and background replies publish immediately', () => {
  for (const foreground of [true, false]) {
    const { value, queued } = deliveryCoordinator(foreground);
    value.currentUrl = 'https://muse.ai/chat/s1';
    for (let n = 0; n < 5; n++) value.handleWebNotification(JSON.stringify(reply({
      eventId: 'round:' + n, messageId: 'round:' + n })), '', '__payload__', {});
    assert.equal(queued.length, foreground ? 0 : 5);
    assert.equal(value.conversationReplies.forProfile('p1').length, 0);
  }
});
test('main protocol identity distinguishes home from offscreen side conversations', () => {
  const { value, queued } = deliveryCoordinator(); value.currentUrl = 'https://muse.ai/';
  value.handleWebNotification(JSON.stringify(reply({ mainConversation: true })), '', '', {});
  assert.equal(queued.length, 0);
  value.handleWebNotification(JSON.stringify(reply({ sessionId: 'side' })), '', '', {});
  assert.equal(queued.length, 1);
  value.currentUrl = 'https://muse.ai/thread/side';
  value.handleWebNotification(JSON.stringify(reply({ mainConversation: true, messageId: 'main-offscreen' })), '', '', {});
  assert.equal(queued.length, 2);
  value.conversationReplies.remember(reply({ mainConversation: true, messageId: 'pending-main' }));
  assert.equal(value.conversationReplies.viewed('p1', 'https://muse.ai/').length, 1);
});
test('a completed reply read in the foreground cannot reappear after Home as a replay', () => {
  const { value, queued } = deliveryCoordinator();
  let foreground = true;
  value.isAppForeground = () => foreground;
  value.currentUrl = 'https://muse.ai/thread/s1';
  value.handleWebNotification(JSON.stringify(reply({ cloudReceipt: true })), '', '', {});
  foreground = false;
  value.handleWebNotification(JSON.stringify(reply()), '', '', {});
  assert.equal(queued.length, 0, 'the same read message must not become a delayed notification');
  value.handleWebNotification(JSON.stringify(reply({ eventId: 'new', messageId: 'new' })), '', '', {});
  assert.equal(queued.length, 1, 'a genuinely new reply remains deliverable');
});
test('a failed offscreen publication retries while the application stays foreground', () => {
  const { value, queued } = deliveryCoordinator();
  value.failPublish = true;
  value.handleWebNotification(JSON.stringify(reply()), '', '__payload__', {});
  assert.equal(queued.length, 1);
  assert.equal(timers.size, 1);
  const [id, timer] = [...timers][0]; timers.delete(id);
  assert.equal(timer.delay, 1500);
  value.failPublish = false; timer.callback();
  assert.equal(queued.length, 2);
  assert.equal(value.conversationReplies.forProfile('p1').length, 0);
});
test('retry skips a conversation opened since failure and only queues eligible replies', () => {
  const { value, queued } = deliveryCoordinator();
  value.failPublish = true;
  value.handleWebNotification(JSON.stringify(reply()), '', '__payload__', {});
  value.currentUrl = 'https://muse.ai/chat/s1';
  const [id, timer] = [...timers][0]; timers.delete(id); timer.callback();
  assert.equal(queued.length, 1, 'viewing a chat must stop its pending alert');
  assert.equal(timers.size, 0, 'suppressed entries must not keep retry timers alive');
  value.conversationReplies.remember(reply({ sessionId: 'other', messageId: 'other' }));
  value.failPublish = false; value.flushPendingReplies();
  assert.deepEqual(queued.map(item => item.candidate.sessionId), ['s1', 'other']);
});
test('pending delivery remains isolated from other profiles, switches and disposal', () => {
  for (const state of ['disposed', 'switching', 'other-profile']) {
    const { value, queued } = deliveryCoordinator();
    value.conversationReplies.remember(reply({ profileId: state === 'other-profile' ? 'p2' : 'p1' }));
    if (state !== 'other-profile') value[state] = true;
    value.flushPendingReplies();
    assert.equal(queued.length, 0);
    assert.equal(timers.size, 0);
  }
});
console.log('Conversation turns: ' + passed + ' tests passed.');
