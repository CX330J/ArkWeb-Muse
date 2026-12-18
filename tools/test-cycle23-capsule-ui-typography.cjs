'use strict';

// ArkUI source contracts and the production color helpers, run without a device.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const ts = require(process.argv[2] || path.join(process.env.DEVECO_HOME || 'D:/DevEco Studio',
  'tools/ohpm/node_modules/typescript/lib/typescript.js'));
const ui = path.resolve(__dirname, '../entry/src/main/ets/ui');
const read = file => fs.readFileSync(path.join(ui, file), 'utf8').replace(/\r/g, '')
  .replace(/\/\*[\s\S]*?\*\/|^[ \t]*\/\/.*$/gm, comment => comment.replace(/[^\n]/g, ''));
const theme = read('theme/DesignTokens.ets');
const tokens = Object.fromEntries([...theme.matchAll(/export const (\w+): number = ([\d.]+);/g)]
  .map(([, name, value]) => [name, Number(value)]));
const expected = {
  SPACE_XS: 4, SPACE_SM: 8, SPACE_MD: 12, SPACE_LG: 16,
  TITLE_SHEET: 18, TITLE_SECTION: 15, TITLE_ROW: 14, BODY: 13, BUTTON_PRIMARY: 14,
  BUTTON_COMPACT: 12, CAPTION: 12, BADGE: 11, SEGMENT_LABEL: 13, FONT_ICON: 16,
  WEIGHT_REGULAR: 400, WEIGHT_MEDIUM: 500, WEIGHT_SEMI: 600, WEIGHT_BOLD: 700,
  BUTTON_PRIMARY_HEIGHT: 40, BUTTON_PRIMARY_RADIUS: 11, BUTTON_PRIMARY_PADDING: 14,
  BUTTON_COMPACT_HEIGHT: 32, BUTTON_COMPACT_RADIUS: 9, BUTTON_COMPACT_PADDING: 8,
  CARD_PADDING: 12, CARD_GAP: 10, CARD_RADIUS: 14, CARD_BORDER: 0.5,
  CONTROL_RADIUS: 10, FIELD_HEIGHT: 40, SEGMENT_BAR_HEIGHT: 38
};
for (const [name, value] of Object.entries(expected)) assert.equal(tokens[name], value, name);
assert.match(theme, /TYPOGRAPHY_SCALE: Array<number> = \[\s*BADGE, CAPTION, BODY, TITLE_ROW, TITLE_SECTION, TITLE_SHEET\s*\]/);
assert.match(theme, /FIELD_PLACEHOLDER: Font = \{ size: BODY, weight: WEIGHT_REGULAR \}/);
for (const kind of ['PRIMARY', 'COMPACT']) {
  assert.match(theme, new RegExp(`${kind}_INSETS: Padding = \\{ left: BUTTON_${kind}_PADDING, right: BUTTON_${kind}_PADDING \\}`));
}

