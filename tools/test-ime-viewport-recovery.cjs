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
const GUARD_SEL = 'nav,[role=tablist],footer,[role=navigation],[role=toolbar]';

function createEnv(options = {}) {
  let innerHeight = options.innerHeight || 844;
  let innerWidth = options.innerWidth || 390;
  let visualHeight = options.visualHeight === undefined ? innerHeight : options.visualHeight;
  const listeners = new Map();
  const timers = [];
  const navs = [];
  const bars = [];
  let observerCallback = null;
  let scrollEvents = 0;

  const addListener = (key, callback) => {
    if (!listeners.has(key)) listeners.set(key, []);
    listeners.get(key).push(callback);
  };
  const fire = (key, event) => {
    for (const callback of listeners.get(key) || []) callback(event);
  };
  function makeStyle() {
    const values = new Map([['visibility', '']]);
    const priorities = new Map();
    return {
      getPropertyValue: key => values.get(key) || '',
      getPropertyPriority: key => priorities.get(key) || '',
      setProperty: (key, value, priority) => {
        values.set(key, value);
        if (priority) priorities.set(key, priority);
        else priorities.delete(key);
      },
      removeProperty: key => { values.delete(key); priorities.delete(key); }
    };
  }
  function makeNav(top = 760, role = 'nav') {
    const nav = {
      nodeType: 1, isConnected: true, top, width: 390, role,
      style: makeStyle(),
      matches: selector => selector.split(',').map(part => part.trim()).includes(role),
      contains: el => el === nav.containsElement,
      closest: () => null,
      getAttribute: () => null,
      getBoundingClientRect: () => ({ top: nav.top, width: nav.width }),
      querySelectorAll: () => []
    };
    navs.push(nav);
    return nav;
  }
  function makeBar(top = 435, iconButtons = 3) {
    const bar = {
      nodeType: 1, isConnected: true, top, width: 390, position: 'fixed',
      style: makeStyle(),
      matches: () => false,
      contains: el => el === bar.containsElement,
      closest: () => null,
      getAttribute: name => name === 'style' ? 'position: fixed; bottom: 0;' : null,
      getBoundingClientRect: () => ({ top: bar.top, width: bar.width }),
      querySelectorAll: selector => {
        if (selector.indexOf('button') >= 0 || selector === 'svg') {
          return Array.from({ length: iconButtons }, (_, index) => ({ nodeType: 1, index }));
        }
        return [];
      }
    };
    bars.push(bar);
    return bar;
  }
  const document = {
    documentElement: {},
    activeElement: null,
    addEventListener: (type, callback) => addListener('document:' + type, callback),
    querySelectorAll: selector => {
      if (selector === GUARD_SEL) return navs.filter(nav => nav.isConnected !== false);
      if (selector === 'div,header,section,ul,aside') {
        return bars.filter(bar => bar.isConnected !== false);
      }
      return [];
    }
  };
  const visualViewport = {
    get height() { return visualHeight; },
    addEventListener: (type, callback) => addListener('vv:' + type, callback)
  };
  const window = {
    get innerWidth() { return innerWidth; },
    get innerHeight() { return innerHeight; },
    visualViewport,
    addEventListener: (type, callback) => addListener('window:' + type, callback),
    dispatchEvent() { scrollEvents++; },
    getComputedStyle: el => ({ position: el && el.position ? el.position : 'static' })
  };
  const context = {
    window, document,
    MutationObserver: class {
      constructor(callback) { observerCallback = callback; }
      observe() {}
      disconnect() {}
    },
    setTimeout(callback) { timers.push(callback); return timers.length; },
    clearTimeout() {}
  };
  window.MutationObserver = context.MutationObserver;
  const editor = {
    closest: selector => selector.includes('textarea') ? editor : null,
    contains: () => false
  };
  return {
    window, document, context, editor, navs, bars, timers,
    scrollEvents: () => scrollEvents,
    makeNav, makeBar, fire,
    setViewport(nextInner, nextVisual = nextInner) {
      if (typeof nextInner === 'number') innerHeight = nextInner;
      if (typeof nextVisual === 'number') visualHeight = nextVisual;
    },
    getObserver: () => observerCallback,
    flushNextTimer() {
      const callback = timers.shift();
      if (!callback) return false;
      callback();
      return true;
    },
    flushTimers(max = 50) {
      let count = 0;
      while (timers.length && count < max) {
        count++;
        timers.shift()();
      }
      return count;
    }
  };
}

