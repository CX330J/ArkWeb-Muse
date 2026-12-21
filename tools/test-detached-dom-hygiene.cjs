/* Focused regression for detached-DOM and SPA-navigation memory hygiene.
 *
 * Covers:
 *   - background reply baseline releases detached [role=log] subtrees after
 *     SPA route switches and re-snapshots only when stale;
 *   - reply-log watchers observe the full ancestor chain, rebind on reparent,
 *     and release detached transcript observers when the log disappears;
 *   - bridge/theme re-injection is idempotent (no duplicate listeners or
 *     observers);
 *   - title/head observers rebind when <head> is replaced;
 *   - hydration-hold teardown drops detached glyph/overlay references.
 *
 * Usage: node tools/test-detached-dom-hygiene.cjs [path/to/typescript.js]
 */
'use strict';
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
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const enhancement = require(path.join(root, 'web/WebEnhancementScripts.ets'));
const content = require(path.join(root, 'web/WebNotificationContent.ets'));

let passed = 0;
function test(name, body) {
  body();
  passed++;
  console.log('PASS ' + name);
}

function assertArrayValues(actual, expected, message) {
  assert.equal(actual.length, expected.length, message);
  for (let i = 0; i < expected.length; i++) {
    assert.equal(actual[i], expected[i], message);
  }
}

function makeTurn(role, text) {
  return {
    innerText: text,
    getAttribute: key => key === 'data-message-role' ? role : key === 'data-message-id' ? role + '-' + text : '',
    closest: () => null,
    querySelector: () => null,
    querySelectorAll: () => [],
    compareDocumentPosition: () => 4
  };
}

function makeLog(turns) {
  const log = {
    turns: turns || [],
    isConnected: true,
    getAttribute: () => '',
    querySelectorAll: () => log.turns,
    contains: node => log.turns.includes(node)
  };
  return log;
}

test('stale reply baseline releases detached transcript after SPA route switch', () => {
  let background = false;
  let currentLog = null;
  const location = { href: 'https://muse.ai/chat/old' };
  const document = {
    addEventListener() {},
    querySelector: selector => selector === '[role="log"]' ? currentLog : null
  };
  const context = vm.createContext({
    window: { addEventListener() {} },
    document, location,
    CHAT_PREVIEW_CHARS: 200, TITLE_MAX_CHARS: 48, cachedAgentName: '',
    readDomNodeText: el => el.innerText || el.textContent || '',
    clampText: (value, max) => String(value || '').slice(0, max),
    contentBackground: () => background
  });
  vm.runInContext(content.WEB_UNREAD_REPLY_HELPERS, context);

  background = false;
  context.trackReplyVisibility();
  assert.equal(context.replyBaseline, null, 'foreground clears any baseline');

  const oldLog = makeLog([makeTurn('user', 'old question'), makeTurn('assistant', 'old reply')]);
  currentLog = oldLog;
  background = true;
  context.trackReplyVisibility();
  assert.equal(context.replyBaseline.log, oldLog, 'background snapshots the active transcript');

  // SPA switch while backgrounded: the old log is detached, new chat mounted.
  location.href = 'https://muse.ai/chat/new';
  oldLog.isConnected = false;
  const newLog = makeLog([makeTurn('user', 'new question')]);
  currentLog = newLog;
  assert.equal(context.freshTitleReply(), '', 'stale baseline cannot report a preview');
  assert.equal(context.replyBaseline, null, 'stale baseline drops its detached log/node references');

  context.trackReplyVisibility();
  assert.equal(context.replyBaseline.log, newLog, 'a later background event re-snapshots the new chat');
  newLog.turns.push(makeTurn('assistant', 'fresh reply'));
  assert.equal(context.freshTitleReply(), 'fresh reply');

  newLog.isConnected = false;
  assert.equal(context.freshTitleReply(), '', 'detached log invalidates the baseline');
  assert.equal(context.replyBaseline, null, 'detached log reference is released');
});

function makeObserverClass() {
  class FakeMutationObserver {
    constructor(callback) {
      this.callback = callback;
      this.targets = new Map();
      FakeMutationObserver.instances.push(this);
    }
    observe(target, options) { this.targets.set(target, options); }
    disconnect() { this.targets.clear(); }
  }
  FakeMutationObserver.instances = [];
  return FakeMutationObserver;
}

