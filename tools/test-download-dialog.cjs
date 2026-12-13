const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const root = path.join(__dirname, '../entry/src/main/ets');
const source = fs.readFileSync(path.join(root, 'web/WebDownloadService.ets'), 'utf8');
// Run the real callback and dialog lifecycle code, excluding only declarative UI and imports.
const code = source.slice(source.indexOf('const TAG:'), source.indexOf('@CustomDialog')) +
  source.slice(source.indexOf('export struct DownloadConfirmDialog'), source.indexOf('  build() {'))
    .replace('export struct', 'export class').replaceAll('@State ', '') + '}\n' +
  source.slice(source.indexOf('const DOWNLOAD_PROGRESS_EVENT_ID:'));
const events = [], listeners = new Map(), api = {};
const emitter = {
  on(name, fn) { listeners.set(name, fn); },
  off(name, fn) { assert.equal(listeners.get(name), fn); listeners.delete(name); },
  emit(name, event) { events.push([name, event.data]); listeners.get(name)?.(event); }
};
class Delegate {
  onBeforeDownload(fn) { this.before = fn; }
  onDownloadUpdated(fn) { this.update = fn; }
  onDownloadFinish(fn) { this.finish = fn; }
  onDownloadFailed(fn) { this.fail = fn; }
}
vm.runInNewContext(ts.transpileModule(code, { compilerOptions: {
  module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
} }).outputText, { exports: api, webview: { WebDownloadDelegate: Delegate }, emitter,
  fileIo: { accessSync: () => true, unlink: async () => {} }, describeCatchError: String,
  CoreServices: { logger: { warn() {}, error(message, detail) { throw Error(detail); } } } });
let delegate;
const transfer = new api.WebDownloadCoordinator({ setDownloadDelegate(d) { delegate = d; } }, '/cache');
transfer.attachToController();
const item = guid => ({ getGuid: () => guid, getSuggestedFileName: () => 'github-readme-53.txt',
  getPercentComplete: () => 65, start() {}, cancel() {} });
delegate.before(item('first'));
assert.deepEqual(events[0], ['webDownloadName', 'github-readme-53.txt']);
delegate.update(item('first'));
assert.deepEqual(events.at(-1), ['webDownloadProgress', 65]);
delegate.finish(item('first'));
assert.deepEqual(events.at(-1), ['webDownloadState', 2]);
const dialog = new api.DownloadConfirmDialog();
dialog.readState = () => ({ fileName: events[0][1], completed: events.at(-1)[1] === 2,
  isDownloading: false, percent: 100, errorText: '' });
const resolutions = [];
dialog.onResolve = save => resolutions.push(save);
dialog.aboutToAppear();
assert.equal(dialog.completed, true);
assert.equal(dialog.fileName, 'github-readme-53.txt');
dialog.handleCancel(); // No injected controller, as in the emulator crash.
assert.deepEqual(resolutions, [false]);
delegate.before(item('second'));
assert.equal(dialog.completed, false);
assert.equal(dialog.isDownloading, true);
const count = events.length;
delegate.finish(item('first')); delegate.fail(item('first')); delegate.update(item(''));
assert.equal(events.length, count);
dialog.handleCancel();
assert.deepEqual(resolutions, [false, false]);
dialog.aboutToDisappear();
assert.equal(listeners.size, 0);
transfer.cancelQuietly();
delegate.finish(item('second'));
assert.equal(events.length, count);
console.log('PASS download name, GUID, early completion, cancel, replacement and stale callbacks');
