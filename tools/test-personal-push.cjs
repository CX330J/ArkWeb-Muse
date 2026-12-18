'use strict';
// Exercise the personal mode separately from the legacy cloud receiver tests.
// No real grant, system pasteboard, Push Kit registration or network access.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = f => fs.readFileSync(path.join(root, f + '.ets'), 'utf8');
function compile(file,names,deps) {
  const ast=ts.createSourceFile('test.ts',read(file),ts.ScriptTarget.Latest,true);
  const rows=ast.statements.filter(s=>ts.isFunctionDeclaration(s)&&names.includes(s.name?.text));
  assert.equal(rows.length, names.length);
  const text=rows.map(row=>row.getText(ast).replace(/^export /,'')).join('\n');
  const js=ts.transpileModule(text,{compilerOptions:{target:ts.ScriptTarget.ES2021}}).outputText;
  return Function(...Object.keys(deps), 'let serial=Promise.resolve();\n'+js+'\nreturn {'+names.join(',')+'};')(...Object.values(deps));
}
const values=new Map([['owner','one'],['mode','local:one']]);
const prefs={getString:(key,fallback)=>values.get(key)??fallback,
  putStringDurable:async(k,v)=>values.set(k,v),putString:async(k,v)=>values.set(k,v)};
let state={state:'confirmed',clean:true,enabled:false,scheduled:false,serverTime:100000,renewed:0,revision:'r'};
const ops=[];
const timers=compile('core/notifications/MuseTimer',
  ['boundProfile','cloudOwnsChat','recordMode','requireOwner','single','changeTimer','refreshEnabled','readTimer'],{
    CoreServices:{isInitialized:true,prefs},PERSONAL_PROFILE:'owner',CHAT_MODE:'mode',LAST_CHECK:'last',
    CAP_FILE:'fixture',RENEW_AFTER:30,hasRegistration:async()=>true,fs:{accessSync:()=>false},
    ensureGrant:async()=>({}),notificationManager:{isNotificationEnabled:async()=>true},remember(){},
    invoke:async(_,op,revision)=>{
      ops.push(op);
      if(op!=='status')assert.equal(revision,state.revision);
      if(op==='enable'||op==='disable')state={...state,scheduled:op==='enable',enabled:op==='enable',clean:op==='disable'};
      return state;
    }});
const route=compile('core/notifications/PersonalRoute',['conversationRoute'],{
  serializeNotificationRoute:JSON.stringify,AGE_LIMIT_SECONDS:604800,PERSONAL_TARGET:'owner'});
(async()=>{
  assert.match(read('core/constants/AppConfig'),/PERSONAL_PUSH_MODE: boolean = true/);
  const ctx={cacheDir:'/fixture'};
  assert.equal(timers.cloudOwnsChat('one'),false);
  await assert.rejects(timers.changeTimer(ctx,true,'other'),/profile/);
  assert.deepEqual(ops,[]);
  await timers.changeTimer(ctx,true,'one');assert.equal(timers.cloudOwnsChat('one'),true);
  assert.equal(timers.cloudOwnsChat('other'),false);
  await timers.refreshEnabled(ctx,true);assert.deepEqual(ops,['status','enable','status','renew']);
  await timers.changeTimer(ctx,false,'one');
  assert.equal(state.clean,true);assert.equal(timers.boundProfile(),'one');
  assert.equal(timers.cloudOwnsChat('one'),false);
  await timers.refreshEnabled(ctx,true);assert.equal(ops.at(-1),'status');
  await timers.changeTimer(ctx,true,'one');assert.equal(timers.cloudOwnsChat('one'),true);
  state={...state,state:'unconfirmed',scheduled:false};
  await assert.rejects(timers.readTimer(ctx,'one'),/unconfirmed/);
  assert.equal(timers.cloudOwnsChat('one'),true);
  const now=1800000000;
  const main=JSON.parse(route.conversationRoute(now+'|m|',now));
  const side=JSON.parse(route.conversationRoute(now+'|s|demo-42',now));
  assert.equal(main.mainConversation,true);assert.equal(side.sessionId,'demo-42');
  assert.equal(side.url,'https://muse.ai/thread/demo-42');assert.equal(main.profileId,side.profileId);
  for(const v of ['|m|side','|s|main','|s|../out','|s|','|x|a'])assert.equal(route.conversationRoute(now+v,now),'');
  assert.equal(route.conversationRoute(now+'|m|',now+604801),'');
  const coordinator=read('app/AppCoordinator');
  assert.match(coordinator,/this\.pageVisible = false;\s*this\.cancelBatchScan\?\.\(\);\s*this\.cancelSmartScreening\?\.\(true\);\s*if \(this\.updateCheckTimerId !== -1\) \{\s*this\.updateCheckDeferredForForeground = true;\s*this\.updateCheckDeferredDelayMs = this\.updateCheckTimerDelayMs;\s*\}\s*this\.clearUpdateCheckTimer\(\);\s*this\.notificationReadGeneration\+\+;\s*this\.notificationRetryAttempt = 0;\s*this\.flushPendingReplies\(\);\s*this\.stopLocalPushPresence\(\);/);
  assert.match(coordinator,/startBackgroundTail\(onComplete:[\s\S]*?this\.waitForLocalReply\(\)/);
  assert.doesNotMatch(coordinator,/backgroundTaskManager\.requestSuspendDelay/);
  assert.match(read('entryability/EntryAbility'),/getTransientTaskInfo\(\)[\s\S]*?requestSuspendDelay\(/);
  assert.match(coordinator,/this\.localReplyLimit = setTimeout\(stop, 30000\)/);
  assert.ok((coordinator.match(/cloudOwnsChat\(payload\.profileId\)/g)||[]).length>=2);
  assert.match(read('entryability/EntryAbility'),/openPersonalTap\([\s\S]*?queueNotificationRoute\(route\)/);
  console.log('PASS owner-only binding, confirmed mode transitions, renewal, local fallback, main and side tap routing');
})().catch(e=>{console.error(e.stack);process.exitCode=1;});
