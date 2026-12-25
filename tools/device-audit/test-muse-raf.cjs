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
  const initial = options.short ? 0 : 440;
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
  const messages = Array.from({ length: options.turns ?? 60 }, () => ({}));
  const log = {
    isConnected: true, parentElement: scroll,
    getAttribute(key) {
      if (key === 'data-session-id' && options.secondId && ticks >= 4) return 'changed';
      if (key !== 'data-conversation-id' || options.noId) return null;
      return options.blankId ? '  ' : options.reuse && ticks >= 4 ? 'changed' : 'fixture';
    },
    contains: () => false,
    getBoundingClientRect: () => {
      const left = options.offscreen || (options.leave && ticks >= 4) ? -500 : options.sliver ? -399 : 0;
      const height = options.short ? 700 : scroll.scrollHeight;
      return { top: -scroll.scrollTop, bottom: height - scroll.scrollTop, height, width: 400, left, right: left + 400 };
    },
    querySelectorAll(selector) {
      const counts = { 'p,pre': 100, img: 8, video: options.removeMedia && ticks >= 4 ? 0 : options.videos ?? 2, li: 18 };
      return selector in counts ? { length: counts[selector] } : messages;
    }
  };
  const document = {
    hidden: false, scrollingElement: scroll,
    elementFromPoint: () => options.covered && ticks >= 4 ? {} : log,
    querySelectorAll: selector => selector === '[role=log]' ? [log] : [],
    querySelector: () => options.busy ? {} : null,
    addEventListener(name, listener) { visibility = listener; },
    removeEventListener(name, listener) { assert.equal(listener, visibility); visibility = null; }
  };
  const context = {
    document, location: { protocol: 'https:', hostname: options.hostname ?? 'app.muse.ai', href: 'fixture' }, innerHeight: 700, innerWidth: 400,
    getComputedStyle: node => ({ visibility: 'visible', overflowY: 'visible', opacity: options.transparent && node === scroll ? '0' : '1',
      display: options.hide && ticks >= 4 ? 'none' : 'block' }),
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
    if (ticks === 4 && options.route) context.location.href = 'changed';
    if (ticks === 4 && options.replace) messages[0] = {};
    if (ticks === 4 && options.range) scroll.scrollHeight += 900;
    if (ticks === 4 && options.interference) scroll.scrollTop -= 5;
    if (ticks === 4 && options.invalid) scroll.scrollTop = NaN;
    const callback = pending;
    pending = null;
    callback(stamp);
    stamp += options.frozen ? 0 : (ticks === 10 ? 83 : 16);
  }
  const result = JSON.parse(await output);
  assert.ok(!pending && !watchdog && !visibility);
  const changed = options.route || options.replace || options.reuse || options.range || options.secondId;
  if (options.invalid) assert.ok(Number.isNaN(scroll.scrollTop));
  else if (log.isConnected && !changed) assert.equal(scroll.scrollTop, initial);
  if (changed) assert.equal(ticks, 4);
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
  ['log-not-visible', { sliver: true }], ['log-not-visible', { covered: true }], ['content-changed', { removeMedia: true }],
  ['session-unverified', { blankId: true }], ['page-changed', { secondId: true }],
  ['unowned-motion', { interference: true }], ['invalid-position', { invalid: true }],
  ['log-not-visible', { offscreen: true }], ['log-not-visible', { transparent: true }], ['log-not-visible', { hide: true }],
  ['log-not-visible', { leave: true }], ['unowned-range', { short: true }], ['unowned-range', { range: true }],
  ['page-changed', { reuse: true }], ['page-changed', { replace: true }], ['page-changed', { route: true }], ['session-unverified', { noId: true }],
  ['page-changed', { detach: true }], ['no-travel', { stuck: true }], ['hidden', { hidden: true }]
]) {
  test('ineligible or interrupted rAF sample: ' + reason + ' ' + Object.keys(options)[0], async () => {
    const sample = await simulate(options);
    assert.deepEqual(sample, { status: 'unavailable', reason });
    assert.equal(summarizeRaf(sample).p95Ms, 'unavailable');
  });
}
