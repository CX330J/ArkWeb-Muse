'use strict';
// Real selector transaction and gate, with fault-injected local controller/native boundaries.
const assert=require('node:assert/strict');
const fs=require('node:fs');
const path=require('node:path');
const Module=require('node:module');
const file=path.join(__dirname,'test-network-handoff.cjs');
const harness=new Module(file,module);harness.filename=file;harness.paths=module.paths;
harness._compile(fs.readFileSync(file,'utf8').split('(async () => {')[0]+'\nmodule.exports={root,native,kit,managerFixture,ProxyMode,WebEgressGate,NetworkWatcher};',file);
const {root,native,kit,managerFixture,ProxyMode,WebEgressGate:gate,NetworkWatcher}=harness.exports;
const {stableProxyIngressKey}=require(path.join(root,'proxy/core/WebEgressGate.ets'));
const {q,ConfigBuilder}=require(path.join(root,'proxy/config/ConfigBuilder.ets'));
let count=0;
Object.assign(kit['@kit.NetworkKit'].http.RequestMethod,{PUT:'PUT',DELETE:'DELETE'});
const streams={sse:true,ws:true};const events=[];
native.webEgressBlock=waiting=>{events.push(waiting?'pause':'block');if(!waiting){streams.sse=false;streams.ws=false;}};
native.webEgressRoute=port=>{events.push(['open',port]);assert.ok(port>0,'no DIRECT route in any switch path');return true;};
async function fixture(fault=''){
 const m=await managerFixture();m.mode=m.snapshot.mode=ProxyMode.STANDARD;
 Object.assign(m.snapshot,{activeGroup:'G',activeNode:'A',mixedPort:7890,verifiedExitReady:true});
 m.schedulePendingLifecycleDrain=()=>{};m.reconcileNetwork=()=>gate.block();m.publish=()=>{
  if(m.snapshot.verifiedExitReady) gate.open(true,7890,0,m.protectedRouteKey());
 };
 await gate.initialize();gate.open(true,7890,0,m.protectedRouteKey());
 streams.sse=streams.ws=true;events.length=0;
 let selected='A',reads=0;const writes=[];
 m.putSelection=async(g,name,deadline)=>{assert.ok(deadline.remainingMs()>0);writes.push(name);if(fault==='put'&&name==='B')return {ok:false};selected=name;return {ok:true};};
 m.fetchGroupNow=async(g,deadline)=>{assert.ok(deadline.remainingMs()>0);reads++;return fault==='read'&&selected==='B'?'wrong':selected;};
 m.probeWebRoute=async(timeout,deadline)=>{
  assert.equal(gate.isWaitingForRoute(),true);assert.ok(deadline.remainingMs()>0);
  if(fault==='epoch'){m.networkHandoffEpoch++;return 100;}
  if((fault==='proof'||fault==='rollback')&&selected==='B')return -1;
  if(fault==='rollback'&&selected==='A')return -1;
  return 100;
 };
 return {m,writes,reads:()=>reads};
}
(async()=>{
 for(const fault of ['', 'put','read','proof','rollback','epoch']){
  const {m,writes,reads}=await fixture(fault);
  const before=m.protectedRouteKey();
  const result=await m.selectVerifiedRoute('G','B',m.lifecycleGeneration,m.networkHandoffEpoch,NetworkWatcher.currentNetId());
  if(!fault){assert.equal(result,100);m.snapshot.activeNode='B';assert.equal(m.protectedRouteKey(),before);m.publish();assert.deepEqual(writes,['B']);assert.equal(reads(),2);}
  else if(['put','read','proof'].includes(fault)){assert.equal(result,-1);assert.deepEqual(writes,['B','A']);assert.equal(m.snapshot.verifiedExitReady,true);assert.equal(gate.isOpen(),true);}
  else {assert.equal(result,-1);assert.equal(gate.isOpen(),false);assert.equal(m.snapshot.verifiedExitReady,false);}
  if(!['rollback','epoch'].includes(fault)){
   assert.equal(streams.sse,true);assert.equal(streams.ws,true);assert.ok(!events.includes('block'),'healthy switch/verified rollback preserves SSE and WS');
  }
  assert.ok(!events.some(e=>Array.isArray(e)&&e[1]===0));m.stopNetworkWatcher();count++;
 }
 const {m}=await fixture();const requests=[];
 m.control=async(route,method)=>{requests.push([route,method]);return {ok:false,body:''};};
 await m.closeConnectionsForDeadProxy('A');assert.deepEqual(requests,[['/connections','GET']]);count++;
 requests.length=0;m.control=async(route,method)=>{requests.push([route,method]);return {ok:true,body:JSON.stringify({connections:[{id:'dead/id',chains:['G','A']},{id:'live',chains:['G','B']}]})};};
 await m.closeConnectionsForDeadProxy('A');assert.deepEqual(requests,[['/connections','GET'],['/connections/dead%2Fid','DELETE']]);count++;
 for(const code of [0x85,0x2028,0x2029]){
  const input='x'+String.fromCharCode(code)+'y';const encoded=q(input);
  assert.equal(encoded,'"x\\u'+code.toString(16).padStart(4,'0')+'y"');assert.equal(JSON.parse(encoded),input);count++;
 }
 assert.equal(stableProxyIngressKey(7890,1,2,false),'');assert.notEqual(stableProxyIngressKey(7890,1,2,true),stableProxyIngressKey(7890,2,2,true));count++;
 m.stopNetworkWatcher();console.log('RESULT zero-leak switch behavior cases='+count+' PASS');
})().catch(e=>{console.error(e.stack);process.exitCode=1;});
