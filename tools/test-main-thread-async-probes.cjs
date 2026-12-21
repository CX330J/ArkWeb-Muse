'use strict';

// Execute the production AppCoordinator probe methods against async SDK seams.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const source = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/ets/app/AppCoordinator.ets'), 'utf8');
const ast = ts.createSourceFile('AppCoordinator.ets', source, ts.ScriptTarget.Latest, true);
const coordinator = ast.statements.find(node => ts.isClassDeclaration(node) &&
  node.name?.text === 'AppCoordinator');
assert.ok(coordinator, 'production coordinator class exists');

function method(name) {
  const found = coordinator.members.find(node => ts.isMethodDeclaration(node) &&
    node.name.getText(ast) === name);
  assert.ok(found, 'production method exists: ' + name);
  return found.getText(ast);
}

const testCode = 'class Probe {' + method('readInstalledVersionName') +
  method('hasLiveMuseCookiesSafe') + '} globalThis.Probe=Probe;';
const output = ts.transpileModule(testCode, {
  compilerOptions: { target: ts.ScriptTarget.ES2021 }
});
assert.equal(output.diagnostics.length, 0, 'extracted production methods transpile');

async function main() {
  let bundleCalls = 0;
  let cookieCalls = 0;
  const context = {
    DEFAULT_APP_VERSION: '1.0.0',
    bundleManager: {
      BundleFlag: { GET_BUNDLE_INFO_DEFAULT: 7 },
      getBundleInfoForSelf(flags) {
        bundleCalls++;
        assert.equal(flags, 7);
        return Promise.resolve({ versionName: '3.2.1' });
      }
    },
    webview: {
      WebCookieManager: {
        fetchCookie(url) {
          cookieCalls++;
          assert.equal(url, 'https://muse.ai');
          return Promise.resolve('session=redacted');
        }
      }
    }
  };
  vm.runInNewContext(output.outputText, context);
  const probe = new context.Probe();
  const versionPromise = probe.readInstalledVersionName();
  const cookiePromise = probe.hasLiveMuseCookiesSafe();
  assert.equal(typeof versionPromise.then, 'function', 'bundle metadata read yields asynchronously');
  assert.equal(typeof cookiePromise.then, 'function', 'cookie probe yields asynchronously');
  assert.deepEqual(await Promise.all([versionPromise, cookiePromise]), ['3.2.1', true]);
  assert.equal(bundleCalls, 1);
  assert.equal(cookieCalls, 1);

  context.bundleManager.getBundleInfoForSelf = () => Promise.reject(Error('fixture'));
  context.webview.WebCookieManager.fetchCookie = () => Promise.reject(Error('fixture'));
  assert.deepEqual(await Promise.all([probe.readInstalledVersionName(), probe.hasLiveMuseCookiesSafe()]),
    ['1.0.0', false], 'both async failures preserve safe fallbacks');

  assert.doesNotMatch(source, /getBundleInfoForSelfSync\s*\(/);
  assert.doesNotMatch(source, /fetchCookieSync\s*\(/);
  console.log('PASS installed-version and live-cookie probes use async SDK calls and retain fail-safe fallbacks');
}

main().catch(error => { console.error(error.stack); process.exitCode = 1; });
