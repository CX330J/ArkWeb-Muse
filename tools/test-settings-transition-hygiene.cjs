'use strict';

// Guard the multi-level Settings surface against branch-local transitions
// that can retain an outgoing row while the replacement is being laid out.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = relative => fs.readFileSync(path.join(root, relative), 'utf8').replace(/\r\n/g, '\n');
const capsule = read('ui/hub/CapsuleBackupPanel.ets');
const accounts = read('ui/accounts/AccountTabView.ets');
const cloud = read('ui/accounts/CloudPushPanel.ets');
const subscriptions = read('ui/proxy/SubscriptionSheet.ets');

function section(source, start, end) {
  const from = source.indexOf(start);
  assert.notEqual(from, -1, 'section start exists: ' + start);
  const to = source.indexOf(end, from + start.length);
  assert.notEqual(to, -1, 'section end exists: ' + end);
  return source.slice(from, to);
}

const transferForm = section(capsule, 'private transferForm() {', 'private diagnosticsCard()');
const capsuleBuild = section(capsule, '  build() {', '\n}\n');
assert.match(transferForm,
  /\.borderRadius\(CARD_RADIUS\)\s*\.clip\(true\)\s*\n\s*\}/,
  'transfer form has no branch-local insertion transition');
assert.match(capsuleBuild,
  /updateForm\(\) animates the state change as one layout transaction/);
assert.match(capsuleBuild, /if \(this\.formMode\.length > 0\) \{\s*this\.transferForm\(\)\s*\}\s*else \{\s*this\.backupRow\(\)/);
assert.match(capsule, /private updateForm\(mode: string[\s\S]*?animateAt120Hz\(/,
  'form mode is still updated inside the 120 Hz animation transaction');
console.log('PASS Capsule backup form replaces its row without branch overlap');

const subscriptionBuild = section(subscriptions, '  build() {', '\n}\n');
const sourceField = section(subscriptionBuild, 'if (this.addSource === AddSourceKind.URL) {',
  'if (this.errorText.length > 0) {');
assert.equal(/\.transition\(dropdownExpandTransition\(\)\)/.test(sourceField), false,
  'URL and paste fields do not independently animate as outgoing/incoming roots');
assert.match(sourceField, /TextInput\([\s\S]*?\.clip\(true\)[\s\S]*?\} else \{\s*TextArea\([\s\S]*?\.clip\(true\)/,
  'both URL and paste inputs stay clipped to their own field bounds');
assert.match(subscriptions,
  /animateAt120Hz\([\s\S]*?this\.addSource = nextSource;/,
  'source mode change remains a single 120 Hz state transaction');
console.log('PASS subscription URL/paste fields switch without cross-fading stale text');

const cloudBuild = section(cloud, '  build() {', '\n}\n');
const pushDetails = section(cloud, 'private pushDetails() {', '  build() {');
assert.equal(/\.transition\(dropdownExpandTransition\(\)\)/.test(pushDetails), false,
  'loaded details do not add a second transition root');
assert.match(cloudBuild,
  /if \(this\.expanded\) \{\s*Column\(\) \{\s*if \(this\.statusLoaded\) \{\s*this\.pushDetails\(\)/);
assert.match(cloudBuild,
  /\.width\('100%'\)\s*\.clip\(true\)\s*\.transition\(dropdownExpandTransition\(\)\)/,
  'one clipped stable wrapper owns the expand/collapse animation');
assert.equal((cloudBuild.match(/\.transition\(dropdownExpandTransition\(\)\)/g) || []).length, 1,
  'loading and loaded branches cannot overlap through separate transitions');
console.log('PASS cloud-push loading/details share one clipped transition owner');

assert.match(capsule, /private lifecycleEpoch: number/);
assert.match(subscriptions, /private lifecycleEpoch: number/);
assert.match(cloud, /private lifecycleEpoch: number/);
assert.match(accounts,
  /\.hitTestBehavior\(this\.generalSettingsOpen \|\| this\.settingsLayerActive \? HitTestMode\.BLOCK_DESCENDANTS : HitTestMode\.Default\)/,
  'the background account column blocks hit testing on its descendants while Settings is active');
assert.match(accounts, /onBack: \(\): void => \{\s*if \(this\.generalSettingsOpen\) \{ this\.generalSettingsOpen = false; \}/,
  'the Settings Back action remains live');
assert.match(accounts, /\.transition\(CAPSULE_SETTINGS_TRANSITION,/,
  'the outer Settings level transition remains owned by the panel');
assert.doesNotMatch(capsule, /HitTestMode\.None/,
  'the Settings panel itself does not disable its Back controls');
console.log('PASS Settings back path, outer transition, and lifecycle guards remain intact');
