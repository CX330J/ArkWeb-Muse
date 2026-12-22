'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const hostPath = path.resolve(__dirname, '../entry/src/main/ets/web/MuseWebHost.ets');
const hostSource = fs.readFileSync(hostPath, 'utf8');
const callbackStart = hostSource.indexOf('.onWindowNew((event: OnWindowNewEvent) => {');
assert.ok(callbackStart >= 0, 'MuseWebHost registers the onWindowNew callback');

const callbackBodyStart = hostSource.indexOf('=> {', callbackStart) + 4;
const callbackEnd = hostSource.indexOf('\n          })', callbackBodyStart);
assert.ok(callbackBodyStart >= 4 && callbackEnd > callbackBodyStart,
  'MuseWebHost onWindowNew callback body is present');

const callbackBody = hostSource.slice(callbackBodyStart, callbackEnd);
assert.match(callbackBody,
  /this\.onWindowNewCallback\(event\.targetUrl, event\.isUserTrigger, event\.handler\)/,
  'registered popup handlers receive the original event handler');

const fallbackStart = callbackBody.indexOf('} else {');
assert.ok(fallbackStart >= 0, 'onWindowNew keeps its no-callback fallback');
const fallback = callbackBody.slice(fallbackStart);
assert.match(fallback, /event\.handler\.setWebController\(null\)/,
  'unhandled popup requests resolve with a null WebviewController');
assert.doesNotMatch(fallback, /new\s+webview\.WebviewController\s*\(/,
  'fallback does not bind an orphan WebviewController');

const executeCallback = new Function('event', callbackBody);
const fallbackValues = [];
executeCallback.call({}, {
  targetUrl: 'https://example.test/popup',
  isUserTrigger: true,
  handler: { setWebController(value) { fallbackValues.push(value); } }
});
assert.deepEqual(fallbackValues, [null], 'fallback binds null to the popup handler');

assert.doesNotThrow(() => executeCallback.call({}, {
  handler: { setWebController() { throw new Error('handler already released'); } }
}), 'fallback tolerates a handler that was already released');

const forwardedHandler = { setWebController() {} };
let forwardedEvent;
executeCallback.call({
  onWindowNewCallback(targetUrl, isUserTrigger, handler) {
    forwardedEvent = { targetUrl, isUserTrigger, handler };
  }
}, {
  targetUrl: 'https://example.test/popup',
  isUserTrigger: true,
  handler: forwardedHandler
});
assert.deepEqual(forwardedEvent, {
  targetUrl: 'https://example.test/popup',
  isUserTrigger: true,
  handler: forwardedHandler
}, 'registered popup callbacks still receive the original event data');

console.log('PASS MuseWebHost onWindowNew fallback resolves without an orphan controller');
