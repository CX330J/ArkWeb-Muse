const assert = require('node:assert/strict');
require('./test-notification-content.cjs');
const { WEB_NOTIFICATION_BRIDGE_JS } = require('../entry/src/main/ets/web/WebEnhancementScripts.ets');
assert.doesNotMatch(WEB_NOTIFICATION_BRIDGE_JS, /WEB_SIDE_REPLY_RECEIVER|TURBOPACK|__museDisposeSideReceivers/,
  'the active notification bridge does not inject or dispose the retired side receiver');
assert.match(WEB_NOTIFICATION_BRIDGE_JS, /window\.__museArmSideReceiver/,
  'the optional page-provided send correlation hook remains compatible');
assert.match(WEB_NOTIFICATION_BRIDGE_JS, /installWebSocketObserver\(\)/,
  'real-time completion observation remains installed');
assert.match(WEB_NOTIFICATION_BRIDGE_JS, /MuseNotification/,
  'the page Notification shim remains installed');
console.log('PASS local notification and completion bridge has no retired side receiver injection');
