'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.env.ARKWEB_TYPESCRIPT || 'D:/DevEco Studio/tools/ohpm/node_modules/typescript');

const pillPath = path.join(__dirname, '../entry/src/main/ets/ui/shell/EdgeControlPill.ets');
const source = fs.readFileSync(pillPath, 'utf8').replace(/\r/g, '');

assert.doesNotMatch(source, /\.onClick\(/, 'capsule tap must not compete with PanGesture through onClick');
assert.match(source, /\.gesture\(\s*GestureGroup\(\s*GestureMode\.Exclusive,/,
  'tap and drag must use an explicit exclusive gesture group');
assert.match(source, /GestureMode\.Exclusive,[\s\S]*?TapGesture\(\{ count: 1 \}\)/,
  'the exclusive group must recognize a single tap');
assert.match(source, /TapGesture\(\{ count: 1 \}\)[\s\S]*?\.onAction\(\(\) => \{\s*this\.handleTap\(\);/,
  'the tap callback must call the existing synchronous tap handler');
assert.match(source, /TapGesture\(\{ count: 1 \}\)[\s\S]*?PanGesture\(\{ direction: PanDirection\.All, distance: PILL_PAN_DISTANCE_VP \}\)/,
  'PanGesture must remain after TapGesture in the exclusive group');
assert.match(source, /private dragWidthVp: number = PILL_WIDTH_VP;/);
assert.match(source, /this\.dragWidthVp = this\.capsuleWidthVp\(\);/);
assert.match(source, /this\.screenWidthVp - this\.dragWidthVp/);

function method(name) {
  const start = source.indexOf('  private ' + name + '(');
  assert.ok(start >= 0, 'production method exists: ' + name);
  const open = source.indexOf('{', start);
  let depth = 0;
  for (let index = open; index < source.length; index++) {
    if (source[index] === '{') depth++;
    if (source[index] === '}' && --depth === 0) return source.slice(start, index + 1);
  }
  throw new Error('method body not found: ' + name);
}

const tapStart = source.indexOf('TapGesture({ count: 1 })');
const panStart = source.indexOf('PanGesture({ direction: PanDirection.All', tapStart);
assert.ok(tapStart >= 0 && panStart > tapStart);
const tapExpression = source.slice(tapStart, panStart).replace(/,\s*$/, '');
const constants = [...source.matchAll(/^(?:export )?const (?:AUTO_COLLAPSE_MS|PILL_ANIM_MS): [^=]+ = [^;]+;/gm)]
  .map(match => match[0].replace('export ', '')).join('\n');
const body = `${constants}\nclass Pill { ${method('handleTap')} bind() { return ${tapExpression}; } }\nreturn Pill;`;
const compiled = ts.transpileModule(body, {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
}).outputText;

let tapAction;
const tapGesture = {
  onAction(action) {
    tapAction = action;
    return this;
  }
};
const curves = { responsiveSpringMotion() { return {}; } };
const Pill = Function('TapGesture', 'curves', 'FRAME_RATE_120HZ', compiled)(
  () => tapGesture, curves, {}
);
const pill = new Pill();
let collapseTimer;
let hubOpens = 0;
Object.assign(pill, {
  disposed: false,
  lifecycleEpoch: 1,
  expanded: false,
  autoCollapseTimer: -1,
  onOpenHub: () => { hubOpens++; },
  scheduleAutoCollapse: () => { collapseTimer = true; },
  clearAutoCollapse: () => { collapseTimer = false; },
  getUIContext: () => ({ animateTo: (_options, action) => { action(); } })
});

pill.bind();
assert.equal(typeof tapAction, 'function', 'TapGesture must register an action synchronously');
tapAction();
assert.equal(pill.expanded, true, 'first tap expands immediately after the gesture action');
assert.equal(collapseTimer, true, 'first tap arms auto-collapse without waiting for animation completion');

pill.expanded = true;
tapAction();
assert.equal(hubOpens, 1, 'second tap opens the hub immediately');
assert.equal(pill.expanded, false, 'second tap collapses in the same tap action');

console.log('PASS capsule tap/pan exclusive gesture group and immediate tap actions');
