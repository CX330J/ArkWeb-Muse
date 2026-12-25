'use strict';

const fs = require('node:fs');
const { UNAVAILABLE, percentile } = require('./audit_lib.cjs');

async function probe() {
  const unavailable = reason => ({ status: 'unavailable', reason });
  if (typeof document === 'undefined' || typeof requestAnimationFrame !== 'function' ||
      location.protocol !== 'https:' || !/(^|\.)muse\.ai$/i.test(location.hostname)) return unavailable('wrong-context');
  const logs = document.querySelectorAll('[role=log]');
  if (document.hidden || logs.length !== 1) return unavailable('no-single-visible-log');
  const log = logs[0];
  const rect = log.getBoundingClientRect();
  if (rect.width <= 0 || rect.bottom <= 0 || rect.top >= innerHeight || rect.height <= 0 ||
      getComputedStyle(log).visibility !== 'visible') return unavailable('log-not-visible');
  const busy = () => document.querySelector('dialog[open],[aria-modal=true],[data-is-streaming=true],[data-streaming=true],[data-message-status=streaming]');
  if (busy()) return unavailable('busy');
  const count = selector => log.querySelectorAll(selector).length;
  const turns = count('[data-message-role=user],[data-message-role=assistant]') ||
    count('[data-message-author-role=user],[data-message-author-role=assistant]') || count('[data-role=user],[data-role=assistant]');
  const content = { turns, textBlocks: count('p,pre'), images: count('img'), videos: count('video'), listItems: count('li') };
  if (turns < 20 || !content.textBlocks) return unavailable('short-log');
  let scroller = log;
  while (scroller && scroller !== document.scrollingElement &&
      (!/^(auto|scroll|overlay)$/.test(getComputedStyle(scroller).overflowY) || scroller.scrollHeight <= scroller.clientHeight)) {
    scroller = scroller.parentElement;
  }
  if (!scroller || scroller.clientHeight <= 0 || scroller.scrollHeight < 6 * scroller.clientHeight) return unavailable('short-scroll-range');
  const original = scroller.scrollTop;
  const intervalsMs = [];
  let topHits = 0;
  let bottomHits = 0;
  let previousTime;
  let previousPosition = original;
  let direction = original > 1 ? -1 : 1;
  const move = top => scroller.scrollTo({ top, behavior: 'instant' });
  return new Promise(resolve => {
    let frame;
    let finished = false;
    const timeout = setTimeout(() => finish(unavailable('timeout')), 35000);
    const onHidden = () => { if (document.hidden) finish(unavailable('hidden')); };
    document.addEventListener('visibilitychange', onHidden);
    function finish(result) {
      if (finished) return;
      finished = true;
      clearTimeout(timeout);
      cancelAnimationFrame(frame);
      document.removeEventListener('visibilitychange', onHidden);
      try {
        if (log.isConnected && scroller.isConnected) move(original);
      } catch {
        return resolve(unavailable('restore-failed'));
      }
      resolve(result);
    }
    function step(stamp) {
      if (finished) return;
      try {
        if (document.hidden || !log.isConnected || !scroller.isConnected) return finish(unavailable('page-changed'));
        if (!Number.isFinite(stamp) || stamp < 0 || stamp <= previousTime) return finish(unavailable('bad-clock'));
        const position = scroller.scrollTop;
        const limit = scroller.scrollHeight - scroller.clientHeight;
        if (previousTime !== undefined) {
          if ((position - previousPosition) * direction <= 0) return finish(unavailable('no-travel'));
          intervalsMs.push((Math.round(stamp * 1000) - Math.round(previousTime * 1000)) / 1000);
          if (direction < 0 && position <= 1) { topHits++; direction = 1; }
          if (direction > 0 && position >= limit - 1) { bottomHits++; direction = -1; }
        }
        if (intervalsMs.length % 30 === 0 || stamp - start >= 30000) {
          if (busy()) return finish(unavailable('busy'));
          const active = document.querySelectorAll('[role=log]');
          if (active.length !== 1 || active[0] !== log) return finish(unavailable('page-changed'));
        }
        if (stamp - start >= 30000) {
          return finish({ status: 'sampled', content, intervalsMs, topHits, bottomHits });
        }
        if (intervalsMs.length >= 12000) return finish(unavailable('sample-limit'));
        previousTime = stamp;
        previousPosition = position;
        move(Math.max(0, Math.min(limit, position + direction * Math.max(2, Math.round(scroller.clientHeight * 0.12)))));
        frame = requestAnimationFrame(step);
      } catch {
        finish(unavailable('probe-error'));
      }
    }
    let start;
    frame = requestAnimationFrame(stamp => { start = stamp; step(stamp); });
  });
}

function summarizeRaf(sample) {
  const empty = { source: 'Web requestAnimationFrame during programmatic scroll', status: UNAVAILABLE,
    p95Ms: UNAVAILABLE, p99Ms: UNAVAILABLE, maxMs: UNAVAILABLE, longOver50Ms: UNAVAILABLE, droppedFrames: UNAVAILABLE };
  const values = sample?.intervalsMs;
  if (sample?.status !== 'sampled' || !Array.isArray(values) || !values.length || values.length > 12000 ||
      !values.every(value => Number.isFinite(value) && value > 0 && value <= 35000)) return empty;
  const counts = {};
  for (const key of ['turns', 'textBlocks', 'images', 'videos', 'listItems']) {
    const value = sample.content?.[key];
    if (!Number.isSafeInteger(value) || value < 0) return empty;
    counts[key] = value;
  }
  const { topHits, bottomHits } = sample;
  if (![topHits, bottomHits].every(value => Number.isSafeInteger(value) && value >= 0) ||
      topHits + bottomHits > values.length || Math.abs(topHits - bottomHits) > 1) return empty;
  const durationMs = Math.round(values.reduce((sum, value) => sum + value, 0) * 1000) / 1000;
  const mixed = counts.turns >= 20 && counts.textBlocks > 0 && counts.images > 0 && counts.videos > 0 && counts.listItems >= 10;
  const complete = mixed && durationMs >= 30000 && durationMs <= 35000 && topHits >= 2 && bottomHits >= 2 && values.length >= 100;
  return { ...empty, status: complete ? 'sampled' : 'partial', content: counts, topHits, bottomHits, durationMs,
    mixedStructure: mixed, intervals: values.length, p95Ms: percentile(values, 0.95), p99Ms: percentile(values, 0.99),
    maxMs: Math.max(...values), longOver50Ms: values.filter(value => value > 50).length };
}

function probeExpression() {
  return `(${probe.toString()})().then(sample => JSON.stringify(sample))`;
}

module.exports = { probeExpression, summarizeRaf };

if (require.main === module) {
  const [action, file] = process.argv.slice(2);
  if (action === '--print-probe') {
    console.log(probeExpression());
  } else if (action === '--replay' && file) {
    try {
      const stat = fs.statSync(file);
      if (!stat.isFile() || stat.size > 512000) throw Error();
      const summary = summarizeRaf(JSON.parse(fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '')));
      console.log(JSON.stringify(summary, null, 2));
      if (summary.status !== 'sampled') process.exitCode = 1;
    } catch {
      console.error('Invalid rAF sample file');
      process.exitCode = 1;
    }
  } else {
    console.error('Usage: node muse-raf.cjs --print-probe | --replay <sample.json>');
    process.exitCode = 2;
  }
}
