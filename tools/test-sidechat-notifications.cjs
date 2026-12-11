const assert = require('node:assert/strict');
const path = require('node:path');
const vm = require('node:vm');
const { fixture, payload, done, root } = require('./test-notification-content.cjs');
const { ConversationReplies, isViewingReplySession } = require(path.join(root, 'core/notifications/ConversationReplies.ets'));

(async () => {
  const models = require('./test-notification-content.cjs').models;
  const decoded = fixture({ hidden: true, foreground: false });
  decoded.location.href = 'https://muse.ai/';
  const record = { type: 'event', seq: 12, ts_ms: Date.now(),
    ...done('decoded-side', { session_id: 'side', transcript: {
      messages: [{ role: 'assistant', content: [{ type: 'text', text: 'Decoded side reply' }] }]
    } }) };
  decoded.context.recordText = JSON.stringify(record);
  vm.runInContext('JSON.parse(recordText)', decoded.context);
  assert.equal(decoded.emitted.length, 0, 'ordinary JSON cannot activate the binary observer');
  decoded.ws.onmessage({ data: new Uint8Array([1, 2, 3]) });
  vm.runInContext('JSON.parse(recordText)', decoded.context);
  assert.equal(decoded.emitted.length, 1, 'already decoded Noise completion is delivered');
  assert.equal(decoded.emitted[0].url, 'https://muse.ai/thread/side');
  assert.equal(decoded.emitted[0].body, 'Decoded side reply');
  decoded.context.reviverText = JSON.stringify({ n: 1 });
  assert.equal(vm.runInContext('JSON.parse(reviverText, (key,value) => key === "n" ? 2 : value).n', decoded.context), 2);
  assert.throws(() => vm.runInContext('JSON.parse("invalid")', decoded.context));
  assert.equal(decoded.emitted.length, 1, 'revivers and unrelated JSON never publish notifications');
  decoded.context.recordText = JSON.stringify({ ...record, type: 'cache', seq: 13 });
  vm.runInContext('JSON.parse(recordText)', decoded.context);
  assert.equal(decoded.emitted.length, 1, 'cached/non-event objects are ignored');
  decoded.context.exotic = Object.defineProperty({}, 'type', { get() { throw new Error('fixture getter'); } });
  assert.equal(vm.runInContext('JSON.parse("{}", () => exotic)', decoded.context), decoded.context.exotic,
    'observer failures cannot change a custom reviver result');
  for (const current of ['https://muse.ai/', 'https://muse.ai/thread/main']) {
    for (const explicit of ['', 'https://muse.ai/', 'https://muse.ai/thread/main']) {
      const f = fixture({ hidden: true, foreground: false });
      f.location.href = current;
      f.ws.frame(done('side-root', { session_id: 'side', url: explicit, text: 'Side reply' }));
      assert.equal(f.emitted[0].url, 'https://muse.ai/thread/side');
      const route = models.parseNotificationRoute(JSON.stringify({
        profileId: 'p1', sessionId: 'side', url: current, action: 'open'
      }));
      assert.equal(route.url, 'https://muse.ai/thread/side', 'old shade notifications recover the side-chat route');
      assert.equal(isViewingReplySession(route.url, 'side'), true);
    }
  }
  assert.equal(models.notificationConversationTarget('', 'side'), 'https://muse.ai/thread/side',
    'a legacy notification with a session id but no URL receives its canonical side-chat route');
  assert.equal(models.notificationConversationTarget('https://untrusted.example/', 'side'), '',
    'an unsafe supplied URL is never replaced with a trusted fallback');
  assert.equal(models.notificationConversationTarget('https://muse.ai/', '../bad'), 'https://muse.ai/');
  const addresslessRoute = models.parseNotificationRoute(JSON.stringify({
    profileId: 'p1', sessionId: 'side', url: '', action: 'open'
  }));
  assert.equal(addresslessRoute.url, 'https://muse.ai/thread/side',
    'the exact WantAgent payload shape repairs the route before navigation');
  assert.equal(isViewingReplySession('https://muse.ai/chat/main', 'side'), false);
  assert.equal(isViewingReplySession('https://muse.ai/chat/side', 'side'), true);
  assert.equal(isViewingReplySession('https://untrusted.example/chat/side', 'side'), false);
  assert.equal(isViewingReplySession('https://muse.ai/?thread_id=side', 'side'), true);
  for (let round = 0; round < 20; round++) {
    const f = fixture({ hidden: false, foreground: true });
    f.location.href = 'https://muse.ai/chat/side';
    f.ws.frame({ event: 'delta.text_append', payload: {
      session_id: 'side', message_id: 'reply-' + round, text_append: 'Side reply ' + round
    } });
    f.location.href = 'https://muse.ai/chat/main';
    f.ws.frame(done('reply-' + round, { session_id: 'side' }));
    assert.equal(f.emitted.length, 1);
    assert.notEqual(f.emitted[0].cloudReceipt, true, 'offscreen reply must not be acknowledged as viewed');
    assert.equal(f.emitted[0].body, 'Side reply ' + round);
    assert.equal(f.emitted[0].url, 'https://muse.ai/chat/side');
    const inbox = new ConversationReplies();
    const reply = payload({ ...f.emitted[0], profileId: 'p1' });
    inbox.remember(reply);
    assert.equal(inbox.viewed('p1', f.location.href).length, 0);
    assert.equal(inbox.forProfile('p1').length, 1);
    f.setNativeForeground(false);
    const queue = new (require('./test-notification-content.cjs').models.NotificationDeliveryQueue)(
      new (require('./test-notification-content.cjs').models.NotificationThrottle)());
    let published = 0;
    assert.equal(await queue.deliver('', reply, () => true, async () => false), false);
    assert.equal(inbox.forProfile('p1').length, 1);
    assert.equal(await queue.deliver('', reply, () => true, async () => { published++; return true; }), true);
    inbox.complete(reply);
    assert.equal(await queue.deliver('', reply, () => true, async () => { published++; return true; }), false);
    assert.equal(published, 1);
    assert.equal(inbox.forProfile('p1').length, 0);
  }
  const f = fixture({ hidden: false, foreground: true });
  f.ws.frame(done('visible'));
  assert.equal(f.emitted[0].cloudReceipt, true);
  const inbox = new ConversationReplies();
  const preview = payload({ timestamp: Date.now(), contentStage: 'preview' });
  const final = payload({ timestamp: Date.now(), body: 'final', contentStage: 'final' });
  inbox.remember(preview); inbox.remember(final); inbox.complete(preview);
  assert.equal(inbox.forProfile('p1')[0], final);
  inbox.remember(payload({ profileId: 'p2', timestamp: Date.now() }));
  assert.equal(inbox.viewed('p1', 'https://muse.ai/chat/s1').length, 1);
  assert.equal(inbox.forProfile('p2').length, 1);
  inbox.remember(payload({ timestamp: Date.now() - 86400001 }));
  assert.equal(inbox.forProfile('p1').length, 0);
  console.log('PASS 20 side-chat lifecycle/delivery rounds, route/account isolation, failed publish retry, stale update protection');
})().catch(error => { console.error(error); process.exitCode = 1; });
