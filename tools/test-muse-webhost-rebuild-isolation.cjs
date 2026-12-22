'use strict';

// Regression test: MuseWebHost's <Web> attribute chain (onPageVisible,
// onFirstScreenPaint, javaScriptProxy, runJavaScriptOnDocumentStart, ...) must
// stay isolated from volatile load state: progress ticks, gate status/error
// text, title, traffic publishes and parent AppUiSnapshot re-publishes.
//
// ArkUI V1 object @Props re-notify on EVERY parent prop sync (the parent
// snapshot hands over a fresh deep copy of `documentStartScripts`, and the
// @Prop reset deep-copies again), so any reactive read inside the <Web> build
// closure re-evaluates the whole attribute chain. The host therefore:
//   1. keeps @Prop documentStartScripts off the build closure: a content-
//      deduping @Watch commits to a plain applied list and bumps a primitive
//      @State revision that is the closure's only script dependency;
//   2. reads only primitive @Props (isDark / isIncognito) besides that;
//   3. delegates the progress bar, retained retry and gate overlay to
//      lightweight child components that only receive primitive @Props;
//   4. evaluates the startup-overlay policy without reading lastProgress.

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));

const root = path.resolve(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(root, file + '.ets'), 'utf8');
const host = read('web/MuseWebHost');
const lifecycle = read('web/WebLifecycle');
const overlays = read('web/MuseWebOverlays');

// ---------------------------------------------------------------------------
// Source scanners (comments stripped, string literals skipped).
// ---------------------------------------------------------------------------
function skipString(source, start) {
  const quote = source[start];
  let i = start + 1;
  while (i < source.length) {
    const ch = source[i];
    if (ch === '\\') { i += 2; continue; }
    i++;
    if (ch === quote) { return i; }
  }
  return i;
}

function stripComments(source) {
  let out = '';
  let i = 0;
  while (i < source.length) {
    const ch = source[i];
    if (ch === "'" || ch === '"' || ch === '`') {
      const end = skipString(source, i);
      out += source.slice(i, end);
      i = end;
      continue;
    }
    if (ch === '/' && source[i + 1] === '/') {
      while (i < source.length && source[i] !== '\n') { i++; }
      continue;
    }
    if (ch === '/' && source[i + 1] === '*') {
      i += 2;
      while (i < source.length && !(source[i] === '*' && source[i + 1] === '/')) {
        if (source[i] === '\n') { out += '\n'; }
        i++;
      }
      i += 2;
      continue;
    }
    out += ch;
    i++;
  }
  return out;
}

function matchDelimiter(source, openIndex, open, close) {
  assert.equal(source[openIndex], open, 'expected ' + open + ' at ' + openIndex);
  let depth = 0;
  let i = openIndex;
  while (i < source.length) {
    const ch = source[i];
    if (ch === "'" || ch === '"' || ch === '`') { i = skipString(source, i); continue; }
    if (ch === open) { depth++; }
    else if (ch === close) {
      depth--;
      if (depth === 0) { return i; }
    }
    i++;
  }
  throw new Error('unbalanced ' + open + close);
}

function splitTopLevelArgs(text) {
  const args = [];
  let depth = 0;
  let start = 0;
  let i = 0;
  while (i < text.length) {
    const ch = text[i];
    if (ch === "'" || ch === '"' || ch === '`') { i = skipString(text, i); continue; }
    if (ch === '(' || ch === '[' || ch === '{') { depth++; }
    else if (ch === ')' || ch === ']' || ch === '}') { depth--; }
    else if (ch === ',' && depth === 0) {
      args.push(text.slice(start, i));
      start = i + 1;
    }
    i++;
  }
  const tail = text.slice(start);
  if (tail.trim().length > 0) { args.push(tail); }
  return args;
}

