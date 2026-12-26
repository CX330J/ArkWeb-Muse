'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const ts = require(process.env.TYPESCRIPT_MODULE ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
require.extensions['.ets'] = (mod, filename) => mod._compile(ts.transpileModule(
  fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
const originalLoad = Module._load;
Module._load = function (name, parent, main) {
  if (name === '@kit.NetworkKit') return { http: {} };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: { info() {}, warn() {}, error() {} } };
  if (name === 'libmihomo.so') return { default: {} };
  return originalLoad.call(this, name, parent, main);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = (relative) => fs.readFileSync(path.join(root, relative), 'utf8');
const loader = require(path.join(root, 'proxy/subscription/SubscriptionLoader.ets'));
const chain = require(path.join(root, 'proxy/chain/ChainBuilder.ets'));
const config = require(path.join(root, 'proxy/config/ConfigBuilder.ets'));
const health = require(path.join(root, 'proxy/chain/StickyHealthController.ets'));
const ranking = require(path.join(root, 'proxy/core/ProxyRankingPolicy.ets'));
const { ProxyProbeScheduler, ProbePriority } = require(path.join(root, 'proxy/core/ProxyProbeScheduler.ets'));
const managerSource = read('proxy/core/ProxyManager.ets');
const heartbeatHarnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const heartbeatHarnessText = fs.readFileSync(heartbeatHarnessFile, 'utf8');
const heartbeatHarnessBoundary = heartbeatHarnessText.indexOf('(async () => {');
const heartbeatHarness = new Module(heartbeatHarnessFile, module);
heartbeatHarness.filename = heartbeatHarnessFile;
heartbeatHarness.paths = Module._nodeModulePaths(__dirname);
heartbeatHarness._compile(heartbeatHarnessText.slice(0, heartbeatHarnessBoundary) +
  '\nmodule.exports = { ProxyManagerImpl, timers };', heartbeatHarnessFile);
const { ProxyManagerImpl: ManagerFixture, timers } = heartbeatHarness.exports;
let passed = 0;
function test(name, body) { body(); passed++; console.log('PASS ' + name); }

test('R-01 heartbeat terminates on stopped runtime, fail stops it, foreground preserves pending error timer', () => {
  const cycle = managerSource.slice(managerSource.indexOf('private runStickyHeartbeatCycle()'),
    managerSource.indexOf('private rescheduleStickyHeartbeat()'));
  assert.match(cycle, /shouldStopStickyHeartbeat\(\)[\s\S]*?stopStickyHeartbeat\(\)/);
  const failure = managerSource.match(/private fail\(message: string\): void \{([\s\S]*?)\n  \}/)[1];
  assert.match(failure, /this\.stopStickyHeartbeat\(\);\s*this\.blockEgress\(\);\s*this\.clearNetworkTransition\(\);/);
  const foreground = managerSource.slice(managerSource.indexOf('setAppForeground(foreground: boolean)'),
    managerSource.indexOf('setAppForeground(foreground: boolean)') + 2600);
  assert.match(foreground, /foreground && this\.shouldStopStickyHeartbeat\(\)\) \{ return; \}/);
  timers.clear();
  const manager = new ManagerFixture({ info() {}, debug() {}, warn() {}, error() {} });
  manager.state = 'running';
  manager.autoProbeIntervalSec = 60;
  manager.startStickyHeartbeat();
  const pending = manager.stickyTimerId;
  manager.state = 'error';
  manager.setAppForeground(false);
  manager.setAppForeground(true);
  assert.equal(manager.stickyTimerId, pending, 'foreground must not consume a timer without a runnable cycle');
  manager.runStickyHeartbeatCycle();
  assert.equal(manager.stickyHeartbeatActive, false);
  assert.equal(manager.stickyTimerId, -1);
});

test('R-02 exact encoded Shadowsocks YAML injection PoC is rejected', () => {
  const encoded = 'plugin=gost-plugin%3Bx%3A%20%221%22%0A%20%20dialer-proxy%3A%20evil%20%23%3Dv';
  const uri = 'ss://YWVzLTEyOC1nY206cGFzcw==@node.example:443?' + encoded;
  const parsed = loader.normalizeSubscriptionFallback(uri);
  assert.equal(parsed.yaml, '');
  const source = read('proxy/subscription/SubscriptionLoader.ets');
  assert.match(source, /\^\[A-Za-z\]\[A-Za-z0-9_-\]\{0,31\}\$/);
  assert.match(source, /seenOptionKeys\.has\(normalizedKey\)/);
  assert.match(source, /\\u0085\\u2028\\u2029/);
});

test('R-03 connection cleanup never globally deletes connections', () => {
  const cleanup = managerSource.slice(managerSource.indexOf('private async closeConnectionsForDeadProxy'),
    managerSource.indexOf('static deadProxyConnectionIds'));
  assert.match(cleanup, /deadName\.length === 0[\s\S]*?return;/);
  assert.match(cleanup, /!result\.ok \|\| result\.body\.length === 0[\s\S]*?return;/);
  assert.doesNotMatch(cleanup, /control\(['"]\/connections['"],\s*http\.RequestMethod\.DELETE/);
  assert.match(cleanup, /\/connections\/'.*RequestMethod\.DELETE/);
});

test('R-04 private destinations reject; no subscription-controlled domain gets DIRECT', () => {
  const yamlRules = ['127.0.0.0/8', '192.168.0.0/16', '10.0.0.0/8', '172.16.0.0/12',
    '169.254.0.0/16'];
  const built = config.ConfigBuilder.buildMihomoConfig({ mixedPort: 7890, controllerPort: 9090,
    controllerSecret: 'test-secret', filesDir: '/data/files', parsed: { proxies: [], groups: [],
      rules: [], ruleProviders: [] }, groupSelections: new Map(), mode: 'standard',
    chainInjection: undefined });
  for (const cidr of yamlRules) assert.match(built, new RegExp('IP-CIDR,' + cidr + ',REJECT,no-resolve'));
  assert.doesNotMatch(built, /IP-CIDR,(?:127\.0\.0\.0|192\.168\.0\.0|10\.0\.0\.0|172\.16\.0\.0|169\.254\.0\.0)[^\n]*,DIRECT/);
  const cb = read('proxy/config/ConfigBuilder.ets');
  assert.doesNotMatch(cb, /L\.push\('  - DOMAIN,' \+ domain \+ ',DIRECT'\)/);
  for (const ip of ['127.0.0.1', '10.1.2.3', '172.31.4.5', '192.168.1.9', '169.254.2.1',
    '::1', 'fc00::1', 'fd12::1', 'fe80::1', '::ffff:127.0.0.1', '0:0:0:0:0:ffff:c0a8:0101']) {
    assert.equal(chain.isValidBypassHost(ip), false, ip);
  }
  assert.equal(chain.isValidBypassHost('203.0.113.5'), true);
});

test('R-05 YAML quoting escapes NEL, line separator, and paragraph separator', () => {
  for (const [input, escape] of [['\u0085', '\\u0085'], ['\u2028', '\\u2028'], ['\u2029', '\\u2029']]) {
    assert.ok(config.q(input).includes(escape));
  }
});

test('R-06 FAR-to-NEAR promotion uses emergency gap; non-promotion keeps 60 second floor', () => {
  const controller = new health.StickyHealthController(() => 1000);
  assert.equal(controller.proactiveSwitchGateSec(true, false), controller.policy.emergencyMinGapSec);
  assert.ok(controller.proactiveSwitchGateSec(false, false) >= 60);
  assert.equal(ranking.upgradeAllowed(450, 60, controller.policy.emergencyMinGapSec, 180,
    true), true);
  assert.equal(ranking.upgradeAllowed(450, 60, 59, 180, false), false);
});

test('R-07 numeric vmess fields normalize safely instead of throwing', () => {
  const json = JSON.stringify({ v: '2', ps: 123, add: 'node.example', port: 443,
    id: '11111111-1111-1111-1111-111111111111', aid: 0, scy: 'auto' });
  const uri = 'vmess://' + Buffer.from(json).toString('base64');
  assert.doesNotThrow(() => loader.normalizeSubscriptionFallback(uri));
  assert.match(loader.normalizeSubscriptionFallback(uri).yaml, /name: "123"/);
  const source = read('proxy/subscription/SubscriptionLoader.ets');
  assert.match(source, /function vmessJsonString\(/);
  assert.match(source, /pure-TS fallback failed:/);
  assert.match(source, /port < 1 \|\| port > 65535/);
  assert.match(source, /aid < 0 \|\| aid > 65535/);
});

test('R-08 dedupe keys separate reserve and higher-priority probe owners', () => {
  const scheduler = new ProxyProbeScheduler();
  const reserve = scheduler.probeKey('node', 'url', 7, ProbePriority.RESERVE);
  const automatic = scheduler.probeKey('node', 'url', 7, ProbePriority.AUTO_SELECT);
  const active = scheduler.probeKey('node', 'url', 7, ProbePriority.ACTIVE);
  assert.notEqual(reserve, automatic);
  assert.notEqual(reserve, active);
  assert.match(read('proxy/core/ProxyManager.ets'),
    /probeKey\(nodeName, probeUrl, epoch, priority(?:,|\))/);
});

test('R-09 removed probe-URL history has no unbounded map to retain stale nodes', () => {
  const source = read('proxy/chain/StickyHealthController.ets');
  assert.doesNotMatch(source, /lastProbeUrls/);
  assert.match(source, /const MAX_HISTORY_NODES: number = STICKY_MAX_NODE_RECORDS/);
  assert.match(source, /setTopology\(nearNodes:[\s\S]*?pruneMapToKnown\(this\.history, known\)/);
});

console.log('RESULT red-team R-01..R-09 cases=' + passed + ' PASS');
