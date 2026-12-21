const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
function read(relativePath) {
  return fs.readFileSync(path.join(root, relativePath), 'utf8');
}

const index = read('pages/Index.ets');
assert.match(index, /private hubDismissPending: boolean = false;/);
assert.match(index, /if \(!this\.hubVisible && !this\.hubDismissPending\) \{ return SheetSize\.MEDIUM; \}/);
assert.match(index, /private beginHubDismiss\(\): void \{[\s\S]*?this\.hubDismissPending = true;[\s\S]*?this\.hubVisible = false;/);
assert.match(index, /onWillDismiss: \(action: DismissSheetAction\): void => \{[\s\S]*?this\.hubDismissPending = true;[\s\S]*?action\.dismiss\(\);[\s\S]*?this\.hubVisible = false;/);
assert.match(index, /onDisappear: \(\): void => \{[\s\S]*?this\.hubDismissPending = false;[\s\S]*?this\.restingHubSize = SheetSize\.MEDIUM;/);
console.log('PASS Sheet dismissal keeps detent stable until onDisappear cleanup');
