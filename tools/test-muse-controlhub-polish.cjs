'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const read = relative => fs.readFileSync(path.join(__dirname, relative), 'utf8');
const hub = read('../entry/src/main/ets/ui/hub/ControlHubSheet.ets');
const accounts = read('../entry/src/main/ets/ui/accounts/AccountTabView.ets');
const proxy = read('../entry/src/main/ets/ui/proxy/ProxyTabView.ets');
const advanced = read('../entry/src/main/ets/ui/advanced/AdvancedProxyTabView.ets');

assert.match(hub, /Scroll\(\)\s*\{[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the Control Hub update-notes scroll hides its vertical scrollbar');
assert.match(accounts, /List\(\{[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the Accounts tab list hides its vertical scrollbar');
assert.match(proxy, /Scroll\(\)\s*\{[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the Proxy tab scroll hides its vertical scrollbar');
assert.match(advanced, /Scroll\(\)\s*\{[\s\S]*?\.scrollBar\(BarState\.Off\)/,
  'the Advanced tab scroll hides its vertical scrollbar');
assert.match(hub, /NO clickEffect and NO responseRegion/,
  'tab cells do not paint a second press effect over the sliding thumb');
assert.match(hub, /if \(tab === this\.currentTab\) \{\s*return;\s*\}\s*this\.currentTab = tab;/,
  'tapping the selected tab does not write the linked selection again');

const tabWatcher = hub.match(/^  onCurrentTabChanged\(\): void \{[\s\S]*?^  \}/m);
assert.ok(tabWatcher, 'the tab watcher exists');
assert.match(tabWatcher[0], /if \(this\.measuredReady !== measuredReady\) \{\s*this\.measuredReady = measuredReady;/,
  'tab switches only write the measured-ready state when it changes');

const trackMeasure = hub.match(/\.onAreaChange\(\(_oldValue: Area, newValue: Area\) => \{[\s\S]*?\n\s*\}\)/);
assert.ok(trackMeasure, 'the segmented track measurement callback exists');
assert.match(trackMeasure[0], /if \(this\.measuredReady\) \{\s*this\.measuredReady = false;/,
  'opening or resizing the sheet does not repeat an already-false animation-state write');
assert.match(hub, /const SEGMENT_THUMB_ANIMATION: AnimateParam = \{[\s\S]*?curves\.responsiveSpringMotion\(0\.3, 0\.9\)[\s\S]*?expectedFrameRateRange: FRAME_RATE_120HZ/,
  'the segment thumb keeps the responsive 120 Hz spring');
assert.match(hub, /\.fontSize\(SEGMENT_LABEL\)/,
  'tab labels use the shared typography token');
assert.doesNotMatch(hub, /Scroll\(\)\s*\{[^]*?\}\s*\.scrollBar\(BarState\.(?:Auto|On)\)/,
  'the Control Hub does not opt an in-file scroll back into visible scrollbars');

console.log('PASS Control Hub scrollbars, tab-switch state hygiene, animation, and typography');
