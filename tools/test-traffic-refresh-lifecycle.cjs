'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.DEVECO_TS ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');

function extract(name, exported = false) {
  const marker = exported ? `export function ${name}(` : `private ${name}(`;
  const at = source.indexOf(marker);
  assert.ok(at >= 0, `missing ${marker}`);
  const start = source.lastIndexOf('\n', at - 1) + 1;
  const open = source.indexOf('{', at);
  let depth = 0;
  for (let i = open; i < source.length; i++) {
    if (source[i] === '{') depth++;
    if (source[i] === '}') {
      depth--;
      if (depth === 0) return source.slice(start, i + 1).replace(/^export /, '');
    }
  }
  throw new Error(`unclosed ${name}`);
}

const body = [
  extract('shouldPollLiveTraffic', true),
  'function copyProxySnapshot(current) { return current; }',
  'class Harness {',
  '  disposed = false;',
  '  pageVisible = true;',
  '  hubVisible = true;',
  '  trafficRefreshTimerId = -1;',
  '  trafficRefreshInFlight = false;',
  '  trafficRefreshGeneration = 0;',
  '  trafficRefreshResumePending = false;',
  '  proxySnapshot = { state: 1, activeSubscriptionId: "", traffic: {} };',
  '  isAppForeground() { return this.pageVisible; }',
  '  publish() {}',
  extract('startTrafficRefresh', false),
  extract('stopTrafficRefresh', false),
  extract('refreshTrafficTick', false),
  extract('syncTrafficRefresh', false),
  '}',
  'return Harness;'
].join('\n');

const compiled = ts.transpileModule(body, {
  reportDiagnostics: true,
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
});
assert.deepEqual(compiled.diagnostics.map(item => item.messageText), []);

const Harness = new Function(
  'ProxyRuntimeState',
  'TRAFFIC_REFRESH_INTERVAL_MS',
  compiled.outputText
)({ IDLE: 0, RUNNING: 1 }, 5000);

const timers = [];
const pending = [];
let concurrent = 0;
let maxConcurrent = 0;
const realSetTimeout = global.setTimeout;
const realClearTimeout = global.clearTimeout;

global.setTimeout = (callback, delay) => {
  const timer = { callback, delay, cleared: false };
  timers.push(timer);
  return timer;
};
global.clearTimeout = timer => {
  if (timer) timer.cleared = true;
};

function activeTimers() {
  return timers.filter(timer => !timer.cleared);
}

function flushPromises() {
  return Promise.resolve().then(() => Promise.resolve());
}

async function run() {
  const coordinator = new Harness();
  coordinator.proxyManager = {
    refreshTraffic: () => {
      concurrent++;
      maxConcurrent = Math.max(maxConcurrent, concurrent);
      return new Promise(resolve => pending.push({
        resolve: value => {
          concurrent--;
          resolve(value);
        }
      }));
    }
  };

  coordinator.refreshTrafficTick();
  assert.equal(pending.length, 1, 'first refresh starts');
  assert.equal(coordinator.trafficRefreshInFlight, true);

  coordinator.pageVisible = false;
  coordinator.stopTrafficRefresh();
  coordinator.pageVisible = true;
  coordinator.syncTrafficRefresh(1);
  assert.equal(coordinator.trafficRefreshResumePending, true,
    'foreground recovery records intent while request is in flight');
  assert.equal(activeTimers().length, 0,
    'foreground recovery does not create a cadence timer before completion');

  pending.shift().resolve({ uploadBytes: 1, downloadBytes: 0, activeConnections: 0 });
  await flushPromises();
  assert.equal(pending.length, 1,
    'the settled request immediately starts the foreground refresh');
  assert.equal(activeTimers().length, 0,
    'immediate recovery does not wait behind a 5 second timer');
  assert.equal(coordinator.trafficRefreshResumePending, false);
  assert.equal(maxConcurrent, 1, 'no concurrent traffic requests');

  pending.shift().resolve({ uploadBytes: 2, downloadBytes: 0, activeConnections: 0 });
  await flushPromises();
  assert.equal(activeTimers().length, 1,
    'normal cadence is re-armed after the immediate refresh settles');
  assert.equal(activeTimers()[0].delay, 5000);
  assert.equal(maxConcurrent, 1, 'no concurrent traffic requests after recovery');

  coordinator.disposed = true;
  coordinator.stopTrafficRefresh();
  assert.equal(activeTimers().length, 0, 'dispose path clears the recovery timer');
  console.log('PASS traffic refresh resumes immediately after hide/show in-flight completion');
  console.log('PASS traffic refresh keeps one in-flight request and restores 5s cadence');
}

run().finally(() => {
  global.setTimeout = realSetTimeout;
  global.clearTimeout = realClearTimeout;
}).catch(error => {
  global.setTimeout = realSetTimeout;
  global.clearTimeout = realClearTimeout;
  console.error(error.stack || error);
  process.exitCode = 1;
});
