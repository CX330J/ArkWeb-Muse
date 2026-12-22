'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const coordinator = read('app/AppCoordinator.ets');
const host = read('web/MuseWebHost.ets');
const lifecycle = read('web/WebLifecycle.ets').replace(/\r\n/g, '\n');

function methodSource(source, startText, endText) {
  const start = source.indexOf(startText);
  const end = source.indexOf(endText, start);
  assert.ok(start >= 0, `find ${startText}`);
  assert.ok(end > start, `find ${endText}`);
  return source.slice(start, end);
}

function compileClass(method, methodName) {
  const classText = method.replace('private ' + methodName, methodName);
  return ts.transpileModule('const RUN_JS_TIMEOUT_MS = 3000;\nclass Harness {\n' + classText + '\n}\nmodule.exports = Harness;', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
}

function createPolicy() {
  const start = lifecycle.indexOf('export class RenderRecoveryPolicy');
  const end = lifecycle.indexOf('\n// ---------------------------------------------------------------------------\n// Renderer ANR', start);
  assert.ok(start >= 0 && end > start, 'extract RenderRecoveryPolicy');
  const classText = lifecycle.slice(start, end).trim().replace('export class', 'class');
  const source = [
    'const MAX_CRASH_RELOADS = 5;',
    'const MAX_OTHER_RELOADS = 10;',
    'const RENDER_RECOVERY_STABLE_WINDOW_MS = 60000;',
    'const OOM_HOME_FALLBACK_EXITS = 2;',
    classText,
    'module.exports = { RenderRecoveryPolicy };'
  ].join('\n');
  const module = { exports: {} };
  vm.runInNewContext(ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, { module, exports: module.exports, Date, Number });
  return new module.exports.RenderRecoveryPolicy();
}

async function testRunJsTimeout() {
  const method = methodSource(coordinator, 'private runJs(script: string)',
    '  private subscribeDownloadEvents(): void');
  const timers = new Map();
  let nextTimerId = 1;
  let callback = null;
  const module = { exports: {} };
  vm.runInNewContext(compileClass(method, 'runJs'), {
    module,
    exports: module.exports,
    Promise,
    setTimeout: (handler, delay) => {
      const id = nextTimerId++;
      timers.set(id, { handler, delay });
      return id;
    },
    clearTimeout: id => timers.delete(id)
  });
  const value = new module.exports();
  value.controller = { runJavaScript: (_script, done) => { callback = done; } };
  const timedOut = value.runJs('fixture');
  assert.equal(timers.size, 1);
  const timer = [...timers.values()][0];
  assert.equal(timer.delay, 3000, 'runJs keeps the 3000ms default bound');
  timer.handler();
  timers.clear();
  assert.equal(await timedOut, '', 'runJs resolves empty on timeout');

  const completed = value.runJs('fixture');
  const activeId = [...timers.keys()][0];
  callback(undefined, 'ok');
  assert.equal(await completed, 'ok');
  assert.equal(timers.has(activeId), false, 'completed runJs clears its timeout');
}

async function main() {
  assert.match(lifecycle, /RENDER_RECOVERY_STABLE_WINDOW_MS: number = 60000/);
  assert.match(lifecycle, /OOM_HOME_FALLBACK_EXITS: number = 2/);
  const policy = createPolicy();
  policy.onSuccessfulPageEnd(0);
  policy.onRenderExited('oom', 1000);
  assert.equal(policy.getOomExitCount(), 1);
  assert.equal(policy.shouldRecoverToHome(), false);
  policy.onSuccessfulPageEnd(1000);
  policy.onRenderExited('oom', 59999);
  assert.equal(policy.getOomExitCount(), 2, 'the 60s window does not refill early');
  assert.equal(policy.shouldRecoverToHome(), true, 'the second unstable OOM falls back home');
  policy.onSuccessfulPageEnd(1000);
  policy.onRenderExited('oom', 61000);
  assert.equal(policy.getOomExitCount(), 1, 'the stable window refills the OOM budget');

  assert.match(host, /performRenderReload\(toHome: boolean = false\)/);
  assert.match(host, /this\.recoveryPolicy\.shouldRecoverToHome\(\)/);
  assert.match(host, /this\.lastRealUrl = HOME_URL/);
  assert.match(host, /cacheMode\(this\.isIncognito \? CacheMode\.None : CacheMode\.Default\)/);

  assert.match(coordinator, /const RUN_JS_TIMEOUT_MS: number = 3000/);
  assert.match(coordinator, /if \(this\.switching\) \{\s*this\.toast\('正在切换账号，请稍候'\);\s*return;/);
  await testRunJsTimeout();
  console.log('PASS Muse OOM stable-window/home fallback, incognito cache mode, and runJs timeout/switch toast');
}

main().catch(error => {
  console.error(error.stack || error);
  process.exitCode = 1;
});
