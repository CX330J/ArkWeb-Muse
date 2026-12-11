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

// Compile the exact production method, stubbing only its external service boundaries.
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('AppCoordinator.ts', source, ts.ScriptTarget.Latest, true);
let handle;
for (const statement of ast.statements) {
  if (!ts.isClassDeclaration(statement)) continue;
  handle ||= statement.members.find(member => member.name?.getText(ast) === 'handleWebNotification');
}
assert.ok(handle, 'the coordinator method must exist');
const compiled = ts.transpileModule('class Harness {' + handle.getText(ast) +
  '} module.exports = Harness;', { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText;
const sandbox = { module: { exports: {} }, parseBridgePayload: models.parseBridgePayload,
  formatNotificationDisplay: payload => ({ suppress: payload.body === 'suppress-fixture' }),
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
console.log('Conversation turns: ' + passed + ' tests passed.');
