/* Verify Cycle 4 tap-latency parity in Muse: 8 vp drag-gated 120 Hz pump,
 * `.enableDrag(false)`, pinch-zoom-preserving Web config, and broadened
 * touch-action: manipulation CSS that leaves sheet transitions and
 * reply/review notification controls untouched.
 * Usage: node tools/test-tap-latency-parity.cjs [path/to/typescript.js]
 */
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
  if (name === '@kit.ArkGraphics2D') {
    return { displaySync: { create: () => { throw new Error('displaySync unused'); } } };
  }
  if (name === '@kit.ArkUI') return { UIContext: class {} };
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const frameRate = require(path.join(root, 'core/performance/FrameRateHelper.ets'));
const enhancement = require(path.join(root, 'web/WebEnhancementScripts.ets'));

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

function hostMethod(hostSource, name, visibility) {
  const start = hostSource.indexOf('  ' + visibility + name + '(');
  assert.ok(start >= 0, 'production host method exists: ' + name);
  const open = hostSource.indexOf('{', start);
  assert.ok(open > start, 'method body starts: ' + name);
  let depth = 0;
  let end = -1;
  for (let i = open; i < hostSource.length; i++) {
    const ch = hostSource[i];
    if (ch === '{') {
      depth++;
    } else if (ch === '}') {
      depth--;
      if (depth === 0) {
        end = i + 1;
        break;
      }
    }
  }
  assert.ok(end > open, 'method body ends: ' + name);
  return hostSource.slice(start, end);
}

test('frame boost drag gate requires 8 vp movement from the Down point', () => {
  const startDistance = frameRate.FRAME_BOOST_START_DISTANCE_VP;
  const started = frameRate.hasFrameBoostDragStarted;
  assert.equal(startDistance, 8);
  assert.equal(started(100, 100, 107, 107), false, 'sub-threshold jitter stays idle');
  assert.equal(started(100, 100, 108, 100), true, 'horizontal 8 vp starts the drag');
  assert.equal(started(100, 100, 100, 92), true, 'vertical 8 vp starts the drag');
  assert.equal(started(0, 0, 0, 8), true, 'edge coordinates are valid start points');
  assert.equal(started(-1, 100, 200, 100), false, 'missing Down point never arms');
  assert.equal(started(100, -1, 100, 200), false, 'missing Down point never arms');
  assert.equal(started(NaN, 100, 200, 100), false, 'non-finite start never arms');
  assert.equal(started(100, 100, Infinity, 100), false, 'non-finite sample never arms');
});

