// Export only a temporary document-start probe for the local emulator CDP.
// Metadata contains routing/event ids and timing, never response content.
const target=process.argv[2];
const fs=require('node:fs');
// Offline probe compatibility only; these retired stubs are never page enhancements.
const receiver=[
  'var sideReceiver={accept:function(){return true;}};',
  'window.__museArmSideReceiver=function(){};',
  'window.__museDisposeSideReceivers=function(){};'
].join('\n');
const script='(function(){var isEnabled=function(){return true;},recentIntent=function(){return null;};'+receiver+
  ';window.__diagSide=sideReceiver;window.__sideMeta=[];var parse=JSON.parse;JSON.parse=function(){var value=parse.apply(this,arguments);try{if(value&&value.type==="event"&&typeof value.seq==="number"&&typeof value.ts_ms==="number"){var payload=value.payload||{};if(["delta.message_done","message.assistant","delta.text_append","chat.seen"].indexOf(value.event)>=0){window.__sideMeta.push({event:value.event,seq:value.seq,ts:value.ts_ms,observed:Date.now(),session:payload.session_id,message:payload.message_id,status:payload.status,role:payload.role,ready:payload.display_text_ready});if(window.__sideMeta.length>180){window.__sideMeta.shift();}}}}catch(e){}return value;};})();';
fs.writeFileSync(target,script);
