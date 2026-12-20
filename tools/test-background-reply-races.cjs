/* Execute the production notification observer with controlled DOM, hashing, and timers.
 * Usage: node tools/test-background-reply-races.cjs [path/to/typescript.js]
 */
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));

require.extensions['.ets'] = (module, filename) => {
  module._compile(ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText, filename);
};
const { WEB_BACKGROUND_REPLY_OBSERVER, WEB_UNREAD_REPLY_HELPERS } =
  require('../entry/src/main/ets/web/WebNotificationContent.ets');

const storageKey = '__museNotifyPendingTurn';

function chat(session, userText, replyText, replyId = 'assistant-1') {
  const turns = [];
  function add(role, id, text) {
    const node = {
      role,
      textContent: text,
      getAttribute: name => name === 'data-message-role' ? role : name === 'data-message-id' ? id : null,
      querySelector: () => null,
      querySelectorAll: () => [],
      compareDocumentPosition: other => turns.indexOf(other) > turns.indexOf(node) ? 4 : 2
    };
    turns.push(node);
    return node;
  }
  if (userText !== undefined) add('user', 'user-1', userText);
  const reply = replyText === undefined ? null : add('assistant', replyId, replyText);
  return {
    session,
    reply,
    add,
    isConnected: true,
    contains: node => turns.includes(node),
    getAttribute(name) { return name === 'data-session-id' ? this.session : null; },
    querySelectorAll(selector) {
      const roles = Array.from(selector.matchAll(/\[data-message-role="([^"]+)"\]/g), m => m[1]);
      return turns.filter(node => roles.includes(node.role));
    }
  };
}

function fixture({ href = 'https://muse.ai/thread/a', log = chat('a', 'Question', 'Partial answer') } = {}) {
  const listeners = new Map(), values = new Map(), timers = new Map();
  const jobs = [], posted = [], armed = [];
  const editor = { tagName: 'TEXTAREA', value: '', closest: () => null };
  const location = { href };
  let activeLog = log, background = true, nextRandom = 0, nextTimer = 0;
  const context = vm.createContext({
    window: {
      addEventListener() {},
      __museArmSideReceiver: (session, request) => armed.push({ session, request })
    },
    document: {
      readyState: 'loading',
      title: 'Muse',
      addEventListener: (name, callback) => listeners.set(name, callback),
      querySelector: selector => selector === '[role="log"]' ? activeLog : selector === 'textarea' ? editor : null
    },
    location,
    URL,
    TextEncoder,
    Uint8Array,
    Uint32Array,
    crypto: {
      getRandomValues(words) { words[0] = ++nextRandom; return words; },
      subtle: { digest: () => new Promise(resolve => jobs.push(resolve)) }
    },
    setTimeout: (callback, delay) => { timers.set(++nextTimer, { callback, delay }); return nextTimer; },
    clearTimeout: id => timers.delete(id),
    sessionStorage: {
      getItem: key => values.get(key) ?? null,
      setItem: (key, value) => values.set(key, value),
      removeItem: key => values.delete(key)
    },
    CHAT_PREVIEW_CHARS: 200,
    cachedAgentName: '',
    mainReplySession: '',
    contentBackground: () => background,
    mainChatPage: () => new URL(location.href).pathname === '/',
    readDomNodeText: node => node.textContent,
    clampText: (text, max) => text.slice(0, max),
    buildPayload: (title, body, sessionId, { source, data }) => ({ ...data, source, title, body, sessionId }),
    post: payload => posted.push(payload)
  });
  vm.runInContext(`${WEB_UNREAD_REPLY_HELPERS}\n${WEB_BACKGROUND_REPLY_OBSERVER}`, context);
  return {
    jobs, armed, posted, timers, log, location,
    publish: () => vm.runInContext('publishRenderedReply()', context),
    bind: () => vm.runInContext('bindPendingSubmission()', context),
    resolve(index, byte = 1) {
      assert.equal(typeof jobs[index], 'function', 'expected a digest waiting in the production observer');
      jobs[index](Uint8Array.of(byte).buffer);
    },
    store(intent = {}) {
      const record = { before: '', at: Date.now(), salt: 'original', digest: '01', session: '', ...intent };
      values.set(storageKey, JSON.stringify(record));
      return record;
    },
    pending: () => JSON.parse(values.get(storageKey) ?? 'null'),
    setLog(value) { activeLog = value; },
    foreground() { background = false; },
    capture(text) {
      editor.value = text;
      return listeners.get('keydown')({ type: 'keydown', target: editor, isTrusted: true, key: 'Enter' });
    },
    runNextTimer() {
      const [id, timer] = timers.entries().next().value;
      timers.delete(id);
      return timer.callback();
    },
    replies: () => posted.filter(payload => !payload.replyPending)
  };
}

const invalidations = {
  'navigating from A to B': f => {
    f.location.href = 'https://muse.ai/thread/b';
    f.setLog(chat('b', 'Other question', 'Other reply'));
  },
  'replacing the log at the same URL': f => f.setLog(chat('a', 'Other question', 'Other reply')),
  'adding a later turn to the same log': f => {
    f.log.add('user', 'user-2', 'Later question');
    f.log.add('assistant', 'assistant-2', 'Later reply');
  },
  'changing the session on the same log and URL': f => { f.log.session = 'b'; },
  'returning to the foreground': f => f.foreground(),
  'replacing the pending intent': f => f.store({ salt: 'newer', digest: '02' })
};

for (const [name, invalidate] of Object.entries(invalidations)) {
  test(`an in-flight reply cannot register or publish after ${name}`, async () => {
    const f = fixture();
    f.store();
    const work = f.publish();
    invalidate(f);
    f.resolve(0);
    await work;
    assert.equal(f.posted.length, 0, 'a stale reply must not post pending registration or body');
    assert.deepEqual(f.armed, [], 'a stale reply must not start a side receiver');
  });
}

test('two real send callbacks completing out of order leave the newer captured intent', async () => {
  const f = fixture({ href: 'https://muse.ai/', log: chat('') });
  const first = f.capture('First question');
  const second = f.capture('Second question');
  f.resolve(1, 2);
  await second;
  const latest = f.pending();
  assert.ok(latest, 'the later valid submission is stored');
  f.resolve(0);
  await first;
  assert.deepEqual(f.pending(), latest);
});

test('a new send supersedes an old stored intent before its digest is ready', async () => {
  const f = fixture();
  const oldIntent = f.store({ session: 'a' });
  const oldReply = f.publish();
  const newCapture = f.capture('A new question while the prior reply is being checked');
  const postsDuringCapture = f.posted.length;
  const armsDuringCapture = f.armed.length;

  f.resolve(0);
  await oldReply;
  f.resolve(1, 2);
  await newCapture;

  assert.equal(f.posted.length, postsDuringCapture, 'old digest cannot publish over the newer send');
  assert.equal(f.armed.length, armsDuringCapture, 'old digest cannot replace the newer receiver');
  assert.notDeepEqual(f.pending(), oldIntent, 'the new capture must still be stored');
});

test('an old bind cannot register after the new bind finishes for a replaced log and intent', async () => {
  const f = fixture();
  f.store();
  const older = f.bind();
  f.setLog(chat('a', 'New question', 'New reply'));
  const latest = f.store({ salt: 'newer', digest: '02' });
  const newer = f.bind();
  f.resolve(1, 2);
  await newer;
  f.resolve(0);
  await older;
  assert.equal(f.posted.length, 1, 'only the current bind may post');
  assert.equal(f.posted[0].replyPending, true);
  assert.equal(f.posted[0].sessionId, 'a');
  assert.equal(f.armed.length, 1, 'only the current bind may subscribe');
  assert.deepEqual(f.pending(), latest);
});

test('an old bind with a failed match cannot leave a retry once a newer intent was bound', async () => {
  const f = fixture();
  f.store();
  const older = f.bind();
  f.setLog(chat('a', 'New question', 'New reply'));
  f.store({ salt: 'newer', digest: '02' });
  const newer = f.bind();
  f.resolve(1, 2);
  await newer;
  f.resolve(0, 3);
  await older;
  assert.equal(f.posted.length, 1);
  assert.equal(f.timers.size, 0, 'a superseded bind cannot install another retry');
});

test('a live intent can retry on its newly mounted thread after the first bind becomes stale', async () => {
  const f = fixture({ log: chat('a', 'First question') });
  f.store();
  const firstBind = f.bind();
  f.location.href = 'https://muse.ai/thread/first-thread';
  f.setLog(chat('first-thread', 'First question'));
  f.resolve(0);
  await firstBind;
  assert.equal(f.posted.length, 0, 'the first route must not receive the pending registration');

  assert.equal(f.timers.size, 1);
  const retry = f.runNextTimer();
  f.resolve(1);
  await retry;
  assert.deepEqual(f.armed.map(item => item.session), ['first-thread']);
  assert.equal(f.posted[0].sessionId, 'first-thread');
});

test('overlapping replies publish the current body once when the digests finish', async () => {
  const f = fixture();
  f.store();
  const first = f.publish();
  f.log.reply.textContent = 'A longer partial answer';
  const second = f.publish();
  f.log.reply.textContent = 'Latest answer produced during the digest';
  for (let i = f.jobs.length - 1; i >= 0; i--) {
    f.resolve(i);
    await Promise.resolve();
  }
  await Promise.all([first, second]);
  const replies = f.replies();
  assert.deepEqual(replies.map(payload => [payload.contentStage, payload.body]),
    [['preview', 'Latest answer produced during the digest']]);
  assert.equal(f.armed.length, 1);
});

test('updating an existing reply to final does not clear the next submission', async () => {
  const f = fixture();
  f.store();
  const preview = f.publish();
  f.resolve(0);
  await preview;
  const latest = f.store({ salt: 'next-send', before: 'assistant-1', digest: '02', session: 'a' });
  f.log.reply.textContent = 'Final answer to the first question';
  await f.publish();
  assert.equal(f.replies().at(-1).contentStage, 'final');
  assert.deepEqual(f.pending(), latest);
});

test('first capture without a session follows the new thread and keeps preview then final', async () => {
  const f = fixture({ href: 'https://muse.ai/', log: chat('') });
  const sent = f.capture('Question that creates a thread');
  f.resolve(0);
  await sent;
  assert.deepEqual(f.armed, [], 'the pre-navigation page does not have a session yet');

  f.location.href = 'https://muse.ai/thread/first-thread';
  const thread = chat('first-thread', 'Question that creates a thread', 'First preview');
  f.setLog(thread);
  const preview = f.publish();
  f.resolve(1);
  await preview;
  thread.reply.textContent = 'Final content';
  await f.publish();
  await f.publish();

  const registrations = f.posted.filter(payload => payload.replyPending);
  assert.equal(registrations.length, 1);
  assert.equal(registrations[0].sessionId, 'first-thread');
  assert.deepEqual(f.armed.map(item => item.session), ['first-thread']);
  assert.deepEqual(f.replies().map(p => [p.sessionId, p.messageId, p.contentStage, p.body]), [
    ['first-thread', 'assistant-1', 'preview', 'First preview'],
    ['first-thread', 'assistant-1', 'final', 'Final content']
  ]);
});
