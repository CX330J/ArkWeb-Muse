'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const html = fs.readFileSync(path.resolve(__dirname,
  '../entry/src/main/resources/rawfile/web_error.html'), 'utf8');
const script = html.match(/<script>([\s\S]*?)<\/script>/i);
assert(script, 'web error page script exists');
assert.doesNotMatch(script[1], /history\.back|location\.reload/,
  'reload must not navigate back to or reload the local error document');

function reloadTarget(referrer) {
  let target = '';
  const context = {
    document: { referrer },
    window: { location: { replace(value) { target = value; } } }
  };
  vm.runInNewContext(script[1], context);
  context.museReload();
  return target;
}

assert.equal(reloadTarget('https://app.muse.ai/chat/abc'), 'https://app.muse.ai/chat/abc',
  'reload retries the last Muse URL');
assert.equal(reloadTarget('https://auth.muse.ai/callback'), 'https://auth.muse.ai/callback',
  'reload accepts the configured Muse subdomains');
assert.equal(reloadTarget('resource://rawfile/web_error.html'), 'https://muse.ai',
  'reload uses Muse home when no usable Muse referrer exists');
assert.equal(reloadTarget('https://muse.ai.attacker.example/'), 'https://muse.ai',
  'reload refuses a lookalike host');

console.log('PASS web error reload leaves the local error document and retries a safe Muse URL');
