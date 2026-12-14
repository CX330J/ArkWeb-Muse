/* Execute the actual injected JavaScript and native pure models with fixtures.
 * No network, account data, or notification bodies are logged.
 * Usage: node tools/test-notification-content.cjs [path/to/typescript.js]
 */
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const Module = require('node:module');
const ts = require(process.argv[2] ||
  path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
    'tools/ohpm/node_modules/typescript/lib/typescript.js'));
require.extensions['.ets'] = (module, filename) => {
  const result = ts.transpileModule(fs.readFileSync(filename, 'utf8'), {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  });
  module._compile(result.outputText, filename);
};
const originalLoad = Module._load;
Module._load = function (name, parent, isMain) {
  if (name === '@kit.ArkWeb') return { webview: {} };
  return originalLoad.call(this, name, parent, isMain);
};
const root = path.resolve(__dirname, '../entry/src/main/ets');
const {
  WEB_NOTIFICATION_BRIDGE_JS: script,
  WEB_NOTIFICATION_BRIDGE_ERROR_LIMIT: bridgeErrorLimit
} = require(path.join(root, 'web/WebEnhancementScripts.ets'));
const models = require(path.join(root, 'core/notifications/NotificationModels.ets'));
let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}
function fixture({ hidden = true, foreground = false, nodes = [], identity = '', scriptOverride = script } = {}) {
  const emitted = [], timers = [], reads = { dom: 0, foreground: 0, clones: 0 };
  const observers = new Map();
  class WS {
    listeners = [];
    addEventListener(name, callback) {
      this.listeners.push(callback);
      this.onmessage = event => this.listeners.slice().forEach(listener => listener(event));
    }
    removeEventListener(name, callback) { this.listeners = this.listeners.filter(listener => listener !== callback); }
    frame(data) { this.onmessage({ data: typeof data === 'object' ? JSON.stringify(data) : data }); }
  }
  const location = { hostname: 'muse.ai', href: 'https://muse.ai/chat/s1', origin: 'https://muse.ai' };
  const document = {
    hidden, title: 'Muse', readyState: 'complete', head: {},
    querySelector: () => null,
    querySelectorAll: () => { reads.dom++; return nodes; },
    addEventListener() {}
  };
  const win = {
    events: {},
    addEventListener(name, callback) {
      (this.events[name] ||= []).push(callback);
    },
    dispatchEvent(event) {
      for (const callback of this.events[event.type] || []) callback(event);
    },
    WebSocket: WS,
    fetch: () => Promise.resolve({
      ok: true, body: {}, headers: { get: () => null },
      clone() {
        reads.clones++;
        let done = false;
        return { body: { getReader: () => ({
          read: () => {
            if (done) return Promise.resolve({ done: true });
            done = true;
            return Promise.resolve({
              done: false, value: new TextEncoder().encode(JSON.stringify({ name: identity }))
            });
          },
          cancel: () => Promise.resolve()
        }) } };
      }
    }),
    museNotifyBridge: {
      notifyPayload: raw => emitted.push(JSON.parse(raw)), isEnabled: () => true,
      isForeground: () => { reads.foreground++; return foreground; }
    }
  };
  const context = vm.createContext({
    window: win, document, location, URL, Uint8Array, TextDecoder, MutationObserver: class {
      constructor(callback) { this.callback = callback; }
      observe(target) { this.target = target; observers.set(target, this.callback); }
      disconnect() { observers.delete(this.target); }
    },
    setTimeout: callback => { timers.push(callback); return timers.length; },
    clearTimeout: () => {}, Promise, Event: class { constructor(type) { this.type = type; } }
  });
  vm.runInContext(scriptOverride, context);
  const ws = new win.WebSocket('wss://muse.ai/test');
  return {
    win, ws, emitted, reads, timers, document, location, context, observers,
    setNativeForeground(value) {
      foreground = value;
      win.__museHostForeground = value;
      win.dispatchEvent({ type: 'muse-host-visibility' });
    }
  };
}
const message = (id, content) => ({ id, role: 'assistant', content: [{ type: 'text', text: content }] });
const done = (id, extra = {}) => ({
  event: 'delta.message_done', payload: {
    session_id: 's1', message_id: id, status: 'completed', ...extra
  }
});
function payload(overrides = {}) {
  return {
    eventId: 'e1', source: 'websocket', profileId: 'p1', sessionId: 's1',
    messageId: 'm1', title: 'Muse', body: '', url: '', kind: 'chat',
    silent: false, unreadCount: 0, timestamp: 1, ...overrides
  };
}
module.exports = { fixture, payload, models, root, message, done, script };
if (require.main === module) (async () => {
  await test('gateway sub-agent task lifecycle never becomes a second reply notification', () => {
    for (const foreground of [true, false]) {
      const f = fixture({ hidden: !foreground, foreground });
      for (const status of ['running', 'completed', 'failed', 'cancelled']) {
        f.ws.frame({ event: 'task.status', payload: { session_id: 's1',
          task_id: 'internal-task', agent_id: 'internal-agent', status,
          title: 'Internal worker', summary: 'Internal lifecycle detail' } });
      }
      assert.equal(f.emitted.length, 0, 'task.status belongs to gateway sub-agent state');
      if (!foreground) {
        f.ws.frame(done('reply', { text: 'The actual reply' }));
        assert.equal(f.emitted.length, 1);
        assert.equal(f.emitted[0].body, 'The actual reply');
      }
    }
    const explicit = fixture();
    new explicit.win.Notification('Scheduled task', { body: 'User-facing task result',
      data: { kind: 'task', sessionId: 's1' } });
    assert.equal(explicit.emitted.length, 1, 'explicit page notifications remain available');
  });
  await test('a fresh rendered reply produces a background notification without an unread title', () => {
    const f = fixture({ hidden: false, foreground: true });
    const makeTurn = (role, id, text) => ({
      innerText: text, getAttribute: key => key === 'data-message-role' ? role : key === 'data-message-id' ? id : '',
      closest: () => null, querySelectorAll: () => [], compareDocumentPosition: () => 4
    });
    const turns = [makeTurn('user', 'user-1', 'fixture question')];
    const log = { getAttribute: () => '', isConnected: true,
      querySelectorAll: selector => selector.includes('data-message-role') ? turns : [],
      contains: node => turns.includes(node) };
    f.document.querySelector = selector => selector === '[role="log"]' ? log : null;
    f.setNativeForeground(false);
    turns.push(makeTurn('assistant', 'reply-1', 'Actual rendered answer'));
    f.observers.get(log)();
    while (f.timers.length) f.timers.shift()();
    assert.equal(f.emitted.length, 1);
    assert.equal(f.emitted[0].body, 'Actual rendered answer');
    assert.equal(f.emitted[0].messageId, 'reply-1');
    f.setNativeForeground(true);
    assert.equal(f.observers.has(log), false);
  });
  await test('unread title uses only an assistant reply added after backgrounding', () => {
    const f = fixture({ hidden: false, foreground: true });
    function turn(role, text) {
      return { innerText: text, getAttribute: () => role, closest: () => null,
        querySelectorAll: () => [], compareDocumentPosition: () => 4 };
    }
    const outgoing = turn('user', 'private draft');
    const turns = [outgoing];
    const log = { querySelectorAll: () => turns, contains: node => turns.includes(node) };
    f.document.querySelector = selector => selector === '[role="log"]' ? log : null;
    f.setNativeForeground(false);
    turns.push(turn('assistant', 'Fresh reply'));
    vm.runInContext('Date.now = () => ' + (Date.now() + 10000), f.context);
    f.document.title = '(1) 聊天 - 测试助手';
    f.win.__museScheduleUnreadTitle();
    while (f.timers.length) f.timers.shift()();
    assert.equal(f.emitted.length, 1);
    assert.equal(f.emitted[0].body, 'Fresh reply');
    assert.equal(f.emitted[0].agentName, '测试助手');
    assert.equal(f.emitted[0].url, f.location.href);
  });
  await test('title count alone never copies a pre-existing reply or an outgoing turn', () => {
    const f = fixture({ hidden: false, foreground: true });
    const old = { innerText: 'old reply', getAttribute: () => 'assistant',
      closest: () => null, querySelectorAll: () => [], compareDocumentPosition: () => 4 };
    const log = { querySelectorAll: () => [old], contains: node => node === old };
    f.document.querySelector = selector => selector === '[role="log"]' ? log : null;
    f.setNativeForeground(false);
    vm.runInContext('Date.now = () => ' + (Date.now() + 10000), f.context);
    f.document.title = '(2) Chat - Agent';
    f.win.__museScheduleUnreadTitle();
    while (f.timers.length) f.timers.shift()();
    assert.equal(f.emitted.length, 1);
    assert.equal(f.emitted[0].body, '');
    assert.equal(f.emitted[0].url, '');
  });
  await test('title fallback alerts only on a new unread marker or an increasing count', () => {
    const f = fixture({ hidden: false, foreground: true });
    f.setNativeForeground(false);
    let now = Date.now() + 10000;
    const change = title => {
      vm.runInContext('Date.now = () => ' + now, f.context);
      f.document.title = title;
      f.win.__museScheduleUnreadTitle();
      while (f.timers.length) f.timers.shift()();
      now += 10000;
    };
    change('(3) Chat - Agent');
    assert.equal(f.emitted.length, 1);
    change('(2) Chat - Agent');
    change('(2) Chat - Renamed Agent');
    assert.equal(f.emitted.length, 1, 'reading or renaming a chat cannot announce an old unread reply');
    change('(4) Chat - Renamed Agent');
    assert.equal(f.emitted.length, 2, 'a later unread increase still alerts');
    change('Chat - Renamed Agent');
    change('(1) Chat - Renamed Agent');
    assert.equal(f.emitted.length, 3, 'clearing the marker rearms the next unread reply');
    const native = new models.NotificationThrottle();
    assert.equal(native.isMeaningfulTitleChange('(3) Muse', '(2) Muse', 10000), false);
    assert.equal(native.isMeaningfulTitleChange('(2) Muse', '(4) Muse', 10000), true);
    assert.equal(native.isMeaningfulTitleChange('Muse', '(1) Muse', 10000), true);
  });
  await test('ordinary title separators never become unread notifications', () => {
    const f = fixture({ hidden: false, foreground: true });
    f.setNativeForeground(false);
    let now = Date.now() + 10000;
    for (const title of ['Chat · Agent', 'Chat - Agent * note', 'Chat - Another Agent']) {
      vm.runInContext('Date.now = () => ' + now, f.context);
      f.document.title = title;
      f.win.__museScheduleUnreadTitle();
      while (f.timers.length) f.timers.shift()();
      now += 10000;
    }
    assert.equal(f.emitted.length, 0, 'navigation titles carry no new unread signal');
  });
  await test('a delayed unread title keeps the exact rendered reply identity across delivery channels', () => {
    for (const main of [false, true]) {
      const f = fixture({ hidden: false, foreground: true });
      if (main) f.location.href = 'https://muse.ai/';
      const session = main ? 'actual-main' : 's1';
      const protocol = main ? { session_id: session, is_thread: false,
        chat_context: { originating_channel: 'main' } } : { session_id: session };
      const turn = (role, id, text) => ({ innerText: text,
        getAttribute: key => key === 'data-message-role' ? role : key === 'data-message-id' ? id : '',
        closest: () => null, querySelectorAll: () => [], compareDocumentPosition: () => 4 });
      const turns = [turn('user', 'question', 'fixture question')];
      const log = { getAttribute: () => '', isConnected: true,
        querySelectorAll: () => turns, contains: node => turns.includes(node) };
      f.document.querySelector = selector => selector === '[role="log"]' ? log : null;
      f.ws.frame(done('baseline', protocol));
      f.setNativeForeground(false);
      turns.push(turn('assistant', 'new-reply', 'Fresh answer'));
      f.ws.frame(done('new-reply', { ...protocol, text: 'Fresh answer' }));
      while (f.timers.length) f.timers.shift()();
      vm.runInContext('Date.now = () => ' + (Date.now() + 10000), f.context);
      f.document.title = '(1) Chat - Agent';
      f.win.__museScheduleUnreadTitle();
      while (f.timers.length) f.timers.shift()();
      const replies = f.emitted.filter(p => p.body === 'Fresh answer');
      assert.ok(replies.length >= 2, 'exercise protocol and title delivery');
      for (const reply of replies) {
        assert.equal(reply.sessionId, session);
        assert.equal(reply.messageId, 'new-reply');
        assert.equal(reply.mainConversation === true, main);
      }
      const ids = replies.map(p => models.notificationIdForPayload(
        models.parseBridgePayload(JSON.stringify(p), '', '', 'p1')));
      assert.equal(new Set(ids).size, 1, 'all channels update the same system entry');
      const titled = replies.find(p => p.source === 'dom' && p.unreadCount === 1);
      assert.equal(titled.contentStage, 'preview', 'title preview must allow a protocol final upgrade');
      const gate = new models.NotificationThrottle();
      for (const [index, reply] of replies.entries()) {
        const normalized = models.parseBridgePayload(JSON.stringify(reply), '', '', 'p1');
        if (gate.allowPayload('', normalized, 1000 + index * 6000) && index > 0) {
          assert.equal(normalized.isUpdate, true, 'a repeated channel must never add a fresh alert');
        }
      }
      f.ws.frame(done('other-reply', { session_id: 'other-side', is_thread: true,
        chat_context: { originating_channel: 'thread' }, text: 'Independent reply' }));
      const other = models.parseBridgePayload(JSON.stringify(f.emitted.at(-1)), '', '', 'p1');
      assert.equal(gate.allowPayload('', other, 40000), true, 'another conversation remains deliverable');
      assert.equal(other.isUpdate, false);
    }
  });
  await test('count-only title correlates a completed protocol reply when its DOM is unavailable', () => {
    for (const main of [false, true]) {
      const f = fixture({ hidden: false, foreground: true });
      if (main) f.location.href = 'https://muse.ai/';
      const session = main ? 'actual-main' : 's1';
      f.setNativeForeground(false);
      f.ws.frame(done('completed-reply', { session_id: session,
        ...(main ? { is_thread: false, chat_context: { originating_channel: 'main' } } : {}),
        text: 'Actual reply' }));
      vm.runInContext('Date.now = () => ' + (Date.now() + 10000), f.context);
      f.document.title = '(1) Muse';
      f.win.__museScheduleUnreadTitle();
      while (f.timers.length) f.timers.shift()();
      assert.equal(f.emitted.length, 2);
      const fallback = f.emitted[1];
      assert.equal(fallback.sessionId, session);
      assert.equal(fallback.messageId, 'completed-reply');
      assert.equal(fallback.body, '', 'unavailable DOM never copies historical text');
      assert.equal(fallback.mainConversation === true, main);
      const gate = new models.NotificationThrottle();
      const first = models.parseBridgePayload(JSON.stringify(f.emitted[0]), '', '', 'p1');
      const second = models.parseBridgePayload(JSON.stringify(fallback), '', '', 'p1');
      assert.equal(models.notificationIdForPayload(first), models.notificationIdForPayload(second));
      assert.equal(gate.allowPayload('', first, 1000), true);
      assert.equal(gate.allowPayload('', second, 11000), false, 'an empty title cannot replace a final body');
    }
  });
  await test('protocol title correlation expires when the viewed page or foreground changes', () => {
    for (const boundary of ['foreground', 'route', 'other-session']) {
      const f = fixture({ hidden: false, foreground: true });
      f.setNativeForeground(false);
      f.ws.frame(done('completed-reply', { session_id: boundary === 'other-session' ? 'other' : 's1',
        text: 'Actual reply' }));
      if (boundary === 'foreground') { f.setNativeForeground(true); f.setNativeForeground(false); }
      if (boundary === 'route') f.location.href = 'https://muse.ai/library';
      vm.runInContext('Date.now = () => ' + (Date.now() + 10000), f.context);
      f.document.title = '(1) Muse';
      f.win.__museScheduleUnreadTitle();
      while (f.timers.length) f.timers.shift()();
      const title = f.emitted.at(-1);
      assert.equal(title.sessionId, 'page-title', boundary);
      assert.equal(title.messageId, '', boundary);
      assert.equal(title.body, '', boundary);
    }
  });
  await test('summary and Agent identity, never conversation title', () => {
    const f = fixture();
    f.ws.frame(done('m1', { summary: '回复开头 内容', identity: { name: '小光' }, thread_title: '会议笔记' }));
    assert.equal(f.emitted[0].agentName, '小光');
    assert.equal(f.emitted[0].title, '小光');
    assert.equal(f.emitted[0].body, '回复开头 内容');
  });
  await test('main protocol identity suppresses visible home replies without a DOM session attribute', () => {
    const f = fixture({ hidden: false, foreground: true }); f.location.href = 'https://muse.ai/';
    f.ws.frame(done('main-visible', { session_id: 'actual-main-id', is_thread: false,
      chat_context: { originating_channel: 'main' }, summary: 'Main reply' }));
    assert.equal(f.emitted.length, 1);
    assert.equal(f.emitted[0].cloudReceipt, true);
    assert.equal(f.emitted[0].mainConversation, true);
    assert.equal(f.emitted[0].sessionId, 'actual-main-id');
    assert.equal(f.emitted[0].body, undefined);
  });
  await test('main replies received on Home background or another page target home with their real session', () => {
    for (const href of ['https://muse.ai/', 'https://muse.ai/thread/side', 'https://muse.ai/library']) {
      const f = fixture({ hidden: true, foreground: false }); f.location.href = href;
      f.ws.frame(done('main-bg', { session_id: 'actual-main-id', is_thread: false,
        chat_context: { originating_channel: 'main' }, summary: 'Main reply' }));
      assert.equal(f.emitted[0].url, 'https://muse.ai/');
      assert.equal(f.emitted[0].mainConversation, true);
      const normalized = models.parseBridgePayload(JSON.stringify(f.emitted[0]), '', '', 'p1');
      assert.equal(normalized.mainConversation, true);
      const route = models.parseNotificationRoute(models.serializeNotificationRoute({
        profileId: 'p1', sessionId: normalized.sessionId, mainConversation: true,
        url: normalized.url, notificationId: 1, action: 'open'
      }));
      assert.equal(route.url, 'https://muse.ai/');
      assert.equal(route.sessionId, 'actual-main-id');
      assert.equal(route.mainConversation, true);
    }
  });
  await test('side protocol and unrelated paths cannot inherit main-chat visibility or routing', () => {
    const f = fixture({ hidden: false, foreground: true }); f.location.href = 'https://muse.ai/';
    f.ws.frame(done('side-visible', { session_id: 'side', is_thread: true,
      chat_context: { originating_channel: 'thread' }, summary: 'Side reply' }));
    assert.notEqual(f.emitted[0].cloudReceipt, true);
    assert.equal(f.emitted[0].url, 'https://muse.ai/thread/side');
    f.location.href = 'https://muse.ai/library';
    f.ws.frame(done('main-offscreen', { session_id: 'actual-main-id', is_thread: false,
      chat_context: { originating_channel: 'main' }, summary: 'Main reply' }));
    assert.notEqual(f.emitted[1].cloudReceipt, true);
    assert.equal(f.emitted[1].url, 'https://muse.ai/');
    assert.equal(models.notificationConversationTarget('https://evil.example/', 'main', true), '');
  });
  await test('rendered main reply shares protocol session identity after backgrounding', () => {
    const f = fixture({ hidden: false, foreground: true }); f.location.href = 'https://muse.ai/';
    f.ws.frame(done('baseline', { session_id: 'actual-main-id', is_thread: false,
      chat_context: { originating_channel: 'main' } }));
    const turn = (role, id, text) => ({ innerText: text,
      getAttribute: key => key === 'data-message-role' ? role : key === 'data-message-id' ? id : '',
      closest: () => null, querySelectorAll: () => [], compareDocumentPosition: () => 4 });
    const turns = [turn('user', 'user', 'question')];
    const log = { getAttribute: () => '', isConnected: true,
      querySelectorAll: selector => selector.includes('data-message-role') ? turns : [],
      contains: node => turns.includes(node) };
    f.document.querySelector = selector => selector === '[role="log"]' ? log : null;
    f.setNativeForeground(false); turns.push(turn('assistant', 'new-main', 'New main reply'));
    f.observers.get(log)(); while (f.timers.length) f.timers.shift()();
    const rendered = f.emitted.find(p => p.source === 'dom');
    assert.equal(rendered.sessionId, 'actual-main-id');
    assert.equal(rendered.mainConversation, true);
    assert.equal(rendered.url, 'https://muse.ai/');
  });
  await test('transcript takes final assistant and excludes tool/thinking/user', () => {
    const f = fixture();
    f.ws.frame(done('turn1', { transcript: { messages: [
      { role: 'user', content: '不要显示用户输入' },
      message('a', '旧消息'),
      { role: 'assistant', id: 'b', content: [
        { type: 'thinking', text: '私有推理' }, { type: 'tool_call', text: '私有工具' },
        { type: 'text', text: '最后一条回复' }
      ] }
    ] } }));
    assert.equal(f.emitted[0].body, '最后一条回复');
  });
  await test('JSON transcript and 200 character prefix', () => {
    const f = fixture();
    f.ws.frame(done('m1', { transcript_json: JSON.stringify({ messages: [message('m1', '字'.repeat(400))] }) }));
    assert.equal(f.emitted[0].body, '字'.repeat(200));
  });
  await test('static replacement ignores summary and buffered pre-redaction content', () => {
    const f = fixture();
    f.ws.frame({ event: 'delta.text_append', payload: { session_id: 's1', message_id: 'm1', text_append: '原正文' } });
    f.ws.frame(done('m1', {
      summary: '原摘要', override_source: 'static_response',
      transcript: { messages: [message('m1', '最终安全回复')] }
    }));
    assert.equal(f.emitted[0].body, '最终安全回复');
    f.ws.frame(done('m2', { override_source: 'static_response', summary: '不得显示' }));
    assert.equal(f.emitted.length, 2);
    assert.equal(f.emitted[1].body, '');
    assert.equal(f.emitted[1].contentStage, 'replacement');
  });
  await test('interleaved messages in same session keep separate delta buffers', () => {
    const f = fixture();
    for (const [id, text] of [['m1', 'Hel'], ['m2', '另一条'], ['m1', 'lo world']]) {
      f.ws.frame({ event: 'delta.text_append', payload: { session_id: 's1', message_id: id, text_append: text } });
    }
    f.ws.frame(done('m2')); f.ws.frame(done('m1'));
    assert.deepEqual(f.emitted.map(p => p.body), ['另一条', 'Hello world']);
  });
  await test('cancelled completion emits no reply', () => {
    const f = fixture();
    f.ws.frame(done('m1', { status: 'cancelled', summary: '取消内容' }));
    assert.equal(f.emitted.length, 0);
  });
  await test('foreground completion sends ids-only receipt and binary/delta frames do no content/DOM work', () => {
    const f = fixture({ hidden: false, foreground: true });
    f.ws.frame(done('m1', { summary: '前台回复' }));
    f.ws.frame({ event: 'delta.text_append', payload: { text_append: 'x' } });
    f.ws.onmessage({ data: new Uint8Array([1, 2, 3]) });
    assert.equal(f.emitted.length, 1); assert.equal(f.reads.dom, 0);
    assert.equal(f.emitted[0].cloudReceipt, true);
    assert.equal(f.emitted[0].messageId, 'm1');
    assert.equal(f.emitted[0].sessionId, 's1');
    assert.equal(f.emitted[0].body, undefined);
    assert.equal(f.reads.foreground, 2); // One startup sample and one terminal-frame sample.
  });
  await test('identity fetch passively captures name without consuming original response', async () => {
    const f = fixture({ identity: '设置中的名字' });
    await f.win.fetch('/api/identity');
    await new Promise(resolve => setImmediate(resolve));
    new f.win.Notification('Muse', { body: '新的回复', data: { sessionId: 's1', messageId: 'm1' } });
    assert.equal(f.emitted[0].agentName, '设置中的名字');
    assert.equal(f.reads.clones, 1);
    await f.win.fetch('/api/chat/history');
    await f.win.fetch('https://other.example/identity');
    assert.equal(f.reads.clones, 1);
  });
  await test('DOM preview requires exact message ID and assistant role', () => {
    const node = {
      innerText: '旧消息', getAttribute: () => 'old', closest: () => null
    };
    const f = fixture({ nodes: [node] });
    new f.win.Notification('Agent', { data: { messageId: 'new', sessionId: 's1' } });
    assert.equal(f.emitted[0].body, '');
    node.getAttribute = () => 'new'; node.innerText = '本条回复';
    f.timers.shift()();
    assert.equal(f.emitted[1].body, '本条回复');
    assert.equal(f.emitted[1].silent, true);
    assert.equal(f.emitted[1].eventId, f.emitted[0].eventId);
  });
  await test('DOM retry cancels when route changes', () => {
    const f = fixture();
    new f.win.Notification('Agent', { data: { messageId: 'm1' } });
    f.location.href = 'https://muse.ai/chat/s2';
    f.timers.shift()();
    assert.equal(f.emitted.length, 1); assert.equal(f.timers.length, 0);
  });
  await test('native projection preserves Agent name including Muse', () => {
    for (const name of ['小光', 'Muse']) {
      const p = models.parseBridgePayload(JSON.stringify(payload({ agentName: name, body: '消息开头' })), '', '', 'p1');
      const formatted = models.formatNotificationDisplay(p);
      assert.equal(formatted.title, name); assert.equal(formatted.text, '消息开头');
    }
  });
  await test('same-message preview bypasses cooldown once and cannot downgrade', () => {
    const gate = new models.NotificationThrottle();
    assert.equal(gate.allowPayload('', payload(), 1000), true);
    const rich = payload({ body: '具体正文', agentName: '小光' });
    assert.equal(gate.allowPayload('', rich, 1250), true);
    assert.equal(rich.silent, true);
    assert.equal(gate.allowPayload('', payload({ body: '具体正文', agentName: '小光' }), 1500), false);
    assert.equal(gate.allowPayload('', payload({ eventId: 'e2', messageId: 'm2', body: '其他回复' }), 1600), false);
    assert.equal(gate.allowPayload('', payload({ eventId: 'e3' }), 6500), false);
    assert.equal(gate.allowPayload('', payload({ eventId: 'e2', messageId: 'm2', body: '其他回复' }), 6600), true);
  });
  await test('identity-only upgrade preserves existing body and isolates accounts', () => {
    const gate = new models.NotificationThrottle();
    assert.equal(gate.allowPayload('', payload({ body: '具体正文' }), 1000), true);
    const named = payload({ agentName: '小光' });
    assert.equal(gate.allowPayload('', named, 1250), true);
    assert.equal(named.body, '具体正文');
    assert.equal(gate.allowPayload('', payload({ profileId: 'p2', agentName: '其他账号' }), 1500), true);
    gate.reset();
    assert.equal(gate.allowPayload('', payload(), 1600), true);
  });
  await test('bridge delivery failures increment a bounded numeric counter without content', () => {
    const ok = fixture();
    new ok.win.Notification('Muse', { body: 'ok' });
    assert.equal(ok.emitted.length, 1);
    assert.equal(ok.win.__museNotifyBridgeErrors, undefined);

    const f = fixture();
    let payloadAttempts = 0;
    let legacyAttempts = 0;
    f.win.museNotifyBridge.notifyPayload = () => {
      payloadAttempts++;
      throw new Error('native bridge rejected');
    };
    f.win.museNotifyBridge.notify = () => {
      legacyAttempts++;
      throw new Error('legacy bridge rejected');
    };
    new f.win.Notification('Private title', { body: 'Private body' });
    assert.equal(payloadAttempts, 1);
    assert.equal(legacyAttempts, 1);
    assert.equal(f.win.__museNotifyBridgeErrors, 2);
    assert.equal(typeof f.win.__museNotifyBridgeErrors, 'number');
    assert.equal(bridgeErrorLimit, 1000);
    for (let i = 0; i < 700; i++) {
      new f.win.Notification('Private title', { body: 'Private body' });
    }
    assert.equal(f.win.__museNotifyBridgeErrors, bridgeErrorLimit);
    assert.equal(typeof f.win.__museNotifyBridgeErrors, 'number');

    // Legacy fallback succeeds after notifyPayload fails: one caught error.
    const legacy = fixture();
    legacy.win.museNotifyBridge.notifyPayload = () => {
      throw new Error('native bridge rejected');
    };
    const legacyEmitted = [];
    legacy.win.museNotifyBridge.notify = (title, body, tag) => {
      legacyEmitted.push({ title, body, tag });
    };
    new legacy.win.Notification('Fallback title', { body: 'Fallback body' });
    assert.equal(legacy.win.__museNotifyBridgeErrors, 1);
    assert.equal(legacyEmitted.length, 1);
    assert.equal(legacyEmitted[0].body, 'Fallback body');
    // The counter is strictly numeric and never contains page content.
    assert.equal(typeof legacy.win.__museNotifyBridgeErrors, 'number');
  });
  console.log('Notification content: ' + passed + ' tests passed.');
})().catch(error => {
  console.error(error.stack); process.exitCode = 1;
});
