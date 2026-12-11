const assert = require('node:assert/strict');
const vm = require('node:vm');
const {fixture} = require('./test-notification-content.cjs');
const crypto = require('node:crypto').webcrypto;
(async () => {
  const f=fixture(), listeners=new Map(), stored=new Map(), arms=[];
  const log={getAttribute:()=>'',querySelectorAll:()=>[]};
  const editor={tagName:'TEXTAREA',value:'First prompt',closest:()=>null};
  f.document.querySelector=selector=>selector==='[role="log"]'?log:selector==='textarea'?editor:null;
  f.document.addEventListener=(name,fn)=>listeners.set(name,fn);
  f.context.crypto=crypto;f.context.TextEncoder=TextEncoder;f.context.Uint32Array=Uint32Array;
  f.context.chatLog=()=>log;f.context.contentBackground=()=>false;f.context.post=value=>f.emitted.push(value);
  f.context.sessionStorage={getItem:key=>stored.get(key),setItem:(key,value)=>stored.set(key,value),removeItem:key=>stored.delete(key)};
  f.win.__museArmSideReceiver=(...args)=>arms.push(args);
  const script=require('../entry/src/main/ets/web/WebNotificationContent.ets').WEB_BACKGROUND_REPLY_OBSERVER;
  // The exported string is escaped once for embedding by its containing bridge.
  vm.runInContext(script.replace(/\\n/g,'\n').replace(/\\"/g,'"').replace(/\\\\/g,'\\'),f.context);
  f.location.href='https://muse.ai/?session_id=query-side';
  const event={isTrusted:true,type:'keydown',key:'Enter',target:editor};
  await listeners.get('keydown')(event);
  await listeners.get('submit')({...event,type:'submit'});
  assert.equal(f.emitted.filter(p=>p.replyPending).length,1,'keydown+submit produce one pending registration');
  assert.equal(arms.length,1);assert.equal(arms[0][0],'query-side');
  editor.value='Different prompt';
  await listeners.get('keydown')(event);
  assert.equal(arms.length,2,'different messages in the same editor remain tracked');
  assert.notEqual(arms[0][1],arms[1][1]);
  console.log('PASS submission capture: query route, trusted send deduplication, different rapid prompts');
})().catch(error=>{console.error(error);process.exitCode=1;});
