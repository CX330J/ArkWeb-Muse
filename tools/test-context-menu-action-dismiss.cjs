'use strict';

// P2-14: a context-menu action (拷贝 and friends) must hide the shell popup and
// clear the overlay flag, not only close the native WebContextMenuResult.
// Chains the real MuseWebHostPanel menu methods and ContextMenuHost
// (ShellPanels.ets) to the real WebContextMenuView and copyTextToPasteboard
// (WebContextMenu.ets). The bindPopup frame and the pasteboard are mocked.
// ARKWEB_SHELL_PANELS_SOURCE_FILE / ARKWEB_CONTEXT_MENU_SOURCE_FILE run the
// checks against other source copies (for example the pre-fix files).
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.join(__dirname, '../entry/src/main/ets');
const readSource = (override, relative) => fs.readFileSync(override || path.join(root, relative), 'utf8')
  .replace(/\r\n/g, '\n');
const shellSource = readSource(process.env.ARKWEB_SHELL_PANELS_SOURCE_FILE, 'app/ShellPanels.ets');
const menuSource = readSource(process.env.ARKWEB_CONTEXT_MENU_SOURCE_FILE, 'web/WebContextMenu.ets');
const tick = () => new Promise(resolve => setImmediate(resolve));

function compile(code, globals) {
  const module = { exports: {} };
  const { outputText } = ts.transpileModule(code, { compilerOptions: {
    module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2021
  } });
  vm.runInNewContext(outputText, { module, exports: module.exports, ...globals });
  return module.exports;
}