function makeNode(name) {
  return { name, isConnected: true, parentElement: null, nodeType: 1 };
}

test('reply log watcher prunes detached ancestors and releases detached transcript', () => {
  const FakeMutationObserver = makeObserverClass();
  let background = true;
  let currentLog = null;
  const html = makeNode('html');
  const body = makeNode('body');
  body.parentElement = html;
  const main = makeNode('main');
  main.parentElement = body;
  const container = makeNode('div');
  container.parentElement = main;
  const oldLog = makeLog([]);
  oldLog.parentElement = container;
  oldLog.isConnected = true;
  currentLog = oldLog;

  let nextTimer = 1;
  const timers = new Map();
  const document = {
    hidden: false, title: 'Muse', readyState: 'complete',
    documentElement: html,
    addEventListener() {},
    querySelector: () => null,
    querySelectorAll: () => []
  };
  const windowObj = { addEventListener() {} };
  const context = vm.createContext({
    window: windowObj, document,
    location: { href: 'https://muse.ai/chat/old', origin: 'https://muse.ai', hostname: 'muse.ai' },
    MutationObserver: FakeMutationObserver,
    setTimeout: (callback, delay) => { const id = nextTimer++; timers.set(id, { callback, delay }); return id; },
    clearTimeout: id => { timers.delete(id); },
    sessionStorage: { getItem: () => null, setItem() {}, removeItem() {} },
    contentBackground: () => background,
    chatLog: () => currentLog,
    post: () => {}
  });
  vm.runInContext(content.WEB_BACKGROUND_REPLY_OBSERVER, context);

  assert.equal(context.watchedLog, oldLog, 'initial log is watched');
  const domObserver = FakeMutationObserver.instances.find(observer => observer.targets.has(oldLog));
  assert.ok(domObserver, 'dom observer targets the transcript log');
  const domOptions = domObserver.targets.get(oldLog);
  assert.equal(domOptions.childList, true);
  assert.equal(domOptions.subtree, true);
  assert.equal(domOptions.characterData, true);
  assert.equal(context.mountAncestors.length, 4, 'ancestor chain is observed');
  assertArrayValues(context.mountAncestors, [container, main, body, html]);

  function fireMutation(target) {
    for (const observer of FakeMutationObserver.instances.slice()) {
      if (observer.targets.has(target)) {
        observer.callback([{ type: 'childList', target, addedNodes: [], removedNodes: [] }]);
      }
    }
  }

  // Wholesale SPA teardown removes the container, not the log directly.
  container.parentElement = null;
  oldLog.isConnected = false;
  container.isConnected = false;
  main.isConnected = false;
  currentLog = null;
  fireMutation(body);
  assert.equal(context.watchedLog, null, 'detached log is released when no replacement exists');
  assert.equal(context.domObserver, null, 'detached transcript observer is disconnected');
  assert.equal(context.mountObserver, null, 'detached ancestor observer is disconnected');
  assert.equal(context.mountAncestors.length, 0);
  assert.equal(FakeMutationObserver.instances.some(observer => observer.targets.has(oldLog)), false,
    'no observer retains the detached log');
  assert.ok([...timers.values()].some(timer => timer.delay === 250), 'bounded mount retry is scheduled');

  // Retry binds the replacement log and its current ancestor chain.
  const newMain = makeNode('main');
  newMain.parentElement = body;
  const newLog = makeLog([]);
  newLog.parentElement = newMain;
  currentLog = newLog;
  const retry = [...timers.entries()].find(([, timer]) => timer.delay === 250);
  assert.ok(retry);
  timers.delete(retry[0]);
  retry[1].callback();
  assert.equal(context.watchedLog, newLog, 'replacement log becomes watched');
  const newDomObserver = FakeMutationObserver.instances.find(observer => observer.targets.has(newLog));
  assert.ok(newDomObserver, 'replacement transcript is observed');
  assertArrayValues(context.mountAncestors, [newMain, body, html]);
  assert.equal(FakeMutationObserver.instances.some(observer => observer.targets.has(oldLog)), false,
    'old detached log stays released');

  // Reparenting the log into a new subtree refreshes ancestor observation.
  const newContainer = makeNode('div');
  newContainer.parentElement = body;
  newLog.parentElement = newContainer;
  fireMutation(newMain);
  assertArrayValues(context.mountAncestors, [newContainer, body, html]);
  assert.equal(context.mountObserver.targets.has(newMain), false,
    'stale ancestor is no longer observed');
  assert.equal(context.mountObserver.targets.has(newContainer), true);
  assert.equal(context.mountObserver.targets.has(body), true);
});

