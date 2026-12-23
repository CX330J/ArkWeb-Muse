'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = name => fs.readFileSync(path.join(root, name + '.ets'), 'utf8');
function compile(relative, imports) {
  const module = { exports: {} };
  const output = ts.transpileModule(read(relative), { compilerOptions: {
    target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
  } }).outputText;
  new Function('require', 'module', 'exports', output)(name => imports[name] || {}, module, module.exports);
  return module.exports;
}
const scripts = compile('web/WebEnhancementScripts', {
  '../core/notifications/NotificationModels': {
    SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
  },
  './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
  './WebNotificationReceivers': {},
  './WebNotificationContent': {}
});
const host = read('web/MuseWebHost');

function env(innerHeight, visualHeight, top) {
  const listeners = new Map();
  const values = new Map([['visibility', '']]);
  const priorities = new Map();
  const nav = {
    nodeType: 1, isConnected: true, top, width: 390,
    style: {
      getPropertyValue: key => values.get(key) || '',
      getPropertyPriority: key => priorities.get(key) || '',
      setProperty: (key, value, priority) => {
        values.set(key, value);
        if (priority) priorities.set(key, priority);
      },
      removeProperty: key => { values.delete(key); priorities.delete(key); }
    },
    matches: selector => selector.split(',').map(part => part.trim()).includes('nav'),
    contains: () => false, closest: () => null, getAttribute: () => null,
    getBoundingClientRect: () => ({ top: nav.top, width: nav.width }),
    querySelectorAll: () => []
  };
  const document = {
    documentElement: {}, activeElement: null,
    addEventListener: (type, callback) => listeners.set('document:' + type, callback),
    querySelectorAll: selector => selector.indexOf('nav,') === 0 ? [nav] : []
  };
  const visualViewport = {
    get height() { return visualHeight; },
    addEventListener: (type, callback) => listeners.set('vv:' + type, callback)
  };
  const window = {
    get innerWidth() { return 390; },
    get innerHeight() { return innerHeight; },
    visualViewport,
    addEventListener: (type, callback) => listeners.set('window:' + type, callback),
    getComputedStyle: () => ({ position: 'static' })
  };
  const context = {
    window, document,
    MutationObserver: class { observe() {} disconnect() {} },
    setTimeout(callback) { callback(); return 1; }, clearTimeout() {}
  };
  const editor = { closest: selector => selector.includes('textarea') ? editor : null, contains: () => false };
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, context);
  return { nav, document, window, listeners, editor };
}

// The exact Node-VM-reproduced regression: innerHeight 814, lifted nav top 435,
// visualViewport.height 455. The old r.top > innerHeight * 0.55 (447.7) failed
// and restored the nav over the keyboard.
{
  const e = env(814, 455, 435);
  e.document.activeElement = e.editor;
  e.listeners.get('document:focusin')({ target: e.editor });
  assert.equal(e.nav.style.getPropertyValue('visibility'), 'hidden',
    'lifted nav is hidden against visualViewport.height');
  e.nav.top = 390;
  e.listeners.get('window:resize')();
  assert.equal(e.nav.style.getPropertyValue('visibility'), 'hidden',
    'locked nav stays hidden when its rect moves while IME is active');
  e.window.__museSetImeActive(false);
  assert.equal(e.nav.style.getPropertyValue('visibility'), '', 'IME close restores the original style');
}

assert.match(host, /private isImeGuardMusePage\(\): boolean \{[\s\S]*?this\.navigation\.requestedUrl\(\)[\s\S]*?this\.lastRealUrl[\s\S]*?this\.initialUrl/,
  'retained Muse pages fall back to verified navigation/last/initial URLs');
assert.match(host, /private onWebImeHeightChanged\(\): void \{[\s\S]*?isImeGuardMusePage\(\)/,
  'IME guard activation no longer depends on isTrustedBridgePage() alone');
assert.match(host, /export const WEB_KEYBOARD_AVOID_MODE:\s*WebKeyboardAvoidMode\s*=\s*WebKeyboardAvoidMode\.RESIZE_VISUAL;/,
  'ArkWeb viewport resizing stays intact');
assert.match(host, /KeyboardAvoidMode\.NONE/, 'the ArkUI root keeps NONE avoidance');
assert.ok(scripts.ICON_BOOST_JS.includes('window.__museImeStateHook=applyImeState'),
  'icon boost registers the IME state hook');
assert.ok(scripts.ICON_BOOST_JS.includes('if(imeActive){if(ov){hideOverlay();}return;}'),
  'icon boost revokes a mounted overlay while IME is active');
assert.doesNotMatch(scripts.IME_BOTTOM_NAV_GUARD_JS, /scrollIntoView|scrollTo\(|scrollBy\(/,
  'the guard never scrolls the page');
console.log('PASS wave7 A3 IME: lifted-nav lock, retained-Muse origin gate and icon overlay suppression');
