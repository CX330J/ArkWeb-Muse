'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');

const index = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/pages/Index.ets'), 'utf8');
const start = index.indexOf('.bindSheet($$this.hubVisible');
const end = index.indexOf('.bindSheet($$this.fpVisible', start);
assert.ok(start >= 0 && end > start, 'Control Hub bindSheet options exist');
const options = index.slice(start, end);
const dismissMatch = options.match(/onWillDismiss: ([\s\S]*?)\n\s*},/);
const springMatch = options.match(/onWillSpringBackWhenDismiss: ([^\n]+),/);
assert.ok(dismissMatch && springMatch, 'dismiss callbacks are explicit');
assert.match(options, /detents:\s*\[SheetSize\.MEDIUM, SheetSize\.LARGE\]/);
assert.match(options, /detentSelection:\s*this\.hubSheetSize\(\)/);
assert.match(options, /scrollSizeMode:\s*ScrollSizeMode\.CONTINUOUS/);
assert.doesNotMatch(dismissMatch[1], /this\.(?:hubVisible|hubDismissPending|restingHubSize)\s*=|setHubVisible|animateTo/);

const callbackCode = ts.transpileModule('module.exports = { dismiss: ' + dismissMatch[1] +
  '\n}, springBack: ' + springMatch[1] + ' };', {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
let nestedSettings = false;
const callbackModule = { exports: {} };
const callbackContext = {
  module: callbackModule,
  DismissReason: { PRESS_BACK: 0 },
  hubVisible: true,
  hubDismissPending: false,
  restingHubSize: 'medium',
  dismissCapsuleSettings: () => {
    if (!nestedSettings) { return false; }
    nestedSettings = false;
    return true;
  }
};
vm.runInNewContext(callbackCode, callbackContext);
const handlers = callbackModule.exports;
let dismissed = 0;
let springBack = 0;
const swipe = { reason: 1, dismiss: () => { dismissed++; }, springBack: () => { springBack++; } };
const stateBefore = [callbackContext.hubVisible, callbackContext.hubDismissPending, callbackContext.restingHubSize];
handlers.springBack(swipe);
handlers.dismiss(swipe);
assert.equal(dismissed, 1, 'swipe dismisses directly');
assert.equal(springBack, 0, 'swipe does not restart the sheet spring');
assert.deepEqual([callbackContext.hubVisible, callbackContext.hubDismissPending, callbackContext.restingHubSize], stateBefore,
  'dismiss callback does not pre-mutate sheet state');
nestedSettings = true;
handlers.dismiss({ ...swipe, reason: 0 });
assert.equal(dismissed, 1, 'Back closes nested capsule settings first');
handlers.dismiss({ ...swipe, reason: 0 });
assert.equal(dismissed, 2, 'Back dismisses the hub after nested settings close');

const sizeStart = index.indexOf('  private hubSheetSize()');
const sizeEnd = index.indexOf('  private rememberHubSize(', sizeStart);
assert.ok(sizeStart >= 0 && sizeEnd > sizeStart, 'hubSheetSize helper exists');
const sizeCode = ts.transpileModule('module.exports = class SheetHarness {\n' + index.slice(sizeStart, sizeEnd) + '\n};', {
  reportDiagnostics: true,
  compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
});
assert.deepEqual(sizeCode.diagnostics, []);
const sizeModule = { exports: {} };
vm.runInNewContext(sizeCode.outputText, { module: sizeModule, SheetSize: { MEDIUM: 0, LARGE: 1 } });
const sheet = new sizeModule.exports();
for (const hubVisible of [false, true]) {
  for (const hubDismissPending of [false, true]) {
    for (const hubKeyboardHeight of [0, 360]) {
      for (const fpVisible of [false, true]) {
        for (const subVisible of [false, true]) {
          Object.assign(sheet, { hubVisible, hubDismissPending, hubKeyboardHeight, fpVisible, subVisible });
          const expected = hubVisible && !hubDismissPending && hubKeyboardHeight > 0 && !fpVisible && !subVisible
            ? 1 : undefined;
          assert.equal(sheet.hubSheetSize(), expected);
        }
      }
    }
  }
}
console.log('PASS half-sheet swipe dismisses without pre-dismiss detent mutation or spring-back');
