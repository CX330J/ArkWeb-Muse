'use strict';
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const ts=require('D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets']=(m,f)=>m._compile(ts.transpileModule(fs.readFileSync(f,'utf8'),{compilerOptions:{target:ts.ScriptTarget.ES2021,module:ts.ModuleKind.CommonJS}}).outputText,f);
const root=path.resolve(__dirname,'../entry/src/main/ets/proxy/core');
const {ProxyProbeScheduler,ProbePriority}=require(path.join(root,'ProxyProbeScheduler.ets'));
const {HeartbeatScheduler}=require(path.join(root,'HeartbeatScheduler.ets'));
let now=10000,seq=0,count=0;
Date.now=()=>now;
const jobs=new Map();
global.setTimeout=(fn,ms)=>{jobs.set(++seq,{at:now+ms,fn});return seq;};
global.clearTimeout=id=>jobs.delete(id);
const ticks=()=>new Promise(r=>setImmediate(r));
async function advance(ms){const end=now+ms;for(let i=0;i<10000;i++){await ticks();const next=[...jobs].filter(([,j])=>j.at<=end).sort((a,b)=>a[1].at-b[1].at)[0];if(!next){now=end;await ticks();return;}jobs.delete(next[0]);now=next[1].at;next[1].fn();}throw Error('unbounded timers');}
function options(s,{chain=false,priority=ProbePriority.AUTO_SELECT,duration=90,deadline=7500,current=()=>true,publish=()=>{}}={}){
 let active=0,peak=0,cancelled=0,calls=0;
 const probe=(name,url,budget,pending)=>new Promise(resolve=>{
  calls++;active++;peak=Math.max(peak,active);let done=false;
  const finish=value=>{if(done)return;done=true;active--;pending.delete(cancel);clearTimeout(timer);resolve(value);};
  const cancel=()=>{cancelled++;finish(-2);};
  pending.add(cancel);const timer=setTimeout(()=>finish(50+Number(name.replace(/\D/g,''))%20),Math.min(duration,budget));
 });
 return {generation:1,networkEpoch:7,deadlineAt:now+deadline,chained:chain,priority,url:'fixture',probeTimeoutMs:1200,current,publish,probe,
  stats:()=>({active,peak,cancelled,calls})};
}
(async()=>{
 const s=new ProxyProbeScheduler();
 let release,calls=0,epoch=7;
 const operation=()=>{calls++;return new Promise(r=>release=r);};
 const key=s.probeKey('A','url',epoch);
 const a=s.run(key,1,epoch,(g,e)=>e===epoch,operation);
 const b=s.run(key,1,epoch,(g,e)=>e===epoch,operation);
  assert.notEqual(a,b,'joined callers receive independent waiter promises');assert.equal(calls,1);epoch++;release(30);
  assert.deepEqual(await Promise.all([a,b]),[-2,-2]);assert.equal(s.pendingCount(),0);count++;
 const names=Array.from({length:197},(_,i)=>'node'+i);
 for(const [chain,width] of [[false,8],[false,10],[false,12],[true,4]]){
  const start=now,updates=[];const o=options(s,{chain,publish:rows=>updates.push([now,rows.length])});
  const run=s.runRound([...names,names[0]],o);
  const callsBeforeJoin=o.stats().calls;
  const joined=s.runRound([...names,names[0]],o);
  assert.notEqual(joined,run,'joined scans receive caller-scoped result promises');
  assert.equal(o.stats().calls,callsBeforeJoin,'joining does not duplicate probe work');
  await advance(7500);const rows=await run;
  assert.equal(rows.length,197);assert.equal(new Set(rows.map(r=>r.name)).size,197);assert.equal(o.stats().peak,width);
  assert.equal(updates[0][0]-start,90,'first success is immediate');
  assert.ok(updates.length<50,'updates are coalesced');assert.ok(rows.every(r=>r.status==='fresh'&&r.networkEpoch===7&&r.url==='fixture'));
  assert.equal(o.stats().active,0);assert.equal(jobs.size,0);count++;
 }
 const low=options(s,{priority:ProbePriority.RESERVE,duration:3000});
 const slow=s.runRound(names,low);await ticks();
 const high=options(s,{priority:ProbePriority.MANUAL_BATCH});
 const fast=s.runRound(['node0','node1'],high);await advance(500);
 assert.deepEqual(await slow,[]);assert.equal(low.stats().cancelled,12);assert.equal((await fast).length,2);count++;
 const timeout=options(s,{duration:10000,deadline:7500});const bounded=s.runRound(names,timeout);await advance(7500);await bounded;
 assert.equal(timeout.stats().active,0);assert.ok(timeout.stats().cancelled>0);assert.equal(jobs.size,0);count++;
 let current=true;const stale=options(s,{current:()=>current});const old=s.runRound(names,stale);current=false;await advance(7500);assert.deepEqual(await old,[]);count++;
 const hb=new HeartbeatScheduler();let runs=0,finish;
 const valid=(g,e)=>g===1&&e===7;
 const run=()=>{runs++;return new Promise(r=>{finish=r;});};
 hb.schedule(100,1,7,valid,run);await advance(100);assert.equal(runs,1);assert.equal(hb.isRunning(),true);
 hb.pause();hb.resume(7,valid,run);await advance(100);assert.equal(runs,1,'hide/resume never duplicates in-flight commit');
 hb.schedule(200,1,7,valid,run);finish();await ticks();assert.equal(hb.isRunning(),false);await advance(200);assert.equal(runs,2);count++;
 hb.stop();finish();await ticks();assert.equal(jobs.size,0);assert.equal(hb.nextDueAt(),0);count++;
 console.log('RESULT scheduler behavior cases='+count+' PASS');
})().catch(e=>{console.error(e.stack);process.exitCode=1;});
