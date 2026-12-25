'use strict';

const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const Module = require('node:module');
const path = require('node:path');
const subscription = path.resolve(__dirname, '../entry/src/main/ets/proxy/subscription/Subscriptions.ets');
const coordinator = path.resolve(__dirname, '../entry/src/main/ets/app/AppCoordinator.ets');
const writes = path.join(__dirname, 'test-subscription-write-order.cjs');
const ui = path.join(__dirname, 'test-wave8-b2-ui-sub.cjs');
const faults = [
  ['drop batch save', subscription, '!ownsYaml() || await this.persist(ownsYaml)', 'true || await this.persist(ownsYaml)'],
  ['lose publication', subscription, 'if (ownsPool()) { settled.poolChanged', 'if (settled.succeeded > 0) { settled.poolChanged'],
  ['prewarm stale slot', coordinator, 'this.publishRefreshedPool(subs, fresh);', 'this.publishRefreshedPool(subs, true);'],
  ['forget pending save', subscription, 'result === RegistryWrite.DURABLE ? null : Date.now()', 'null'],
  ['skip activation guard', coordinator, 'activation === SubscriptionActivation.SKIPPED || !current()', 'false'],
  ['claim durable switch', subscription, 'return result === RegistryWrite.DURABLE ? SubscriptionActivation.DURABLE',
    'return true ? SubscriptionActivation.DURABLE'],
  ['allow buffered draft', subscription, 'this.prefs === null || this.prefs.putStringDurable === undefined', 'this.prefs === null'],
  ['accept split writes', subscription, 'return RegistryWrite.PARTIAL;', 'return RegistryWrite.DURABLE;']
];
for (const name of ['testSubscriptionSheet', 'testAutoRefreshPool', 'testManualRefreshResults',
  'testSubscriptionDeletion', 'testQuietPrewarmLifecycle', 'testLateNodeProbe']) {
  const start = 'async function ' + name + '() {';
  faults.push(['hang ' + name, ui, start, start + ' await new Promise(() => {});']);
}

function inject([label, target, before, after]) {
  const read = fs.readFileSync;
  fs.readFileSync = function (file, ...args) {
    const source = read.call(this, file, ...args);
    if (typeof file !== 'string' || path.resolve(file) !== target) return source;
    if (source.split(before).length !== 2) throw Error('invalid mutation anchor: ' + label);
    process.stderr.write('injected: ' + label + '\n');
    return source.replace(before, after);
  };
  const file = target === ui ? ui : writes;
  process.argv = [process.execPath, file];
  const fixture = new Module(file, module);
  fixture.filename = file;
  fixture.paths = module.paths;
  fixture._compile(fs.readFileSync(file, 'utf8'), file);
}

if (process.argv[2] === '--inject') {
  inject(faults[Number(process.argv[3])]);
} else {
  for (const [index, [label, target]] of faults.entries()) {
    const result = spawnSync(process.execPath, [__filename, '--inject', String(index)], {
      encoding: 'utf8', timeout: 60000, windowsHide: true
    });
    if (result.error) throw result.error;
    assert.equal(result.status, 1, label + ' must fail the fixture');
    assert.ok(result.stderr.includes('injected: ' + label), label + ' did not reach the target');
    const diagnostic = target === ui ? 'Error: subscription UI fixtures did not settle' : 'AssertionError [ERR_ASSERTION]';
    assert.ok(result.stderr.includes(diagnostic), label + ' did not trigger the expected guard');
    console.log('PASS detected ' + label);
  }
}
