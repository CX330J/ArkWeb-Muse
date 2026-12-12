const assert = require('node:assert/strict');
const Module = require('node:module');
const path = require('node:path');
const { root, payload } = require('./test-notification-content.cjs');
const originalLoad = Module._load;
let active = [], countsFail = false, badgeHold = null, countHook = null;
const operations = [];
const sdk = {
  SlotType: { SOCIAL_COMMUNICATION: 1, SERVICE_INFORMATION: 2, CONTENT_INFORMATION: 3 },
  ContentType: { NOTIFICATION_CONTENT_BASIC_TEXT: 1, NOTIFICATION_CONTENT_LONG_TEXT: 2 },
  async publish(request) { active.push(request); operations.push(['publish', request.badgeNumber]); },
  async cancel(id) { active = active.filter(request => request.id !== id); },
  async cancelGroup() {},
  async getActiveNotifications() { return active.slice(); },
  async getActiveNotificationCount() {
    if (countsFail) throw Error('count unavailable');
    if (countHook) countHook();
    return active.length;
  },
  async getNotificationParameters(id) {
    return { wantParameters: { 'muse.profileId': 'p1', 'muse.sessionId': 'main',
      'muse.mainConversation': true } };
  },
  async setBadgeNumber(count) {
    operations.push(['badge-start', count]);
    if (badgeHold) await badgeHold;
    operations.push(['badge-end', count]);
  }
};
Module._load = function(name, parent, main) {
  if (name === '@kit.NotificationKit') return { notificationManager: sdk };
  if (name === '@kit.PerformanceAnalysisKit') return { hilog: { warn() {}, info() {}, debug() {}, error() {} } };
  if (name === '@kit.AbilityKit') return { wantAgent: {
    getWantAgent: async () => ({}), OperationType: { START_ABILITY: 1 },
    WantAgentFlags: { UPDATE_PRESENT_FLAG: 1 }
  } };
  return originalLoad.call(this, name, parent, main);
};
const { AppNotificationService } = require(path.join(root, 'core/notifications/AppNotificationService.ets'));
const context = { abilityInfo: { name: 'EntryAbility', bundleName: 'fixture' } };
function fixture() {
  active = []; countsFail = false; badgeHold = null; countHook = null; operations.length = 0;
  return new AppNotificationService();
}
let checks = 0;
async function test(name, run) { await run(); checks++; console.log('PASS ' + name); }
(async () => {
  await test('viewing the final notification clears its accumulated launcher badge', async () => {
    const service = fixture(); active = [{ id: 1 }];
    await service.cancelVisibleConversation('p1', 'https://muse.ai/', () => true);
    assert.deepEqual(operations, [['badge-start', 0], ['badge-end', 0]]);
  });
  await test('notification tap can clear a badge after the system already removed the card', async () => {
    const service = fixture();
    await service.cancelByTag('p1', 's1');
    assert.deepEqual(operations, [['badge-start', 0], ['badge-end', 0]]);
  });
  await test('unread notifications from another conversation or account retain the badge', async () => {
    const service = fixture(); active = [{ id: 2 }];
    await service.cancelByTag('p1', 's1');
    assert.equal(active.length, 1); assert.deepEqual(operations, []);
  });
  await test('unavailable counts and stale foreground queries never zero the badge', async () => {
    const service = fixture(); countsFail = true;
    await service.cancelByTag('p1', 's1');
    assert.deepEqual(operations, []);
    countsFail = false; let current = true; countHook = () => { current = false; };
    await service.cancelVisibleConversation('p1', 'https://muse.ai/', () => current);
    assert.deepEqual(operations, []);
  });
  await test('a new reply waits for earlier empty-badge cleanup to settle', async () => {
    const service = fixture(); let release;
    badgeHold = new Promise(resolve => { release = resolve; });
    const cleanup = service.cancelByTag('p1', 's1');
    for (let i = 0; i < 12; i++) await Promise.resolve();
    const publish = service.publishPayload(context, payload({ body: 'fixture' }));
    for (let i = 0; i < 12; i++) await Promise.resolve();
    assert.deepEqual(operations, [['badge-start', 0]]);
    release(); await cleanup; assert.equal(await publish, true);
    assert.deepEqual(operations, [['badge-start', 0], ['badge-end', 0], ['publish', 1]]);
  });
  await test('earlier publication is visible to a later cleanup and keeps its badge', async () => {
    const service = fixture();
    const publish = service.publishPayload(context, payload({ body: 'fixture' }));
    const cleanup = service.cancelByTag('p1', 'other');
    assert.equal(await publish, true); await cleanup;
    assert.deepEqual(operations, [['publish', 1]]);
  });
  await test('queued publication rechecks foreground and account scope before posting', async () => {
    const service = fixture(); let release, current = true;
    badgeHold = new Promise(resolve => { release = resolve; });
    const cleanup = service.cancelByTag('p1', 's1');
    for (let i = 0; i < 12; i++) await Promise.resolve();
    const publish = service.publishPayload(context, payload({ body: 'fixture' }), () => current);
    current = false; release(); await cleanup;
    assert.equal(await publish, false);
    assert.deepEqual(operations, [['badge-start', 0], ['badge-end', 0]]);
  });
  console.log('Notification badge ' + checks + ' tests passed.');
})().catch(error => { console.error(error.stack); process.exitCode = 1; });