function makeBridgeFixture() {
  const listeners = { window: new Map(), document: new Map() };
  const observerClass = makeObserverClass();
  let nextTimer = 1;
  const timers = new Map();
  const themeReports = [];
  const mediaListeners = [];
  let theme = 'dark';
  let background = 'rgb(0, 0, 0)';
  const media = { matches: true, addEventListener: (_type, callback) => mediaListeners.push(callback) };
  const add = (map) => (type, callback) => {
    if (!map.has(type)) map.set(type, []);
    map.get(type).push(callback);
  };
  const html = { nodeName: 'HTML', getAttribute: name => name === 'data-theme' ? theme : null };
  const head1 = { nodeName: 'HEAD' };
  const title1 = { nodeName: 'TITLE' };
  let currentTitle = title1;
  const document = {
    hidden: false, title: 'Muse', readyState: 'complete',
    documentElement: html, body: { nodeName: 'BODY', getAttribute: name => name === 'data-theme' ? theme : null },
    head: head1,
    addEventListener: add(listeners.document),
    querySelector: selector => selector === 'title' ? currentTitle : null,
    querySelectorAll: () => []
  };
  const win = {
    addEventListener: add(listeners.window),
    MutationObserver: observerClass,
    matchMedia: () => media,
    getComputedStyle: () => ({ backgroundColor: background }),
    museNotifyBridge: {
      isEnabled: () => true,
      isForeground: () => true,
      notifyPayload: () => {},
      report: value => themeReports.push(JSON.parse(value))
    }
  };
  const context = vm.createContext({
    window: win, document,
    location: { hostname: 'muse.ai', href: 'https://muse.ai/chat/s1', origin: 'https://muse.ai' },
    MutationObserver: observerClass,
    setTimeout: (callback, delay) => { const id = nextTimer++; timers.set(id, { callback, delay }); return id; },
    clearTimeout: id => { timers.delete(id); },
    sessionStorage: { getItem: () => null, setItem() {}, removeItem() {} }
  });
  const listenerCount = () => {
    let total = 0;
    for (const map of [listeners.window, listeners.document]) {
      for (const list of map.values()) total += list.length;
    }
    return total;
  };
  return {
    win, document, context, observerClass, listenerCount, themeReports, mediaListeners, media,
    initialTitle: title1, initialHead: head1,
    setTheme(value) { theme = value; },
    setBackground(value) { background = value; },
    setTitle(title) { currentTitle = title; },
    setHead(head) { document.head = head; },
    fireMutation(target) {
      for (const observer of observerClass.instances.slice()) {
        if (observer.targets.has(target)) {
          observer.callback([{ type: 'childList', target, addedNodes: [], removedNodes: [] }]);
        }
      }
    }
  };
}

