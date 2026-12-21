const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require('./test-notification-content.cjs');
const { WEB_SIDE_REPLY_RECEIVER } = require('../entry/src/main/ets/web/WebNotificationReceivers.ets');
const lifetimeSource = fs.readFileSync(path.join(__dirname, '../entry/src/main/ets/web/WebEnhancementScripts.ets'), 'utf8');
const lifetimeAst = ts.createSourceFile('WebEnhancementScripts.ts', lifetimeSource, ts.ScriptTarget.Latest, true);
const lifetimeDeclaration = lifetimeAst.statements.find(statement =>
  ts.isFunctionDeclaration(statement) && statement.name?.text === 'withDomLifetime');
assert.ok(lifetimeDeclaration, 'withDomLifetime production wrapper exists');
const lifetimeJs = ts.transpileModule(lifetimeDeclaration.getText(lifetimeAst), {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;
const withDomLifetime = new Function(lifetimeJs + '\nreturn withDomLifetime;')();

function fixture(queue) {
  const events = new Map();
  let timers = 0;
  const context = vm.createContext({
    document: {},
    Proxy: function () { throw new Error('side receiver must not proxy module factories'); },
    setTimeout() { timers++; },
    setInterval() { timers++; },
    addEventListener(type, listener) { events.set(type, listener); }
  });
  context.window = context;
  if (queue !== undefined) context.TURBOPACK = queue;
  const before = Object.getOwnPropertyDescriptor(context, 'TURBOPACK');
  vm.runInContext(withDomLifetime(WEB_SIDE_REPLY_RECEIVER + '\nwindow.__testSideReceiver=sideReceiver;',
    'side-receivers'), context);
  assert.deepEqual(Object.getOwnPropertyDescriptor(context, 'TURBOPACK'), before,
    'Turbopack descriptor is untouched, including when not yet initialized');
  assert.equal(timers, 0, 'no receiver timers or polling');
  assert.equal(context.__museArmSideReceiver('side', 'request', 10000), undefined);
  assert.equal(context.__museDisposeSideReceivers(), undefined);
  assert.equal(context.__museDisposeSideReceivers(), undefined, 'disposal is idempotent');
  for (const record of [null, {}, { event: 'delta.message_done' }, { event: 'message.assistant' }]) {
    assert.equal(context.__testSideReceiver.accept(record), true,
      'current-document notification records are never filtered by the retired receiver');
  }
  return { context, events };
}

const originalFactory = function (moduleContext) { moduleContext.s(['value', 0, 42]); };
originalFactory.toString = () => { throw new Error('module exports must not be scanned'); };
const initialChunk = ['client', 1, originalFactory];
const queue = [initialChunk];
const originalPush = queue.push;
const initial = fixture(queue);
assert.equal(initial.context.TURBOPACK, queue);
assert.equal(queue.push, originalPush);
assert.equal(queue[0], initialChunk);
assert.equal(queue[0][2], originalFactory, 'queued module factory identity is preserved');

let receivedContext;
const moduleContext = { s(values) { assert.deepEqual(values, ['value', 0, 42]); } };
const runtime = { push(chunk) { receivedContext = moduleContext; chunk[2](moduleContext); } };
const runtimePush = runtime.push;
const absent = fixture();
absent.context.TURBOPACK = runtime;
runtime.push(initialChunk);
assert.equal(absent.context.TURBOPACK, runtime, 'late runtime replacement is not intercepted');
assert.equal(runtime.push, runtimePush);
assert.equal(receivedContext, moduleContext, 'module context identity is preserved');
fixture(runtime);
for (const persisted of [true, false]) initial.events.get('pagehide')?.({ persisted });
assert.equal(queue.push, originalPush, 'lifecycle teardown does not alter the runtime');
console.log('PASS side receiver compatibility stubs leave Turbopack and local notifications untouched');
