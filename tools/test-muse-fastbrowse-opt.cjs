'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const repositoryRoot = path.resolve(__dirname, '..');
const hostPath = path.join(repositoryRoot, 'entry/src/main/ets/web/MuseWebHost.ets');
const host = fs.readFileSync(hostPath, 'utf8');
const sdkRoot = process.env.DEVECO_SDK_HOME ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio', 'sdk');
const webDeclarations = fs.readFileSync(path.join(sdkRoot,
  'default/openharmony/ets/component/web.d.ts'), 'utf8');

const buildStart = host.indexOf('  build() {');
const webStart = host.indexOf('        Web({', buildStart);
const webEnd = host.indexOf('// A retained document stays in place', webStart);
assert.ok(buildStart >= 0 && webStart > buildStart && webEnd > webStart,
  'primary Web component block is present');
const web = host.slice(webStart, webEnd);

const gestureModeStart = webDeclarations.indexOf('declare enum GestureFocusMode {');
const gestureModeEnd = webDeclarations.indexOf('\n}', gestureModeStart);
assert.ok(gestureModeStart >= 0 && gestureModeEnd > gestureModeStart,
  'installed SDK declares GestureFocusMode');
const gestureMode = webDeclarations.slice(gestureModeStart, gestureModeEnd);

assert.match(webDeclarations,
  /optimizeParserBudget\(optimizeParserBudget:\s*boolean\):\s*WebAttribute;/);
assert.match(webDeclarations,
  /gestureFocusMode\(mode:\s*GestureFocusMode\):\s*WebAttribute;/);
assert.match(gestureMode, /DEFAULT\s*=\s*0/);
assert.match(gestureMode, /GESTURE_TAP_AND_LONG_PRESS\s*=\s*1/);
assert.match(web, /\.optimizeParserBudget\(true\)/);
assert.equal((web.match(/\.optimizeParserBudget\(true\)/g) || []).length, 1,
  'parser-budget optimization is enabled once on the primary Web component');
assert.match(web, /\.gestureFocusMode\(GestureFocusMode\.DEFAULT\)/);
assert.doesNotMatch(web,
  /\.gestureFocusMode\(GestureFocusMode\.GESTURE_TAP_AND_LONG_PRESS\)/);
assert.doesNotMatch(web, /\.(?:gesture|priorityGesture|parallelGesture)\s*\(/);
assert.doesNotMatch(web, /(?:TapGesture|LongPressGesture|GestureGroup)\s*\(/);
assert.match(web,
  /\.onContextMenuShow\(\(event: OnContextMenuShowEvent\) => \{[\s\S]*?this\.onContextMenuShowCallback\(event\)/);
assert.match(web,
  /\.onTouch\(\(event: TouchEvent\): void => \{\s*this\.onWebTouch\(event\);\s*\}\)/);
assert.match(web, /\.enableDrag\(false\)/);
assert.doesNotMatch(web, /\.zoomAccess\(\s*false\s*\)/);
assert.match(web, /\.fileAccess\(false\)/);
assert.match(web, /\.mixedMode\(MixedMode\.None\)/);
assert.match(web, /renderMode:\s*RenderMode\.SYNC_RENDER/);

console.log('PASS Muse fast-browse parser, focus, gesture, and Web security invariants');
