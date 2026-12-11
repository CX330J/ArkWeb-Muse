const assert=require('node:assert/strict');
const vm=require('node:vm');
require('./test-notification-content.cjs');
const {CHAT_ROUTE_TRANSITION_JS,buildDefaultEnhancementScripts}=require('../entry/src/main/ets/web/WebEnhancementScripts.ets');
for(const kind of ['hatch-mobile-push','hatch-mobile-pop','hatch-desktop-replace',null]){
 let skipped=0,calls=0;
 const callback=()=>{};
 const transition={skipTransition(){skipped++;},ready:Promise.resolve(),finished:Promise.resolve(),updateCallbackDone:Promise.resolve()};
 const document={documentElement:{getAttribute:()=>kind},startViewTransition(...args){assert.equal(this,document);assert.equal(args[0],callback);calls++;return transition;}};
 const context=vm.createContext({window:{},document,Reflect});
 vm.runInContext(CHAT_ROUTE_TRANSITION_JS,context);vm.runInContext(CHAT_ROUTE_TRANSITION_JS,context);
 assert.equal(document.startViewTransition(callback),transition);
 assert.equal(calls,1);assert.equal(skipped,kind==='hatch-mobile-push'||kind==='hatch-mobile-pop'?1:0);
}
vm.runInNewContext(CHAT_ROUTE_TRANSITION_JS,{window:{},document:{}});
const scripts=buildDefaultEnhancementScripts();assert.equal(scripts.filter(s=>s.script===CHAT_ROUTE_TRANSITION_JS).length,1);
console.log('PASS mobile route snapshots: scoped skip, native callback and promise identity, idempotence, unsupported browser');
