/* Focused Cycle 12 regression guards: picker return, renderer ANR and IME. */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');

const chooser = read('web/WebFileChooser.ets');
const host = read('web/MuseWebHost.ets');
const lifecycle = read('web/WebLifecycle.ets');
const index = read('pages/Index.ets');
const pill = read('ui/shell/EdgeControlPill.ets');
const enhancement = read('web/WebEnhancementScripts.ets');

assert.match(chooser, /export function isFilePickerActive\(\): boolean/);
assert.match(chooser, /beginFilePicker\(\);/);
assert.match(chooser, /result\.resultCode === 0[\s\S]*?deliverFileList/);
assert.match(chooser, /else \{[\s\S]*?abortFileSelection\(event\);/);
assert.match(chooser, /event\.result\.handleFileList\(\[\]\)/);
assert.match(host, /isFilePickerActive\(\)/);
assert.match(host, /this\.controller\.onActive\(\)/);
assert.doesNotMatch(host, /\.bypassVsyncCondition\s*\(/);
console.log('PASS picker cancel aborts and return re-activates the warm compositor');

assert.match(lifecycle, /ANR_GRACE_PERIOD_MS: number = 15000/);
assert.match(host, /if \(!this\.nativeForeground \|\| isFilePickerActive\(\)\)/);
assert.match(host, /this\.anrPolicy\.onResponding\(\);[\s\S]*?return;/);
assert.match(host, /deferredRenderRecovery = true/);
console.log('PASS transient ANR recovery is delayed while hidden or picking');

assert.doesNotMatch(index, /StorageProp\(IME_HEIGHT_VP\)/);
assert.match(pill, /StorageProp\(IME_HEIGHT_VP\).*onImeHeightChanged/);
assert.match(pill, /imeFrameBooster\.boostFor\(420\)/);
assert.match(enhancement, /heavyPaused/);
assert.match(enhancement, /focusin/);
assert.match(enhancement, /visualViewport\.addEventListener\("resize"/);
console.log('PASS IME boost is scoped to the pill and enhancement work pauses on composer transitions');

