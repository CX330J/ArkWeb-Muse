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

function fixture() {
  let now = 10000, seq = 0, enabled = true;
  const timers = new Map(), events = new Map(), calls = [], requests = [];
  const state = { connected: true, listener: null, retains: 0, releases: 0, created: 0, connectionId: 'one', disconnects: 0, implicitAck: false };
  const main = {
    updateConfig(value) { calls.push(['main-config', value]); },
    updatePolicy(value) { calls.push(['main-policy', value]); }
  };
  const context = vm.createContext({
    AbortController, Promise, isEnabled: () => enabled,
    setTimeout(fn, delay) { const id = ++seq; timers.set(id, { fn, at: now + delay }); return id; },
    clearTimeout(id) { timers.delete(id); },
    Date: class extends Date { static now() { return now; } },
    addEventListener(type, fn) {
      const listeners = events.get(type) || [];
      listeners.push(fn);
      events.set(type, listeners);
    },
    recentIntent() { return null; },
    state, main, calls, requests, document: {}
  });
  context.window = context;
  vm.runInContext(withDomLifetime(WEB_SIDE_REPLY_RECEIVER + '\nwindow.__testSideReceiver=sideReceiver;',
    'side-receivers'), context);
  // Exercise the initial array, runtime replacement object and module context.
  vm.runInContext('TURBOPACK=[]; TURBOPACK={push:function(chunk){chunk[2]({s:function(values){for(var i=0;i<values.length;i+=3){window[values[i]]=values[i+2];}}});}};', context);
  vm.runInContext('TURBOPACK.push(["client",1,function(e){function Z(config,policy){state.created++;calls.push(["config",config]);calls.push(["policy",policy]);return {retainForDocument:function(){},retain:function(){state.retains++;return function(){state.releases++;};},activateConfig:function(){},subscribe:function(fn){state.listener=fn;return function(){state.listener=null;};},updateConfig:function(value){calls.push(["config",value,requests.every(function(r){return r.signal.aborted;})]);},updatePolicy:function(value){calls.push(["policy",value]);},getSnapshot:function(){return {isConnected:state.connected,getConnectionHealth:function(){return {connectionId:state.connectionId};},disconnect:function(){state.disconnects++;},sendRequest:function(name,params,options){requests.push({name:name,params:params,signal:options.signal,meta:options.onResponseMeta});return Promise.resolve(state.implicitAck?undefined:{session_id:params.session_id,conn_id:state.connectionId,capabilities:{official:true}});}};}};}function q(){return main;}e.s(["Z",0,Z,"q",0,q,"o",0,function(){}]);}]);', context);
  vm.runInContext('TURBOPACK.push(["params",2,function(e){e.s(["T",0,function(route){return {session_id:route.sessionId,after_stream_seq:0,after_chat_event_seq:0,capabilities:{official:true}};}]);}]);', context);
  const config = { gatewayUrl: 'wss://gateway.example', vmName: 'vm', onLifecycleEvent() {}, credentials: 'NEVER_COPY' };
  const policy = { attestationTier: 'strict', cvmEnabled: true, cvmReplacementEnabled: true, presenceRequiresRecentInput: true, transport: 'NEVER_COPY' };
  context.initialConfig = config; context.initialPolicy = policy;
  vm.runInContext('q(initialConfig,initialPolicy)', context);
  function tick(ms) {
    const end = now + ms;
    for (;;) {
      const due = [...timers].filter(([, v]) => v.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
      if (!due) break;
      now = due[1].at; timers.delete(due[0]); due[1].fn();
    }
    now = end;
  }
  function arm(id, request = id) { context.__museArmSideReceiver(id, request, now); }
  function event(name, value = {}) {
    for (const listener of events.get(name) || []) listener(value);
  }
  return { context, main, state, calls, requests, arm, tick, event, now: () => now,
    disable() { enabled = false; },
    accept(record) {
      context.record = record;
      return vm.runInContext('window.__testSideReceiver.accept(record)', context);
    } };
}

(async () => {
  const f = fixture();
  assert.equal(f.state.created, 0, 'idle document does not start a second socket');
  f.arm('side'); await Promise.resolve();
  assert.equal(f.state.created, 1); assert.equal(f.state.retains, 1);
  assert.equal(f.requests.length, 1);
  assert.equal(f.requests[0].params.session_id, 'side');
  assert.equal(f.requests[0].params.capabilities.official, true);
  assert.deepEqual(Object.keys(f.calls.find(c => c[0] === 'config')[1]).sort(), ['gatewayUrl', 'vmName']);
  assert.equal(f.calls.find(c => c[0] === 'policy')[1].transport, undefined);
  f.arm('side'); assert.equal(f.requests.length, 1, 'same submission is idempotent');
  assert.equal(f.accept({event:'delta.message_done',ts_ms:f.now()-1,payload:{session_id:'side',status:'completed'}}), false, 'historical replay cannot finish or notify a fresh turn');
  assert.equal(f.requests[0].signal.aborted, false);
  assert.equal(f.accept({event:'message.assistant',ts_ms:NaN,payload:{session_id:'side'}}),false);
  assert.equal(f.accept({event:'message.assistant',payload:{session_id:'side'}}),false);
  assert.equal(f.accept({event:'delta.message_done',ts_ms:f.now(),payload:{session_id:'side',status:'completed',role:'user'}}), false);
  assert.equal(f.accept({event:'delta.message_done',ts_ms:f.now(),payload:{session_id:'side',status:'completed',display_text_ready:false}}), false);
  f.tick(0); assert.equal(f.requests[0].signal.aborted, false, 'nonassistant and display-not-ready records cannot stop the stream');
  f.accept({event:'delta.message_done',ts_ms:f.now(),payload:{session_id:'side',status:'completed'}});
  f.tick(0); assert.equal(f.requests[0].signal.aborted, true);
  assert.equal(f.state.releases, 0, 'terminal stream abort retains the document client');
  f.arm('next'); await Promise.resolve();
  assert.equal(f.state.created, 1); assert.equal(f.state.retains, 1);
  f.main.updatePolicy({attestationTier:'strictest',cvmEnabled:true,cvmReplacementEnabled:false,presenceRequiresRecentInput:false});
  assert.equal(f.calls.filter(c=>c[0]==='policy').at(-1)[1].attestationTier, 'strictest');
  f.event('pagehide', {persisted:true}); assert.equal(f.requests.at(-1).signal.aborted, true);
  assert.equal(f.state.releases, 0);
  f.event('pageshow'); await Promise.resolve(); assert.equal(f.requests.length, 3);
  f.state.connected=false; f.state.listener(); assert.equal(f.requests.at(-1).signal.aborted, true);
  f.state.connected=true; f.state.listener(); await Promise.resolve(); assert.equal(f.requests.length, 4);
  f.state.connectionId='two'; f.state.listener(); await Promise.resolve();
  assert.equal(f.requests.length, 5, 'connected-to-connected connection replacement resubscribes');
  assert.equal(f.requests[3].signal.aborted, true);
  f.main.updateConfig({gatewayUrl:'wss://other.example',vmName:'other'});
  assert.equal(f.calls.filter(c=>c[0]==='config').at(-1)[2], true, 'target changes abort streams before changing config');
  f.arm('other'); await Promise.resolve();
  f.main.updateConfig(null); assert.equal(f.requests.at(-1).signal.aborted, true); assert.equal(f.state.releases, 0);
  f.main.updateConfig({gatewayUrl:'wss://third.example',vmName:'third'}); f.arm('third'); await Promise.resolve();
  assert.equal(f.requests.at(-1).signal.aborted, false, 'valid config resumes after a null config');
  f.context.__museDisposeSideReceivers(); f.context.__museDisposeSideReceivers(); assert.equal(f.state.releases, 1, 'cleanup is idempotent');

  const bounded = fixture();
  for (let i=0;i<5;i++) { bounded.arm('s'+i); await Promise.resolve(); }
  assert.equal(bounded.requests[0].signal.aborted, true, 'oldest of more than four pending sessions is aborted');
  assert.equal(bounded.requests.slice(1).filter(r=>!r.signal.aborted).length, 4);
  bounded.tick(120000); assert.equal(bounded.requests.every(r=>r.signal.aborted), true);
  assert.equal(bounded.state.releases, 0);
  bounded.event('pagehide', {persisted:false}); assert.equal(bounded.state.releases, 1);

  const disabled = fixture(); disabled.arm('side'); await Promise.resolve(); disabled.disable();
  disabled.event('muse-host-visibility'); assert.equal(disabled.requests[0].signal.aborted, true);
  assert.equal(disabled.state.releases, 0);
  disabled.context.__museDisposeSideReceivers(); assert.equal(disabled.state.releases, 1);
  const invalid = fixture(); invalid.arm('bad/session'); invalid.arm('bad session');
  assert.equal(invalid.state.created, 0, 'invalid ids cannot create subscriptions');
  const failed = fixture(); failed.arm('side'); await Promise.resolve();
  assert.equal(failed.accept({event:'delta.message_done',ts_ms:failed.now(),payload:{session_id:'side',status:'failed'}}), false);
  failed.tick(0); assert.equal(failed.requests[0].signal.aborted, true, 'failed terminal stops without displaying a reply');
  const implicit=fixture(); implicit.state.implicitAck=true; implicit.arm('side'); await Promise.resolve();
  implicit.tick(5000); assert.equal(implicit.requests.length,1,'implicit first-event ACK keeps a healthy subscription');
  console.log('PASS independent side receivers: official factory capture, bounded pending/replay/timeout, policy and target updates, reconnect, BFCache, teardown');
})().catch(error => { console.error(error); process.exitCode = 1; });