test('MuseWebHost disables ArkUI drag recognizer and keeps pinch-zoom default', () => {
  const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
  assert.match(host, /renderMode:\s*RenderMode\.ASYNC_RENDER/,
    'Web content stays on the asynchronous renderer');
  assert.equal(/\.onScroll\s*\(/.test(host), false,
    'a per-frame ArkWeb scroll callback cannot delay taps on the ArkTS bridge');
  assert.ok(host.includes('.enableDrag(false)'),
    'ArkUI built-in drag recognizer is disabled on the Web host');
  assert.equal(/\.zoomAccess\s*\(/.test(host), false,
    'Web leaves zoomAccess at the pinch-zoom-preserving SDK default');
  assert.equal(/\.bypassVsyncCondition\s*\(/.test(host), false,
    'Web keeps the API-26 bypass-vsync crash path disabled');
  assert.equal(/\.(?:PanGesture|TapGesture|LongPressGesture|PinchGesture)\s*\(/.test(host), false,
    'Web host has no competing high-level gesture recognizer on ordinary taps');
  assert.match(host, /\.onTouch\(\(event: TouchEvent\): void => \{\s*this\.onWebTouch\(event\);\s*\}\)/);
  assert.equal((host.match(/\.runJavaScriptOnDocument(?:Start|End)\(/g) || []).length, 2,
    'enhancement scripts are installed through one document-start/end registration each');
  assert.match(host,
    /\.onVisibleAreaChange\(\[0\.0\], \(isExpanding: boolean, currentRatio: number\): void => \{\s*this\.onWebSurfaceVisibilityChanged\(isExpanding, currentRatio\);\s*\}\)/);
  assert.match(host,
    /private stopFrameRateBoost\(\): void \{\s*this\.frameBooster\.stop\(\);\s*this\.lastFrameBoostArmMs = 0;\s*this\.frameBoostGestureActive = false;\s*this\.lastTouchDownXvp = -1;\s*this\.lastTouchDownYvp = -1;\s*\}/);
  assert.match(host,
    /private armFrameRateBoost\(touchKind: number\): void \{\s*if \(this\.frameBoostUnavailable \|\| this\.disposed \|\| !this\.nativeForeground \|\|\s*!this\.frameBoostSurfaceVisible\) \{/);
  assert.match(host,
    /private onNativeForegroundChanged\(\): void \{\s*if \(!this\.nativeForeground\) \{[\s\S]*?this\.stopFrameRateBoost\(\);\s*this\.cancelContinuityCapture\(\);\s*this\.clearInitialRetryTimer\(\);[\s\S]*?\} else \{\s*this\.resumeInitialRetry\(\);\s*\}\s*this\.webIme\?\.setForeground\(this\.nativeForeground\);[\s\S]*?this\.syncWebActivity\(\);\s*this\.syncNotificationForeground\(\);/);
  assert.match(host,
    /aboutToDisappear\(\): void \{[\s\S]*?this\.stopFrameRateBoost\(\);\s*this\.frameBooster\.dispose\(\);/);
});

test('onWebTouch arms the 120Hz pump only after a real drag and keeps taps gesture-free', () => {
  const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
  const touchSource = ts.transpileModule('class Harness {\n' +
    hostMethod(host, 'onWebTouch', 'private ') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const TouchHarness = new Function('TOUCH_KIND_DOWN', 'TOUCH_KIND_UP', 'TOUCH_KIND_MOVE',
    'isFrameBoostReleaseTouch', 'hasFrameBoostDragStarted',
    touchSource + '\nreturn Harness;')(
    frameRate.TOUCH_KIND_DOWN, frameRate.TOUCH_KIND_UP, frameRate.TOUCH_KIND_MOVE,
    frameRate.isFrameBoostReleaseTouch, frameRate.hasFrameBoostDragStarted);
  const page = new TouchHarness();
  page.frameBoostGestureActive = false;
  page.lastTouchDownXvp = -1;
  page.lastTouchDownYvp = -1;
  page.boostKinds = [];
  page.armFrameRateBoost = kind => page.boostKinds.push(kind);
  const touch = (type, x, y) => page.onWebTouch({ type, touches: [{ x, y }] });

  touch(0, 100, 100);
  touch(2, 102, 102);
  touch(1, 102, 102);
  assert.deepEqual(page.boostKinds, [], 'a light tap and jitter never start a boost');
  touch(0, 100, 100);
  touch(2, 107, 100);
  assert.deepEqual(page.boostKinds, [], 'movement below 8 vp stays idle');
  touch(2, 108, 100);
  assert.deepEqual(page.boostKinds, [frameRate.TOUCH_KIND_MOVE],
    'the first real drag arms the display-rate window');
  touch(2, 110, 110);
  touch(3, 110, 110);
  assert.deepEqual(page.boostKinds, [2, 2, 3],
    'an active drag stays boosted through cancel');
  touch(3, 110, 110);
  assert.deepEqual(page.boostKinds, [2, 2, 3], 'an idle cancel does not wake the pump');
  page.onWebTouch({ type: frameRate.TOUCH_KIND_MOVE, touches: [] });
  assert.deepEqual(page.boostKinds, [2, 2, 3], 'empty move samples are ignored');

  const stopSource = ts.transpileModule('class Harness {\n' +
    hostMethod(host, 'stopFrameRateBoost', 'private ') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const StopHarness = new Function(stopSource + '\nreturn Harness;')();
  const stopPage = new StopHarness();
  let stopCalls = 0;
  stopPage.frameBooster = { stop() { stopCalls++; } };
  stopPage.lastFrameBoostArmMs = 123;
  stopPage.frameBoostGestureActive = true;
  stopPage.lastTouchDownXvp = 10;
  stopPage.lastTouchDownYvp = 20;
  stopPage.stopFrameRateBoost();
  assert.equal(stopCalls, 1);
  assert.equal(stopPage.lastFrameBoostArmMs, 0);
  assert.equal(stopPage.frameBoostGestureActive, false);
  assert.deepEqual([stopPage.lastTouchDownXvp, stopPage.lastTouchDownYvp], [-1, -1]);
});

test('armFrameRateBoost respects foreground, surface visibility, disposal and coalescing', () => {
  const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
  const armSource = ts.transpileModule('class Harness {\n' +
    hostMethod(host, 'armFrameRateBoost', 'private ') + '\n}', {
    compilerOptions: { target: ts.ScriptTarget.ES2021 }
  }).outputText;
  const ArmHarness = new Function('FRAME_BOOST_FLING_MS', 'FRAME_BOOST_IDLE_MS',
    'isFrameBoostReleaseTouch', 'shouldRearmFrameBoost',
    armSource + '\nreturn Harness;')(
    frameRate.FRAME_BOOST_FLING_MS, 600,
    frameRate.isFrameBoostReleaseTouch, frameRate.shouldRearmFrameBoost);

  function makePage() {
    const page = new ArmHarness();
    page.frameBoostUnavailable = false;
    page.disposed = false;
    page.nativeForeground = true;
    page.frameBoostSurfaceVisible = true;
    page.lastFrameBoostArmMs = 0;
    page.budgets = [];
    page.running = true;
    page.frameBooster = {
      boostFor(ms) { page.budgets.push(ms); },
      isRunning() { return page.running; }
    };
    return page;
  }

  const page = makePage();
  page.nativeForeground = false;
  page.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.deepEqual(page.budgets, [], 'backgrounded app never arms');
  page.nativeForeground = true;
  page.frameBoostSurfaceVisible = false;
  page.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.deepEqual(page.budgets, [], 'hidden surface never arms');
  page.frameBoostSurfaceVisible = true;
  page.disposed = true;
  page.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.deepEqual(page.budgets, [], 'disposed host never arms');
  page.disposed = false;

  page.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.deepEqual(page.budgets, [600], 'drag uses the idle window');
  assert.ok(page.lastFrameBoostArmMs > 0);
  page.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.deepEqual(page.budgets, [600], 'move samples inside 250 ms coalesce');
  page.armFrameRateBoost(frameRate.TOUCH_KIND_UP);
  assert.deepEqual(page.budgets, [600, frameRate.FRAME_BOOST_FLING_MS],
    'release extends the inertial fling budget');

  const dead = makePage();
  dead.running = false;
  dead.armFrameRateBoost(frameRate.TOUCH_KIND_MOVE);
  assert.equal(dead.frameBoostUnavailable, true,
    'unavailable displaySync is marked permanently unavailable');
});

test('touch-action manipulation covers controls without disabling pinch-zoom or sheet motion', () => {
  const css = enhancement.TOUCH_RESPONSE_CSS;
  assert.equal(typeof css, 'string');
  for (const selector of [
    'a', 'button', '[role="button"]', '[role="menuitem"]', '[role="menuitemradio"]',
    '[role="menuitemcheckbox"]', '[role="option"]', '[role="tab"]', '[role="switch"]',
    '[role="checkbox"]', '[role="radio"]', '[role="combobox"]', '[aria-haspopup]',
    '[data-radix-collection-item]', '[tabindex]', 'input', 'textarea', 'select',
    'summary', 'label', '[contenteditable="true"]'
  ]) {
    assert.ok(css.includes(selector), 'touch CSS covers ' + selector);
  }
  assert.match(css, /touch-action:manipulation/);
  for (const hover of [
    '[role="tab"]:hover', '[role="switch"]:hover', '[role="checkbox"]:hover',
    '[role="radio"]:hover', '[role="combobox"]:hover', 'input:hover',
    'textarea:hover', 'label:hover', '[contenteditable="true"]:hover'
  ]) {
    assert.ok(css.includes(hover), 'hover neutralizer covers ' + hover);
  }
  assert.equal(/(?:^|,)img(?:[,\[]|\s*\{)/.test(css), false,
    'image pinch-zoom is not disabled by the control CSS');
  assert.equal(/(?:^|,)video(?:[,\[]|\s*\{)/.test(css), false,
    'video pinch-zoom is not disabled by the control CSS');
  assert.equal(/(?:^|,)\*(?:[,\[]|\s*\{)/.test(css), false,
    'no universal touch-action rule overrides page gesture surfaces');
  assert.equal(css.includes('[tabindex]:hover'), false,
    'focusable sheet containers keep their sheet-motion transition duration');

  const js = enhancement.HOVER_FIX_JS;
  new vm.Script(js, { filename: 'HOVER_FIX_JS' });
  assert.equal(/pointer-events/.test(js), false,
    'no pointer-events suppression on the click chain');
  assert.equal(/addEventListener\(['"](?:touch|pointer)/.test(js), false,
    'no touch/pointer listener intercepts taps or reply/review controls');
  assert.equal(/preventDefault|stopPropagation/.test(js), false,
    'CSS injection never cancels or retargets page events');

  let injected = null;
  const head = { appendChild(node) { injected = node; } };
  const document = {
    head,
    documentElement: head,
    getElementById: () => null,
    createElement: () => ({ id: '', textContent: '' }),
    addEventListener() {}
  };
  vm.runInNewContext(js, { document });
  assert.ok(injected !== null, 'HOVER_FIX_JS injects a style element');
  assert.equal(injected.id, 'muse-tap-css');
  const text = injected.textContent;
  assert.ok(text.includes('touch-action:manipulation'));
  assert.ok(text.includes('[contenteditable="true"]'),
    'reply editors receive the instant-tap fast path');
  assert.ok(text.includes('[data-slot="sheet-content"]'),
    'sheet motion rules remain injected alongside touch rules');
  assert.ok(text.includes(
    '.w-full.transition-transform.duration-300{transition-duration:1ms!important;transition-delay:0ms!important}'),
    'settings pane transition shortening is preserved');
});

console.log('Tap latency parity: ' + passed + ' tests passed.');