const pages = [
  'accounts/AccountCard', 'accounts/AccountTabView', 'accounts/CloudPushPanel',
  'accounts/FingerprintDetailSheet', 'accounts/HuaweiAccountRow',
  'advanced/AdvancedProxyTabView', 'advanced/AutoSelectScoreCard', 'advanced/ChainedProxyCard',
  'advanced/PoolTargetCard', 'advanced/SmartFilterPanel', 'hub/CapsuleBackupPanel',
  'hub/ControlHubSheet', 'proxy/NetworkAutomationCard', 'proxy/NodeExplorerView',
  'proxy/ProxyTabView', 'proxy/ProxyUiWidgets', 'proxy/SubscriptionSheet',
  'shell/EdgeControlPill', 'shell/StartupLoadingView'
];
const sources = new Map();
for (const file of fs.readdirSync(ui, { recursive: true })) {
  if (!file.endsWith('.ets')) continue;
  const source = read(file);
  assert.doesNotMatch(source, /\.bypassVsyncCondition\s*\(/, file);
  if (/@Component(?:V2)?\b|@Builder\b/.test(source)) sources.set(file.slice(0, -4).split(path.sep).join('/'), source);
}
for (const page of pages) assert.ok(sources.has(page), `missing UI component ${page}`);

// A label must own its modifiers. Stop at the next sibling so a compliant
// neighbour cannot mask a missing font, weight, or geometry on this button.
function components(source) {
  const lines = source.split('\n');
  const result = [];
  for (let i = 0; i < lines.length; i++) {
    const match = lines[i].match(/^( *)(Button|Text|TextInput|TextArea|SymbolGlyph)\(/);
    if (!match) continue;
    const [, indent, type] = match;
    const custom = type === 'Button' && lines[i].endsWith('{');
    let end = i + 1;
    if (custom) {
      while (end < lines.length && lines[end] !== indent + '}') end++;
      assert.ok(end < lines.length, `unclosed custom button at ${i + 1}`);
      end++;
    }
    const start = end;
    while (end < lines.length && (!lines[end].trim() || lines[end].startsWith(indent + ' ') ||
      (custom && lines[end].startsWith(indent + '.')))) end++;
    result.push({ type, custom, line: i + 1, text: lines.slice(i, end).join('\n'),
      attrs: lines.slice(custom ? start : i, end).join('\n') });
  }
  return result;
}

const weights = {
  TITLE_SHEET: 'WEIGHT_BOLD', TITLE_SECTION: 'WEIGHT_SEMI', TITLE_ROW: 'WEIGHT_MEDIUM',
  BODY: 'WEIGHT_REGULAR', BUTTON_PRIMARY: 'WEIGHT_MEDIUM', BUTTON_COMPACT: 'WEIGHT_MEDIUM',
  CAPTION: 'WEIGHT_REGULAR', BADGE: 'WEIGHT_MEDIUM', FONT_ICON: 'WEIGHT_MEDIUM',
  SEGMENT_LABEL: 'tab === this.currentTab ? WEIGHT_SEMI : WEIGHT_MEDIUM',
  'this.segmentFontSize': 'this.effectiveSelected() === option.value ? WEIGHT_SEMI : WEIGHT_MEDIUM'
};
const props = { segmentFontSize: 'SEGMENT_LABEL', barHeight: 'SEGMENT_BAR_HEIGHT', glyphSize: 'FONT_ICON' };
const buttons = [];
let labels = 0;
let fields = 0;
for (const [page, source] of sources) {
  assert.match(source, /from '\.\.\/theme\/DesignTokens'/, page);
  assert.doesNotMatch(source, /\.(?:font|fontSize|fontWeight|minFontSize|maxFontSize)\(\s*['"]?\d/, page);
  assert.doesNotMatch(source, /button(?:Height|Radius):/, page);
  for (const [, prop, value] of source.matchAll(/\b(segmentFontSize|barHeight|glyphSize):\s*(?:number = )?(\w+)/g)) {
    assert.equal(value, props[prop], `${page} ${prop}`);
  }
  for (const match of source.matchAll(/^( *)\.borderRadius\(CARD_RADIUS\)/gm)) {
    const indent = match[1];
    const before = source.slice(0, match.index);
    const card = before.slice(before.lastIndexOf(`\n${indent}}\n`));
    if (page === 'accounts/CloudPushPanel') {
      // The header keeps its full-width hit area. Each drawer branch owns its insets.
      assert.match(source, /\.height\(52\)\s*\.padding\(\{ left: CARD_PADDING, right: CARD_PADDING \}\)/);
      assert.equal([...source.matchAll(/\.padding\(\{ left: CARD_PADDING, right: CARD_PADDING, bottom: CARD_PADDING \}\)/g)].length, 2);
    } else if (page === 'proxy/SubscriptionSheet' && card.includes('left: SPACE_SM, right: SPACE_SM, top: CARD_PADDING')) {
      assert.match(card, /\.padding\(\{ left: SPACE_SM, right: SPACE_SM, top: CARD_PADDING, bottom: CARD_PADDING \}\)/);
    } else {
      assert.match(card, /\.padding\((?:CARD_PADDING|\{ left: CARD_PADDING, right: CARD_PADDING \})\)/, `${page} card padding`);
    }
    assert.match(card, /\.border\(\{\s*width: (?:this\.isActive \? 1 : )?CARD_BORDER,/, `${page} card border`);
  }
  if (page !== 'hub/CapsuleBackupPanel') assert.doesNotMatch(source, /本地诊断日志/, page);
  const controls = components(source);
  for (const { type, custom, line, text, attrs } of controls) {
    const at = `${page}:${line}`;
    const values = key => [...attrs.matchAll(new RegExp(`\\.${key}\\((.*)\\)`, 'g'))].map(m => m[1]);
    const only = (key, value) => assert.deepEqual(values(key), [value], `${at} ${key}`);
    if (type === 'SymbolGlyph') {
      assert.match(values('fontSize')[0], /^(?:BUTTON_PRIMARY|BUTTON_COMPACT|FONT_ICON|this\.glyphSize)$/, at);
      assert.equal(values('fontSize').length, 1, at);
      continue;
    }
    let role = values('fontSize')[0];
    if (custom) {
      // The entire Huawei account card is the accessible hit target. Its
      // trailing action and title are checked separately as Text controls.
      if (page === 'accounts/HuaweiAccountRow') {
        assert.match(text, /Text\('华为帐号'\)\s*\.fontSize\(TITLE_ROW\)/, at);
        assert.match(text, /Text\(this\.actionLabel\(\)\)\s*\.fontSize\(BUTTON_COMPACT\)/, at);
        only('height', '52');
        only('borderRadius', 'CARD_RADIUS');
        only('padding', '{ left: CARD_PADDING, right: CARD_PADDING }');
        assert.match(attrs, /\.onClick\(\(\) => \{ this\.authorize\(\); \}\)/, at);
        continue;
      }
      const label = text.match(/^\s*Text\(.+?\)\s*\.fontSize\((\w+)\)/m);
      if (!label) {
        assert.equal(page, 'hub/CapsuleBackupPanel', at);
        assert.match(text, /sys\.symbol\.chevron_left/, at);
        continue;
      }
      role = label[1];
      assert.match(text, /\.maxLines\(1\)\s*\.textOverflow\(\{ overflow: TextOverflow\.Ellipsis \}\)/, at);
      assert.deepEqual(values('fontSize'), [], at);
    } else {
      assert.ok(Object.hasOwn(weights, role), `${at} unexpected font ${role}`);
      only('fontSize', role);
      only('fontWeight', weights[role]);
      labels++;
    }
    if (type === 'TextInput' || type === 'TextArea') {
      assert.equal(role, 'BODY', at);
      only('placeholderFont', 'FIELD_PLACEHOLDER');
      only('borderRadius', 'CONTROL_RADIUS');
      if (type === 'TextInput') only('height', 'FIELD_HEIGHT');
      fields++;
    }
    const accountAction = page === 'accounts/HuaweiAccountRow' && text.includes('Text(this.actionLabel())');
    if (type === 'Text' && (attrs.includes('.onClick(') || accountAction) &&
        !/Text\((?:rule\.pattern|option\.label|'⋯'|'✕')\)/.test(text)) {
      assert.equal(role, 'BUTTON_COMPACT', at);
      only('height', 'BUTTON_COMPACT_HEIGHT');
      only('borderRadius', 'BUTTON_COMPACT_RADIUS');
      only('padding', 'COMPACT_INSETS');
      only('maxLines', '1');
    }
    if (type !== 'Button') continue;
    assert.ok(['BUTTON_PRIMARY', 'BUTTON_COMPACT'].includes(role), `${at} button uses ${role}`);
    assert.match(text, /type: ButtonType\.Normal/, at);
    if (!custom) {
      only('labelStyle', '{ maxLines: 1, overflow: TextOverflow.Ellipsis }');
      assert.ok(attrs.indexOf('.labelStyle(') < attrs.indexOf('.fontSize('), `${at} label overrides font`);
    }
    only('height', `${role}_HEIGHT`);
    only('borderRadius', `${role}_RADIUS`);
    const heroAction = page === 'proxy/ProxyTabView' && /Text\((?:this\.)?model\.(toggleLabel|autoSelectLabel|batchLabel)\)/.test(text);
    only('padding', heroAction ? 'HERO_ACTION_INSETS' : role === 'BUTTON_PRIMARY' ? 'PRIMARY_INSETS' : 'COMPACT_INSETS');
    buttons.push({ page, role, text, attrs });
  }
}

function button(page, label) {
  const found = buttons.filter(b => b.page === page && b.text.includes(label));
  assert.equal(found.length, 1, `${page} ${label}`);
  return found[0];
}
const chain = 'advanced/ChainedProxyCard';
assert.match(sources.get(chain), /Row\(\{ space: SPACE_SM \}\) \{\s*Button\(this\.saving .*'保存配置'[\s\S]*?this\.saveNow\(\)\)\s*Button\(this\.probing .*'链路检测'/);
for (const label of ["'保存配置'", "'链路检测'", "'保存并启用链式出口'"]) {
  const action = button(chain, label);
  assert.equal(action.role, 'BUTTON_PRIMARY', label);
  assert.match(action.attrs, /\.fontWeight\(WEIGHT_MEDIUM\)/);
  assert.match(action.attrs, /\.height\(BUTTON_PRIMARY_HEIGHT\)/);
  if (label === "'保存并启用链式出口'") assert.match(action.attrs, /\.width\('100%'\)/);
  else assert.match(action.attrs, /\.layoutWeight\(1\)/);
}
assert.match(button(chain, "'保存配置'").attrs, /\.onClick\(\(\) => this\.saveNow\(\)\)/);
assert.match(button(chain, "'链路检测'").attrs, /\.onClick\(\(\) => this\.runAttributionProbe\(\)\)/);
assert.match(button(chain, "'保存并启用链式出口'").attrs, /\.onClick\(\(\) => this\.saveNow\(\)\)/);
assert.match(sources.get(chain), /private animateGuarded\([\s\S]*?animateAt120Hz\([\s\S]*?this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
for (const drawer of ['landingExpanded', 'advancedExpanded']) {
  assert.match(sources.get(chain),
    new RegExp(`this\\.animateGuarded\\(DROPDOWN_ANIM_MS, [^{]+\\{\\s*this\\.${drawer} = !this\\.${drawer};`), drawer);
}
assert.equal(button(chain, "'解析'").role, 'BUTTON_COMPACT');
const proxy = 'proxy/ProxyTabView';
const power = button(proxy, 'Text(this.model.toggleLabel)');
assert.equal(power.role, 'BUTTON_PRIMARY');
assert.match(power.text, /Text\(this\.model\.toggleLabel\)[\s\S]*?\.fontColor\(this\.model\.toggleInk\)/);
assert.match(power.attrs, /\.backgroundColor\(this\.model\.running\s*\? ProxyUiColors\.danger\(this\.darkMode\)/);
assert.match(sources.get(proxy), /Row\(\{ space: SPACE_XS \}\) \{\s*Button\(\{ type: ButtonType.Normal/);
assert.match(sources.get(proxy), /toggleInk: running \? readableForegroundOn\(ProxyUiColors\.danger\(dark\)\)/);
for (const label of ['autoSelectLabel', 'batchLabel']) {
  const action = button(proxy, `Text(this.model.${label})`);
  assert.equal(action.role, 'BUTTON_PRIMARY');
  assert.match(action.text, /\.fontColor\(ProxyUiColors\.primary\(this\.darkMode\)\)/);
  assert.match(action.attrs, /\.backgroundColor\(ProxyUiColors\.primarySoft\(this\.darkMode\)\)/);
}
assert.match(sources.get('proxy/ProxyUiWidgets'), /struct PrimaryButton \{[\s\S]+?Button\(this\.label,[^}]+}\)\s*\.labelStyle\([^)]+\)\s*\.fontSize\(BUTTON_PRIMARY\)/);
assert.match(sources.get('proxy/SubscriptionSheet'), /PrimaryButton\(\{\s*label: .*'添加订阅'/);
const subscription = components(sources.get('proxy/SubscriptionSheet'));
for (const label of ['普通', '链式', '更新', '删除']) {
  const action = subscription.find(c => c.text.trimStart().startsWith(`Text('${label}')`));
  assert.ok(action, label);
  assert.match(action.attrs, /\.fontSize\(BUTTON_COMPACT\)/, label);
  assert.match(action.attrs, /\.layoutWeight\(1\)/, label);
  assert.match(action.attrs, /\.onClick\(/, label);
}
assert.match(sources.get('hub/CapsuleBackupPanel'), /Text\('通用设置'\)[\s\S]*this\.diagnosticsCard\(\)/);
assert.match(sources.get('hub/CapsuleBackupPanel'), /Text\('本地诊断日志'\)/);
assert.match(sources.get('accounts/AccountTabView'), /if \(this\.generalSettingsOpen\) \{\s*CapsuleBackupPanel\(/);
assert.match(sources.get('shell/EdgeControlPill'), /this\.disposed \|\| epoch !== this\.lifecycleEpoch/);
assert.match(sources.get(proxy), /ProxyHeroCard\(\{\s*model: this\.heroCardModel\(\)/);
assert.match(sources.get('proxy/NodeExplorerView'), /this\.nodeRow\(node, this\.rowVisualFor\(node\)\)/);

const hub = sources.get('hub/ControlHubSheet');
assert.match(hub, /\.height\(SEGMENT_BAR_HEIGHT\)\s*\.padding\(3\)\s*\.borderRadius\(CONTROL_RADIUS\)/);
assert.match(hub, /\.animation\(this\.measuredReady \? SEGMENT_THUMB_ANIMATION : SEGMENT_THUMB_SNAP\)/);
assert.match(hub, /this\.measuredReady = false;\s*this\.segmentTrackInnerWidthVp = rawWidth/);
const account = sources.get('accounts/AccountTabView');
assert.match(account, /\.hitTestBehavior\(this\.generalSettingsOpen \|\| this\.settingsLayerActive \? HitTestMode\.BLOCK_DESCENDANTS/);
assert.match(account, /\.transition\(CAPSULE_SETTINGS_TRANSITION,[\s\S]*?if \(!transitionIn && !this\.disposed && !this\.generalSettingsOpen\)/);
assert.match(account, /additionalSettings: .*this\.cloudPushPanel\(\)/);
assert.match(sources.get('hub/CapsuleBackupPanel'), /this\.additionalSettings\(\)\s*this\.diagnosticsCard\(\)/);

const cloud = 'accounts/CloudPushPanel';
const panel = sources.get(cloud);
assert.match(panel, /Text\('后台推送'\)\s*\.fontSize\(TITLE_SECTION\)/);
assert.match(panel, /profileCache\.get\(this\.profileId\)/);
assert.match(panel, /profileCache\.set\(profile, state\)/);
assert.match(panel, /if \(this\.statusLoaded\) \{\s*this\.pushDetails\(\)\s*} else \{\s*Row[\s\S]*?\.height\(64\)[\s\S]*?\.transition\(dropdownExpandTransition\(\)\)/);
assert.match(panel, /private togglePanel\(\)[\s\S]*?animateAt120Hz\(this\.getUIContext\(\), DROPDOWN_ANIM_MS, dropdownCurve\(\)/);
assert.equal((panel.match(/\.type\(InputType\.Password\)\s*\.enableAutoFill\(false\)/g) || []).length, 2);
for (const label of ['保存令牌', '移除令牌', '授权当前 Muse 账号', '打开 Muse 官方令牌页', '开通并测试', '关闭后台推送']) {
  assert.equal(button(cloud, `'${label}'`).role, 'BUTTON_PRIMARY', label);
}
for (const label of ['刷新状态', '重试']) {
  const action = button(cloud, `'${label}'`);
  assert.equal(action.role, 'BUTTON_COMPACT', label);
  assert.match(action.attrs, /\.fontColor\(ProxyUiColors\.primary\(this\.isDark\)\)/);
  assert.match(action.attrs, /\.backgroundColor\(this\.palette\(\)\.bgElevated\)/);
}

// Execute only the pure palette and contrast helpers. The checks follow any
// change to the actual foreground decision or surface colors in the app.
function section(source, from, to) {
  const start = source.indexOf(from);
  const end = source.indexOf(to, start + from.length);
  assert.ok(start >= 0 && end > start, `missing ${from} through ${to}`);
  return source.slice(start, end);
}
const models = read('proxy/ProxyUiModels.ets');
const colorCode = section(theme, 'const LIGHT_PALETTE', 'export const SPACE_XS') +
  section(models, 'export class ProxyUiColors', 'const NEUTRAL_STATUS_COLORS') +
  section(models, 'function parseHexRgb', 'function hasCjkText');
const compiled = ts.transpileModule(colorCode, { reportDiagnostics: true, compilerOptions: {
  target: ts.ScriptTarget.ES2021, module: ts.ModuleKind.CommonJS
} });
assert.deepEqual(compiled.diagnostics.map(d => d.messageText), []);
const colors = {};
vm.runInNewContext(compiled.outputText, { exports: colors });
const { ProxyUiColors: palette, readableForegroundOn, contrastRatio } = colors;
const stopFill = palette.danger(true);
const stopRatio = contrastRatio(readableForegroundOn(stopFill), stopFill);
const controlRatio = contrastRatio(palette.primary(true), colors.getPalette(true).bgElevated);
const softRatio = contrastRatio(palette.primary(true), palette.primarySoft(true));
assert.ok(stopRatio >= 6, `关闭代理 ${stopRatio}`);
assert.ok(controlRatio >= 5.5, `dark control ${controlRatio}`);
assert.ok(softRatio >= 5.5, `dark secondary action ${softRatio}`);
console.log(`Dark contrast: stop ${stopRatio.toFixed(2)}, control ${controlRatio.toFixed(2)}, soft ${softRatio.toFixed(2)}.`);

// Conservative full-width CJK advances at 1.2x. These are layout budgets,
// not screenshots or a substitute for a device font-shaping test.
for (const width of [360, 390, 420]) {
  const inner = width - 2 * (tokens.SPACE_LG + tokens.CARD_PADDING + tokens.CARD_BORDER);
  const paired = (inner - tokens.SPACE_SM) / 2 - 2 * tokens.BUTTON_PRIMARY_PADDING;
  assert.ok(paired >= '保存配置'.length * tokens.BUTTON_PRIMARY * 1.2, `chain at ${width}`);
  const hero = ['toggleLabel', 'autoSelectLabel', 'batchLabel'].map(key => button(proxy, `Text(this.model.${key})`));
  const shares = hero.map(b => Number(b.attrs.match(/\.layoutWeight\((\d+)\)/)[1]));
  assert.deepEqual(shares, [1,1,1]);
  const sum = shares.reduce((a, b) => a + b);
  hero.forEach(({ role }, i) => {
    const available = (inner - 2 * tokens.SPACE_XS) * shares[i] / sum - 2 * tokens.SPACE_XS;
    const glyphs = ['关闭代理', '立即选优', '测速中'][i].length + 1;
    assert.equal(role, 'BUTTON_PRIMARY');
    assert.match(hero[i].text, /\.minFontSize\(BADGE\)/);
    assert.match(hero[i].attrs, /\.height\(BUTTON_PRIMARY_HEIGHT\)/);
    assert.ok(available >= (glyphs - 1) * tokens.BADGE * 1.2 + tokens[role] + 3, `hero button ${i} at ${width}`);
  });
}
console.log(`Cycle 23 passed across ${sources.size} components, ${labels} labels/fields, ${fields} inputs and ${buttons.length} text buttons.`);