// 1. Docked nav locks before the keyboard opens and never restores while active.
{
  const env = createEnv({ innerHeight: 844, visualHeight: 844 });
  const nav = env.makeNav(760);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'docked bottom nav hides on first focus');
  assert.equal(nav.style.getPropertyPriority('visibility'), 'important', 'hide uses an important override');

  env.fire('document:focusin', { target: env.editor });
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'double-tap selection leaves nav suppressed');
  assert.equal(env.scrollEvents(), 0, 'the guard never writes scroll or viewport state');

  const hydratedNav = env.makeNav(780);
  env.getObserver()();
  assert.equal(env.timers.length, 1, 'hydration scan is coalesced');
  env.flushNextTimer();
  assert.equal(hydratedNav.style.getPropertyValue('visibility'), 'hidden', 'late nav insertion is suppressed');

  // Broader bottom-chrome selectors are covered, but an ancestor of the editor is never hidden.
  const tablist = env.makeNav(770, '[role=tablist]');
  const footer = env.makeNav(771, 'footer');
  footer.containsElement = env.editor;
  env.fire('window:resize');
  assert.equal(tablist.style.getPropertyValue('visibility'), 'hidden', 'bottom tablist is suppressed');
  assert.equal(footer.style.getPropertyValue('visibility'), '', 'footer containing the editor is never hidden');

  // Keyboard opens: fixed nav LIFTS above the visual viewport (the old bug
  // restored it because r.top <= innerHeight * 0.55). It must stay hidden.
  for (const height of [776, 790, 814]) {
    for (const top of [390, 435]) {
      env.setViewport(height, 455);
      nav.top = top;
      hydratedNav.top = top;
      tablist.top = top;
      env.fire('vv:resize');
      env.fire('window:resize');
      assert.equal(nav.style.getPropertyValue('visibility'), 'hidden',
        `locked nav stays hidden at top=${top}, innerHeight=${height}, visualViewport=455`);
      assert.equal(hydratedNav.style.getPropertyValue('visibility'), 'hidden',
        `hydrated nav stays hidden at top=${top}, innerHeight=${height}`);
      assert.equal(tablist.style.getPropertyValue('visibility'), 'hidden',
        `tablist stays hidden at top=${top}, innerHeight=${height}`);
      assert.equal(footer.style.getPropertyValue('visibility'), '',
        'editor ancestor stays visible while locked nav is lifted');
    }
  }
  // A locked nav is never shown merely because its rect moved away while active.
  env.setViewport(814, 455);
  nav.top = 100;
  env.fire('window:resize');
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden',
    'locked nav is never restored by a rect change while IME is active');
  nav.top = 435;

  vm.runInNewContext(recovery.buildImeNavigationStateScript(false), env.context);
  assert.equal(nav.style.getPropertyValue('visibility'), '', 'native keyboard close restores original nav style');
  assert.equal(hydratedNav.style.getPropertyValue('visibility'), '', 'late nav also restores');
  assert.equal(tablist.style.getPropertyValue('visibility'), '', 'tablist restores on close');

  // Hydration replaces the locked nav node during IME: re-bind by structure.
  env.setViewport(844, 844);
  nav.top = 760;
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'nav hides again on refocus');
  env.setViewport(814, 455);
  nav.isConnected = false;
  const replacement = env.makeNav(435);
  env.getObserver()();
  assert.equal(env.timers.length, 1, 'replacement scan is coalesced');
  env.flushNextTimer();
  assert.equal(replacement.style.getPropertyValue('visibility'), 'hidden',
    'hydration replacement nav is re-bound and hidden during IME');
  replacement.top = 390;
  env.fire('vv:resize');
  assert.equal(replacement.style.getPropertyValue('visibility'), 'hidden',
    'replacement nav stays locked across lifted viewport changes');

  // Blur while the keyboard is still up keeps the nav hidden; restoration waits
  // for the viewport to settle.
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  env.fire('document:focusout');
  env.document.activeElement = null;
  assert.equal(env.flushNextTimer(), true, 'blur check timer runs');
  assert.equal(replacement.style.getPropertyValue('visibility'), 'hidden',
    'blur with IME still open does not restore the nav');
  assert.equal(env.timers.length, 1, 'restore recheck is scheduled while keyboard inset remains');
  env.setViewport(814, 814);
  env.fire('vv:resize');
  assert.equal(replacement.style.getPropertyValue('visibility'), '',
    'viewport restoration after blur restores the nav');
  env.flushTimers();

  // Blur with viewport already restored restores immediately.
  env.setViewport(844, 844);
  nav.isConnected = true;
  nav.top = 760;
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'nav hides before blur check');
  env.fire('document:focusout');
  env.document.activeElement = null;
  env.flushNextTimer();
  assert.equal(nav.style.getPropertyValue('visibility'), '', 'blur with closed keyboard restores the nav');
}

// 2. Keyboard opened before initial discovery: lifted nav is detected relative
//    to visualViewport.height via focus and via native state.
{
  const env = createEnv({ innerHeight: 814, visualHeight: 455 });
  const lifted = env.makeNav(390);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(lifted.style.getPropertyValue('visibility'), 'hidden',
    'already-lifted nav is detected against visualViewport.height on focus');
}
{
  const env = createEnv({ innerHeight: 776, visualHeight: 455 });
  const lifted = env.makeNav(435);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.window.__museSetImeActive(true);
  assert.equal(lifted.style.getPropertyValue('visibility'), 'hidden',
    'native IME state locks an already-lifted nav without a focus event');
  env.window.__museSetImeActive(false);
  assert.equal(lifted.style.getPropertyValue('visibility'), '', 'native IME close restores the lifted nav');
}