function collectReactiveFields(source) {
  const fields = new Map();
  const decorator = /@(Prop|State|StorageProp|StorageLink|Link|Consume|Provide|ObjectLink)\b/g;
  let match;
  while ((match = decorator.exec(source)) !== null) {
    const semi = source.indexOf(';', match.index);
    assert.ok(semi > 0, 'decorated member terminates');
    let decl = source.slice(match.index + match[0].length, semi);
    decl = decl.replace(/@\w+\s*\([^)]*\)/g, ' ');
    decl = decl.replace(/^\s*\([^)]*\)/, ' ');
    decl = decl.trim().replace(/^(?:private|public|protected)\s+/, '').trim();
    const parsed = /^([A-Za-z_$][\w$]*)\s*:\s*([^=]+?)\s*=/.exec(decl);
    assert.ok(parsed, 'reactive member declaration parsed: ' + decl);
    fields.set(parsed[1], { kind: match[1], type: parsed[2].trim() });
    decorator.lastIndex = semi;
  }
  return fields;
}

function extractMethod(source, name) {
  const pattern = new RegExp('\\n  (?:private\\s+|public\\s+)?' + name + '\\s*\\(');
  const match = pattern.exec(source);
  assert.ok(match, 'method ' + name + ' exists');
  const paramsOpen = match.index + match[0].length - 1;
  const paramsClose = matchDelimiter(source, paramsOpen, '(', ')');
  const bodyOpen = source.indexOf('{', paramsClose);
  assert.ok(bodyOpen > 0, 'method ' + name + ' has a body');
  const bodyClose = matchDelimiter(source, bodyOpen, '{', '}');
  return source.slice(match.index + 1, bodyClose + 1);
}

function extractFunction(source, name) {
  const pattern = new RegExp('export function ' + name + '\\s*\\(');
  const match = pattern.exec(source);
  assert.ok(match, 'function ' + name + ' exists');
  const paramsOpen = match.index + match[0].length - 1;
  const paramsClose = matchDelimiter(source, paramsOpen, '(', ')');
  const bodyOpen = source.indexOf('{', paramsClose);
  assert.ok(bodyOpen > 0, 'function ' + name + ' has a body');
  const bodyClose = matchDelimiter(source, bodyOpen, '{', '}');
  return source.slice(match.index, bodyClose + 1);
}

function isCallbackExpression(text) {
  return /=>|\bfunction\b/.test(text);
}

// ---------------------------------------------------------------------------
// 1. The <Web> attribute chain only reads primitive isDark / isIncognito.
// ---------------------------------------------------------------------------
const hostStripped = stripComments(host);
const reactiveFields = collectReactiveFields(hostStripped);
assert.ok(reactiveFields.has('documentStartScripts'), '@Prop documentStartScripts is recognized');
assert.ok(reactiveFields.has('documentStartScriptsRevision'), '@State documentStartScriptsRevision is recognized');
assert.ok(reactiveFields.has('lastProgress'), '@State lastProgress is recognized');

const buildStart = hostStripped.indexOf('\n  build() {');
assert.ok(buildStart >= 0, 'MuseWebHost.build exists');
const webStart = hostStripped.indexOf('Web({', buildStart);
assert.ok(webStart >= 0, 'MuseWebHost.build creates the <Web> node');

const webCalls = [];
{
  let cursor = webStart + 'Web'.length;
  assert.equal(hostStripped[cursor], '(');
  const close = matchDelimiter(hostStripped, cursor, '(', ')');
  webCalls.push({ name: 'Web', args: splitTopLevelArgs(hostStripped.slice(cursor + 1, close)) });
  cursor = close + 1;
  while (cursor < hostStripped.length) {
    while (cursor < hostStripped.length && /\s/.test(hostStripped[cursor])) { cursor++; }
    if (hostStripped[cursor] !== '.') { break; }
    cursor++;
    const nameMatch = /^[A-Za-z_$][\w$]*/.exec(hostStripped.slice(cursor));
    assert.ok(nameMatch, 'Web chain attribute name');
    const name = nameMatch[0];
    cursor += name.length;
    while (cursor < hostStripped.length && /\s/.test(hostStripped[cursor])) { cursor++; }
    assert.equal(hostStripped[cursor], '(', 'Web chain attribute call parentheses for .' + name);
    const attrClose = matchDelimiter(hostStripped, cursor, '(', ')');
    webCalls.push({ name, args: splitTopLevelArgs(hostStripped.slice(cursor + 1, attrClose)) });
    cursor = attrClose + 1;
  }
}