test('notification bridge re-injection is idempotent and releases replaced head observers', () => {
  const fixture = makeBridgeFixture();
  vm.runInContext(enhancement.WEB_NOTIFICATION_BRIDGE_JS, fixture.context);
  assert.equal(fixture.win.__museNotifyBridgeInstalled, true);
  const listenersAfterFirst = fixture.listenerCount();
  const observersAfterFirst = fixture.observerClass.instances.length;
  const firstNotification = fixture.win.Notification;
  assert.ok(listenersAfterFirst > 0, 'bridge installs listeners');
  assert.ok(observersAfterFirst >= 2, 'bridge installs title/head observers');

  vm.runInContext(enhancement.WEB_NOTIFICATION_BRIDGE_JS, fixture.context);
  assert.equal(fixture.listenerCount(), listenersAfterFirst,
    're-injection adds no duplicate listeners');
  assert.equal(fixture.observerClass.instances.length, observersAfterFirst,
    're-injection adds no duplicate observers');
  assert.equal(fixture.win.Notification, firstNotification,
    're-injection keeps the installed Notification shim');

  const titleObserver = fixture.observerClass.instances.find(o => o.targets.has(fixture.initialTitle));
  const headObserver = fixture.observerClass.instances.find(o => o.targets.has(fixture.initialHead));
  assert.ok(titleObserver, 'initial title observer exists');
  assert.ok(headObserver, 'initial head observer exists');
  assert.equal(headObserver.targets.has(fixture.document.documentElement), true,
    'head observer watches html direct children for head swaps');

  const replacementHead = { nodeName: 'HEAD' };
  const replacementTitle = { nodeName: 'TITLE' };
  fixture.setHead(replacementHead);
  fixture.setTitle(replacementTitle);
  fixture.fireMutation(fixture.document.documentElement);
  assert.equal(titleObserver.targets.size, 0, 'old title observer is disconnected');
  assert.equal(headObserver.targets.size, 0, 'old head observer is disconnected');
  const newTitleObserver = fixture.observerClass.instances.find(o => o.targets.has(replacementTitle));
  assert.ok(newTitleObserver, 'new title observer binds the replacement title');
  const newHeadObserver = fixture.observerClass.instances.find(o => o.targets.has(replacementHead));
  assert.ok(newHeadObserver, 'new head observer binds the replacement head');
  assert.equal(newHeadObserver.targets.has(fixture.document.documentElement), true,
    'head observer also watches html direct children for future head swaps');
});

test('theme reports use the registered notify proxy and react to page theme changes once', () => {
  const fixture = makeBridgeFixture();
  vm.runInContext(enhancement.THEME_REPORT_JS, fixture.context);
  const reportsAfterFirstRun = fixture.themeReports.length;
  const observerCount = fixture.observerClass.instances.length;
  vm.runInContext(enhancement.THEME_REPORT_JS, fixture.context);
  assert.equal(fixture.mediaListeners.length, 1, 'media change listener is installed once');
  assert.equal(fixture.observerClass.instances.length, observerCount, 'theme observers are installed once');
  assert.equal(fixture.themeReports.length, reportsAfterFirstRun, 're-injection does not duplicate reports');
  assert.equal(fixture.themeReports[0].dark, true);
  assert.equal(fixture.themeReports[0].source, 'attribute');
  assert.equal(typeof fixture.themeReports[0].epoch, 'number');

  fixture.setTheme('light');
  const themeObserver = fixture.observerClass.instances.find(observer =>
    observer.targets.has(fixture.document.documentElement));
  assert.ok(themeObserver, 'document theme attributes are observed');
  themeObserver.callback([{ type: 'attributes', target: fixture.document.documentElement,
    attributeName: 'data-theme' }]);
  assert.equal(fixture.themeReports.at(-1).dark, false);
  assert.equal(fixture.themeReports.at(-1).source, 'attribute');

  fixture.setTheme('');
  fixture.setBackground('transparent');
  fixture.media.matches = true;
  fixture.mediaListeners[0]();
  assert.equal(fixture.themeReports.at(-1).dark, true);
  assert.equal(fixture.themeReports.at(-1).source, 'system', 'ambiguous page background falls back to media preference');
});

test('hydration-hold teardown drops detached overlay references and queued nav nodes', () => {
  const js = enhancement.ICON_BOOST_JS;
  assert.ok(js.includes(
    'ov=null;ovSlots=null;ovHydration=false;hImgs=null;hRects=null;hSlots=null;hNav=null;'),
    'hideOverlay releases detached hydration overlay glyphs and nav reference');
  assert.ok(js.includes('armed=false;shots=null;nq=[];'),
    'disarm clears the pending nav reset queue');
  assert.ok(js.includes('if(svg.isConnected===false){return true;}'),
    'detached queued nav SVG is dropped without scheduling a follow-up reset');
  assert.ok(js.includes(
    'if(!svg||!svg.style||svg.__museNavSvgFixed||svg.isConnected===false){return;}'),
    'detached nav SVG is never queued');
});

console.log('Detached DOM hygiene: ' + passed + ' tests passed.');
