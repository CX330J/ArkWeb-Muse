'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] ||
  'D:/DevEco Studio/tools/ohpm/node_modules/typescript/lib/typescript.js');
const root = path.resolve(__dirname, '../entry/src/main/ets');
const imports = {
  '../core/notifications/NotificationModels': {
    SESSION_COOLDOWN_MS: 1000, TAG_COOLDOWN_MS: 1000, TITLE_STARTUP_GRACE_MS: 1000
  },
  './WebLifecycle': {},
  './WebNotificationKeyboard': { NOTIFICATION_KEYBOARD_INTENT_JS: '' },
  './WebNotificationReceivers': {},
  './WebNotificationContent': {}
};
function compile(relative) {
  const source = fs.readFileSync(path.join(root, relative), 'utf8');
  const module = { exports: {} };
  const output = ts.transpileModule(source, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  new Function('require', 'module', 'exports', output)(name => imports[name] || {}, module, module.exports);
  return module.exports;
}

const scripts = compile('web/WebEnhancementScripts.ets');
const host = fs.readFileSync(path.join(root, 'web/MuseWebHost.ets'), 'utf8');
const recovery = compile('web/WebImeRecovery.ets');
const listeners = new Map();
const timers = [];
const navs = [];
let observerCallback;
let scrollEvents = 0;
function makeNav(top = 760, role = 'nav') {
  const values = new Map([['visibility', '']]);
  const nav = {
    style: {
      getPropertyValue: key => values.get(key) || '',
      getPropertyPriority: () => '',
      setProperty: (key, value) => values.set(key, value),
      removeProperty: key => values.delete(key)
    },
    matches: selector => selector.split(',').includes(role),
    contains: el => el === nav.containsElement,
    closest: () => null,
    getBoundingClientRect: () => ({ top, width: 390 })
  };
  navs.push(nav);
  return nav;
}
const document = {
  documentElement: {}, activeElement: null,
  addEventListener: (type, callback) => listeners.set('document:' + type, callback),
  querySelectorAll: selector => selector === 'nav,[role=tablist],footer' ? navs : []
};
const window = {
  innerWidth: 390, innerHeight: 844,
  addEventListener: (type, callback) => listeners.set('window:' + type, callback),
  dispatchEvent() { scrollEvents++; }
};
const context = {
  window, document,
  MutationObserver: class {
    constructor(callback) { observerCallback = callback; }
    observe() {}
  },
  setTimeout(callback) { timers.push(callback); return timers.length; }
};
window.MutationObserver = context.MutationObserver;
const nav = makeNav();
vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, context);
const editor = { closest: selector => selector.includes('textarea') ? editor : null };
listeners.get('document:focusin')({ target: editor });
assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'bottom nav hides on first focus');

listeners.get('document:focusin')({ target: editor });
assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'double-tap selection leaves nav suppressed');
assert.equal(scrollEvents, 0, 'the guard never writes scroll or viewport state');

const hydratedNav = makeNav(780);
observerCallback();
assert.equal(timers.length, 1, 'hydration scan is coalesced');
timers.shift()();
assert.equal(hydratedNav.style.getPropertyValue('visibility'), 'hidden', 'late nav insertion is suppressed');

// Broader bottom-chrome selectors are covered, but an ancestor of the editor is never hidden.
const tablist = makeNav(770, '[role=tablist]');
const footer = makeNav(771, 'footer');
footer.containsElement = editor;
listeners.get('window:resize')();
assert.equal(tablist.style.getPropertyValue('visibility'), 'hidden', 'bottom tablist is suppressed');
assert.equal(footer.style.getPropertyValue('visibility'), '', 'footer containing the editor is never hidden');

vm.runInNewContext(recovery.buildImeNavigationStateScript(false), context);
assert.equal(nav.style.getPropertyValue('visibility'), '', 'native keyboard close restores original nav style');
assert.equal(hydratedNav.style.getPropertyValue('visibility'), '', 'late nav also restores');
assert.equal(tablist.style.getPropertyValue('visibility'), '', 'tablist restores on close');

document.activeElement = editor;
listeners.get('document:focusin')({ target: editor });
listeners.get('document:focusout')();
document.activeElement = null;
timers.shift()();
assert.equal(nav.style.getPropertyValue('visibility'), '', 'blur restores the bottom nav');

assert.doesNotMatch(host, /avoidVisibleViewportBottom|restoreImeViewport|buildImeLayoutRepair/);
assert.match(host, /buildImeNavigationStateScript\(this\.webImeHeightVp > 0\)/);
assert.doesNotMatch(scripts.IME_BOTTOM_NAV_GUARD_JS, /scrollIntoView|scrollTo\(|scrollBy\(|visualViewport/);
console.log('PASS IME focus/nav suppression, hydration, close/blur restore and no viewport writes');
