'use strict';

// Explicit transport policy regression checks for Wave 2b background HTTP.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8');
const update = read('core/update/GitHubUpdateChecker.ets');
const coordinator = read('app/AppCoordinator.ets');
const cloudPush = read('core/notifications/CloudPushService.ets');
const museTimer = read('core/notifications/MuseTimer.ets');

assert.match(update,
  /usingCache:\s*false[\s\S]*?reuseConnections:\s*false[\s\S]*?usingProxy:\s*proxySetting/,
  'update checks explicitly disable cache/reuse and pass their resolved proxy');
assert.match(update,
  /resolveUpdateProxySetting\(proxyRequired, proxyPort, gateOpen\)/);
assert.match(update,
  /if \(proxySetting === null\) \{\s*return buildErrorState/,
  'a required-proxy check returns before creating a request if the gate is down');
assert.match(update,
  /const validPort:\s*boolean\s*=\s*Number\.isInteger\(proxyPort\)[\s\S]*?if \(!gateOpen \|\| \(proxyRequired && !validPort\)\)/,
  'invalid or unavailable required proxy settings fail closed');
assert.match(coordinator,
  /fetchLatestGitHubRelease\(currentVersion, proxyPort,[\s\S]*?this\.proxyRequired, WebEgressGate\.isOpen\(\)\)/,
  'AppCoordinator forwards proxy-required and gate state to update checks');
console.log('PASS GitHub update checks fail closed and pin explicit request transport');

assert.match(cloudPush,
  /usingProxy:\s*proxy[\s\S]*?usingCache:\s*false[\s\S]*?reuseConnections:\s*false[\s\S]*?generation/,
  'cloud push requires its validated proxy and guards asynchronous completion');
assert.match(museTimer,
  /usingCache:\s*false[\s\S]*?usingProxy:\s*proxy[\s\S]*?reuseConnections:\s*false[\s\S]*?generation/,
  'personal push timer requires its validated proxy and guards asynchronous completion');
console.log('PASS cloud push and MuseTimer pin their explicit direct-request options');
