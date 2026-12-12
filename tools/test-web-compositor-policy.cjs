const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
for (const name of ['MuseWebHost.ets', 'WebOAuthSheet.ets']) {
  const source = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/web', name), 'utf8');
  assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(/,
    name + ' must not send a bypass-vsync condition during compositor replacement');
  assert.match(source, /renderMode:\s*RenderMode\.ASYNC_RENDER/,
    name + ' retains asynchronous rendering');
  console.log('PASS ' + name + ' uses asynchronous rendering without the compositor bypass override');
}
