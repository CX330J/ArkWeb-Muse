'use strict';

// Execute the production media payload with deterministic DOM/events.
// SOURCE_COMMIT=<full-or-abbreviated-SHA> reads a fixed baseline with git show;
// it never checks out files or substitutes a repaired payload.
// Counts below are executed operations, not rendering time or frame rate.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { execFileSync } = require('node:child_process');
const ts = require(process.argv[2] || path.join(
  process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const repo = path.resolve(__dirname, '..');
const relativeSource = 'entry/src/main/ets/web/WebEnhancementScripts.ets';
const sourceCommit = process.env.SOURCE_COMMIT || '';
let passed = 0;
let failed = 0;

function test(name, run) {
  try {
    run();
    passed++;
    console.log('PASS ' + name);
  } catch (error) {
    failed++;
    console.error('FAIL ' + name + ': ' + error.message);
  }
}

function loadProductionPayload() {
  if (sourceCommit) assert.match(sourceCommit, /^[0-9a-f]{7,40}$/i, 'SOURCE_COMMIT must be a commit SHA');
  const source = sourceCommit
    ? execFileSync('git', ['show', sourceCommit + ':' + relativeSource], {
      cwd: repo, encoding: 'utf8', maxBuffer: 1024 * 1024
    })
    : fs.readFileSync(path.join(repo, relativeSource), 'utf8');
  const ast = ts.createSourceFile(relativeSource, source, ts.ScriptTarget.Latest, true);
  // These two exact production declarations are self-contained. Extracting them
  // avoids loading ArkWeb/native modules into Node and preserves the real wrapper.
  const declarations = ast.statements.filter(node =>
    (ts.isFunctionDeclaration(node) && node.name?.text === 'withDomLifetime') ||
    (ts.isVariableStatement(node) && node.declarationList.declarations.some(
      item => item.name.getText(ast) === 'OFFSCREEN_MEDIA_PAUSER_JS')));
  assert.equal(declarations.length, 2, 'production lifetime wrapper and media export exist');
  const compiled = ts.transpileModule(declarations.map(node => node.getText(ast)).join('\n'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const loaded = { exports: {} };
  vm.runInNewContext(compiled, { module: loaded, exports: loaded.exports });
  assert.equal(typeof loaded.exports.OFFSCREEN_MEDIA_PAUSER_JS, 'string');
  return loaded.exports.OFFSCREEN_MEDIA_PAUSER_JS;
}

function makeVideo(extra = {}) {
  const stats = { protectionQueries: 0, pauses: 0, plays: 0 };
  const video = {
    nodeType: 1, tagName: 'VIDEO', isConnected: true,
    paused: false, ended: false, muted: true, autoplay: true, loop: true,
    controls: false, duration: 30, currentTime: 0, streaming: false, stats,
    closest(selector) {
      if (selector === 'video') return this;
      stats.protectionQueries++;
      return this.streaming ? { streaming: true } : null;
    },
    querySelectorAll: () => [],
    pause() { stats.pauses++; this.paused = true; },
    play() { stats.plays++; this.paused = false; return Promise.resolve(); },
    ...extra
  };
  return video;
}

function makeFixture(payload, videos = []) {
  const listeners = new Set();
  const tasks = new Map();
  const mutations = [];
  const intersections = [];
  let sequence = 0;
  function target(extra) {
    const capture = options => options === true || options?.capture === true;
    const find = (type, callback, options) => [...listeners].find(item =>
      item.owner === owner && item.type === type && item.callback === callback &&
      item.capture === capture(options));
    const owner = {
      addEventListener(type, callback, options) {
        if (!find(type, callback, options)) {
          listeners.add({ owner, type, callback, capture: capture(options), once: options?.once === true });
        }
      },
      removeEventListener(type, callback, options) { listeners.delete(find(type, callback, options)); },
      ...extra
    };
    return owner;
  }
  class Mutation {
    constructor(callback) { this.callback = callback; this.targets = new Map(); mutations.push(this); }
    observe(node, options) { this.targets.set(node, options); }
    disconnect() { this.targets.clear(); }
  }
  class Intersection {
    constructor(callback, options) {
      this.callback = callback; this.options = options; this.targets = new Map(); intersections.push(this);
    }
    observe(node, options) { this.targets.set(node, options); }
    unobserve(node) { this.targets.delete(node); }
    disconnect() { this.targets.clear(); }
  }
  const root = {
    nodeType: 1, tagName: 'HTML', isConnected: true,
    querySelectorAll(selector) { return selector === 'video' ? videos : []; },
    contains(node) { return videos.includes(node); }
  };
  const document = target({
    documentElement: root, readyState: 'complete', hidden: false,
    activeElement: null, pictureInPictureElement: null, fullscreenElement: null
  });
  const window = target({ MutationObserver: Mutation, IntersectionObserver: Intersection });
  const context = vm.createContext({
    window, document, location: { hostname: 'muse.ai' },
    MutationObserver: Mutation, IntersectionObserver: Intersection,
    setTimeout(callback) { const id = ++sequence; tasks.set(id, callback); return id; },
    clearTimeout(id) { tasks.delete(id); }
  });
  const inject = () => vm.runInContext(payload, context);
  inject();
  assert.equal(mutations.length, 1, 'one production mutation observer');
  assert.equal(intersections.length, 1, 'one production intersection observer');
  const mo = mutations[0];
  const io = intersections[0];
  assert.equal(mo.targets.has(root), true, 'production observes the document');
  assert.equal(io.options.rootMargin, '240px');
  assert.equal(io.options.threshold, 0);
  function emit(owner, type, event = {}) {
    for (const item of [...listeners]) {
      if (!listeners.has(item) || item.owner !== owner || item.type !== type) continue;
      if (item.once) listeners.delete(item);
      item.callback.call(owner, event);
    }
  }
  function resetStats() {
    for (const video of videos) {
      video.stats.protectionQueries = 0;
      video.stats.pauses = 0;
      video.stats.plays = 0;
    }
  }
  function offscreen(list = videos) {
    io.callback(list.map(target => ({ target, isIntersecting: false })));
  }
  function visible(list = videos) {
    io.callback(list.map(target => ({ target, isIntersecting: true })));
  }
  function flushTasks() {
    const pending = [...tasks.values()];
    tasks.clear();
    for (const callback of pending) callback();
  }
  return {
    videos, document, window, root, mo, io, mutations, intersections, listeners, tasks,
    emit, resetStats, offscreen, visible, flushTasks, inject
  };
}

function attributeRecords(count = 64) {
  const unrelated = { nodeType: 1, tagName: 'DIV', isConnected: true, contains: () => false };
  return Array.from({ length: count }, () => ({
    type: 'attributes', target: unrelated, attributeName: 'data-status',
    addedNodes: [], removedNodes: []
  }));
}

function childRecord(target, addedNodes = [], removedNodes = []) {
  return { type: 'childList', target, addedNodes, removedNodes };
}

function assertAtMostOneProtectionQuery(videos, label) {
  const excess = videos.map((video, index) => ({ index, queries: video.stats.protectionQueries }))
    .filter(item => item.queries > 1);
  assert.equal(excess.length, 0, label + ': each video is protected at most once per callback; ' +
    JSON.stringify(excess.slice(0, 3)));
}

function loopBoundary(fixture, video) {
  video.currentTime = 2;
  fixture.emit(fixture.document, 'timeupdate', { target: video });
  video.currentTime = 0.1;
  fixture.emit(fixture.document, 'timeupdate', { target: video });
}

function protect(fixture, video, mode) {
  if (mode === 'streaming') video.streaming = true;
  else if (mode === 'user') fixture.emit(fixture.document, 'pointerdown', { target: video, isTrusted: true });
  else if (mode === 'fullscreen') fixture.document.fullscreenElement = video;
  else if (mode === 'PiP') fixture.document.pictureInPictureElement = video;
  else assert.fail('unsupported protection mode');
}

function main() {
  const payload = loadProductionPayload();

  for (const hidden of [false, true]) {
    test('64 attribute records protect each of 128 paused videos at most once per batch; hidden=' + hidden, () => {
      const videos = Array.from({ length: 128 }, () => makeVideo());
      const f = makeFixture(payload, videos);
      f.offscreen();
      assert.ok(videos.every(video => video.paused));
      f.document.hidden = hidden;
      for (let batch = 0; batch < 2; batch++) {
        f.resetStats();
        f.mo.callback(attributeRecords());
        assertAtMostOneProtectionQuery(videos, 'batch ' + batch);
        assert.equal(videos.reduce((total, video) => total + video.stats.protectionQueries, 0), 0,
          'unrelated streaming mutations do not scan tracked media');
        assert.ok(videos.every(video => video.paused && video.stats.plays === 0));
      }
    });
  }

  test('mixed childList/attribute batch removes stale media, enrolls additions and coalesces protection', () => {
    const videos = Array.from({ length: 4 }, () => makeVideo());
    const f = makeFixture(payload, videos);
    f.offscreen();
    const removed = videos[0];
    removed.isConnected = false;
    videos[1].streaming = true;
    const added = makeVideo();
    const subtree = { nodeType: 1, tagName: 'DIV', querySelectorAll: () => [added] };
    f.resetStats();
    const attributes = attributeRecords();
    f.mo.callback([
      attributes[0], childRecord(f.root, [], [removed]),
      ...attributes.slice(1, 32).map(record => ({ ...record, target: videos[1] })),
      childRecord(f.root, [subtree]),
      ...attributes.slice(32)
    ]);
    assertAtMostOneProtectionQuery(videos, 'mixed batch');
    assert.equal(f.io.targets.has(removed), false);
    assert.equal(removed.stats.plays, 0, 'detached media is not resumed');
    assert.equal(f.io.targets.has(added), true, 'new nested video is observed');
    assert.equal(videos[1].paused, false);
    assert.equal(videos[1].stats.plays, 1, 'protected video is resumed once');
    assert.ok(videos.slice(2).every(video => video.paused));
    f.offscreen([added]);
    assert.equal(added.paused, true, 'new media keeps offscreen pausing behavior');
  });

  test('attribute protection restores only eligible owned pauses and calls play once across batches', () => {
    const videos = [makeVideo(), makeVideo(), makeVideo({ paused: true })];
    const f = makeFixture(payload, videos);
    f.offscreen();
    videos[0].streaming = true;
    videos[2].streaming = true;
    f.resetStats();
    f.mo.callback(attributeRecords(64).map(record => ({ ...record, target: videos[0] })));
    f.mo.callback(attributeRecords(1).map(record => ({ ...record, target: videos[2] })));
    assert.deepEqual(videos.map(video => video.paused), [false, true, true]);
    assert.deepEqual(videos.map(video => video.stats.plays), [1, 0, 0]);
    f.mo.callback(attributeRecords(64).map(record => ({ ...record, target: f.root })));
    assert.deepEqual(videos.map(video => video.stats.plays), [1, 0, 0],
      'later attributes cannot replay a restored or preexisting pause');
  });

  test('restoring adjacent protected entries while iterating paused does not skip later videos', () => {
    const videos = Array.from({ length: 32 }, () => makeVideo());
    const f = makeFixture(payload, videos);
    f.offscreen();
    for (const video of videos) video.streaming = true;
    f.resetStats();
    f.mo.callback(attributeRecords(64).map(record => ({ ...record, target: f.root })));
    assert.ok(videos.every(video => !video.paused && video.stats.plays === 1),
      'every protected entry is resumed once even though resume removes it from paused');
    assertAtMostOneProtectionQuery(videos, 'adjacent protected entries');
    f.mo.callback(attributeRecords());
    assert.ok(videos.every(video => video.stats.plays === 1));
  });

  test('childList-only batches do not requery protection for existing paused videos', () => {
    const videos = Array.from({ length: 32 }, () => makeVideo());
    const f = makeFixture(payload, videos);
    f.offscreen();
    const text = { nodeType: 3 };
    const subtree = { nodeType: 1, tagName: 'P', querySelectorAll: () => [] };
    f.resetStats();
    f.mo.callback(Array.from({ length: 64 }, () => childRecord(f.root, [text, subtree])));
    assert.equal(videos.reduce((total, video) => total + video.stats.protectionQueries, 0), 0);
    assert.ok(videos.every(video => video.paused && video.stats.plays === 0));
  });

  test('detached paused videos are unobserved before attributes and never replayed on unload', () => {
    const removed = makeVideo();
    const f = makeFixture(payload, [removed]);
    f.offscreen();
    removed.isConnected = false;
    removed.streaming = true;
    f.resetStats();
    f.mo.callback([childRecord(f.root, [], [removed]), ...attributeRecords()]);
    assert.equal(f.io.targets.has(removed), false);
    assert.equal(removed.stats.protectionQueries, 0);
    assert.equal(removed.stats.plays, 0);
    f.emit(f.window, 'pagehide', { persisted: false });
    f.flushTasks();
    assert.equal(removed.stats.plays, 0);
    assert.equal(f.io.targets.size + f.mo.targets.size, 0);
  });

  for (const mode of ['streaming', 'user', 'fullscreen', 'PiP']) {
    test(mode + ' video keeps playing and looping across a visible timeupdate rewind', () => {
      const video = makeVideo();
      const f = makeFixture(payload, [video]);
      f.visible();
      protect(f, video, mode);
      f.resetStats();
      loopBoundary(f, video);
      assert.equal(video.stats.pauses, 0, 'protected playback cannot be stopped at a loop boundary');
      assert.equal(video.paused, false);
      assert.equal(video.loop, true, 'protection preserves the page loop setting');
    });
  }

  test('ordinary progressing timeupdate events avoid protection queries and keep playback', () => {
    const video = makeVideo();
    const f = makeFixture(payload, [video]);
    f.visible();
    f.resetStats();
    for (const currentTime of [0.1, 0.8, 1.5, 2.1]) {
      video.currentTime = currentTime;
      f.emit(f.document, 'timeupdate', { target: video });
    }
    assert.equal(video.stats.protectionQueries, 0, 'only a terminating rewind needs a protection query');
    assert.equal(video.stats.pauses, 0);
    assert.equal(video.loop, true);
  });

  test('ordinary decorative looping video still stops after a visible loop boundary', () => {
    const video = makeVideo();
    const f = makeFixture(payload, [video]);
    f.visible();
    f.resetStats();
    loopBoundary(f, video);
    assert.equal(video.stats.pauses, 1);
    assert.equal(video.paused, true);
    assert.equal(video.loop, false);
  });

  // The production ended listener is another intervention point. These tests
  // execute its contract directly; they do not claim looping media naturally
  // produces a browser ended event.
  for (const mode of ['streaming', 'user', 'fullscreen', 'PiP']) {
    test(mode + ' video is protected when the ended intervention listener runs', () => {
      const video = makeVideo();
      const f = makeFixture(payload, [video]);
      f.visible();
      protect(f, video, mode);
      f.resetStats();
      f.emit(f.document, 'ended', { target: video });
      assert.equal(video.stats.pauses, 0);
      assert.equal(video.paused, false);
      assert.equal(video.loop, true);
    });
  }

  test('ordinary decorative video keeps the existing ended intervention', () => {
    const video = makeVideo();
    const f = makeFixture(payload, [video]);
    f.visible();
    f.resetStats();
    f.emit(f.document, 'ended', { target: video });
    assert.equal(video.stats.pauses, 1);
    assert.equal(video.loop, false);
  });

  test('two BFCache visits restore both observers, additions and attribute handling without reinjection leaks', () => {
    const initial = makeVideo();
    const preexisting = makeVideo({ paused: true });
    const videos = [initial, preexisting];
    const f = makeFixture(payload, videos);
    const observers = [...f.mutations, ...f.intersections];
    const listeners = [...f.listeners];
    for (let visit = 0; visit < 2; visit++) {
      initial.streaming = false;
      f.offscreen();
      assert.equal(initial.paused, true);
      f.emit(f.window, 'pagehide', { persisted: true });
      assert.ok(observers.every(observer => observer.targets.size === 0));
      f.resetStats();
      f.mo.callback(attributeRecords(64).map(record => ({ ...record, target: initial })));
      assert.equal(initial.stats.protectionQueries, 0, 'suspended callbacks perform no media work');
      assert.equal(initial.stats.plays, 0);
      f.emit(f.window, 'pageshow', { persisted: true });
      assert.ok(videos.every(video => f.io.targets.has(video)));
      assert.equal(f.mo.targets.has(f.root), true);
      f.inject();
      assert.deepEqual([...f.mutations, ...f.intersections], observers);
      assert.deepEqual([...f.listeners], listeners);
      initial.streaming = true;
      f.mo.callback(attributeRecords(64).map(record => ({ ...record, target: initial })));
      assert.equal(initial.stats.plays, 1, 'attribute restoration works after BFCache');
      assert.equal(preexisting.paused, true, 'preexisting pause remains untouched');
      const added = makeVideo();
      videos.push(added);
      f.mo.callback([childRecord(f.root, [added])]);
      assert.equal(f.io.targets.has(added), true, 'new video is observed after restoration');
      f.offscreen([added]);
      assert.equal(added.paused, true);
    }
    f.emit(f.window, 'pagehide', { persisted: false });
    f.flushTasks();
    assert.ok(observers.every(observer => observer.targets.size === 0));
    assert.equal(f.listeners.size, 0);
    assert.equal(f.tasks.size, 0);
  });

  test('ordinary pagehide releases only owned connected pauses and prevents later restoration', () => {
    const owned = makeVideo();
    const preexisting = makeVideo({ paused: true });
    const f = makeFixture(payload, [owned, preexisting]);
    f.offscreen();
    f.resetStats();
    f.emit(f.window, 'pagehide', { persisted: false });
    assert.equal(owned.paused, true, 'unloading does not restart media just to release an owned pause');
    assert.equal(owned.stats.plays, 0);
    assert.equal(preexisting.paused, true);
    assert.equal(preexisting.stats.plays, 0);
    f.flushTasks();
    f.emit(f.window, 'pageshow', { persisted: true });
    assert.equal(f.mo.targets.size + f.io.targets.size, 0);
    assert.equal(f.listeners.size, 0);
    assert.equal(f.tasks.size, 0);
  });

  test('background hides both observers, pauses eligible playback and resumes observation on return', () => {
    const decorative = makeVideo();
    const streaming = makeVideo({ streaming: true });
    const f = makeFixture(payload, [decorative, streaming]);
    f.visible();
    f.resetStats();
    f.document.hidden = true;
    f.emit(f.document, 'visibilitychange');
    assert.equal(f.mo.targets.size, 0, 'streaming observer disconnects while hidden');
    assert.equal(f.io.targets.size, 0, 'intersection observer disconnects while hidden');
    assert.equal(decorative.paused, true, 'eligible visible autoplay media pauses in background');
    assert.equal(decorative.stats.pauses, 1);
    assert.equal(streaming.paused, false, 'streaming media is protected');
    f.resetStats();
    f.mo.callback(attributeRecords(1).map(record => ({ ...record, target: streaming })));
    assert.equal(streaming.stats.protectionQueries, 0, 'queued hidden callbacks do no work');

    f.document.hidden = false;
    f.emit(f.document, 'visibilitychange');
    assert.equal(f.io.targets.size, 2, 'tracked videos are reobserved after foreground return');
    assert.equal(f.mo.targets.has(f.root), true, 'streaming state observation resumes');
    f.visible();
    assert.equal(decorative.paused, false, 'foreground intersection resumes the owned pause');
    assert.equal(decorative.stats.plays, 1);
    assert.equal(streaming.stats.plays, 0);
  });
}

try {
  main();
} catch (error) {
  failed++;
  console.error('FAIL production payload setup: ' + error.message);
} finally {
  console.log('RESULT passed=' + passed + ' failed=' + failed +
    ' total=' + (passed + failed) + ' skipped=0 source=' + (sourceCommit || 'working-tree'));
  if (failed > 0) process.exitCode = 1;
}