// 3. Structural fallback: a fixed bottom bar container with icon buttons.
{
  const env = createEnv({ innerHeight: 814, visualHeight: 455 });
  const bar = env.makeBar(435, 4);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.window.__museSetImeActive(true);
  assert.equal(bar.style.getPropertyValue('visibility'), 'hidden',
    'fixed bottom bar with >=4 nav buttons is locked as a structural fallback');
  env.window.__museSetImeActive(false);
  assert.equal(bar.style.getPropertyValue('visibility'), '', 'structural bar restores on close');
}
{
  const env = createEnv({ innerHeight: 814, visualHeight: 455 });
  const bar = env.makeBar(435, 4);
  bar.containsElement = env.editor;
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(bar.style.getPropertyValue('visibility'), '',
    'a fixed bar containing the composer editor is never hidden');
}

// 3b. Visual-viewport-only keyboard dismissal must restore the nav even while
//     focus stays inside the editor (native IME height callback absent).
{
  const env = createEnv({ innerHeight: 844, visualHeight: 844 });
  const nav = env.makeNav(760);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.document.activeElement = env.editor;
  env.fire('document:focusin', { target: env.editor });
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'nav hides before keyboard opens');
  env.setViewport(814, 455);
  env.fire('vv:resize');
  assert.equal(nav.style.getPropertyValue('visibility'), 'hidden', 'nav stays hidden while keyboard is up');
  env.setViewport(814, 810);
  env.fire('vv:resize');
  assert.equal(nav.style.getPropertyValue('visibility'), '',
    'visual-viewport-only keyboard dismissal restores the nav while focus stays in the editor');
  assert.equal(env.document.activeElement, env.editor, 'the editor keeps focus across dismissal');
}

// 3c. A generic toolbar/footer without a real bottom-nav signature is not hidden.
{
  const env = createEnv({ innerHeight: 814, visualHeight: 455 });
  const toolbar = env.makeBar(435, 3);
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.window.__museSetImeActive(true);
  assert.equal(toolbar.style.getPropertyValue('visibility'), '',
    'a 3-control fixed toolbar is not a bottom navigation bar');
  env.window.__museSetImeActive(false);
}

// 3d. Dialogs/sheets are strictly excluded even when they look like a nav.
{
  const env = createEnv({ innerHeight: 814, visualHeight: 455 });
  const sheetBar = env.makeBar(435, 4);
  sheetBar.closest = selector => selector && selector.indexOf('dialog') >= 0 ? sheetBar : null;
  vm.runInNewContext(scripts.IME_BOTTOM_NAV_GUARD_JS, env.context);
  env.window.__museSetImeActive(true);
  assert.equal(sheetBar.style.getPropertyValue('visibility'), '',
    'a docked 4-control sheet toolbar inside a dialog is never hidden');
  env.window.__museSetImeActive(false);
}

// 4. Icon snapshot overlays are revoked/suppressed while IME is active.
{
  const js = scripts.ICON_BOOST_JS;
  assert.ok(js.includes('window.__museImeStateHook=applyImeState'),
    'icon boost registers the IME state hook');
  assert.ok(js.includes('if(imeActive){if(ov){hideOverlay();}return;}'),
    'icon boost checkHold tears down the overlay while IME is active');
  assert.ok(js.includes('if(imeActive||hydrationHoldActive||hydrationHoldDone'),
    'hydration hold never mounts while IME is active');
  assert.ok(js.includes('if(imeActive){if(ov){hideOverlay();}return;}'),
    'mountMissing refuses overlays while IME is active');
}

assert.doesNotMatch(host, /avoidVisibleViewportBottom|restoreImeViewport|buildImeLayoutRepair/);
assert.match(host, /buildImeNavigationStateScript\(this\.webImeHeightVp > 0\)/);
assert.match(host, /isImeGuardMusePage\(\)/);
assert.match(host, /private onWebImeHeightChanged\(\): void \{[\s\S]*?isImeGuardMusePage\(\)/,
  'IME guard activation uses the retained Muse page origin check');
assert.doesNotMatch(scripts.IME_BOTTOM_NAV_GUARD_JS, /scrollIntoView|scrollTo\(|scrollBy\(/,
  'the guard never issues programmatic scroll writes');
assert.doesNotMatch(scripts.IME_BOTTOM_NAV_GUARD_JS, /visualViewport\s*\.\s*(?:height|width|offsetTop|pageTop)\s*=/,
  'the guard only reads visualViewport geometry');
console.log('PASS IME docked/lifted nav locking, hydration rebind, close/blur restore, overlay suppression and no viewport writes');
