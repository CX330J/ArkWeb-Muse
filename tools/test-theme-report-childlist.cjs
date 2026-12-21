/**
 * Regression for the theme bridge's DOM observer scope.
 *
 * The theme report only needs data-theme attributes. A body childList
 * observer makes every streamed DOM insertion cross the ArkWeb JavaScript
 * proxy even when the theme did not change.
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
    compilerOptions: {
      target: ts.ScriptTarget.ES2021,
      module: ts.ModuleKind.CommonJS
    }
  }).outputText, filename);
};

const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkWeb') {
    return { webview: {} };
  }
  return originalLoad.call(this, name, parent, isMain);
};

const root = path.resolve(__dirname, '../entry/src/main/ets');
const { THEME_REPORT_JS } = require(path.join(root, 'web/WebEnhancementScripts.ets'));

class Observer {
  static instances = [];

  constructor(callback) {
    this.callback = callback;
    this.targets = new Map();
    Observer.instances.push(this);
  }

  observe(target, options) {
    this.targets.set(target, options);
  }

  disconnect() {
    this.targets.clear();
  }
}

function makeFixture() {
  const listeners = new Map();
  const addListener = (type, callback) => {
    const callbacks = listeners.get(type) || [];
    callbacks.push(callback);
    listeners.set(type, callbacks);
  };
  const html = {
    nodeName: 'HTML',
    getAttribute(name) {
      return name === 'data-theme' ? this.theme : '';
    },
    theme: 'dark'
  };
  const body = {
    nodeName: 'BODY',
    getAttribute(name) {
      return name === 'data-theme' ? this.theme : '';
    },
    theme: ''
  };
  const reports = [];
  const document = {
    hidden: false,
    readyState: 'complete',
    documentElement: html,
    body,
    addEventListener: addListener
  };
  const window = {
    addEventListener: addListener,
    MutationObserver: Observer,
    matchMedia: () => ({
      matches: true,
      addEventListener() {}
    }),
    getComputedStyle: () => ({ backgroundColor: 'rgb(0, 0, 0)' }),
    museNotifyBridge: {
      report(value) {
        reports.push(JSON.parse(value));
      }
    }
  };
  const context = vm.createContext({
    window,
    document,
    MutationObserver: Observer,
    setTimeout(callback) {
      callback();
      return 1;
    },
    clearTimeout() {},
    location: { hostname: 'muse.ai' }
  });
  return { context, document, html, body, reports };
}

function fire(target, type) {
  for (const observer of Observer.instances) {
    const options = observer.targets.get(target);
    if (!options || (type === 'childList' && options.childList !== true) ||
      (type === 'attributes' && options.attributes !== true)) {
      continue;
    }
    observer.callback([{ type, target, attributeName: type === 'attributes' ? 'data-theme' : undefined,
      addedNodes: [], removedNodes: [] }]);
  }
}

Observer.instances.length = 0;
const fixture = makeFixture();
vm.runInContext(THEME_REPORT_JS, fixture.context);

assert.equal(Observer.instances.length, 1,
  'theme report installs one data-theme observer');
assert.equal(Observer.instances[0].targets.has(fixture.html), true,
  'observer is scoped to documentElement');
const bodyOptions = Observer.instances[0].targets.get(fixture.body);
assert.equal(bodyOptions.attributes, true);
assert.equal(bodyOptions.childList, undefined,
  'body is not observed for streamed childList changes');
assert.deepEqual(Array.from(bodyOptions.attributeFilter), ['data-theme']);

const initialReports = fixture.reports.length;
for (let i = 0; i < 10000; i++) {
  fire(fixture.body, 'childList');
}
assert.equal(fixture.reports.length, initialReports,
  '10000 body childList changes do not cross the theme bridge');

fixture.html.theme = 'light';
fire(fixture.html, 'attributes');
assert.equal(fixture.reports.length, initialReports + 1,
  'data-theme attribute changes still report');
assert.equal(fixture.reports.at(-1).dark, false);
assert.equal(fixture.reports.at(-1).source, 'attribute');

console.log('PASS theme report ignores 10000 body childList changes and keeps data-theme reporting');
