/* Exercise the production read-cleanup entry points with deferred system I/O. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const source = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('Coordinator.ts', source, ts.ScriptTarget.Latest, true);
const declaration = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === 'AppCoordinator');
const names = ['noteWebLoadState', 'markVisibleConversationRead', 'cancelCloudPushWarmup', 'onPageHide'];
const methods = names.map(name => {
  const method = declaration.members.find(member => member.name?.getText(ast) === name);
  assert.ok(method, name);
  return method.getText(ast);
});
const sandbox = { module: { exports: {} },
  isMuseOrigin: value => /^https:\/\/muse\.ai(?:\/|$)/.test(value),
  notificationSessionFromUrl: value => value.match(/\/thread\/([^/?#]+)/)?.[1] || '',
  CoreServices: { logger: { warn() {} } }, TAG: 'fixture' };
vm.runInNewContext(ts.transpileModule('class Harness {' + methods.join('\n') +
  '} module.exports = Harness;', { compilerOptions: { target: ts.ScriptTarget.ES2021,
    module: ts.ModuleKind.CommonJS } }).outputText, sandbox);
function fixture() {
  const value = new sandbox.module.exports();
  const queries = [], cancellations = [];
  Object.assign(value, { activeProfile: { id: 'p1', isIncognito: false },
    currentUrl: 'https://muse.ai/', webMountKey: 'mount1', pageVisible: true,
    pushReceiverWebReady: true, disposed: false, switching: false,
    notificationReadGeneration: 0, notificationRetryAttempt: 0, context: null, cloudPushWarmupTimerId: -1,
    proxySnapshot: { state: 'idle' },
    syncBackgroundKeeper(...args) { assert.deepEqual(args, []); },
    isAppForeground() { return this.pageVisible; },
    conversationReplies: { viewed: () => [] }, acknowledgeLocalReply() {},
    cloudPush: { trackConversation: async () => {} },
    notificationService: {
      cancelVisibleConversation(profile, url, current) {
        queries.push({ profile, url, current }); return Promise.resolve();
      },
      cancelByTag(profile, session) { cancellations.push({ profile, session }); return Promise.resolve(); }
    }
  });
for (const name of ['waitForLocalReply', 'pollLocalPushReceiver', 'clearUpdateCheckTimer', 'clearBfCacheRelax',
    'pauseBfCacheRelax',
    'stopLocalPushPresence', 'clearStorageRestoreAfterFirstMusePageEnd',
    'maybeCommitCookieJarClean', 'maybeAdvanceBlanklessEpoch', 'maybeEmitStartupTimeline',
    'maybeScheduleIdlePrefetch', 'flushPendingReplies', 'cancelDirectPrewarm', 'stopTrafficRefresh']) value[name] = () => {};
  value.proxyManager = { setAppForeground() {} };
  return { value, queries, cancellations };
}
const state = overrides => ({ currentUrl: 'https://muse.ai/', title: 'Muse',
  progress: 100, isLoading: false, hasError: false, ...overrides });
let passed = 0;
function test(name, run) { run(); passed++; console.log('PASS ' + name); }
test('repeated clean title and progress states do not query notifications again', () => {
  const { value, queries } = fixture();
  for (let i = 0; i < 100; i++) value.noteWebLoadState(state({ title: 'Muse ' + i }));
  assert.equal(queries.length, 0);
});
test('a completed navigation or reload clears the visible conversation once', () => {
  const { value, queries, cancellations } = fixture();
  const currentUrl = 'https://muse.ai/thread/side';
  value.noteWebLoadState(state({ currentUrl }));
  value.noteWebLoadState(state({ currentUrl, title: 'Updated title' }));
  assert.equal(queries.length, 1);
  assert.equal(cancellations.length, 1);
  value.noteWebLoadState(state({ currentUrl, isLoading: true }));
  value.noteWebLoadState(state({ currentUrl }));
  assert.equal(queries.length, 2);
});
test('failed, unrelated and background pages cannot mark a conversation read', () => {
  for (const patch of [{ hasError: true }, { currentUrl: 'https://other.example/' }, { isLoading: true }]) {
    const { value, queries, cancellations } = fixture();
    value.pushReceiverWebReady = false;
    value.noteWebLoadState(state(patch));
    assert.equal(queries.length, 0);
    assert.equal(cancellations.length, 0);
  }
  const { value, queries } = fixture(); value.pageVisible = false;
  value.noteWebLoadState(state({ currentUrl: 'https://muse.ai/thread/side' }));
  assert.equal(queries.length, 0);
});
test('Home followed by return to the same page invalidates the old system query', () => {
  const { value, queries } = fixture();
  value.markVisibleConversationRead();
  const old = queries[0].current;
  assert.equal(old(), true);
  value.onPageHide();
  assert.equal(old(), false);
  value.pageVisible = true;
  assert.equal(old(), false, 'the earlier foreground query must stay invalid');
  value.markVisibleConversationRead();
  assert.equal(queries[1].current(), true);
});
test('a newer read pass and route or account replacement invalidate earlier cleanup', () => {
  const { value, queries } = fixture();
  value.markVisibleConversationRead(); value.markVisibleConversationRead();
  assert.equal(queries[0].current(), false);
  assert.equal(queries[1].current(), true);
  value.currentUrl = 'https://muse.ai/thread/side';
  assert.equal(queries[1].current(), false);
  value.markVisibleConversationRead(); value.activeProfile.id = 'p2';
  assert.equal(queries[2].current(), false);
});
test('foreground entry cannot clear an unread conversation before its page is ready', () => {
  for (const patch of [{ pushReceiverWebReady: false }, { switching: true },
    { disposed: true }, { pageVisible: false }, { currentUrl: 'https://other.example/' }]) {
    const { value, queries, cancellations } = fixture();
    let viewed = 0;
    value.conversationReplies.viewed = () => { viewed++; return []; };
    Object.assign(value, patch);
    value.markVisibleConversationRead();
    assert.equal(viewed, 0, JSON.stringify(patch));
    assert.equal(queries.length, 0);
    assert.equal(cancellations.length, 0);
  }
});
test('a system cleanup pending when navigation starts becomes invalid immediately', () => {
  const { value, queries } = fixture();
  value.markVisibleConversationRead();
  const old = queries[0].current;
  value.noteWebLoadState(state({ isLoading: true }));
  assert.equal(old(), false);
  value.noteWebLoadState(state());
  assert.equal(queries.length, 2);
  assert.equal(queries[1].current(), true);
});
console.log('Notification read cleanup: ' + passed + ' tests passed.');
