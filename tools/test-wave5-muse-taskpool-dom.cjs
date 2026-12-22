'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const Module = require('node:module');
const vm = require('node:vm');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
let executedTasks = 0;
let rejectTask = false;
const taskpool = {
  Priority: { HIGH: 1 },
  GenericsTask: class {
    constructor(fn, ...args) { this.fn = fn; this.args = args; }
  },
  async execute(task, priority) {
    assert.equal(priority, this.Priority.HIGH);
    executedTasks++;
    if (rejectTask) throw Error('task rejected');
    const worker = vm.runInNewContext('(' + task.fn.toString() + ')', {});
    return structuredClone(worker(...structuredClone(task.args)));
  }
};

const originalLoad = Module._load;
Module._load = function(name, parent, main) {
  if (name === '@kit.ArkTS') return { taskpool };
  return originalLoad.call(this, name, parent, main);
};
require.extensions['.ets'] = (module, file) => {
  const source = fs.readFileSync(file, 'utf8').replace(/^@Concurrent\s*$/gm, '');
  module._compile(ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, file);
};

const worker = require(path.join(root, 'profiles/ProfileVaultJsonTask.ets'));
const repository = read('profiles/ProfileRepository.ets');
const index = read('pages/Index.ets');
const pill = read('ui/shell/EdgeControlPill.ets');
const host = read('web/MuseWebHost.ets');
const coordinator = read('app/AppCoordinator.ets');

const payload = {
  profileId: 'muse-large',
  cookies: [],
  storage: {
    origin: 'https://muse.ai',
    localStorage: [{ key: 'large', value: 'x'.repeat(60 * 1024) }],
    sessionStorage: [],
    capturedAt: 123
  },
  lastUrl: 'https://muse.ai/chat',
  savedAt: 456
};
const small = { ...payload, storage: { ...payload.storage, localStorage: [] } };

(async () => {
  assert.match(read('profiles/ProfileVaultJsonTask.ets'), /48 \* 1024/);
  assert.match(repository, /const task = await import\('\.\/ProfileVaultJsonTask'\)/);
  assert.match(repository, /return await task\.stringifyProfileVault\(payload\)/);
  assert.match(repository, /return await task\.parseProfileVault\(raw\)/);
  assert.match(repository, /const plain: string = await this\.vault\.decryptString\(cipher\)/);
  assert.match(repository, /this\.stringifyVaultJson\(safePayload\)/);
  assert.match(repository, /this\.parseVaultJson\(plain\)/);

  executedTasks = 0;
  const json = await worker.stringifyProfileVault(payload);
  assert.equal(json, JSON.stringify(payload));
  assert.equal(executedTasks, 1, 'large stringify runs in TaskPool');
  const parsed = await worker.parseProfileVault(json);
  assert.deepEqual(parsed, payload);
  assert.equal(executedTasks, 2, 'large parse runs in TaskPool');

  executedTasks = 0;
  assert.equal(await worker.stringifyProfileVault(small), JSON.stringify(small));
  assert.deepEqual(await worker.parseProfileVault(JSON.stringify(small)), small);
  assert.equal(executedTasks, 0, 'small payloads stay inline');

  rejectTask = true;
  assert.equal(await worker.stringifyProfileVault(payload), JSON.stringify(payload));
  assert.deepEqual(await worker.parseProfileVault(json), payload);
  rejectTask = false;
  taskpool.execute = undefined;
  assert.equal(await worker.stringifyProfileVault(payload), JSON.stringify(payload));
  assert.deepEqual(await worker.parseProfileVault(json), payload);
  taskpool.execute = async (task, priority) => {
    assert.equal(priority, taskpool.Priority.HIGH);
    executedTasks++;
    return structuredClone(task.fn(...structuredClone(task.args)));
  };

  assert.match(index, /if \(this\.pendingNav !== command\) \{ this\.pendingNav = command; \}/);
  assert.match(index, /if \(this\.hubDismissPending\) \{ this\.hubDismissPending = false; \}/);
  assert.match(pill, /private dragWidthVp: number = PILL_WIDTH_VP;/);
  assert.match(pill, /this\.dragWidthVp = this\.capsuleWidthVp\(\);/);
  assert.match(pill, /this\.screenWidthVp - this\.dragWidthVp/);
  assert.match(host, /private lastUserGestureKind: number = -1;/);
  assert.match(host, /private onWebTouch\(event: TouchEvent\): void \{\s*if \(this\.disposed\) \{ return; \}/);
  // Only Down and Up stamp the user-gesture clock, and a repeated kind does
  // not restamp it (Move/Cancel only drive the frame booster since 5d1e68c).
  assert.match(host, /if \(kind === TOUCH_KIND_DOWN\) \{\s*if \(kind !== this\.lastUserGestureKind\) \{\s*this\.lastUserGestureKind = kind;\s*this\.lastUserGestureMs = Date\.now\(\);/);
  assert.match(host, /if \(kind === TOUCH_KIND_UP && kind !== this\.lastUserGestureKind\) \{\s*this\.lastUserGestureKind = kind;\s*this\.lastUserGestureMs = Date\.now\(\);/);
  assert.equal((host.match(/this\.lastUserGestureMs = Date\.now\(\);/g) || []).length, 2,
    'no other touch kind stamps the user-gesture clock');
  assert.doesNotMatch(host, /\.onScroll\(/);
  assert.match(coordinator, /const CLOUD_PUSH_WARMUP_DELAY_MS: number = 500;/);
  assert.match(coordinator, /\}, CLOUD_PUSH_WARMUP_DELAY_MS\);/);
  assert.match(coordinator, /private cancelCloudPushWarmup\(\): void \{[\s\S]*?clearTimeout\(this\.cloudPushWarmupTimerId\)/);

  console.log('Wave 5 Muse: TaskPool vault JSON checks passed.');
})().catch(error => {
  console.error(error.stack);
  process.exitCode = 1;
}).finally(() => {
  Module._load = originalLoad;
});
