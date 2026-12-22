/* Verify Muse ArkWeb touch windows boost immediately and retain native scrolling. */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));
require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkUI') return { UIContext: class {} };
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
const enhancement = require(path.join(root, 'web/WebEnhancementScripts.ets'));
let passed = 0;
function test(name, body) { body(); passed++; console.log('PASS ' + name); }
function hostMethod(source, name) {
  const start = source.indexOf('  private ' + name + '(');
  assert.ok(start >= 0, 'production host method exists: ' + name);
  const open = source.indexOf('{', start);
  let depth = 0;
  for (let index = open; index < source.length; index++) {
    if (source[index] === '{') depth++;
    if (source[index] === '}' && --depth === 0) return source.slice(start, index + 1);
  }
  throw new Error('method body not found: ' + name);
}

test('MuseWebHost uses synchronous ArkWeb composition and keeps touch boosts off the scroll IPC path', () => {
  assert.match(host, /renderMode:\s*RenderMode\.SYNC_RENDER/);
  assert.doesNotMatch(host, /renderMode:\s*RenderMode\.ASYNC_RENDER/);
  assert.match(host, /private frameBooster:\s*DisplaySync120HzBooster\s*=\s*new DisplaySync120HzBooster\(\)/);
  assert.match(host, /this\.frameBooster\.dispose\(\)/);
  assert.match(host, /this\.frameBooster\.stop\(\)/);
  assert.equal(/\.onScroll\s*\(/.test(host), false);
  assert.ok(host.includes('.enableDrag(false)'));
  assert.equal(/\.zoomAccess\s*\(/.test(host), false);
  assert.equal(/\.bypassVsyncCondition\s*\(/.test(host), false);
  assert.equal(/\.(?:PanGesture|TapGesture|LongPressGesture|PinchGesture)\s*\(/.test(host), false);
  assert.match(host, /\.onTouch\(\(event: TouchEvent\): void => \{\s*this\.onWebTouch\(event\);\s*\}\)/);
  assert.equal((host.match(/\.runJavaScriptOnDocument(?:Start|End)\(/g) || []).length, 2);
});

test('onWebTouch arms Down, coalesces Move, and extends Up / Cancel to the fling tail', () => {
  const source = ts.transpileModule('class Harness {\n' + hostMethod(host, 'onWebTouch') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const Harness = new Function('TOUCH_KIND_DOWN', 'TOUCH_KIND_UP', 'TOUCH_KIND_MOVE',
    'TOUCH_KIND_CANCEL', 'FRAME_BOOST_IDLE_MS', 'FRAME_BOOST_FLING_MS',
    'FRAME_BOOST_REARM_COALESCE_MS', source + '\nreturn Harness;')(
    0, 1, 2, 3, 600, 1600, 250);
  const page = new Harness();
  const requests = [];
  page.frameBooster = {
    coalescedBoostFor(duration, gap) { requests.push([duration, gap]); }
  };
  page.disposed = false;
  page.lastUserGestureMs = 0;
  page.onWebTouch({ type: 0, touches: [] });
  assert.ok(page.lastUserGestureMs > 0, 'Down records a native gesture timestamp');
  assert.deepEqual(requests, [[600, 0]], 'Down requests an immediate short burst');
  page.onWebTouch({ type: 2, touches: [{ x: 10, y: 10 }] });
  assert.deepEqual(requests[1], [600, 250], 'Move extends through the 250 ms coalescing window');
  const down = page.lastUserGestureMs;
  page.onWebTouch({ type: 1, touches: [] });
  assert.ok(page.lastUserGestureMs >= down, 'Up may refresh authorization');
  assert.deepEqual(requests[2], [1600, 0], 'Up extends through the fling tail');
  page.onWebTouch({ type: 3, touches: [] });
  assert.deepEqual(requests[3], [1600, 0], 'Cancel also extends through the fling tail');
});

test('touch-action manipulation remains limited to controls and preserves page gestures', () => {
  const css = enhancement.TOUCH_RESPONSE_CSS;
  assert.equal(typeof css, 'string');
  for (const selector of [
    'a', 'button', '[role="button"]', '[role="menuitem"]', '[role="menuitemradio"]',
    '[role="menuitemcheckbox"]', '[role="option"]', '[role="tab"]', '[role="switch"]',
    '[role="checkbox"]', '[role="radio"]', '[role="combobox"]', '[aria-haspopup]',
    '[data-radix-collection-item]', '[tabindex]', 'input', 'textarea', 'select',
    'summary', 'label', '[contenteditable="true"]'
  ]) assert.ok(css.includes(selector), 'touch CSS covers ' + selector);
  assert.match(css, /touch-action:manipulation/);
  assert.equal(/(?:^|,)img(?:[,\[]|\s*\{)/.test(css), false);
  assert.equal(/(?:^|,)video(?:[,\[]|\s*\{)/.test(css), false);
  const js = enhancement.HOVER_FIX_JS;
  new vm.Script(js, { filename: 'HOVER_FIX_JS' });
  assert.doesNotMatch(js, /preventDefault|stopPropagation/);
});

console.log('Tap latency parity: ' + passed + ' tests passed.');
