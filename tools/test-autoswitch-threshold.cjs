'use strict';
// Execute real ArkTS policies, including both sticky finders and the manager's final policy.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file; harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] + '\nmodule.exports={root};', file);
const { root } = harness.exports;
const { StickyHealthController, PoolTier } = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const { LatencyHealthController } = require(path.join(root, 'proxy/core/ProxyRankingPolicy.ets'));
const { confirmFreshUpgrade, clampAutoSwitchMinGain } = require(path.join(root, 'proxy/core/AutoSwitchPolicy.ets'));
let now = 1000000, count = 0;
Date.now = () => now;
const meta = (name, host, tier) => ({ name, frontName:name, frontHost:host, provider:name, tier });
function fixture(C, baseline, gain, far = false, sameHost = false) {
  const c = new C(() => now / 1000);
  const tier = far ? PoolTier.FAR : PoolTier.NEAR;
  c.setTopology([meta('B', sameHost ? 'host-a' : 'host-b', PoolTier.NEAR), ...(!far ? [meta('A','host-a',tier)] : [])],
    far ? [meta('A','host-a',tier)] : []);
  c.observeActive('A',tier); c.applyAutoSchedule(20,60,true); c.setUpgradeThreshold(30);
  now += 60000;
  for(let i=0;i<2;i++) { c.recordChainProbe('A',baseline); c.recordChainProbe('B',baseline-gain); }
  return c;
}
(async () => {
  for (const baseline of [250,344]) for (const gain of [29,30,31]) for (const far of [false,true]) {
    const sticky=fixture(StickyHealthController,baseline,gain,far);
    let commits=0;
    const result=await sticky.evaluateProactiveOrPromote(async()=>baseline-gain,async()=>{commits++;return true;});
    assert.equal(result.switched,gain>=30,`sticky baseline=${baseline} gain=${gain} far=${far}`);
    assert.equal(commits,gain>=30?1:0);
    const ranking=fixture(LatencyHealthController,baseline,gain,far);
    assert.equal(ranking.canUpgrade('A',baseline,{name:'B',delay:baseline-gain,score:0},far),gain>=30);
    count+=2;
  }
  for(const C of [StickyHealthController,LatencyHealthController]) {
    const c=fixture(C,344,42);
    c.history.delete('B'); c.recordChainProbe('B',-1); c.recordChainProbe('B',302); c.recordChainProbe('B',302);
    assert.ok(c.computeStats('B',30).successRate<0.85);
    const result=await c.evaluateProactiveOrPromote(async()=>302,async()=>true);
    assert.equal(result.switched,true,'isolated timeout followed by two successes recovers'); count++;
    const stale=fixture(C,344,42); now+=31000;
    assert.equal((await stale.evaluateProactiveOrPromote(async()=>302,async()=>true)).switched,false); count++;
    const host=fixture(C,344,42,false,true);
    assert.equal((await host.evaluateProactiveOrPromote(async()=>302,async()=>true)).switched,false); count++;
    const cooldown=fixture(C,344,42); cooldown.applyAutoSchedule(20,180,true);
    assert.equal((await cooldown.evaluateProactiveOrPromote(async()=>302,async()=>true)).switched,false); count++;
    const custom=fixture(C,344,42); custom.setUpgradeThreshold(50);
    assert.equal((await custom.evaluateProactiveOrPromote(async()=>302,async()=>true)).switched,false); count++;
  }
  const calls=[];
  const fallback=await confirmFreshUpgrade('A','B',['primary','fallback'],30,7,now+5000,
    async(name,url,budget)=>{calls.push([name,url,budget]);return url==='primary'?-1:name==='A'?344:302;},()=>true);
  assert.equal(fallback.url,'fallback'); assert.equal(fallback.gainConfirmations,2);
  assert.equal(fallback.activeMedianMs-fallback.candidateMedianMs,42);
  assert.ok(calls.every(row=>row[2]>0)); count++;
  const fastCalls=[];
  const fast=await confirmFreshUpgrade('A','B',['primary'],30,7,now+5000,
    async(name,url,budget)=>{fastCalls.push([name,url,budget]);return name==='A'?344:302;},()=>true,1);
  assert.equal(fast.successes,1); assert.equal(fast.gainConfirmations,1);
  assert.equal(fastCalls.length,2,'one fresh paired confirmation avoids a redundant second round'); count++;
  let valid=true;
  assert.equal(await confirmFreshUpgrade('A','B',['primary'],30,7,now+5000,
    async()=>{valid=false;return 300;},()=>valid),null); count++;
  assert.deepEqual([clampAutoSwitchMinGain(NaN),clampAutoSwitchMinGain(1),clampAutoSwitchMinGain(999)],[30,5,500]);count++;
  console.log('RESULT threshold behavior cases='+count+' PASS');
})().catch(e=>{console.error(e.stack);process.exitCode=1;});
