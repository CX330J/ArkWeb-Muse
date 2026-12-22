'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const moduleText = read('entry/src/main/module.json5');

assert.match(moduleText, /"scheme": "musearkweb",\s*"host": "thread"/);
assert.match(moduleText, /"scheme": "musearkweb",\s*"host": "main"/);
assert.doesNotMatch(moduleText, /"host": "thread"[\s\S]*?"pathStartWith"/);
assert.doesNotMatch(moduleText, /"host": "push"[\s\S]*?"pathStartWith"/);
assert.doesNotMatch(moduleText, /"host": "conversation"[\s\S]*?"pathStartWith"/);

console.log('PASS musearkweb thread, push and conversation skills use host matching without a doubled slash prefix');
