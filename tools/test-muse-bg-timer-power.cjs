'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8').replace(/\r\n/g, '\n');
const lifecycle = read('web/WebLifecycle.ets');
const ability = read('entryability/EntryAbility.ets');
const host = read('web/MuseWebHost.ets');
const index = read('pages/Index.ets');
const enhancements = read('web/WebEnhancementScripts.ets');

function loadActivityPolicy() {
  const start = lifecycle.indexOf('export interface WebBackgroundTimerActivitySnapshot');
  const end = lifecycle.indexOf('export interface ContinuitySnapshotScope', start);
  assert.ok(start >= 0 && end > start, 'extract timer activity policy');
  const source = lifecycle.slice(start, end).replace(/\bexport\s+/g, '') +
    '\nmodule.exports = { WebBackgroundTimerActivitySignal, shouldPauseAllWebTimers, ' +
    'pauseAllWebTimersIfIdle, resumeAllWebTimers };';
  const output = ts.transpileModule(source, { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  const module = { exports: {} };
  vm.runInNewContext(output, { module, exports: module.exports });
  return module.exports;
}

function methodSource(source, marker) {
  const start = source.indexOf(marker);
  assert.ok(start >= 0, 'find method ' + marker);
  const open = source.indexOf('{', start);
  assert.ok(open > start, 'find method body ' + marker);
  let depth = 0;
  for (let index = open; index < source.length; index++) {
    if (source[index] === '{') { depth++; }
    if (source[index] === '}') {
      depth--;
      if (depth === 0) { return source.slice(start, index + 1); }
    }
  }
  assert.fail('unterminated method ' + marker);
}

function newIdleSignal(policy) {
  const signal = new policy.WebBackgroundTimerActivitySignal();
  signal.reportStreaming(false, true);
  signal.reportTransfer(false, true);
  signal.reportPicker(false, true);
  signal.reportDownloadPicker(false, true);
  signal.reportRetention(false, true);
  signal.reportBackgroundWork(false, true);
  return signal;
}

function testGateMatrix(policy) {
  const defaultSignal = new policy.WebBackgroundTimerActivitySignal();
  assert.equal(policy.shouldPauseAllWebTimers(true, defaultSignal.snapshot()), false,
    'unknown activity defaults busy and fails closed');
  assert.equal(policy.shouldPauseAllWebTimers(false, newIdleSignal(policy).snapshot()), false,
    'foreground never pauses timers');

  const idle = newIdleSignal(policy);
  let pauses = 0;
  assert.equal(policy.pauseAllWebTimersIfIdle(true, idle.snapshot(), () => { pauses++; }), true,
    'fully known idle background pauses');
  assert.equal(pauses, 1);

  const states = [
    ['streaming', 'reportStreaming'],
    ['transfer', 'reportTransfer'],
    ['picker', 'reportPicker'],
    ['download picker', 'reportDownloadPicker'],
    ['retention', 'reportRetention'],
    ['background work', 'reportBackgroundWork']
  ];
  for (const [label, reportName] of states) {
    const unknown = newIdleSignal(policy);
    unknown[reportName](true, false);
    assert.equal(policy.shouldPauseAllWebTimers(true, unknown.snapshot()), false,
      label + ' unknown state fails closed');
    const busy = newIdleSignal(policy);
    busy[reportName](true, true);
    assert.equal(policy.shouldPauseAllWebTimers(true, busy.snapshot()), false,
      label + ' active state blocks pause');
  }

  let resumes = 0;
  policy.resumeAllWebTimers(() => { resumes++; });
  policy.resumeAllWebTimers(() => { resumes++; });
  assert.equal(resumes, 2, 'every foreground resume request reaches the API');
}

function testLifecycleWiring() {
  const foreground = methodSource(ability, 'onForeground(): void');
  const background = methodSource(ability, 'onBackground(): void');
  const resumeAt = foreground.indexOf('resumeAllWebTimers(');
  assert.ok(resumeAt >= 0 && !foreground.slice(0, resumeAt).includes('if ('),
    'foreground calls resume before any conditional path');
  assert.match(foreground, /webview\.WebviewController\.resumeAllTimers\(\)/);
  assert.match(foreground, /reportDownloadPicker\(false, true\)/,
    'foreground return clears a completed download-picker hop');
  assert.match(background, /WEB_BACKGROUND_TIMER_ACTIVITY\.reportPicker\(isFilePickerActive\(\), true\)/);
  assert.match(background, /reportBackgroundWork\(coordinator\.hasPendingBackgroundTail\(\), true\)/);
  assert.match(background, /pauseAllWebTimersIfIdle\(true, WEB_BACKGROUND_TIMER_ACTIVITY\.snapshot\(\)/);
  assert.match(background, /webview\.WebviewController\.pauseAllTimers\(\)/);
  assert.ok(background.indexOf('coordinator.onAbilityBackground()') <
    background.indexOf('pauseAllWebTimersIfIdle('), 'background work is sampled after lifecycle handoff');
  assert.match(host, /reportRetention\(\s*this\.backgroundWebMode === MUSE_BACKGROUND_WEB_MODE_ACTIVE, true\)/,
    'active-retained mode blocks timer pause even before the storage watcher runs');
  assert.match(index, /reportTransfer\(snap\.downloadState\.isDownloading, true\)/,
    'native download state publishes transfer activity synchronously with coordinator snapshots');
  assert.match(index, /reportDownloadPicker\(true, true\)/,
    'completed save/open handoff stays busy until foreground return');
  assert.match(host, /reportDownloadPicker\(true, true\)/,
    'native download start marks a pending destination-picker hop');
}

function testWebActivityScript() {
  const startBuilder = methodSource(enhancements, 'export function buildDefaultEnhancementScripts()');
  const deferredBuilder = methodSource(enhancements, 'export function buildDeferredEnhancementScripts()');
  assert.match(startBuilder, /script: WEB_BACKGROUND_ACTIVITY_SCRIPT/,
    'activity tracking is injected at document start');
  assert.doesNotMatch(deferredBuilder, /WEB_BACKGROUND_ACTIVITY_SCRIPT/,
    'activity tracking is not delayed to document end');
  assert.match(enhancements, /document\.addEventListener\("submit",onSubmit,true\)/,
    'submission activity is captured in the capture phase');
  assert.match(enhancements, /document\.addEventListener\("click",onClick,true\)/,
    'send-button activity is captured synchronously');
  assert.match(enhancements, /target\.closest\("a\[download\]"\)\)reportDownload\(true,true\)/,
    'download link marks the picker handoff before the native download bridge');
  assert.match(enhancements, /report\(true,false\)/,
    'script failures report unknown/busy rather than idle');
  assert.match(host, /WEB_BACKGROUND_TIMER_ACTIVITY\.reportStreaming\(busy, known\)/,
    'trusted bridge forwards the page activity signal');
}

const policy = loadActivityPolicy();
testGateMatrix(policy);
testLifecycleWiring();
testWebActivityScript();
console.log('PASS Muse background timer gate: unknown/busy activity blocks pause, idle pauses, foreground always resumes');
