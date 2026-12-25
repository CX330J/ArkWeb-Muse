'use strict';

const assert = require('node:assert/strict');
const { test } = require('node:test');
const vm = require('node:vm');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { probeExpression, summarizeRaf } = require('./muse-raf.cjs');

async function simulate(options = {}) {
  const initial = 440;
  let pending;
  let watchdog;
  let visibility;
  let ticks = 0;
  const scroll = {
    isConnected: true, clientHeight: 700, scrollHeight: options.height ?? 7000, scrollTop: initial,
    scrollTo({ top, behavior }) {
      assert.equal(behavior, 'instant');
      if (!options.stuck) this.scrollTop = top;
    }
  };
  const log = {
    isConnected: true, parentElement: scroll,
    getBoundingClientRect: () => ({ top: 0, bottom: 700, height: 700, width: 400 }),
    querySelectorAll(selector) {
      const counts = { 'p,pre': 100, img: 8, video: options.videos ?? 2, li: 18 };
      return { length: counts[selector] ?? (options.turns ?? 60) };
    }
  };
  const document = {
    hidden: false, scrollingElement: scroll,
    querySelectorAll: selector => selector === '[role=log]' ? [log] : [],
    querySelector: () => options.busy ? {} : null,
    addEventListener(name, listener) { visibility = listener; },
    removeEventListener(name, listener) { assert.equal(listener, visibility); visibility = null; }
  };
  const context = {
    document, location: { protocol: 'https:', hostname: options.hostname ?? 'app.muse.ai' }, innerHeight: 700,
    getComputedStyle: () => ({ visibility: 'visible', overflowY: 'visible' }),
    setTimeout(callback) { watchdog = callback; return 1; }, clearTimeout() { watchdog = null; },
    requestAnimationFrame(callback) { pending = callback; return ticks; }, cancelAnimationFrame() { pending = null; }
  };
  const output = vm.runInNewContext(probeExpression(), context, { timeout: 1000 });
  let stamp = 0;
  while (pending) {
    assert.ok(++ticks < 12100);
    if (ticks === 4 && options.timeout) { watchdog(); break; }
    if (ticks === 4 && options.hidden) { document.hidden = true; visibility(); break; }
    if (ticks === 4 && options.detach) log.isConnected = false;
    const callback = pending;
    pending = null;
    callback(stamp);
    stamp += options.frozen ? 0 : (ticks === 10 ? 83 : 16);
  }
  const result = JSON.parse(await output);
  assert.ok(!pending && !watchdog && !visibility);
  if (log.isConnected) assert.equal(scroll.scrollTop, initial);
  return result;
}

test('the emitted expression traverses the actual scroll ancestor, measures only motion and restores position', async () => {
  const sample = await simulate();
  const summary = summarizeRaf(sample);
  assert.equal(summary.status, 'sampled');
  assert.ok(summary.topHits > 2 && summary.bottomHits > 2);
  assert.ok(summary.durationMs >= 30000 && summary.durationMs < 30016);
  assert.equal(summary.p95Ms, 16);
  assert.equal(summary.p99Ms, 16);
  assert.equal(summary.maxMs, 83);
  assert.equal(summary.longOver50Ms, 1);
  assert.equal(summary.droppedFrames, 'unavailable');
  assert.equal(summarizeRaf(await simulate({ videos: 0 })).status, 'partial');
});

test('offline CLI replays numeric JSON only and fails closed on invalid input', async () => {
  const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'raf-replay-'));
  const file = path.join(temp, 'sample.json');
  const run = () => spawnSync(process.execPath, [require.resolve('./muse-raf.cjs'), '--replay', file],
    { windowsHide: true, encoding: 'utf8' });
  try {
    const sample = await simulate();
    fs.writeFileSync(file, '\uFEFF' + JSON.stringify(sample));
    const replay = run();
    assert.equal(replay.status, 0);
    assert.deepEqual(JSON.parse(replay.stdout), summarizeRaf(sample));
    fs.writeFileSync(file, 'private fixture');
    const invalid = run();
    assert.equal(invalid.status, 1);
    assert.ok(!invalid.stderr.includes('private fixture'));
  } finally {
    fs.rmSync(file, { force: true });
    fs.rmdirSync(temp);
  }
});

test('nearest-rank P95/P99, strict >50 and no echo of raw data', () => {
  const sample = { status: 'sampled', topHits: 1, bottomHits: 1, extra: 'private fixture',
    content: { turns: 24, textBlocks: 24, images: 4, videos: 1, listItems: 22, text: 'private fixture' },
    intervalsMs: [130, 60, 51, 50, 50, 49, ...Array(94).fill(16)] };
  const summary = summarizeRaf(sample);
  assert.equal(summary.p95Ms, 49);
  assert.equal(summary.p99Ms, 60);
  assert.equal(summary.maxMs, 130);
  assert.equal(summary.longOver50Ms, 3);
  assert.equal(summary.status, 'partial');
  assert.ok(!JSON.stringify(summary).includes('private fixture'));
  for (const values of [[], [1, null], [1, NaN], [0], [Infinity], [-17], ['16'], Array(12001).fill(16)]) {
    assert.equal(summarizeRaf({ ...sample, intervalsMs: values }).longOver50Ms, 'unavailable');
  }
  assert.equal(summarizeRaf({ ...sample, topHits: 9 }).status, 'unavailable');
});

for (const [reason, options] of [
  ['wrong-context', { hostname: 'notmuse.ai' }], ['short-log', { turns: 19 }], ['short-scroll-range', { height: 4100 }],
  ['busy', { busy: true }], ['bad-clock', { frozen: true }], ['timeout', { timeout: true }],
  ['page-changed', { detach: true }], ['no-travel', { stuck: true }], ['hidden', { hidden: true }]
]) {
  test('ineligible or interrupted rAF sample: ' + reason, async () => {
    const sample = await simulate(options);
    assert.deepEqual(sample, { status: 'unavailable', reason });
    assert.equal(summarizeRaf(sample).p95Ms, 'unavailable');
  });
}
