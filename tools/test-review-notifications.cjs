/* Verify Muse review / approval notification wiring across WS, binary Noise JSON.parse,
 * window.Notification shim, URL sanitization, and ConversationReplies isolation.
 * Usage: node tools/test-review-notifications.cjs [path/to/typescript.js]
 */
const assert = require('node:assert/strict');
const path = require('node:path');
const vm = require('node:vm');
const { fixture, payload, models, root } = require('./test-notification-content.cjs');
const { ConversationReplies } = require(path.join(root, 'core/notifications/ConversationReplies.ets'));

let passed = 0;
async function test(name, body) {
  await body();
  passed++;
  console.log('PASS ' + name);
}

(async () => {
  await test('WS review/approval/permission events normalize to approval with review_id and target URL', () => {
    const f = fixture({ hidden: true, foreground: false });
    f.ws.frame({
      event: 'review.pending',
      payload: {
        session_id: 's2',
        review_id: 'rev-101',
        title: '发布方案待审核',
        summary: '请审核变更摘要后继续执行',
        url: 'https://muse.ai/chat/s2?review_id=rev-101&token=secret'
      }
    });
    assert.equal(f.emitted.length, 1);
    const item = f.emitted[0];
    assert.equal(item.kind, 'approval');
    assert.equal(item.sessionId, 's2');
    assert.equal(item.messageId, 'rev-101');
    assert.equal(item.title, '发布方案待审核');
    assert.equal(item.body, '请审核变更摘要后继续执行');
    const normalized = models.parseBridgePayload(JSON.stringify(item), '', '', 'p1');
    assert.equal(normalized.kind, 'approval');
    assert.equal(normalized.url, 'https://muse.ai/chat/s2');
    assert.equal(
      models.sanitizeNotificationTargetUrl('https://muse.ai/reviews?review_id=rev-101&token=secret'),
      'https://muse.ai/reviews?review_id=rev-101'
    );

    // Empty title/body uses review-specific fallback copy
    f.ws.frame({
      event: 'review_request',
      payload: { session_id: 's3', request_id: 'req-2' }
    });
    assert.equal(f.emitted.length, 2);
    assert.equal(f.emitted[1].kind, 'approval');
    assert.equal(f.emitted[1].title, 'Muse · 待审核');
    assert.equal(f.emitted[1].body, '有内容或操作等待你的审核');
    assert.equal(f.emitted[1].messageId, 'req-2');

    // Permission request also maps to approval
    f.ws.frame({
      event: 'permission.request',
      payload: { session_id: 's4', approval_id: 'apr-3', tool_name: 'shell_exec' }
    });
    assert.equal(f.emitted.length, 3);
    assert.equal(f.emitted[2].kind, 'approval');
    assert.equal(f.emitted[2].title, 'Muse · 待确认');
    assert.equal(f.emitted[2].body, 'shell_exec');
  });

  await test('resolved/completed/rejected review and approval events never notify', () => {
    const f = fixture({ hidden: true, foreground: false });
    for (const event of [
      'review.approved',
      'review.rejected',
      'review.completed',
      'approval.resolved',
      'approval.cancelled',
      'permission.denied'
    ]) {
      f.ws.frame({
        event,
        payload: { session_id: 's2', review_id: 'rev-1', title: 'Should ignore' }
      });
    }
    assert.equal(f.emitted.length, 0);
  });

  await test('decrypted Noise binary JSON.parse observer emits review.request', () => {
    const f = fixture({ hidden: true, foreground: false });
    // Trigger binarySeen = true on the wrapped WebSocket
    f.ws.onmessage({ data: new Uint8Array([1, 2, 3]) });
    const raw = JSON.stringify({
      type: 'event',
      event: 'review.request',
      seq: 42,
      ts_ms: Date.now(),
      payload: {
        session_id: 's9',
        review_id: 'rev-bin-1',
        title: '代码修改待审核',
        description: '需要确认后才提交'
      }
    });
    const parsed = vm.runInContext('JSON.parse(' + JSON.stringify(raw) + ')', f.context);
    assert.equal(parsed.event, 'review.request');
    assert.equal(f.emitted.length, 1);
    assert.equal(f.emitted[0].kind, 'approval');
    assert.equal(f.emitted[0].sessionId, 's9');
    assert.equal(f.emitted[0].messageId, 'rev-bin-1');
    assert.equal(f.emitted[0].title, '代码修改待审核');
  });

  await test('foreground suppresses same-session review but delivers other-session review', () => {
    const f = fixture({ hidden: false, foreground: true });
    // Current page is https://muse.ai/chat/s1
    f.ws.frame({
      event: 'review.request',
      payload: { session_id: 's1', review_id: 'rev-same', title: '当前会话审核' }
    });
    assert.equal(f.emitted.length, 0, 'same-session review must stay suppressed in foreground');

    f.ws.frame({
      event: 'review.request',
      payload: { session_id: 's2', review_id: 'rev-other', title: '其他会话待审核' }
    });
    assert.equal(f.emitted.length, 1, 'other-session review must deliver in foreground');
    assert.equal(f.emitted[0].kind, 'approval');
    assert.equal(f.emitted[0].sessionId, 's2');
    assert.equal(f.emitted[0].url, 'https://muse.ai/chat/s2');
  });

  await test('window.Notification infers approval for Chinese/English review notifications without misclassifying chat', () => {
    const f = fixture({ hidden: true, foreground: false });
    new f.win.Notification('有内容待审核', {
      body: '点击查看审核详情',
      tag: 's5'
    });
    new f.win.Notification('Muse', {
      body: 'Action required',
      data: { kind: 'review', sessionId: 's6', review_id: 'r6', url: 'https://muse.ai/chat/s6?review_id=r6' }
    });
    new f.win.Notification('Assistant', {
      body: 'Let us review your essay draft together',
      data: { kind: 'chat', sessionId: 's7' }
    });
    assert.equal(f.emitted.length, 3);
    assert.equal(f.emitted[0].kind, 'approval');
    assert.equal(f.emitted[1].kind, 'approval');
    assert.equal(f.emitted[1].messageId, 'r6');
    assert.equal(f.emitted[2].kind, 'chat');
  });

  await test('ConversationReplies isolates approval and chat entries sharing session/message ids', () => {
    const replies = new ConversationReplies();
    const now = Date.now();
    const chat = payload({ kind: 'chat', sessionId: 's1', messageId: 'id-1', body: 'Chat body', timestamp: now });
    const approval = payload({ kind: 'approval', sessionId: 's1', messageId: 'id-1', eventId: 'ws:review:s1:id-1', body: 'Review body', timestamp: now });
    replies.remember(chat, now);
    replies.remember(approval, now);
    const list = replies.forProfile('p1', now);
    assert.equal(list.length, 2);
    assert.deepEqual(list.map(x => x.kind).sort(), ['approval', 'chat']);
  });

  console.log('ALL ' + passed + ' review notification tests passed.');
})().catch(err => {
  console.error(err);
  process.exit(1);
});
