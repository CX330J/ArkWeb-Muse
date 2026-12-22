'use strict';

// P1-1: system Back on the download dialog must resolve the session, not
// orphan it. Runs the real WebDownloadCoordinator + DownloadConfirmDialog
// (WebDownloadService.ets), the real AppCoordinator download methods and the
// real MuseWebHostPanel dialog methods (ShellPanels.ets) against a mocked
// CustomDialogController. No device, ArkUI runtime or file I/O.
// ARKWEB_SHELL_PANELS_SOURCE_FILE=<path> runs against another ShellPanels copy.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.join(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8').replace(/\r\n/g, '\n');
const shellSource = (process.env.ARKWEB_SHELL_PANELS_SOURCE_FILE
  ? fs.readFileSync(process.env.ARKWEB_SHELL_PANELS_SOURCE_FILE, 'utf8') : read('app/ShellPanels.ets'))
  .replace(/\r\n/g, '\n');
const downloadSource = read('web/WebDownloadService.ets');
const coordinatorSource = read('app/AppCoordinator.ets');

// SDK common.d.ts values.
const DismissReason = { PRESS_BACK: 0, TOUCH_OUTSIDE: 1, CLOSE_BUTTON: 2, SLIDE_DOWN: 3, SLIDE: 4 };

function compile(code, globals) {
  const module = { exports: {} };
  const { outputText } = ts.transpileModule(code, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } });
  vm.runInNewContext(outputText, { module, exports: module.exports, ...globals });
  return module.exports;
}

/**
 * Methods of an ArkTS struct, cut at the 2-space closing brace. `optional`
 * names may be absent so a pre-fix source fails on behavior, not extraction.
 */
function structMethods(source, structName, names, optional = []) {
  const start = source.indexOf('export struct ' + structName + ' {');
  assert.ok(start >= 0, 'production struct ' + structName);
  const end = source.indexOf('\n}\n', start);
  const body = source.slice(start, end);
  return names.map(name => {
    const found = [...body.matchAll(new RegExp('^  private ' + name + '\\([^]*?^  }$', 'gm'))];
    if (found.length === 0 && optional.includes(name)) return '';
    assert.equal(found.length, 1, 'unique production method ' + structName + '.' + name);
    return found[0][0];
  }).join('\n');
}

function classMethods(source, className, names) {
  const ast = ts.createSourceFile(className + '.ts', source, ts.ScriptTarget.Latest, true);
  const declaration = ast.statements.find(node => ts.isClassDeclaration(node) && node.name?.text === className);
  assert.ok(declaration, 'production class ' + className);
  return names.map(name => {
    const members = declaration.members.filter(node => node.name?.getText(ast) === name);
    assert.equal(members.length, 1, 'unique production member ' + className + '.' + name);
    return members[0].getText(ast);
  }).join('\n');
}

function topLevelFunctions(source, names) {
  const ast = ts.createSourceFile('functions.ts', source, ts.ScriptTarget.Latest, true);
  return names.map(name => {
    const fn = ast.statements.find(node => ts.isFunctionDeclaration(node) && node.name?.text === name);
    assert.ok(fn, 'production function ' + name);
    return fn.getText(ast);
  }).join('\n');
}