/** One ArkTS struct as a plain class: decorators dropped, build() optional. */
function structClass(source, name, keepBuild) {
  const start = source.indexOf('export struct ' + name + ' {');
  assert.ok(start >= 0, 'production struct ' + name);
  const end = source.indexOf('\n}\n', start);
  let body = source.slice(start, end);
  if (!keepBuild) body = body.slice(0, body.indexOf('\n  build() {'));
  return body.replace('export struct', 'class')
    .replace(/@(?:Prop|State|Link|Watch)(?:\('[^']*'\))?\s+/g, '') + '\n}\n';
}

function structMethods(source, structName, names, optional = []) {
  const start = source.indexOf('export struct ' + structName + ' {');
  assert.ok(start >= 0, 'production struct ' + structName);
  const body = source.slice(start, source.indexOf('\n}\n', start));
  return names.map(name => {
    const found = [...body.matchAll(new RegExp('^  private ' + name + '\\([^]*?^  }$', 'gm'))];
    if (found.length === 0 && optional.includes(name)) return '';
    assert.equal(found.length, 1, 'unique production method ' + structName + '.' + name);
    return found[0][0];
  }).join('\n');
}

// The simulated bindPopup hide below stands in for this production handler.
assert.match(shellSource, /onStateChange: \(event: PopupVisibilityEvent\): void => \{\s*if \(!event\.isVisible\) \{\s*this\.closeContextMenu\(\);/,
  'bindPopup onStateChange(isVisible=false) routes through closeContextMenu');

const ContextMenuMediaType = { None: 0, Image: 1 };

function fixture() {
  const clipboard = [], warnings = [], overlay = [], navigations = [], toasts = [];
  const pasteboard = {
    MIMETYPE_TEXT_PLAIN: 'text/plain',
    createData: (mime, text) => ({ mime, text }),
    getSystemPasteboard: () => ({ async setData(data) { clipboard.push(data.text); } })
  };
  const appLogger = { info() {}, warn(tag, message) { warnings.push(message); }, error() {} };
  const menuCode = menuSource.slice(menuSource.indexOf('const TAG:'), menuSource.indexOf('@Component'))
    .replace(/^@SuppressWarnings.*$/m, '') + structClass(menuSource, 'WebContextMenuView', false) +
    'module.exports = { ContextMenuKind, classifyContextMenu, buildContextMenuActions, WebContextMenuView };';
  const menu = compile(menuCode, { pasteboard, appLogger, describeCatchError: String, ContextMenuMediaType,
    WebEgressGate: { isOpen: () => true, isWaitingForRoute: () => false } });

  const views = [];
  /** ArkUI child construction: props land on a fresh instance, then aboutToAppear. */
  const mount = (Klass, props) => { const view = new Klass(); Object.assign(view, props); view.aboutToAppear?.(); return view; };
  const Host = compile(structClass(shellSource, 'ContextMenuHost', true) + 'module.exports = ContextMenuHost;', {
    ContextMenuKind: menu.ContextMenuKind,
    WebContextMenuView: props => { views.push(mount(menu.WebContextMenuView, props)); }
  });
  const Panel = compile('class Panel {\n' + structMethods(shellSource, 'MuseWebHostPanel', [
    'menuAnchorVp', 'handleContextMenu', 'closeContextMenu', 'onContextMenuActionDone', 'contextMenuBuilder'
  ], ['onContextMenuActionDone']) + '\n}\nmodule.exports = Panel;', {
    ContextMenuKind: menu.ContextMenuKind, classifyContextMenu: menu.classifyContextMenu,
    buildContextMenuActions: menu.buildContextMenuActions, ProxyRuntimeState: { RUNNING: 2 },
    ContextMenuHost: props => { mount(Host, props).build(); }
  });

  const panel = new Panel();
  Object.assign(panel, {
    menuVisible: false, menuKind: menu.ContextMenuKind.NONE, menuResult: null, menuAnchorX: 0, menuAnchorY: 0,
    menuActions: { copyText: '', navigateUrl: '', saveImageUrl: '' }, isDark: false,
    ui: { proxySnapshot: { state: 2, mixedPort: 17890 }, proxyRequired: true, proxyGateReady: true },
    coordinator: { loadUrl: url => navigations.push(url) },
    getUIContext: () => ({ px2vp: px => px / 2 }), hostContext: () => null,
    toast: message => toasts.push(message), onOverlayChange: open => overlay.push(open)
  });
  let popupShown = false;
  /**
   * One ArkUI frame of the hidden anchor's bindPopup(this.menuVisible):
   * show builds the popup content; hide tears it down and fires onStateChange.
   */
  const frame = () => {
    if (panel.menuVisible && !popupShown) {
      popupShown = true;
      panel.contextMenuBuilder();
    } else if (!panel.menuVisible && popupShown) {
      popupShown = false;
      panel.closeContextMenu();
    }
  };
  const nativeResult = () => {
    const result = { closes: 0, edits: [], closeContextMenu() { result.closes++; } };
    for (const edit of ['cut', 'copy', 'paste', 'selectAll']) result[edit] = () => result.edits.push(edit);
    return result;
  };
  /** Long-press: the real handleContextMenu, then the popup frame. */
  const longPress = ({ editable = false, image = false, selection = '', link = '', source = '', linkUrl = '' }) => {
    const result = nativeResult();
    const param = { isEditable: () => editable, getMediaType: () => image ? 1 : 0,
      getSelectionText: () => selection, getUnfilteredLinkUrl: () => link, getSourceUrl: () => source,
      getLinkUrl: () => linkUrl, x: () => 240, y: () => 600 };
    assert.equal(panel.handleContextMenu({ param, result }), true, 'the custom menu takes the long-press');
    frame();
    return { result, view: views.at(-1) };
  };
  const tap = (view, label) => {
    const row = view.cachedItems.find(item => item.label === label);
    assert.ok(row, 'menu row ' + label);
    row.action();
  };
  const overlayOpen = () => overlay.length > 0 && overlay.at(-1) === true;
  return { menu, panel, views, clipboard, warnings, overlay, navigations, toasts, frame, longPress, tap,
    overlayOpen, popupShown: () => popupShown, nativeResult };
}

function assertDismissed(f, result, label) {
  assert.equal(f.panel.menuVisible, false, label + ': the popup is hidden');
  assert.equal(f.panel.menuResult, null, label + ': the shell holds no result');
  assert.equal(f.overlayOpen(), false, label + ': the page overlay flag is cleared');
  assert.equal(result.closes, 1, label + ': the native result is closed once');
  f.frame();
  assert.equal(f.popupShown(), false, label + ': the popup content is torn down');
  assert.equal(result.closes, 1, label + ': the popup hide never closes the result twice');
  assert.equal(f.overlayOpen(), false);
}

/** Row labels copied out of the vm realm so deepStrictEqual compares plain arrays. */
const labels = view => Array.from(view.cachedItems, item => item.label);

const tests = [];
const test = (name, run) => tests.push({ name, run });

test('拷贝 on a text selection copies, closes the result and dismisses the popup', async () => {
  const f = fixture();
  const { result, view } = f.longPress({ selection: 'muse prompt text' });
  assert.equal(f.panel.menuVisible, true);
  assert.equal(f.overlayOpen(), true, 'an open menu holds the page overlay');
  assert.equal(f.panel.menuAnchorX, 120, 'menu anchors at the touch point in vp');
  assert.equal(view.menuResult, result, 'the view owns the live native result');
  assert.deepEqual(labels(view), ['拷贝']);
  f.tap(view, '拷贝');
  await tick();
  assert.deepEqual(f.clipboard, ['muse prompt text']);
  assertDismissed(f, result, 'selection copy');
});

test('a second long-press after 拷贝 opens a fresh menu bound to the new result', async () => {
  const f = fixture();
  const first = f.longPress({ selection: 'first' });
  f.tap(first.view, '拷贝');
  f.frame();
  const second = f.longPress({ selection: 'second' });
  assert.equal(f.views.length, 2, 'the popup content is rebuilt, not left stale');
  assert.equal(second.view.menuResult, second.result);
  f.tap(second.view, '拷贝');
  await tick();
  assert.deepEqual(f.clipboard, ['first', 'second']);
  assert.equal(first.result.closes, 1);
  assertDismissed(f, second.result, 'second copy');
});

test('link, image-link and in-page navigation rows all dismiss the popup', async () => {
  const f = fixture();
  const link = f.longPress({ link: 'https://muse.ai/watch/abc' });
  assert.deepEqual(labels(link.view), ['拷贝链接', '在当前页打开']);
  f.tap(link.view, '拷贝链接');
  await tick();
  assert.deepEqual(f.clipboard, ['https://muse.ai/watch/abc']);
  assertDismissed(f, link.result, 'copy link');

  const open = f.longPress({ link: 'https://muse.ai/watch/def' });
  f.tap(open.view, '在当前页打开');
  assert.deepEqual(f.navigations, ['https://muse.ai/watch/def']);
  assertDismissed(f, open.result, 'open link');

  const image = f.longPress({ image: true, source: 'https://cdn.muse.ai/a.jpg', linkUrl: 'https://muse.ai/v/a' });
  assert.deepEqual(labels(image.view), ['拷贝图片链接']);
  f.tap(image.view, '拷贝图片链接');
  await tick();
  assert.deepEqual(f.clipboard.at(-1), 'https://muse.ai/v/a');
  assertDismissed(f, image.result, 'copy image link');
});

test('editable 拷贝/剪切/粘贴/全选 run the web edit once, then dismiss', () => {
  for (const [label, edit] of [['拷贝', 'copy'], ['剪切', 'cut'], ['粘贴', 'paste'], ['全选', 'selectAll']]) {
    const f = fixture();
    const { result, view } = f.longPress({ editable: true, selection: 'ignored' });
    f.tap(view, label);
    assert.deepEqual(result.edits, [edit], label + ' reaches the web engine once');
    assertDismissed(f, result, 'editable ' + label);
  }
});

test('a repeated tap stays closed and never closes the native result twice', () => {
  const f = fixture();
  const { result, view } = f.longPress({ editable: true });
  f.tap(view, '拷贝');
  f.tap(view, '拷贝');
  assert.deepEqual(result.edits, ['copy'], 'no web edit without a live result');
  assert.equal(result.closes, 1);
  assertDismissed(f, result, 'double tap');
});

test('the native result still closes when the dismiss callback throws or is absent', () => {
  const f = fixture();
  const throwing = new f.menu.WebContextMenuView();
  const thrown = f.nativeResult();
  Object.assign(throwing, { kind: f.menu.ContextMenuKind.SELECTION, copyText: 'x', menuResult: thrown,
    onDismiss: () => { throw Error('host gone'); } });
  throwing.aboutToAppear();
  assert.doesNotThrow(() => throwing.cachedItems[0].action());
  assert.equal(thrown.closes, 1, 'ArkWeb input is never left frozen');

  const standalone = new f.menu.WebContextMenuView();
  const alone = f.nativeResult();
  Object.assign(standalone, { kind: f.menu.ContextMenuKind.LINK, copyText: 'https://muse.ai/', navigateUrl: '',
    menuResult: alone });
  standalone.aboutToAppear();
  standalone.cachedItems[0].action();
  assert.equal(alone.closes, 1, 'the default no-op dismiss keeps the view usable on its own');
});

(async () => {
  let failed = 0;
  for (const { name, run } of tests) {
    try {
      await run();
      console.log('ok - ' + name);
    } catch (err) {
      failed++;
      console.error('not ok - ' + name + '\n' + (err && err.stack ? err.stack : err));
    }
  }
  if (failed > 0) {
    console.error('FAIL ' + failed + '/' + tests.length + ' context menu dismiss checks');
    process.exit(1);
  }
  console.log('PASS ' + tests.length + ' context menu dismiss checks');
})();
