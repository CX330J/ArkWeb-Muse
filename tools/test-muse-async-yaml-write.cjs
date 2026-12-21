'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');

const harnessPath = path.join(__dirname, 'test-network-handoff.cjs');
const harnessText = fs.readFileSync(harnessPath, 'utf8');
const boundary = harnessText.indexOf('(async () => {');
assert.ok(boundary >= 0, 'network handoff fixture boundary is missing');
const harness = new Module(harnessPath, module);
harness.filename = harnessPath;
harness.paths = Module._nodeModulePaths(path.dirname(harnessPath));
harness._compile(harnessText.slice(0, boundary) + '\nmodule.exports = { root, kit };', harnessPath);

const { root, kit } = harness.exports;
const fileIo = kit['@kit.CoreFileKit'].fileIo;
const disk = new Map();
let writes = 0;
let failNextWrite = false;
let activeOperations = 0;
let maxActiveOperations = 0;
const pause = () => new Promise(resolve => setImmediate(resolve));
async function operation(body) {
  activeOperations++;
  maxActiveOperations = Math.max(maxActiveOperations, activeOperations);
  try { await pause(); return await body(); } finally { activeOperations--; }
}

Object.assign(fileIo, {
  OpenMode: { CREATE: 1, READ_WRITE: 2, TRUNC: 4 },
  async open(key) { return operation(() => ({ fd: key })); },
  async write(fd, content) {
    return operation(() => {
      if (failNextWrite) { failNextWrite = false; throw Error('simulated write failure'); }
      writes++;
      disk.set(fd, content);
    });
  },
  async fsync() { return operation(() => {}); },
  async close() { return operation(() => {}); },
  async readText(key) {
    return operation(() => {
      if (!disk.has(key)) throw Error('ENOENT');
      return disk.get(key);
    });
  },
  async rename(from, to) {
    return operation(() => {
      if (!disk.has(from)) throw Error('missing temp');
      disk.set(to, disk.get(from));
      disk.delete(from);
    });
  },
  async unlink(key) { return operation(() => { disk.delete(key); }); }
});

const { writeActiveConfigFileAtomically, removeActiveConfigFile, formatBootTiming } =
  require(path.join(root, 'proxy/core/ProxyManager.ets'));

async function run(name, body) {
  await body();
  console.log('PASS ' + name);
}

(async () => {
  await run('boot timing includes numeric HUKS, composition, and write phases', async () => {
    const line = formatBootTiming({
      configMs: 10, kernelMs: 20, readyMs: 30, applyJoinMs: 4, applyTotalMs: 40,
      verifyMs: 50, probeWallMs: 60, fastGate: true, totalMs: 70, slot0: false,
      cfgInputsMs: 8, cfgChainMs: 24, cfgHuksMs: 17, cfgComposeMs: 6,
      cfgYamlMs: 5, cfgWriteMs: 3, fastGateOpenMs: 9
    });
    assert.match(line, /cfgChain=24ms cfgHuks=17ms cfgCompose=6ms cfgYaml=5ms cfgWrite=3ms/);
    assert.doesNotMatch(line, /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+|https?:\/\//);
  });

  await run('async config writes serialize across overlapping requests', async () => {
    await Promise.all([
      writeActiveConfigFileAtomically('/config/active.yaml', 'first'),
      writeActiveConfigFileAtomically('/config/active.yaml', 'second')
    ]);
    assert.equal(maxActiveOperations, 1);
    assert.equal(disk.get('/config/active.yaml'), 'second');
  });

  await run('unchanged config content skips the atomic write', async () => {
    const before = writes;
    await writeActiveConfigFileAtomically('/config/active.yaml', 'second');
    assert.equal(writes, before);
  });

  await run('write failure closes and removes the temporary file', async () => {
    failNextWrite = true;
    await assert.rejects(writeActiveConfigFileAtomically('/config/failing.yaml', 'retry me'),
      /simulated write failure/);
    assert.equal(disk.has('/config/failing.yaml.tmp'), false);
  });

  await run('failed hot-reload candidate cleanup cannot suppress a same-content retry', async () => {
    const candidate = '/config/active.yaml.candidate';
    await writeActiveConfigFileAtomically(candidate, 'candidate-yaml');
    await removeActiveConfigFile(candidate);
    assert.equal(disk.has(candidate), false);
    const before = writes;
    await writeActiveConfigFileAtomically(candidate, 'candidate-yaml');
    assert.equal(writes, before + 1);
    assert.equal(disk.get(candidate), 'candidate-yaml');
  });

  console.log('4/4 focused async YAML tests passed');
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
