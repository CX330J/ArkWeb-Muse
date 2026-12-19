'use strict';

// Production watcher, rule engine and manager, with virtual time and a record
// of every native route request. No real devices, sockets or persistent data.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const file = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(file, module);
harness.filename = file;
harness.paths = module.paths;
harness._compile(fs.readFileSync(file, 'utf8').split('(async () => {')[0] +
  '\nmodule.exports = { root, log, native, NetworkWatcher, WebEgressGate, ProxyManagerImpl, environment, callbacks, timers };', file);
const { root, log, native, NetworkWatcher: watcher, WebEgressGate: gate, ProxyManagerImpl,
  environment: net, callbacks, timers } = harness.exports;
const load = name => require(path.join(root, name + '.ets'));
const { ProxyMode: Mode, ProxyRuntimeState: State } = load('contracts/ProxyContracts');
const { computeProxyGateView } = load('proxy/core/ProxyRecoveryPolicy');
const { createDefaultAutomationConfig } = load('proxy/core/NetworkAutoRuleEngine');
const { MihomoCore } = load('proxy/core/MihomoCore');
const home = { enabled: true, pattern: 'home', matchMode: 'exact', action: 'disable_proxy' };
const opened = [];
let now = 1000, serial = 0, enables = 0;
Date.now = () => now;
global.setTimeout = (callback, delay) => {
  timers.set(++serial, { at: now + delay, callback });
  return serial;
};
const route = native.webEgressRoute;
native.webEgressRoute = (port, id) => {
  opened.push([now, port, id]);
  return route(port, id);
};
const direct = () => opened.filter(row => row[1] === 0);
async function settle(m) {
  await m.networkEvaluationTail;
  await new Promise(resolve => setImmediate(resolve));
}
async function advance(m, ms) {
  const end = now + ms;
  for (let count = 0; ; count++) {
    assert.ok(count < 40, 'unbounded network retry');
    const job = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
    if (!job) break;
    timers.delete(job[0]);
    now = job[1].at;
    job[1].callback();
    await settle(m);
  }
  now = end;
  await settle(m);
}
async function start(ssid = 'home') {
  watcher.stop();
  timers.clear();
  gate.block();
  opened.length = 0;
  enables = 0;
  Object.assign(net, { netId: 1, bearer: 1, ssid });
  const config = { ...createDefaultAutomationConfig(), enabled: true,
    respectManualOverrideUntilNetworkChanges: true, ssidRules: [{ ...home }],
    cellularAction: 'enable_standard', defaultWifiAction: 'enable_standard' };
  const settings = { automation: config, chainAdvanced: { enabled: false } };
  const m = new ProxyManagerImpl(log);
  m.settings = { getCached: () => settings, loadAll: async () => settings,
    saveAutomation: async value => { settings.automation = value; }, saveEnabled: async () => {} };
  m.getAutomationConfig = async () => settings.automation;
  m.setModeInternal = async mode => { m.mode = m.snapshot.mode = mode; };
  m.enableInternal = async () => {
    enables++;
    m.snapshot.verifiedExitReady = true;
    m.verifiedNetworkEpoch = m.networkHandoffEpoch;
    m.publish(State.RUNNING);
    return true;
  };
  m.snapshot.mixedPort = 7891;
  m.subscribe(s => {
    const proxy = s.state === State.RUNNING;
    if (computeProxyGateView(true, proxy, s, m.mode).ready) {
      gate.open(proxy, s.mixedPort, s.approvedDirectNetworkId ?? 0, 'fixture');
    }
  });
  m.startNetworkWatcher();
  await settle(m);
  if (ssid) assert.equal(direct().at(-1)?.[2], 1);
  else assert.deepEqual(direct(), []);
  opened.length = 0;
  return m;
}
async function resume(m) {
  m.reconcileNetwork();
  await m.applyAutomationNow(false);
  await settle(m);
}
let finished = false;
process.on('beforeExit', () => {
  if (!finished && !process.exitCode) throw Error('unsettled foreground network fixture');
});
(async () => {
  await gate.initialize();
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    assert.equal(gate.isOpen(), false);
    assert.equal(m.snapshot.approvedDirectNetworkId ?? 0, 0);
    net.ssid = '';
    await advance(m, 300);
    await advance(m, 900);
    assert.deepEqual(direct(), [], 'foreground cannot grant the old SSID even transiently');
    assert.equal(m.snapshot.networkTransitionPending, false);
    net.ssid = 'home';
    callbacks.wifiConnectionChange(1);
    await advance(m, 1200);
    assert.deepEqual(direct().map(x => x[2]), [2]);
    console.log('PASS resume before raw callbacks holds stale metadata and recovers on a confirmed SSID');
  }
  {
    const m = await start();
    const at = now;
    net.netId = 2;
    await m.applyAutomationNow(false);
    for (let i = 0; i < 9; i++) {
      await advance(m, 50);
      await resume(m);
      watcher.refreshNow();
      callbacks.netCapabilitiesChange({ netHandle: { netId: 2 } });
    }
    await advance(m, 51);
    assert.ok(direct().some(row => row[2] === 2 && row[0] <= at + 500),
      'a readable reused SSID is admitted within the bounded confirmation window');
    assert.ok(timers.size <= 1, 'foreground confirmation leaves at most one bounded recheck');
    console.log('PASS explicit policy, raw event and foreground share one bounded deadline');
  }
  {
    const m = await start();
    net.netId = 2;
    net.ssid = '';
    callbacks.netAvailable({ netId: 2 });
    await advance(m, 65);
    net.ssid = 'home';
    await advance(m, 15);
    await resume(m);
    await advance(m, 375);
    assert.ok(direct().some(row => row[2] === 2),
      'the reused readable SSID is accepted only after the stepped confirmation');
    opened.length = 0;
    net.ssid = 'different';
    await advance(m, 800);
    assert.deepEqual(direct(), []);
    assert.notEqual(m.state, State.ERROR, 'identity change remains a policy transition, not a proxy failure');
    assert.ok(enables <= 1, 'identity handling never starts redundant proxy work');
    console.log('PASS initial empty SSID cannot smuggle a previous name through debounce');
  }
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    await advance(m, 425);
    opened.length = 0;
    net.netId = 3;
    const at = now;
    await resume(m);
    await advance(m, 160);
    assert.deepEqual(direct(), [[at + 160, 0, 3]], 'a reused old SSID needs two matching reads');
    console.log('PASS a second unseen network gets its own confirmation and discards the first timer');
  }
  for (const event of [false, true]) {
    const m = await start();
    net.netId = 2;
    await resume(m);
    await advance(m, 60);
    Object.assign(net, { netId: 3, bearer: 2, ssid: '' });
    const at = now;
    if (event) callbacks.netAvailable({ netId: 3 });
    else await resume(m);
    await advance(m, 80);
    assert.equal(enables, 1);
    assert.equal(m.state, State.RUNNING);
    assert.ok(opened.some(([t, port]) => t <= at + 80 && port === 7891));
    await advance(m, 1200);
    assert.deepEqual(direct(), []);
    assert.equal(m.snapshot.networkTransitionPending, false);
  }
  console.log('PASS cellular preempts confirmation with or without a new callback');
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    const next = { ...m.settings.getCached().automation, ssidRules: [] };
    await m.saveAutomationConfig(next);
    await m.applyAutomationNow(true);
    assert.deepEqual(direct(), []);
    await advance(m, 501);
    assert.equal(m.state, State.RUNNING);
    assert.equal(enables, 1);
    assert.deepEqual(direct(), []);
    console.log('PASS deleting the rule during confirmation cannot revive the removed grant');
  }
  {
    const m = await start('');
    m.recordManualOverride();
    await m.applyAutomationNow(false);
    assert.deepEqual(direct(), [], 'manual intent cannot approve an unknown Wi-Fi identity');
    assert.equal(gate.isOpen(), false);
    m.stopNetworkWatcher();
    console.log('PASS unknown Wi-Fi remains fail-closed even with a manual override');
  }
  {
    const m = await start();
    net.netId = 2;
    await resume(m);
    const stop = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      assert.deepEqual(direct(), []);
      opened.length = 0;
      await advance(m, 1200);
      assert.deepEqual(direct().map(row => row[2]), [2],
        'a confirmed home identity may still follow its configured DIRECT policy after manual stop');
      assert.equal(gate.isOpen(), true);
    } finally { MihomoCore.stopAsync = stop; }
    console.log('PASS manual stop cannot grant an unresolved replacement network');
  }
  {
    const m = await start();
    Object.assign(net, { netId: 2, ssid: '' });
    callbacks.netAvailable({ netId: 2 });
    const original = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      await m.applyAutomationNow(false);
      await advance(m, 79);
      assert.deepEqual(direct(), [], 'an explicit stop cannot bypass an unfinished raw debounce');
      net.ssid = 'home';
      await advance(m, 1);
      assert.deepEqual(direct(), [], 'no grant when the old name appears at the 80 ms read');
      await advance(m, 420);
      assert.deepEqual(direct().map(row => row[2]), [2]);
      assert.equal(m.lastDecision.suppressedByManualOverride, false, 'initial anonymous intent expired');
      assert.equal(m.snapshot.networkTransitionPending, false);
    } finally { MihomoCore.stopAsync = original; }
    console.log('PASS manual stop and stepped confirmation preserve the identity barrier');
  }
  {
    const m = await start();
    m.settings.getCached().automation.ssidRules.push({ ...home, pattern: 'other' });
    Object.assign(net, { netId: 2, ssid: 'other' });
    callbacks.netAvailable({ netId: 2 });
    const stop = MihomoCore.stopAsync;
    MihomoCore.stopAsync = async () => ({ ok: true });
    try {
      await m.disable();
      assert.deepEqual(direct(), []);
      const queued = [...timers.values()].find(t => t.at === now + 500);
      assert.ok(queued);
      queued.callback();
      m.stopNetworkWatcher();
      await settle(m);
      assert.deepEqual(direct(), [], 'a callback already queued by a stopped watcher cannot reopen transport');
      assert.equal(gate.isOpen(), false);
      m.startNetworkWatcher();
      await settle(m);
      assert.deepEqual(direct().map(row => row[2]), [2], 'a new registration can authorize its own route');
      m.stopNetworkWatcher();
    } finally { MihomoCore.stopAsync = stop; }
    console.log('PASS a stopped watcher cannot resurrect a queued direct approval after manual teardown');
  }
  {
    const m = await start();
    const at = now;
    callbacks.wifiConnectionChange(1);
    assert.equal(gate.isOpen(), false);
    await resume(m);
    watcher.refreshNow();
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 80);
    assert.deepEqual(direct(), []);
    await advance(m, 79);
    assert.deepEqual(direct(), [], 'one matching read cannot approve the reused identity');
    await advance(m, 1);
    assert.deepEqual(direct(), [[at + 160, 0, 1]],
      'the second consecutive matching read after a non-zero settle confirms the identity');
    assert.equal(timers.size, 0);
    m.stopNetworkWatcher();
    console.log('PASS forced reads preserve the two-read same-handle Wi-Fi confirmation');
  }
  {
    const m = await start();
    net.ssid = '';
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 55);
    net.ssid = 'home';
    await advance(m, 25);
    await resume(m);
    await advance(m, 80);
    assert.deepEqual(direct(), [], 'one matching read cannot approve the prior SSID');
    await advance(m, 79);
    assert.deepEqual(direct(), []);
    await advance(m, 1);
    assert.deepEqual(direct().map(row => row[2]), [1],
      'two consecutive matching reads after a non-zero settle confirm the SSID');
    opened.length = 0;
    net.ssid = 'different';
    await advance(m, 1200);
    assert.deepEqual(direct(), []);
    m.stopNetworkWatcher();
    console.log('PASS an anonymous same-handle callback cannot restore a stale name at 80 ms');
  }
  {
    const m = await start();
    net.ssid = '';
    callbacks.netAvailable({ netId: 1 });
     await advance(m, 1100);
    assert.deepEqual(direct(), []);
    assert.equal(m.snapshot.networkTransitionPending, false);
    net.ssid = 'home';
    const at = now;
    callbacks.wifiConnectionChange(1);
    await advance(m, 80);
    assert.deepEqual(direct(), [], 'one post-event read cannot approve a reused Wi-Fi identity');
    await advance(m, 79);
    assert.deepEqual(direct(), []);
    await advance(m, 1);
    assert.deepEqual(direct(), [[at + 160, 0, 1]],
      'two matching post-event reads confirm the reused Wi-Fi identity');
    opened.length = 0;
    net.ssid = '';
    callbacks.netAvailable({ netId: 1 });
    await advance(m, 55);
    net.ssid = 'home';
    await resume(m);
    watcher.refreshNow();
    await advance(m, 80);
    assert.deepEqual(direct(), [], 'a previous anonymous retry is not a permanent fast pass');
    await advance(m, 80);
    assert.deepEqual(direct().map(row => row[2]), [1],
      'a later anonymous retry still requires two fresh matching reads');
    m.stopNetworkWatcher();
    console.log('PASS full anonymous retry permits a fast recovery only until the next identity change');
  }
  {
    const m = await start();
    callbacks.wifiConnectionChange(1);
    await advance(m, 90);
    Object.assign(net, { netId: 2, bearer: 2, ssid: '' });
    const at = now;
    callbacks.netAvailable({ netId: 2 });
    await advance(m, 80);
    assert.equal(m.state, State.RUNNING);
    assert.ok(opened.some(([t, port]) => t <= at + 80 && port === 7891));
    await advance(m, 900);
    assert.deepEqual(direct(), []);
    assert.equal(enables, 1);
    assert.equal(timers.size, 0);
    m.stopNetworkWatcher();
    console.log('PASS cellular preempts same-handle confirmation without stale direct approvals');
  }
  for (const firstName of ['', 'home']) {
    const m = await start();
    Object.assign(net, { netId: 2, ssid: '' });
    callbacks.netAvailable({ netId: 2 });
    Object.assign(net, { netId: 1, ssid: firstName });
    callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
    await advance(m, 55);
    net.ssid = 'home';
    await advance(m, 25);
    await resume(m);
    assert.deepEqual(direct(), [], 'a returned handle cannot renew the prior approval at 80 ms (' +
      firstName + ', gate=' + gate.isOpen().toString() + ')');
    await advance(m, 300);
    opened.length = 0;
    net.ssid = 'different';
    await advance(m, 880);
    assert.deepEqual(direct(), []);
    m.stopNetworkWatcher();
  }
  console.log('PASS rapid A-B-A callbacks retain the returning handle check for anonymous and stale names');
  {
    const m = await start();
    const proxyConfig = { ...m.settings.getCached().automation, ssidRules: [] };
    await m.saveAutomationConfig(proxyConfig);
    await m.applyAutomationNow();
    await settle(m);
    opened.length = 0;
    callbacks.netAvailable({ netId: 1 });
    await advance(m, 500);
    assert.equal(m.state, State.RUNNING);
    assert.equal(gate.isOpen(), true);
    opened.length = 0;
    const before = gate.generation();
    for (let i = 0; i < 15; i++) {
      callbacks.netCapabilitiesChange({ netHandle: { netId: 1 } });
      await advance(m, 25);
    }
    await advance(m, 850);
    assert.equal(gate.generation(), before);
    assert.equal(enables, 1);
    assert.equal(gate.isOpen(), true);
    assert.deepEqual(direct(), []);
    assert.equal(timers.size, 0);
    m.stopNetworkWatcher();
    console.log('PASS duplicate same-handle capability signals leave the verified proxy route open');
  }
  watcher.stop();
  finished = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
