'use strict';

// Replay the real emitter listeners, page lifecycle and keeper arbitration.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'app/AppCoordinator.ets'), 'utf8').replace(/\r/g, '');
const constants = source.match(/^const DOWNLOAD_\w+:[^;]+;/gm);
const methods = ['onPageHide', 'subscribeDownloadEvents', 'syncBackgroundKeeper',
  'syncDownloadKeeper', 'releaseKeeperIfIdle'].map(name =>
  source.match(new RegExp('^  (?:private )?' + name + '\\([\\s\\S]*?^  }', 'm'))[0]);
const js = ts.transpileModule(constants.join('\n') + '\nclass Coordinator {\n' +
  '  clearUpdateCheckTimer(): void {}\n  clearBfCacheRelax(): void {}\n  stopLocalPushPresence(): void {}\n' +
  methods.join('\n') + '\n}',
  { compilerOptions: { target: ts.ScriptTarget.ES2021 } }).outputText;
const noop = () => {};
const events = new Map();
const keeper = { active: false, starts: 0, stops: 0,
  async acquire() { this.active = true; this.starts++; },
  async release() { this.active = false; this.stops++; } };
const State = { IDLE: 'idle', RUNNING: 'running', ERROR: 'error', STARTING: 'starting' };
const bindings = { emitter: { on: (name, fn) => events.set(name, fn) }, ProxyRuntimeState: State,
  BackgroundKeeper: keeper, copyDownloadState: value => ({ ...value }), CoreServices: { logger: { warn: noop } } };
const Coordinator = new Function(...Object.keys(bindings), js + '\nreturn Coordinator;')(...Object.values(bindings));
const c = Object.assign(new Coordinator(), {
  context: {}, pageVisible: true, disposed: false, notificationReadGeneration: 0,
  proxyManager: { setAppForeground: noop }, proxySnapshot: { state: State.IDLE, networkTransitionPending: false },
  downloadState: { visible: false, isDownloading: false }, cancelDirectPrewarm: noop, stopTrafficRefresh: noop,
  waitForLocalReply: noop, flushPendingReplies: noop, pollLocalPushReceiver: noop, publish: noop
});
c.subscribeDownloadEvents();
const send = data => events.get('webDownloadState')({ data });
for (const end of [2, 3, 0]) {
  c.pageVisible = true;
  send(1);
  c.onPageHide();
  assert.equal(keeper.active, true);
  send(end);
  assert.equal(c.downloadState.visible, end !== 0);
  assert.equal(keeper.active, false);
  const starts = keeper.starts;
  c.onPageHide();
  assert.equal(keeper.starts, starts, 'a result dialog cannot start a transfer task');
}
c.proxySnapshot.state = State.RUNNING;
c.syncBackgroundKeeper();
assert.equal(keeper.active, false, 'an idle proxy never acquires DATA_TRANSFER');
send(1); send(2);
assert.equal(keeper.active, false, 'a running proxy cannot retain a completed transfer task');
c.proxySnapshot.state = State.ERROR;
c.syncBackgroundKeeper();
assert.equal(keeper.active, false);
send(1);
c.proxySnapshot.state = State.IDLE;
c.syncBackgroundKeeper();
assert.equal(keeper.active, true, 'closing the proxy cannot interrupt an actual download');
send(3);
assert.equal(keeper.active, false);
send(1);
assert.equal(keeper.active, true);
c.pageVisible = true;
c.releaseKeeperIfIdle();
assert.equal(keeper.active, false, 'foreground return immediately releases DATA_TRANSFER');
const starts = keeper.starts;
c.downloadState.isDownloading = false;
c.disposed = true;
send(1);
assert.equal(keeper.starts, starts);
assert.equal(c.downloadState.isDownloading, false);
console.log('PASS real hidden downloads only; success, failure, cancel, foreground, idle proxy and teardown');
