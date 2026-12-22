'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const repo = path.resolve(__dirname, '..');
const sheet = fs.readFileSync(path.join(repo, 'entry/src/main/ets/web/WebOAuthSheet.ets'), 'utf8');
const index = fs.readFileSync(path.join(repo, 'entry/src/main/ets/pages/Index.ets'), 'utf8');

const popupStart = sheet.indexOf('.onWindowNew((event: OnWindowNewEvent) => {');
const popupEnd = sheet.indexOf('.onWindowExit(', popupStart);
assert.notEqual(popupStart, -1, 'second-level popup callback exists');
assert.notEqual(popupEnd, -1, 'popup exit callback follows the popup handler');
const popupCallback = sheet.slice(popupStart, popupEnd);
assert.match(popupCallback, /try\s*\{\s*event\.handler\.setWebController\(null\);\s*\}\s*catch \(err\) \{\s*appLogger\.warn\(TAG, 'popup handler release failed: ' \+ describeCatchError\(err\)\);\s*\}/);
assert.doesNotMatch(popupCallback, /new webview\.WebviewController/);

assert.match(index, /if \(this\.webSheetOpen\) \{\s*this\.sendNav\(WebNavCommand\.BACK_WEB_SHEET\);\s*return true;\s*\}/);
assert.match(sheet, /aboutToDisappear\(\): void \{\s*this\.disposed = true;[\s\S]*?this\.frameBooster\.dispose\(\);[\s\S]*?if \(this\.attached\) \{\s*try \{\s*this\.popupController\.stop\(\);/);
assert.match(sheet, /\.onWindowExit\(\(\) => \{[\s\S]*?this\.onRequestClose\(\);/);

console.log('PASS Muse OAuth popup handler cleanup, Back routing, and teardown guards');
