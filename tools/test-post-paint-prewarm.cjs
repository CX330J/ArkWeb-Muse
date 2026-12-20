'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const root = path.join(__dirname, '../entry/src/main/ets/web');
const host = fs.readFileSync(path.join(root, 'MuseWebHost.ets'), 'utf8');
const lifecycle = fs.readFileSync(path.join(root, 'WebLifecycle.ets'), 'utf8');
let checks = 0;
function test(name, body) { body(); checks++; console.log('PASS ' + name); }
function callback(from, to) {
  const start = host.indexOf(from);
  assert.ok(start >= 0, 'missing ' + from);
  const end = host.indexOf(to, start + from.length);
  assert.ok(end > start, 'missing callback boundary ' + to);
  return host.slice(start, end);
}
test('prewarm waits for LCP or page end, with a bounded post-FCP fallback', () => {
  const fcp = callback('.onFirstContentfulPaint(', '.onFirstMeaningfulPaint(');
  const lcp = callback('.onLargestContentfulPaint(', '.onFirstScreenPaint(');
  const pageEnd = callback('.onPageEnd(', '.onPageVisible(');
  assert.match(fcp, /armPostPaintPrewarmFallback\(\)/);
  assert.doesNotMatch(fcp, /schedulePostPaintPrewarm\(\)/);
  for (const guard of [
    /this\.disposed \|\| this\.benchMode \|\| !this\.nativeForeground \|\| !this\.frameBoostSurfaceVisible/,
    /this\.navigation\.failedDocument\(\)/,
    /!this\.proxyGateReady \|\| !WebEgressGate\.isOpen\(\)/,
    /this\.navigation\.presentForCurrentGate\(this\.currentUrlSafe\(\), WebEgressGate\.generation\(\), true\)/
  ]) {
    assert.match(lcp, guard, 'LCP prewarm requires the current visible, healthy, verified document');
    assert.ok(lcp.search(guard) < lcp.indexOf('schedulePostPaintPrewarm()'),
      'LCP admission guards must run before the prewarm epoch can be claimed');
  }
  assert.match(lcp, /schedulePostPaintPrewarm\(\)/);
  assert.match(pageEnd, /schedulePostPaintPrewarm\(\)/);
  assert.match(lifecycle, /POST_GATE_PREWARM_FALLBACK_MS: number = 2500/);
});
test('every origin call is epoch and proxy-gate guarded and staggered', () => {
  const run = host.match(/private runNextPostGatePrewarm\(epoch: number\): void \{([\s\S]*?)\n  \}/);
  assert.ok(run);
  assert.match(run[1], /this\.benchMode/);
  assert.match(run[1], /WebEgressGate\.isOpen\(\)/);
  assert.match(run[1], /shouldRunDeferredPostGatePrewarm/);
  assert.match(run[1], /this\.gateOpenEpoch !== epoch/);
  assert.match(run[1], /prewarmOrigin\(target\.url, target\.sockets\)/);
  assert.match(run[1], /\}, 120\)/);
  assert.doesNotMatch(host, /prewarmMuseOrigins\(\);/);
});
test('repeated callbacks claim one warm pass per open epoch', () => {
  assert.match(host, /!claimPostGatePrewarmEpoch\(epoch\)/);
  assert.match(host, /this\.postGatePrewarmArmedEpoch = epoch/);
  assert.match(lifecycle, /epoch === lastPrewarmedPostGateEpoch/);
});
console.log('Passed ' + checks + ' post-paint prewarm checks.');
