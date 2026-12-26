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
  const visible = () => {
    let left = 0, top = 0, right = innerWidth, bottom = innerHeight;
    for (let node = log; node; node = node.parentElement) {
      const style = getComputedStyle(node);
      if (style.visibility !== 'visible' || style.display === 'none' || style.contentVisibility === 'hidden' ||
          Number(style.opacity) === 0 || node.hidden || node.getAttribute?.('aria-hidden') === 'true') return false;
      if (node !== log && node === document.scrollingElement) continue;
      const rect = node.getBoundingClientRect();
      if (node === log || /hidden|clip|auto|scroll|overlay/.test(style.overflowX)) {
        left = Math.max(left, rect.left);
        right = Math.min(right, rect.right);
      }
      if (node === log || /hidden|clip|auto|scroll|overlay/.test(style.overflowY)) {
        top = Math.max(top, rect.top);
        bottom = Math.min(bottom, rect.bottom);
      }
    }
    if (!(right - left >= innerWidth / 2 && bottom - top >= innerHeight / 2)) return false;
    const hit = document.elementFromPoint?.((left + right) / 2, (top + bottom) / 2);
    return hit === log || (hit && log.contains(hit));
  };
  if (!visible()) return unavailable('log-not-visible');
  const busy = () => document.querySelector('dialog[open],[aria-modal=true],[data-is-streaming=true],[data-streaming=true],[data-message-status=streaming]');
  if (busy()) return unavailable('busy');
  const count = selector => log.querySelectorAll(selector).length;
  const selector = ['data-message-role', 'data-message-author-role', 'data-role']
    .map(key => `[${key}=user],[${key}=assistant]`).find(key => count(key));
  const messages = selector ? Array.from(log.querySelectorAll(selector)) : [];
  const turns = messages.length;
  const structure = () => ({ turns, textBlocks: count('p,pre'), images: count('img'), videos: count('video'), listItems: count('li') });
  const content = structure();
  if (turns < 20 || !content.textBlocks) return unavailable('short-log');
  const owner = () => {
    let node = log;
    while (node && node !== document.scrollingElement &&
        (!/^(auto|scroll|overlay)$/.test(getComputedStyle(node).overflowY) || node.scrollHeight <= node.clientHeight)) {
      node = node.parentElement;
    }
    return node;
  };
  const scroller = owner();
  if (!scroller || scroller.clientHeight <= 0 || scroller.scrollHeight < 6 * scroller.clientHeight) return unavailable('short-scroll-range');
  const height = scroller.scrollHeight;
  const viewport = scroller.clientHeight;
  const belongs = () => {
    if (owner() !== scroller || scroller.scrollHeight !== height || scroller.clientHeight !== viewport) return false;
    if (scroller === log) return true;
    const rect = log.getBoundingClientRect();
    const origin = scroller === document.scrollingElement ? 0 : scroller.getBoundingClientRect().top + (scroller.clientTop || 0);
    const offset = rect.top - origin + scroller.scrollTop;
    return Math.abs(offset) <= 1 && Math.abs(rect.height - height) <= 1;
  };
  if (!belongs()) return unavailable('unowned-range');
  const route = location.href;
  const identity = () => [log.getAttribute('data-conversation-id'), log.getAttribute('data-session-id')].map(value => value?.trim() || '');
  const session = identity();
  const messageId = node => node.getAttribute?.('data-message-id')?.trim();
  const ids = messages.map(messageId);
  if (!session.some(Boolean) && (ids.some(value => !value) || new Set(ids).size !== turns)) return unavailable('session-unverified');
  const sameSession = () => {
    if (!log.isConnected || !scroller.isConnected || route !== location.href || identity().some((value, index) => value !== session[index])) return false;
    const active = document.querySelectorAll('[role=log]');
    if (active.length !== 1 || active[0] !== log) return false;
    const current = log.querySelectorAll(selector);
    return current.length === turns && messages.every((node, index) => node === current[index] && messageId(node) === ids[index]);
  };
  const original = scroller.scrollTop;
  if (!Number.isFinite(original) || original < 0 || original > height - viewport) return unavailable('invalid-position');
  let requested = original;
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
        if (sameSession() && belongs()) {
          move(original);
          if (!Number.isFinite(scroller.scrollTop) || Math.abs(scroller.scrollTop - original) > 1) return resolve(unavailable('restore-failed'));
        } else if (result.status === 'sampled') return resolve(unavailable('page-changed'));
      } catch {
        return resolve(unavailable('restore-failed'));
      }
      resolve(result);
    }
    function step(stamp) {
      if (finished) return;
      try {
        if (document.hidden || !sameSession()) return finish(unavailable('page-changed'));
        const position = scroller.scrollTop;
        const limit = scroller.scrollHeight - scroller.clientHeight;
        if (!Number.isFinite(position) || position < 0 || position > limit) return finish(unavailable('invalid-position'));
        if (!visible()) return finish(unavailable('log-not-visible'));
        if (!belongs()) return finish(unavailable('unowned-range'));
        if (busy()) return finish(unavailable('busy'));
        if (!Number.isFinite(stamp) || stamp < 0 || stamp <= previousTime) return finish(unavailable('bad-clock'));
        if (previousTime !== undefined) {
          if ((position - previousPosition) * direction <= 0) return finish(unavailable('no-travel'));
          if (Math.abs(position - requested) > 1) return finish(unavailable('unowned-motion'));
          intervalsMs.push((Math.round(stamp * 1000) - Math.round(previousTime * 1000)) / 1000);
          if (direction < 0 && position <= 1) { topHits++; direction = 1; }
          if (direction > 0 && position >= limit - 1) { bottomHits++; direction = -1; }
        }
        if (stamp - start >= 30000) {
          const finalContent = structure();
          if (Object.keys(content).some(key => content[key] !== finalContent[key])) return finish(unavailable('content-changed'));
          return finish({ status: 'sampled', continuityVerified: true, content, intervalsMs, topHits, bottomHits });
        }
        if (intervalsMs.length >= 12000) return finish(unavailable('sample-limit'));
        previousTime = stamp;
        previousPosition = position;
        requested = Math.max(0, Math.min(limit, position + direction * Math.max(2, Math.round(scroller.clientHeight * 0.12))));
        move(requested);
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
  const complete = sample.continuityVerified === true && mixed && durationMs >= 30000 && durationMs <= 35000 && topHits >= 2 && bottomHits >= 2 && values.length >= 100;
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
