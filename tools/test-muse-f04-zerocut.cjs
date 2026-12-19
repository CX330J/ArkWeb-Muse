'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harnessText = fs.readFileSync(harnessFile, 'utf8');
const boundary = harnessText.indexOf('(async () => {');
assert.ok(boundary >= 0, 'network handoff fixture boundary is missing');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = Module._nodeModulePaths(path.dirname(harnessFile));
const savedArgv = process.argv;
const compilerFile = process.env.POOL_TYPESCRIPT_JS ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js';
try {
  process.argv = [savedArgv[0], harnessFile, compilerFile];
  harness._compile(harnessText.slice(0, boundary) +
    '\nmodule.exports = { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate, '
    + 'managerFixture, kit, originalTimeout, originalClear };', harnessFile);
} finally {
  process.argv = savedArgv;
}

const { ProxyManagerImpl, ProxyRuntimeState, ProxyMode, NetworkWatcher, WebEgressGate,
  managerFixture, kit, originalTimeout, originalClear } = harness.exports;
const root = path.resolve(__dirname, '../entry/src/main/ets');
const { ProxyDiagnostics } = require(path.join(root, 'proxy/core/ProxyDiagnostics.ets'));

async function fileFixture() {
  const { fileIo } = kit['@kit.CoreFileKit'];
  const configDisk = new Map();
  Object.assign(fileIo, {
    async open(key) { return { fd: key }; },
    async close() {},
    async write(fd, body) { configDisk.set(fd, body); return Buffer.byteLength(body); },
    async fsync() {},
    async readText(key) { if (!configDisk.has(key)) throw Error('ENOENT'); return configDisk.get(key); },
    async unlink(key) { configDisk.delete(key); },
    async rename(from, to) { configDisk.set(to, configDisk.get(from)); configDisk.delete(from); }
  });
  return fileIo;
}

function candidate(manager) {
  return {
    candidateSettings: { chainAdvanced: {} }, candidateNodes: [], candidateYaml: 'fixture',
    candidateRevision: manager.selectionRevision, controllerPort: 22, mixedPort: 33,
    exitGroup: 'G', signature: 'next'
  };
}

async function run(name, body) {
  NetworkWatcher.stop();
  await body();
  console.log('PASS ' + name);
}

(async () => {
  await run('F-04 405 probes before handoff and stays sticky', async () => {
    await fileFixture();
    const manager = await managerFixture();
    manager.filesDir = '/fixture';
    manager.snapshot.activeGroup = 'G'; manager.snapshot.activeNode = 'A';
    manager.snapshot.controllerPort = 22; manager.snapshot.mixedPort = 33;
    let handoffs = 0;
    const oldBegin = WebEgressGate.beginHandoff;
    const oldControl = manager.control;
    const oldList = ProxyDiagnostics.list().length;
    WebEgressGate.beginHandoff = () => { handoffs++; return oldBegin.call(WebEgressGate); };
    let requests = 0;
    manager.control = async (requestPath, method, body) => {
      requests++;
      assert.equal(requestPath, '/configs?force=false');
      assert.match(body, /__codex_muse_hot_reload_capability_probe_missing__/);
      return { ok: false, body: 'method not allowed', error: '405', statusCode: 405 };
    };
    try {
      assert.equal(await manager.hotReloadConfig(candidate(manager), true), false);
      assert.equal(handoffs, 0);
      assert.equal(requests, 1);
      assert.equal(manager.hotReloadSupported, false);
      assert.equal(manager.lastHotReloadRejectReason, 'unsupported');
      assert.equal(ProxyDiagnostics.list().slice(0, ProxyDiagnostics.list().length - oldList)
        .filter(entry => entry.event === 'hot_reload_unsupported').length, 1);
      assert.equal(await manager.hotReloadConfig(candidate(manager), true), false);
      assert.equal(handoffs, 0);
      assert.equal(requests, 1);
    } finally {
      manager.control = oldControl;
      WebEgressGate.beginHandoff = oldBegin;
      manager.stopNetworkWatcher();
    }
  });

  await run('F-04 capable probe is cached and real reload still proves the route', async () => {
    await fileFixture();
    const manager = await managerFixture();
    manager.filesDir = '/fixture';
    manager.snapshot.activeGroup = 'G'; manager.snapshot.activeNode = 'A';
    manager.snapshot.controllerPort = 22; manager.snapshot.mixedPort = 33;
    manager.fetchGroupMembersDetailed = async () => ({ ok: true, members: ['A'] });
    manager.writeRoute = async () => 55;
    let handoffs = 0;
    let probeCalls = 0;
    let applyCalls = 0;
    const oldBegin = WebEgressGate.beginHandoff;
    const oldControl = manager.control;
    WebEgressGate.beginHandoff = () => { handoffs++; return oldBegin.call(WebEgressGate); };
    manager.control = async (requestPath, method, body) => {
      assert.equal(requestPath, '/configs?force=false');
      if (body.includes('__codex_muse_hot_reload_capability_probe_missing__')) {
        probeCalls++;
        assert.match(body, /__codex_muse_hot_reload_capability_probe_missing__/);
        return { ok: false, body: 'bad path', error: '400', statusCode: 400 };
      }
      applyCalls++;
      assert.doesNotMatch(body, /__codex_muse_hot_reload_capability_probe_missing__/);
      return { ok: true, body: '', statusCode: 204 };
    };
    try {
      assert.equal(await manager.hotReloadConfig(candidate(manager), true), true);
      assert.equal(await manager.hotReloadConfig(candidate(manager), true), true);
      assert.equal(probeCalls, 1);
      assert.equal(applyCalls, 2);
      assert.equal(handoffs, 2);
      assert.equal(manager.snapshot.verifiedExitReady, true);
    } finally {
      manager.control = oldControl;
      WebEgressGate.beginHandoff = oldBegin;
      manager.stopNetworkWatcher();
    }
  });

  await run('F-04 501 is unsupported without a route cut or candidate path', async () => {
    await fileFixture();
    const manager = await managerFixture();
    manager.filesDir = '/fixture';
    manager.snapshot.activeGroup = 'G'; manager.snapshot.activeNode = 'A';
    manager.snapshot.controllerPort = 22; manager.snapshot.mixedPort = 33;
    let handoffs = 0;
    let requests = 0;
    const oldBegin = WebEgressGate.beginHandoff;
    const oldControl = manager.control;
    WebEgressGate.beginHandoff = () => { handoffs++; return oldBegin.call(WebEgressGate); };
    manager.control = async (requestPath, method, body) => {
      requests++;
      assert.match(body, /__codex_muse_hot_reload_capability_probe_missing__/);
      return { ok: false, body: 'not implemented', error: '501', statusCode: 501 };
    };
    try {
      assert.equal(await manager.hotReloadConfig(candidate(manager), true), false);
      assert.equal(manager.hotReloadSupported, false);
      assert.equal(manager.lastHotReloadRejectReason, 'unsupported');
      assert.equal(requests, 1);
      assert.equal(handoffs, 0);
    } finally {
      manager.control = oldControl;
      WebEgressGate.beginHandoff = oldBegin;
      manager.stopNetworkWatcher();
    }
  });

  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  process.exit(0);
})().catch(error => {
  global.setTimeout = originalTimeout;
  global.clearTimeout = originalClear;
  console.error(error.stack || error);
  process.exit(1);
});