function fixture() {
  const listeners = new Map(), events = [], unlinked = [], errors = [];
  const emitter = {
    on(name, fn) { listeners.set(name, [...(listeners.get(name) || []), fn]); },
    off(name, fn) {
      const list = listeners.get(name) || [];
      assert.ok(list.includes(fn), 'off() receives the exact listener reference');
      listeners.set(name, list.filter(entry => entry !== fn));
    },
    emit(name, event) { events.push([name, event.data]); for (const fn of [...(listeners.get(name) || [])]) fn(event); }
  };
  const listenerCount = () => [...listeners.values()].reduce((sum, list) => sum + list.length, 0);
  class Delegate {
    onBeforeDownload(fn) { this.before = fn; }
    onDownloadUpdated(fn) { this.update = fn; }
    onDownloadFinish(fn) { this.finish = fn; }
    onDownloadFailed(fn) { this.fail = fn; }
  }
  const logger = { info() {}, warn() {}, error(tag, message) { errors.push(message); } };

  // Real transfer engine and dialog view (declarative build() excluded).
  const downloadCode = downloadSource.slice(downloadSource.indexOf('const TAG:'), downloadSource.indexOf('@CustomDialog')) +
    downloadSource.slice(downloadSource.indexOf('export struct DownloadConfirmDialog'),
      downloadSource.indexOf('  build() {', downloadSource.indexOf('export struct DownloadConfirmDialog')))
      .replace('export struct', 'export class').replaceAll('@State ', '') + '}\n' +
    downloadSource.slice(downloadSource.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:'));
  const web = compile(downloadCode, {
    webview: { WebDownloadDelegate: Delegate }, emitter,
    fileIo: { accessSync: () => true, unlink: async p => { unlinked.push(p); } },
    describeCatchError: String, CoreServices: { logger },
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false },
    SchemeActionKind: { ALLOW_IN_WEB: 0 },
    extractWebUrlHost: url => (/^https:\/\/muse\.ai\//.test(url) ? 'muse.ai' : ''),
    evaluateWebViewLoadIntercept: url => ({ action: /^https:\/\/muse\.ai\//.test(url) ? 0 : 1 })
  });

  // Real coordinator download state machine.
  const constants = coordinatorSource.match(/^const DOWNLOAD_[A-Z_]+: (?:number|string) = [^;]+;$/gm);
  assert.ok(constants && constants.length >= 6, 'production download event constants');
  const App = compile(constants.join('\n') + '\n' +
    topLevelFunctions(coordinatorSource, ['buildHiddenDownloadState', 'copyDownloadState']) +
    '\nclass App {\n' + classMethods(coordinatorSource, 'AppCoordinator', [
      'subscribeDownloadEvents', 'getDownloadState', 'resolveDownloadDialog'
    ]) + '\n}\nmodule.exports = { App, buildHiddenDownloadState };', { emitter });

  // Mocked CustomDialogController that drives the real dialog lifecycle.
  const controllers = [];
  class CustomDialogController {
    constructor(options) {
      this.options = options; this.opened = 0; this.closed = 0; this.dismissed = 0;
      this.view = null; this.closeThrows = false; controllers.push(this);
    }
    open() {
      this.opened++;
      this.view = new web.DownloadConfirmDialog();
      Object.assign(this.view, this.options.builder);
      this.view.aboutToAppear();
    }
    close() {
      this.closed++;
      if (this.view !== null) { this.view.aboutToDisappear(); this.view = null; }
      if (this.closeThrows) throw Error('dialog already torn down');
    }
    /** ArkUI interactive dismissal: without onWillDismiss the view just closes. */
    interact(reason) {
      if (typeof this.options.onWillDismiss !== 'function') {
        if (reason === DismissReason.PRESS_BACK) this.close();
        return;
      }
      this.options.onWillDismiss({ reason, dismiss: () => { this.dismissed++; this.close(); } });
    }
  }
  const Panel = compile('class Panel {\n' + structMethods(shellSource, 'MuseWebHostPanel', [
    'onUiChanged', 'openDownloadDialog', 'onDownloadDialogWillDismiss', 'closeDownloadDialog'
  ], ['onDownloadDialogWillDismiss']) + '\n}\nmodule.exports = Panel;', {
    CustomDialogController, DismissReason, DownloadConfirmDialog: props => props,
    isSwitchStageActive: () => false,
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false }
  });

  let delegate;
  const transfer = new web.WebDownloadCoordinator({ setDownloadDelegate(d) { delegate = d; } }, '/cache');
  transfer.attachToController();
  const app = new App.App();
  const panel = new Panel();
  const resolutions = [];
  let published = null;
  Object.assign(app, { downloadEventsBound: false, disposed: false, downloadCompleted: false,
    downloadState: App.buildHiddenDownloadState(), downloadCoordinator: transfer, context: null,
    syncDownloadKeeper() {}, publish() { published = app.getDownloadState(); } });
  const resolve = app.resolveDownloadDialog.bind(app);
  app.resolveDownloadDialog = save => { resolutions.push(save); return resolve(save); };
  app.subscribeDownloadEvents();
  const baseListeners = listenerCount();
  Object.assign(panel, { coordinator: app, oauthVisible: false, downloadDialog: null, downloadDialogOpen: false,
    popupSessionKey: '', ui: { activeProfile: { id: 'p1' }, webMountKey: 'm1', downloadState: app.getDownloadState() } });
  /** One frame: the published snapshot reaches the panel's @Watch('onUiChanged'). */
  const frame = () => {
    if (published !== null) { panel.ui = { ...panel.ui, downloadState: published }; published = null; }
    panel.onUiChanged();
  };
  const items = new Map();
  const item = guid => {
    if (!items.has(guid)) {
      const entry = { guid, starts: [], cancels: 0, getGuid: () => guid, getUrl: () => 'https://muse.ai/files/' + guid,
        getSuggestedFileName: () => guid + '.mp4', getMimeType: () => 'video/mp4', getPercentComplete: () => 40,
        start(p) { entry.starts.push(p); }, cancel() { entry.cancels++; } };
      items.set(guid, entry);
    }
    return items.get(guid);
  };
  const begin = guid => { delegate.before(item(guid)); frame(); return controllers.at(-1); };
  return { app, panel, transfer, delegate: () => delegate, controllers, events, unlinked, errors, resolutions,
    item, begin, frame, listenerCount, baseListeners };
}

const tests = [];
const test = (name, run) => tests.push({ name, run });

test('Back while downloading cancels the transfer and the next download reopens the dialog', () => {
  const f = fixture();
  const dialog = f.begin('first');
  assert.equal(f.controllers.length, 1);
  assert.equal(dialog.options.autoCancel, false, 'the mask still never dismisses the dialog');
  assert.equal(typeof dialog.options.onWillDismiss, 'function', 'Back is intercepted by the shell');
  assert.equal(dialog.view.isDownloading, true);
  assert.equal(f.listenerCount(), f.baseListeners + 2, 'dialog listens for progress and state');
  const tempPath = f.item('first').starts[0];
  assert.match(tempPath, /^\/cache\/web_download\/\d+_\d+_first\.mp4$/);

  dialog.interact(DismissReason.PRESS_BACK);
  assert.equal(dialog.closed, 1, 'the dialog closes through its controller');
  assert.equal(dialog.view, null);
  assert.equal(f.panel.downloadDialogOpen, false, 'shell flag is reset');
  assert.equal(f.panel.downloadDialog, null);
  assert.deepEqual(f.resolutions, [false], 'Back resolves like 取消下载');
  assert.equal(f.item('first').cancels, 1, 'native item is cancelled');
  assert.ok(f.unlinked.includes(tempPath), 'temp file is deleted');
  assert.equal(f.transfer.hasActiveDownload(), false, 'no orphaned session remains');
  assert.equal(f.app.getDownloadState().visible, false, 'coordinator state is hidden');
  assert.equal(f.listenerCount(), f.baseListeners, 'dialog listeners are released');

  f.frame();
  assert.equal(f.controllers.length, 1, 'hidden state does not reopen the dialog');
  const eventCount = f.events.length;
  f.delegate().update(f.item('first'));
  f.delegate().finish(f.item('first'));
  f.delegate().fail(f.item('first'));
  f.frame();
  assert.equal(f.events.length, eventCount, 'late callbacks of the cancelled item are ignored');
  assert.equal(f.controllers.length, 1);

  const next = f.begin('second');
  assert.equal(f.controllers.length, 2, 'a later download gets its dialog');
  assert.equal(next.opened, 1);
  assert.equal(next.view.isDownloading, true);
  assert.equal(f.panel.downloadDialogOpen, true);
  assert.equal(f.item('second').starts.length, 1);
});

test('Back on a completed download releases the session like 关闭', () => {
  const f = fixture();
  const dialog = f.begin('done');
  f.delegate().finish(f.item('done'));
  f.frame();
  assert.equal(dialog.view.completed, true, 'dialog shows 下载完成');
  assert.equal(f.app.getDownloadState().completed, true);
  assert.equal(f.controllers.length, 1, 'completion reuses the open dialog');

  dialog.interact(DismissReason.PRESS_BACK);
  assert.deepEqual(f.resolutions, [false]);
  assert.equal(f.panel.downloadDialogOpen, false);
  assert.equal(f.transfer.hasActiveDownload(), false);
  assert.equal(f.app.getDownloadState().visible, false);
  assert.equal(f.app.downloadCompleted, false);
  f.frame();
  assert.equal(f.controllers.length, 1);

  f.begin('again');
  assert.equal(f.controllers.length, 2, 'the next download is not suppressed');
  assert.equal(f.panel.downloadDialogOpen, true);
});

test('other dismiss reasons keep the dialog and the session; a late Back never resolves twice', () => {
  const f = fixture();
  const dialog = f.begin('keep');
  for (const reason of [DismissReason.TOUCH_OUTSIDE, DismissReason.SLIDE_DOWN, DismissReason.SLIDE]) {
    dialog.interact(reason);
  }
  assert.equal(dialog.closed, 0, 'only Back and the buttons close the dialog');
  assert.equal(dialog.dismissed, 0);
  assert.notEqual(dialog.view, null);
  assert.equal(f.panel.downloadDialogOpen, true);
  assert.deepEqual(f.resolutions, []);
  assert.equal(f.item('keep').cancels, 0);
  assert.equal(f.transfer.hasActiveDownload(), true);

  dialog.view.handleCancel(); // 取消下载
  assert.deepEqual(f.resolutions, [false]);
  assert.equal(f.item('keep').cancels, 1);
  dialog.interact(DismissReason.PRESS_BACK);
  assert.deepEqual(f.resolutions, [false], 'a resolved dialog is not resolved again');
  assert.equal(dialog.dismissed, 1, 'the stale view is allowed to go');
  assert.equal(f.item('keep').cancels, 1);
});

test('Back after the window tore the dialog down still resets the shell', () => {
  const f = fixture();
  const dialog = f.begin('gone');
  dialog.closeThrows = true;
  assert.doesNotThrow(() => dialog.interact(DismissReason.PRESS_BACK));
  assert.equal(f.panel.downloadDialogOpen, false);
  assert.equal(f.panel.downloadDialog, null);
  assert.deepEqual(f.resolutions, [false]);
  assert.equal(f.transfer.hasActiveDownload(), false);
  f.frame();
  f.begin('after');
  assert.equal(f.controllers.length, 2);
  assert.equal(f.panel.downloadDialogOpen, true);
});

test('a shell-driven hide still closes the dialog once and keeps the session state', () => {
  const f = fixture();
  const dialog = f.begin('hidden');
  f.app.downloadState = { ...f.app.getDownloadState(), visible: false };
  f.app.publish();
  f.frame();
  assert.equal(dialog.closed, 1);
  assert.equal(f.panel.downloadDialogOpen, false);
  assert.deepEqual(f.resolutions, [], 'a programmatic hide is not a user resolution');
  dialog.interact(DismissReason.PRESS_BACK);
  assert.deepEqual(f.resolutions, []);
});

let failed = 0;
for (const { name, run } of tests) {
  try {
    run();
    console.log('ok - ' + name);
  } catch (err) {
    failed++;
    console.error('not ok - ' + name + '\n' + (err && err.stack ? err.stack : err));
  }
}
if (failed > 0) {
  console.error('FAIL ' + failed + '/' + tests.length + ' download dialog Back-press checks');
  process.exit(1);
}
console.log('PASS ' + tests.length + ' download dialog Back-press checks');
