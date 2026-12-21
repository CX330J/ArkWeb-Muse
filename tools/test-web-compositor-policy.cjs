const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
for (const name of ['MuseWebHost.ets', 'WebOAuthSheet.ets']) {
  const source = fs.readFileSync(path.resolve(__dirname, '../entry/src/main/ets/web', name), 'utf8');
  assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(/,
    name + ' must not send a bypass-vsync condition during compositor replacement');
  const expectedMode = name === 'MuseWebHost.ets' ? 'SYNC_RENDER' : 'ASYNC_RENDER';
  assert.match(source, new RegExp('renderMode:\\s*RenderMode\\.' + expectedMode),
    name + ' keeps its deliberate render mode');
  console.log('PASS ' + name + ' keeps its render mode without the compositor bypass override');
}
