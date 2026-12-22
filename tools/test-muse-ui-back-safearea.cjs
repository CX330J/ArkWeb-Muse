'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const indexSource = fs.readFileSync(path.join(__dirname,
  '../entry/src/main/ets/pages/Index.ets'), 'utf8').replace(/\r\n/g, '\n');

const dockedStart = indexSource.indexOf(
  'if (this.hubVisible && this.screenWidthVp >= PHONE_BREAKPOINT_VP) {');
assert.ok(dockedStart >= 0, 'tablet docked hub branch exists');
const dockedEnd = indexSource.indexOf('\n      }', dockedStart);
assert.ok(dockedEnd > dockedStart, 'tablet docked hub branch closes');
const dockedBranch = indexSource.slice(dockedStart, dockedEnd);
assert.match(dockedBranch,
  /\.padding\(\{\s*top:\s*this\.topInsetVp,\s*bottom:\s*this\.bottomInsetVp\s*\}\)/,
  'docked panel reserves both system safe areas');

const builderStart = indexSource.indexOf('private hubModalBuilder()');
const builderEnd = indexSource.indexOf('\n  /** Profile targeted by', builderStart);
assert.ok(builderStart >= 0 && builderEnd > builderStart, 'shared hub builder exists');
assert.match(indexSource.slice(builderStart, builderEnd),
  /\.padding\(\{\s*bottom:\s*this\.hubKeyboardInset\(\)\s*\}\)/,
  'keyboard avoidance remains applied inside the panel');

console.log('PASS docked tablet hub applies top and bottom safe-area insets');
console.log('PASS docked hub retains keyboard bottom avoidance');
