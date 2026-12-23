'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const source = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/proxy/core/ProxyManager.ets'), 'utf8');
const keyStart = source.indexOf('private standbyConfigSettingsKey(');
assert.notEqual(keyStart, -1, 'standby settings fingerprint helper exists');
const keyEnd = source.indexOf('\n  private clearStandbyIdleTimer()', keyStart);
assert.notEqual(keyEnd, -1, 'standby settings fingerprint helper has a bounded body');
const keyBody = source.slice(keyStart, keyEnd);

assert.match(keyBody, /return JSON\.stringify\(\[chain\.enabled, chain\.transitMode/,
  'fingerprint serializes explicit scalar fields in a stable order');
assert.match(keyBody, /landing\.passwordEncrypted, landing\.uuidOrSecretEncrypted/,
  'all encrypted credential inputs remain part of the fingerprint');
assert.match(keyBody, /landing\.tls === true/,
  'optional TLS is normalized so undefined and false have the same meaning');
assert.match(keyBody, /selections\.push\(\[selection\.group, selection\.node\]\)/,
  'group selections are serialized as ordered scalar pairs, not mutable objects');
assert.doesNotMatch(keyBody, /JSON\.stringify\(\[snap\.mode,\s*snap\.chainAdvanced,\s*snap\.groupSelections/,
  'object insertion order cannot create a false settings mismatch');

const enableStart = source.indexOf('private async startCore(');
const enableEnd = source.indexOf('\n  private ', enableStart + 1);
const enableBody = source.slice(enableStart, enableEnd);
for (const code of [
  '1=inactive', '2=noConfig', '3=stoppedDuringStart', '4=mode', '5=revision',
  '6=signature', '7=settings', '8=ports', '9=health', '10=dependencies'
]) {
  assert.ok(enableBody.includes(code), `numeric standby miss mapping includes ${code}`);
}
assert.match(enableBody, /standbyReuse=0 miss=' \+ standbyMissCode\.toString\(\)/,
  'a miss emits one numeric-only diagnostic');
assert.match(enableBody, /standbyNetworkKey\.length === 0 \|\| this\.standbyNetworkKey !== bootKey[\s\S]{0,240}standbyMissCode = 11/,
  'a cross-bearer change NEVER reuses a Wi-Fi-era standby kernel');
assert.match(enableBody, /control\('\/connections',[\s\S]{0,320}\/cache\/dns\/flush/,
  'same-bearer promotion flushes stale connections and DNS before reuse');
assert.match(enableBody, /control\('\/version',[\s\S]{0,100}150\)/,
  'promotion still requires the bounded healthy controller probe');

console.log('PASS standby fingerprint ignores object key order and preserves reuse guards');

const native = fs.readFileSync(path.join(__dirname, 'mihomo/cshared_main.go'), 'utf8');
const start = native.slice(native.indexOf('func MihomoStart()'), native.indexOf('func MihomoStop()'));
const stopCoreStart = native.indexOf('func stopCoreLocked()');
const stopCoreEnd = native.indexOf('func MihomoInit', stopCoreStart);
assert.notEqual(stopCoreStart, -1, 'stop helper exists');
assert.notEqual(stopCoreEnd, -1, 'stop helper has a bounded body');
const stop = native.slice(stopCoreStart, stopCoreEnd);
assert.match(start, /if !controllerStarted \{[\s\S]*?route\.StartEmbedServer\(&route\.Config\{/,
  'every post-stop start recreates the standby controller from the current config');
assert.ok(stop.indexOf('route.StopEmbedServer()') < stop.indexOf('controllerStarted = false'));
assert.ok(stop.indexOf('controllerStarted = false') < stop.indexOf('executor.Shutdown()'));
console.log('PASS standby stop closes and invalidates the embedded controller before restart');
