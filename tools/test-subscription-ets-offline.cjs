'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessFile = path.join(__dirname, 'test-network-handoff.cjs');
const harness = new Module(harnessFile, module);
harness.filename = harnessFile;
harness.paths = module.paths;
const source = fs.readFileSync(harnessFile, 'utf8');
const harnessEnd = source.indexOf('(async () => {');
assert.ok(harnessEnd > 0, 'offline harness entry point missing');
harness._compile(source.slice(0, harnessEnd) + '\nmodule.exports = { kit, originalTimeout, originalClear };', harnessFile);
const { kit, originalTimeout, originalClear } = harness.exports;
global.setTimeout = originalTimeout;
global.clearTimeout = originalClear;

const disk = new Map();
Object.assign(kit['@kit.CoreFileKit'].fileIo, {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async access(key) { return disk.has(key); },
  async mkdir() {},
  async open(key) { return { fd: key }; },
  async write(key, body) { disk.set(key, body); return Buffer.byteLength(body); },
  async readText(key) { assert.ok(disk.has(key)); return disk.get(key); },
  async fsync() {},
  async close() {},
  async rename(from, to) { assert.ok(disk.has(from)); disk.set(to, disk.get(from)); disk.delete(from); },
  async unlink(key) { disk.delete(key); }
});
kit['libmihomo.so'].default.normalizeSubscriptionAsync = async () => { throw Error('offline native bridge'); };

const cases = [];
kit['@ohos/hypium'] = {
  describe(name, register) { register(); },
  it(name, level, body) { cases.push({ name, body }); },
  expect(actual) {
    return {
      assertTrue() { assert.equal(actual, true); },
      assertFalse() { assert.equal(actual, false); },
      assertNull() { assert.equal(actual, null); },
      assertEqual(expected) { assert.equal(actual, expected); },
      assertLarger(bound) { assert.ok(actual > bound); }
    };
  }
};

async function runSuite(file, expected) {
  cases.length = 0;
  require(path.resolve(__dirname, '../entry/src', file + '.test.ets')).default();
  assert.equal(cases.length, expected, file + ': unexpected number of registered cases');
  for (const { name, body } of cases) {
    disk.clear();
    try {
      await body();
    } catch (error) {
      console.error('FAIL ' + file + ': ' + name);
      throw error;
    }
    console.log('PASS ' + name);
  }
  console.log(file + ': ' + expected + '/' + expected);
}

let complete = false;
process.once('beforeExit', () => {
  if (!complete && !process.exitCode) throw Error('subscription ETS fixtures did not settle');
});
(async () => {
  await runSuite('test/AuditPass1SubKernel', 29);
  await runSuite('test/SubscriptionsPoolCache', 6);
  await runSuite('test/SubscriptionModePool', 10);
  await runSuite('ohosTest/ets/test/SubscriptionsPoolCache', 6);
  complete = true;
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
