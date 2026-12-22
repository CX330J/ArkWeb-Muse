'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
function methodSource(source, signature) {
  const start = source.indexOf(signature);
  if (start < 0) throw Error(`Missing production method ${signature}`);
  const body = source.indexOf('{', start);
  let depth = 0;
  for (let index = body; index < source.length; index++) {
    if (source[index] === '{') depth++;
    if (source[index] === '}') depth--;
    if (depth === 0) return source.slice(start, index + 1);
  }
  throw Error(`Unclosed production method ${signature}`);
}
function loadClass(source, globals) {
  const exports = {};
  const compiled = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  vm.runInNewContext(compiled, { exports, ...globals });
  return exports;
}

const sheetSource = read('entry/src/main/ets/ui/proxy/SubscriptionSheet.ets');
const sheetMethods = [
  methodSource(sheetSource, 'private clearPoolOptimisticTimer('),
  methodSource(sheetSource, 'private onEnabledIdsChanged('),
  methodSource(sheetSource, 'private sameEnabledIds('),
  methodSource(sheetSource, 'private onPoolToggle(')
];
const pendingTimers = new Map();
let nextTimer = 1;
const sheetHarness = loadClass('export class SheetHarness { ' + sheetMethods.join('\n') + '\n}', {
  animateAt120Hz: (_context, _duration, _curve, callback) => callback(),
  curves: { responsiveSpringMotion: () => ({}) },
  PILL_ANIM_MS: 160,
  STANDARD_OPTIMISTIC_TIMEOUT_MS: 2000,
  setTimeout: (callback, delay) => {
    const id = nextTimer++;
    pendingTimers.set(id, { callback, delay });
    return id;
  },
  clearTimeout: id => pendingTimers.delete(id)
}).SheetHarness;

function newSheet() {
  return Object.assign(new sheetHarness(), {
    disposed: false,
    lifecycleEpoch: 0,
    poolEpoch: 0,
    poolOptimisticTimer: -1,
    subscriptions: [{ id: 'one' }, { id: 'two' }],
    enabledSubscriptionIds: ['one'],
    poolEnabledIds: [],
    poolSelectionLocal: false,
    getUIContext: () => ({}),
    isPoolEnabled(id) {
      const source = this.poolSelectionLocal ? this.poolEnabledIds : this.enabledSubscriptionIds;
      return source.includes(id);
    },
    onToggleSubscriptionEnabled() {}
  });
}

const ui = newSheet();
ui.onPoolToggle({ id: 'one' }, false);
assert.equal(ui.poolSelectionLocal, true, 'the tap paints its local optimistic selection');
assert.deepEqual(Array.from(ui.poolEnabledIds), [], 'the tapped subscription is optimistically removed');
const timeoutId = ui.poolOptimisticTimer;
assert.equal(pendingTimers.get(timeoutId).delay, 2000, 'the chain toggle has a two-second safety timeout');
pendingTimers.get(timeoutId).callback();
assert.equal(ui.poolSelectionLocal, false, 'timeout retires an unacknowledged optimistic state');
assert.deepEqual(Array.from(ui.poolEnabledIds), [], 'timeout returns rendering to the host array');

const echo = newSheet();
echo.onPoolToggle({ id: 'one' }, false);
const echoedTimer = echo.poolOptimisticTimer;
echo.enabledSubscriptionIds = ['one', 'two'];
echo.onEnabledIdsChanged();
assert.equal(echo.poolSelectionLocal, false, 'a fresh host prop retires optimistic state');
assert.equal(echo.poolOptimisticTimer, -1, 'host acknowledgement cancels the fallback timer');
assert.equal(pendingTimers.has(echoedTimer), false);

const coordinatorSource = read('entry/src/main/ets/app/AppCoordinator.ets');
const coordinatorMethod = methodSource(coordinatorSource, 'async setSubscriptionEnabled(');
const outcomes = { SUPERSEDED: 'superseded', BUSY: 'busy', FAILED: 'failed' };
const coordinatorClass = loadClass('export class CoordinatorHarness { ' + coordinatorMethod + '\n}', {
  ProxyTransitionOutcome: outcomes,
  PROXY_LANE_SUBSCRIPTION_ENABLED: 'subscription-enabled:'
}).CoordinatorHarness;
async function rejectedHostOutcome(outcome) {
  let publishedIds = null;
  const coordinator = Object.assign(new coordinatorClass(), {
    enabledSubscriptionIds: ['host-enabled'],
    lifecycleQueue: {
      enqueue: async () => ({ seq: 7, result: { outcome } }),
      isSupersededInLane: () => false
    },
    toast() {},
    publish() { publishedIds = this.enabledSubscriptionIds; }
  });
  const previousIds = coordinator.enabledSubscriptionIds;
  await coordinator.setSubscriptionEnabled('candidate', true);
  assert.notEqual(coordinator.enabledSubscriptionIds, previousIds, `${outcome} publishes fresh array identity`);
  assert.notEqual(publishedIds, previousIds, `${outcome} snapshot reaches the @Prop watcher`);
  assert.deepEqual(Array.from(publishedIds), ['host-enabled']);
}

Promise.all([rejectedHostOutcome(outcomes.BUSY), rejectedHostOutcome(outcomes.FAILED)])
  .then(() => console.log('PASS chained-pool timeout and fresh host array on BUSY/FAILED'))
  .catch(error => { console.error(error); process.exitCode = 1; });
