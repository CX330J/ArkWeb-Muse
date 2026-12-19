const fs = require('fs');
const path = require('path');
const assert = require('assert');

const root = path.resolve(__dirname, '..');
const widgets = fs.readFileSync(path.join(root, 'entry/src/main/ets/ui/proxy/ProxyUiWidgets.ets'), 'utf8');
const dropdownStart = widgets.indexOf('export struct DropdownIndicator {');
const dropdownEnd = widgets.indexOf('/** Minimum touch target', dropdownStart);
const dropdown = dropdownStart >= 0 && dropdownEnd > dropdownStart
  ? [widgets.slice(dropdownStart, dropdownEnd)] : null;
assert(dropdown, 'DropdownIndicator definition exists');
const row = dropdown[0].match(/Row\([\s\S]*?\n    \.(?:justifyContent|alignItems)[\s\S]*?\n  \}/);
assert(row, 'DropdownIndicator owns a Row with its layout modifiers');
assert(/\.height\(BUTTON_COMPACT_HEIGHT\)/.test(row[0]), 'compact height is owned by the Row');
assert(/\.borderRadius\(BUTTON_COMPACT_RADIUS\)/.test(row[0]), 'compact radius is owned by the Row');
assert(/\.alignItems\(VerticalAlign\.Center\)/.test(row[0]), 'Row centers its children vertically');
assert(/\.justifyContent\(FlexAlign\.Center\)/.test(row[0]), 'Row centers its content horizontally');
assert(/\.padding\(this\.label\.length > 0 \? \{ left: 8, right: 0 \} : 0\)/.test(row[0]),
  'only labeled indicators receive left padding, preserving the right edge');

const callers = [
  'entry/src/main/ets/ui/proxy/NetworkAutomationCard.ets',
  'entry/src/main/ets/ui/proxy/NodeExplorerView.ets',
  'entry/src/main/ets/ui/advanced/AutoSelectScoreCard.ets',
  'entry/src/main/ets/ui/advanced/PoolTargetCard.ets',
  'entry/src/main/ets/ui/accounts/FingerprintDetailSheet.ets',
  'entry/src/main/ets/ui/hub/CapsuleBackupPanel.ets'
];
for (const relative of callers) {
  const source = fs.readFileSync(path.join(root, relative), 'utf8');
  const matches = [...source.matchAll(/DropdownIndicator\s*\([\s\S]*?\n\s*\}\)/g)];
  assert(matches.length > 0, `${relative} retains a DropdownIndicator call`);
  for (const match of matches) {
    const tail = source.slice(match.index + match[0].length).match(/^(?:\s*\.[\s\S]*?)(?=\n\s{4,}[A-Za-z_$][\w$]*\s*\(|\n\s{4,}\}|$)/)?.[0] || '';
    assert(!/\.height\s*\(|\.padding\s*\(/.test(tail), `${relative} does not attach height/padding outside DropdownIndicator`);
    assert(!/\.borderRadius\s*\(/.test(tail), `${relative} does not attach radius outside DropdownIndicator`);
  }
}
console.log('PASS dropdown indicator centering and caller geometry');