const webAttributes = webCalls.map(call => call.name);
for (const attribute of ['onPageVisible', 'onFirstScreenPaint', 'javaScriptProxy',
  'runJavaScriptOnDocumentStart', 'onProgressChange', 'onTitleReceive']) {
  assert.ok(webAttributes.includes(attribute), 'Web attribute chain still registers .' + attribute);
}

const reactiveReadsInWebChain = new Set();
const helperCallsInWebChain = new Set();
for (const call of webCalls) {
  for (const arg of call.args) {
    if (isCallbackExpression(arg)) { continue; }
    for (const read of arg.matchAll(/this\.([A-Za-z_$][\w$]*)/g)) {
      const field = read[1];
      if (reactiveFields.has(field)) {
        reactiveReadsInWebChain.add(field);
      }
      if (arg.slice(read.index + read[0].length).startsWith('(')) {
        helperCallsInWebChain.add(call.name + '->' + field);
      }
    }
  }
}

assert.deepEqual([...reactiveReadsInWebChain].sort(), ['isDark', 'isIncognito'],
  '<Web> attribute expressions only read the primitive isDark / isIncognito flags');
assert.equal(reactiveFields.get('isDark').kind, 'Prop');
assert.equal(reactiveFields.get('isDark').type, 'boolean');
assert.equal(reactiveFields.get('isIncognito').kind, 'Prop');
assert.equal(reactiveFields.get('isIncognito').type, 'boolean');
for (const volatile of ['lastProgress', 'lastProgressSample', 'proxyGateError', 'proxyGateStatusText',
  'lastTitle', 'isLoading', 'awaitingFirstContent', 'documentStartScripts', 'fingerprint']) {
  assert.ok(!reactiveReadsInWebChain.has(volatile),
    volatile + ' must never dirty the <Web> attribute closure');
}

assert.deepEqual([...helperCallsInWebChain].sort(),
  ['runJavaScriptOnDocumentStart->documentStartScriptsForLoad'],
  'documentStartScriptsForLoad is the only host helper the <Web> chain evaluates at build time');
const documentStartCall = webCalls.find(call => call.name === 'runJavaScriptOnDocumentStart');
assert.equal(documentStartCall.args.length, 1);
assert.equal(documentStartCall.args[0].trim(), 'this.documentStartScriptsForLoad()');

// ---------------------------------------------------------------------------
// 2. documentStartScripts @Watch -> applied clone + primitive @State revision.
// ---------------------------------------------------------------------------
assert.match(hostStripped,
  /@Prop\s+@Watch\('onDocumentStartScriptsChanged'\)\s+documentStartScripts\s*:/,
  'documentStartScripts carries the dedupe @Watch');
assert.equal(reactiveFields.get('documentStartScriptsRevision').kind, 'State');
assert.equal(reactiveFields.get('documentStartScriptsRevision').type, 'number');

const onChangedSource = extractMethod(hostStripped, 'onDocumentStartScriptsChanged');
const applySource = extractMethod(hostStripped, 'applyDocumentStartScripts');
const forLoadSource = extractMethod(hostStripped, 'documentStartScriptsForLoad');

function reactiveReadsIn(text) {
  return [...new Set([...text.matchAll(/this\.([A-Za-z_$][\w$]*)/g)]
    .map(match => match[1]).filter(name => reactiveFields.has(name)))].sort();
}

assert.deepEqual(reactiveReadsIn(forLoadSource), ['documentStartScriptsRevision'],
  'documentStartScriptsForLoad depends on the revision @State only');
