'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const ets = path.join(__dirname, '../entry/src/main/ets');
const read = file => fs.readFileSync(path.join(ets, file), 'utf8');

const network = read('ui/proxy/NetworkAutomationCard.ets');
assert.match(network, /selectedValue: this\.state\.ethernetAction,[\s\S]*?onBaseActionChange\('ethernet', toAutoAction\(value\)\)/);
const proxySettings = read('proxy/core/ProxySettings.ets');
assert.match(proxySettings, /ethernetAction/);
const defaultState = read('ui/proxy/ProxyUiModels.ets');
assert.match(defaultState, /ethernetAction:/);

const proxyTab = read('ui/proxy/ProxyTabView.ets');
assert.match(proxyTab, /Text\('切换后刷新网页'\)[\s\S]*?onRefreshAfterSwitchChange/);
assert.match(proxyTab, /Text\('启动时自动选优'\)[\s\S]*?onAutoSelectOnStartChange/);
assert.match(read('app/ShellPanels.ets'), /updateRefreshAfterSwitch[\s\S]*?updateAutoSelectOnStart/);
assert.match(read('ui/hub/ListenerPortCard.ets'), /保存后将重启应用生效/);

const personal = read('core/notifications/PersonalPush.ets');
assert.match(personal, /if \(inFlight\) \{[\s\S]*pendingRenewed = renewed[\s\S]*pendingRequest = pendingRequest \|\| request/);
assert.match(personal, /finally \{\s*inFlight = false;[\s\S]*refreshPersonalPush\(context, nextRequest, nextRenewed\)/);

const timer = read('core/notifications/MuseTimer.ets');
assert.match(timer, /await recordMode\(boundProfile\(\), result\);[\s\S]*remember\(ctx, result\.enabled/);
assert.match(timer, /remember\(ctx,[\s\S]*putString\(LAST_CHECK,now\.toString\(\)\)/);

const route = read('core/notifications/PersonalRoute.ets');
const ability = read('entryability/EntryAbility.ets');
const coordinator = read('app/AppCoordinator.ets');
assert.match(coordinator, /beginNotificationTap\(\): number/);
assert.match(route, /isCurrent: \(\) => boolean[\s\S]*if \(!isCurrent\(\)\) \{ return; \}/);
assert.match(ability, /coordinator\.beginNotificationTap\(\)[\s\S]*openPersonalTap\([\s\S]*isCurrentNotificationTap\(sequence\)/);
assert.match(coordinator, /isCurrentNotificationTap\(sequence: number\): boolean/);
assert.match(coordinator, /queueNotificationRoute\([\s\S]*tapSequence[\s\S]*tapSequence !== this\.notificationTapSequence/);
assert.match(coordinator, /queueCloudDelivery\([\s\S]*beginNotificationTap\(\)/);

const cloud = read('core/notifications/CloudPushService.ets');
assert.match(cloud, /err\.status < 400 \|\| err\.status >= 500[\s\S]*err\.status === 408 \|\| err\.status === 429/);
assert.match(cloud, /err\.status === 404[\s\S]*parkInstalledProfile\(\)[\s\S]*putStringDurable\(this\.key\(item\.profileId\), ''\)/);
assert.match(cloud, /this\.pendingRefreshToken = this\.pendingRefreshToken \|\| refreshToken/);
assert.match(cloud, /this\.restoreProfile\(nextProfileId, nextRefreshToken\)/);
assert.match(cloud, /installationIdFlight: Promise<string> \| null/);

const scripts = read('web/WebEnhancementScripts.ets');
assert.match(scripts, /function listen\(target,type,fn,opts\).*target\.addEventListener\(type,fn,opts\)/);
assert.doesNotMatch(scripts, /if\(!event\|\|!event\.persisted\)original\(event\)/);
assert.match(scripts, /function ownedObserver\(Native\).*function\(fn,opts\).*new Native\([\s\S]*?,opts\)/);
assert.match(scripts, /rootMargin:"240px",threshold:0/);

const host = read('web/MuseWebHost.ets');
assert.equal((host.match(/\.javaScriptProxy\(\{/g) || []).length, 1,
  'notification and theme methods share one registered JavaScript proxy');
assert.match(host, /name: 'museNotifyBridge'[\s\S]*methodList: NOTIFY_BRIDGE_METHOD_LIST/);
assert.match(read('web/WebLifecycle.ets'), /'setSheetOpen', 'report'/);
assert.match(host, /report\(themeJson:[\s\S]*emitter\.emit\(WEB_THEME_EVENT/);
assert.match(scripts, /window\[BRIDGE\]\|\|window\.museNotifyBridge/);
assert.match(scripts, /bridge\.report\(JSON\.stringify\(\{dark:dark,source:source,epoch:/);
assert.match(ability, /onWebThemeReport[\s\S]*reapplyWindowChrome\(\)/);
assert.match(ability, /private reapplyWindowChrome\(\)[\s\S]*const epoch: number = \+\+this\.systemBarEpoch[\s\S]*applyWindowChrome\(windowClass, dark, epoch\)/);
assert.match(ability, /private applySystemBarProperties\([\s\S]*epoch !== this\.systemBarEpoch/);
assert.match(ability, /onForeground\(\)[\s\S]*reapplyForegroundStatusBar\(\)/);
assert.match(ability, /loadContent\([\s\S]*reapplyWindowChrome\(\)/);
assert.match(ability, /onConfigurationUpdate\([\s\S]*reapplyWindowChrome\(\)/);

console.log('PASS Muse settings and notification race regression guards');
