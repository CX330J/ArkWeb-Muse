'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const read = file => fs.readFileSync(path.join(__dirname, '../entry/src/main/ets', file + '.ets'), 'utf8');
const entry = read('entryability/EntryAbility');
const host = read('web/MuseWebHost');
const index = read('pages/Index');

// A later override would reintroduce double avoidance or leave the composer covered.
assert.match(entry, /^\s*this\.applyKeyboardAvoidMode\(windowClass\);/m);
assert.deepEqual([...entry.matchAll(/\.setKeyboardAvoidMode\s*\(([^)]+)\)/g)].map(m => m[1].trim()),
  ['APP_KEYBOARD_AVOID_MODE']);
assert.match(host, /^export const WEB_KEYBOARD_AVOID_MODE:\s*WebKeyboardAvoidMode\s*=\s*WebKeyboardAvoidMode\.RESIZE_CONTENT;/m);
assert.deepEqual([...host.matchAll(/\.keyboardAvoidMode\s*\(([^)]+)\)/g)].map(m => m[1].trim()),
  ['WEB_KEYBOARD_AVOID_MODE']);
assert.doesNotMatch(host, /\.bypassVsyncCondition\s*\(/);
assert.match(host, /\.onInterceptKeyboardAttach\([^\n]*this\.interceptNotificationKeyboard\(\)/);
for (const source of [index, read('app/ShellPanels')]) {
  assert.doesNotMatch(source, /keyboardAvoidMode\s*:\s*SheetKeyboardAvoidMode\.NONE/);
}

// Run the real ability listeners with a 2 px/vp window and a recording AppStorage.
const modes = [];
const heights = [];
const listeners = new Map();
const ui = { setKeyboardAvoidMode: mode => modes.push(mode), px2vp: px => px / 2 };
const win = {
  getUIContext: () => ui,
  on: (event, callback) => listeners.set(event, callback),
  off(event, callback) {
    assert.equal(listeners.get(event), callback);
    listeners.delete(event);
  }
};
const modules = {
  '@kit.AbilityKit': { UIAbility: class {} },
  '@kit.ArkUI': { KeyboardAvoidMode: { NONE: 4, RESIZE: 1 }, window: { AvoidAreaType: { TYPE_KEYBOARD: 1 } } },
  '../core/constants/StorageKeys': { IME_HEIGHT_VP: 'imeVp' },
  '../core/logging/SafeLogger': { appLogger: { info() {}, errorObject(tag, message, err) { throw err; } } }
};
const abilityModule = {};
const { outputText } = ts.transpileModule(entry, {
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
});
vm.runInNewContext(outputText, {
  exports: abilityModule, require: name => modules[name] || {},
  AppStorage: { setOrCreate: (key, value) => heights.push([key, value]) }
});
const ability = new abilityModule.default();
ability.mainWindow = win;
ability.subscribeWindowListeners(win);
ability.applyKeyboardAvoidMode(win);
assert.deepEqual(modes, [modules['@kit.ArkUI'].KeyboardAvoidMode.NONE]);
listeners.get('keyboardHeightChange')(600);
for (const height of [600, 720]) {
  listeners.get('avoidAreaChange')({ type: 1, area: { bottomRect: { height } } });
}
listeners.get('keyboardHeightChange')(0);
assert.deepEqual(heights, [['imeVp', 300], ['imeVp', 360], ['imeVp', 0]]);
ability.detachWindowListeners();
assert.equal(listeners.size, 0);
assert.match(read('ui/shell/EdgeControlPill'), /@StorageProp\(IME_HEIGHT_VP\)\s*@Watch\('onImeHeightChanged'\)/);
assert.doesNotMatch(index, /@Storage(?:Prop|Link)\(IME_HEIGHT_VP\)/);
console.log('PASS fixed ArkUI root, ArkWeb viewport resizing, sheet avoidance and independent pill IME updates');