assert.doesNotMatch(forLoadSource, /this\.documentStartScripts\b/,
  'documentStartScriptsForLoad never reads the raw @Prop');
assert.match(forLoadSource, /this\.appliedDocumentStartScripts/,
  'documentStartScriptsForLoad filters the applied script list');
assert.deepEqual(reactiveReadsIn(applySource), ['documentStartScriptsRevision'],
  'applyDocumentStartScripts only writes the revision @State');
assert.deepEqual(reactiveReadsIn(onChangedSource), ['documentStartScripts'],
  'the @Watch handler is the only place that reads the raw @Prop');

// Startup overlay policy must not read lastProgress.
const showStartupSource = extractMethod(hostStripped, 'showStartupLoading');
assert.deepEqual(reactiveReadsIn(showStartupSource),
  ['awaitingFirstContent', 'isLoading', 'proxyGateReady'],
  'showStartupLoading reads only the overlay flags');
assert.doesNotMatch(showStartupSource, /lastProgress/,
  'showStartupLoading no longer reads the progress tick');
assert.match(showStartupSource, /shouldShowStartupOverlay\(/);

const lifecycleStripped = stripComments(lifecycle);
const overlayPolicy = extractFunction(lifecycleStripped, 'shouldShowStartupOverlay');
assert.match(overlayPolicy, /return\s+isLoading\s*&&\s*awaitingFirstContent\s*;/);
assert.doesNotMatch(overlayPolicy, /progress/i, 'shouldShowStartupOverlay ignores progress');
assert.match(extractFunction(lifecycleStripped, 'shouldShowStartupLoading'),
  /shouldShowStartupOverlay\(state\.isLoading, state\.awaitingFirstContent, proxyGateReady\)/,
  'shouldShowStartupLoading delegates to the flag-only policy');

// ---------------------------------------------------------------------------
// 3. Behaviour: identical parent re-syncs never bump the Web dependency.
// ---------------------------------------------------------------------------
function sameDocumentStartScriptsBuild() {
  const sameSource = extractFunction(hostStripped, 'sameDocumentStartScripts');
  const fixtureCode = [
    sameSource,
    "const ICON_BOOST_JS: string = '__ICON_BOOST__';",
    'class Fixture {',
    '  constructor() {',
    '    this.documentStartScripts = [];',
    '    this.appliedDocumentStartScripts = [];',
    '    this.documentStartScriptsRevision = 0;',
    "    this.defaultEnhancementScripts = [{ script: 'default', scriptRules: ['https://muse.ai'] }];",
    "    this.downloadScripts = [{ script: 'download', scriptRules: ['https://muse.ai'] }];",
    '    this.cachedDocumentStartRevision = -1;',
    '    this.cachedDocumentStartSource = null;',
    '    this.cachedDocumentStartLoadScripts = [];',
    '  }',
    onChangedSource,
    applySource,
    forLoadSource,
    '}',
    'exports.Fixture = Fixture;',
    'exports.ICON_BOOST_JS = ICON_BOOST_JS;'
  ].join('\n');
  const output = ts.transpileModule(fixtureCode, {
    compilerOptions: { target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS }
  }).outputText;
  const fixtureModule = { exports: {} };
  new Function('exports', 'module', output)(fixtureModule.exports, fixtureModule);
  return fixtureModule.exports;
}

const fixture = sameDocumentStartScriptsBuild();
const sameDocumentStartScripts = fixture.sameDocumentStartScripts;
assert.equal(typeof sameDocumentStartScripts, 'function', 'real sameDocumentStartScripts is extracted');
assert.equal(sameDocumentStartScripts([], []), true);
const scriptA = { script: 'a', scriptRules: ['https://muse.ai'] };
assert.equal(sameDocumentStartScripts([scriptA], [scriptA]), true, 'identical references match');
assert.equal(sameDocumentStartScripts([scriptA], [{ script: 'a', scriptRules: ['https://muse.ai'] }]), true,
  'deep-copied equal content matches');
assert.equal(sameDocumentStartScripts([scriptA], [{ script: 'b', scriptRules: ['https://muse.ai'] }]), false,
  'changed script body is detected');
assert.equal(sameDocumentStartScripts([scriptA],
  [{ script: 'a', scriptRules: ['https://muse.ai', 'https://www.muse.ai'] }]), false,
  'extra script rule is detected');
assert.equal(sameDocumentStartScripts([scriptA], [{ script: 'a', scriptRules: ['https://app.muse.ai'] }]), false,
  'changed script rule text is detected');
assert.equal(sameDocumentStartScripts([scriptA], []), false, 'different lengths are detected');

const ICON_BOOST = fixture.ICON_BOOST_JS;
const cloneScripts = list => list.map(item => ({ script: item.script, scriptRules: item.scriptRules.slice() }));
const mountSnapshot = [
  { script: 'fingerprint', scriptRules: ['https://muse.ai', 'https://www.muse.ai'] },
  { script: 'restore', scriptRules: ['https://muse.ai'] },
  { script: ICON_BOOST, scriptRules: ['https://muse.ai'] }
];
const hostFixture = new fixture.Fixture();
// aboutToAppear seeds the applied set from the mount-time @Prop.
hostFixture.documentStartScripts = cloneScripts(mountSnapshot);
hostFixture.applyDocumentStartScripts(hostFixture.documentStartScripts);
assert.equal(hostFixture.documentStartScriptsRevision, 1, 'mount applies the initial scripts once');
const appliedAtMount = hostFixture.appliedDocumentStartScripts;
assert.notEqual(appliedAtMount, hostFixture.documentStartScripts, 'applied list is a private clone');
const mountLoadScripts = hostFixture.documentStartScriptsForLoad();
assert.deepEqual(mountLoadScripts.map(item => item.script), ['fingerprint', 'restore', 'download'],
  'icon boost is excluded and the download bridge is appended');
assert.equal(hostFixture.documentStartScriptsForLoad(), mountLoadScripts, 'load bundle is cached');

// Twelve parent AppUiSnapshot publishes: each resets the object @Prop with a
// fresh deep copy and fires @Watch unconditionally.
for (let i = 0; i < 12; i++) {
  hostFixture.documentStartScripts = cloneScripts(mountSnapshot);
  hostFixture.onDocumentStartScriptsChanged();
}
assert.equal(hostFixture.documentStartScriptsRevision, 1,
  'identical parent re-syncs never advance the <Web> closure dependency');
assert.equal(hostFixture.appliedDocumentStartScripts, appliedAtMount,
  'identical parent re-syncs keep the applied list identity');
assert.equal(hostFixture.documentStartScriptsForLoad(), mountLoadScripts,
  'identical parent re-syncs never invalidate the Web script cache');

// First clean Muse page end drops the one-shot storage-restore script.
const afterRestore = [
  { script: 'fingerprint', scriptRules: ['https://muse.ai', 'https://www.muse.ai'] },
  { script: ICON_BOOST, scriptRules: ['https://muse.ai'] }
];
hostFixture.documentStartScripts = cloneScripts(afterRestore);
hostFixture.onDocumentStartScriptsChanged();
assert.equal(hostFixture.documentStartScriptsRevision, 2,
  'a real content change advances the <Web> closure dependency once');
assert.notEqual(hostFixture.appliedDocumentStartScripts, appliedAtMount);
assert.deepEqual(hostFixture.documentStartScriptsForLoad().map(item => item.script),
  ['fingerprint', 'download'], 'the post-restore script set is applied');
hostFixture.documentStartScripts = cloneScripts(afterRestore);
hostFixture.onDocumentStartScriptsChanged();
assert.equal(hostFixture.documentStartScriptsRevision, 2,
  'a repeated identical sync after a real change does not advance again');

const mutableIncoming = cloneScripts(afterRestore);
mutableIncoming.push({ script: 'late', scriptRules: [] });
hostFixture.applyDocumentStartScripts(mutableIncoming);
assert.equal(hostFixture.documentStartScriptsRevision, 3);
mutableIncoming.length = 0;
assert.deepEqual(hostFixture.appliedDocumentStartScripts.map(item => item.script),
  ['fingerprint', ICON_BOOST, 'late'], 'applied script list is immune to caller-array mutation');

// ---------------------------------------------------------------------------
// 4. Volatile overlay UI is isolated in lightweight primitive-@Prop children.
// ---------------------------------------------------------------------------
const overlaysStripped = stripComments(overlays);
const overlayBodies = new Map();
for (const match of overlaysStripped.matchAll(/@Component\s+export struct\s+([A-Za-z_$][\w$]*)\s*\{/g)) {
  const open = match.index + match[0].length - 1;
  const close = matchDelimiter(overlaysStripped, open, '{', '}');
  overlayBodies.set(match[1], overlaysStripped.slice(open + 1, close));
}
assert.deepEqual([...overlayBodies.keys()].sort(),
  ['MuseWebGateOverlay', 'MuseWebProgressBar', 'MuseWebRetainedRetryBar'],
  'the three volatile overlays are lightweight child components');
for (const [name, body] of overlayBodies) {
  const props = [...body.matchAll(/@Prop\s+([A-Za-z_$][\w$]*)\s*:\s*([^=;\n]+)/g)];
  assert.ok(props.length > 0, name + ' receives primitive @Prop inputs');
  for (const [, propName, propType] of props) {
    assert.ok(['number', 'boolean', 'string'].includes(propType.trim()),
      name + '.' + propName + ' must be a primitive @Prop, got ' + propType.trim());
  }
  assert.doesNotMatch(body, /\bWeb\s*\(/, name + ' never embeds a Web node');
}

function overlayProps(callee) {
  const marker = callee + '({';
  const idx = hostStripped.indexOf(marker, buildStart);
  assert.ok(idx >= 0, callee + ' is instantiated in MuseWebHost.build');
  const open = idx + callee.length;
  const close = matchDelimiter(hostStripped, open, '(', ')');
  const body = hostStripped.slice(open + 1, close).trim();
  assert.ok(body.startsWith('{') && body.endsWith('}'));
  return splitTopLevelArgs(body.slice(1, -1)).map(raw => {
    const entry = raw.trim();
    const colon = entry.indexOf(':');
    return { name: entry.slice(0, colon).trim(), value: entry.slice(colon + 1).trim() };
  });
}

for (const [callee, expected] of [
  ['MuseWebProgressBar', { progress: 'lastProgress', dark: 'isDark', topInset: 'topInsetVp' }],
  ['MuseWebRetainedRetryBar', { dark: 'isDark' }],
  ['MuseWebGateOverlay', { dark: 'isDark', topInset: 'topInsetVp', errorText: 'proxyGateError' }]
]) {
  const entries = overlayProps(callee);
  for (const [propName, field] of Object.entries(expected)) {
    const entry = entries.find(item => item.name === propName);
    assert.ok(entry, callee + ' passes ' + propName);
    assert.equal(entry.value, 'this.' + field, callee + '.' + propName + ' comes straight from host state');
    assert.ok(['number', 'boolean', 'string'].includes(reactiveFields.get(field).type),
      callee + '.' + propName + ' source ' + field + ' is a primitive');
  }
  for (const entry of entries) {
    if (isCallbackExpression(entry.value)) { continue; }
    assert.ok(Object.prototype.hasOwnProperty.call(expected, entry.name),
      callee + ' receives only primitive values besides callbacks (unexpected ' + entry.name + ')');
  }
  assert.ok(!webAttributes.includes(callee), callee + ' is not part of the <Web> attribute chain');
}

console.log('PASS MuseWebHost <Web> rebuild isolation: document-start dedupe, primitive Web reads and child overlays');
