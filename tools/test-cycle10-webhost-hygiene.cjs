'use strict';

// Cycle 10 source-level regression guards for redraw coalescing and teardown.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..', 'entry', 'src', 'main', 'ets', 'web');
const host = fs.readFileSync(path.join(root, 'MuseWebHost.ets'), 'utf8');
const oauth = fs.readFileSync(path.join(root, 'WebOAuthSheet.ets'), 'utf8');
const download = fs.readFileSync(path.join(root, 'WebDownloadService.ets'), 'utf8');

assert.match(host, /initialRetryTimerId: number = -1/);
assert.match(host, /clearTimeout\(this\.initialRetryTimerId\)/);
assert.match(host, /this\.initialRetryTimerId = -1/);
assert.match(host, /private clearInitialRetryTimer\(\): void \{\s*if \(this\.initialRetryTimerId >= 0\)/);
assert.doesNotMatch(host, /private clearInitialRetryTimer\(\): void \{\s*this\.clearInitialRetryTimer\(\);/);
assert.match(host, /if \(this\.anrTimerId >= 0\) \{\s*clearTimeout\(this\.anrTimerId\);/);
assert.match(host, /aboutToDisappear\(\): void \{[\s\S]*?this\.resetInitialRetryState\(\);/);
assert.match(host, /private resetInitialRetryState\(\): void \{\s*this\.clearInitialRetryTimer\(\);/);
assert.match(host, /this\.frameBoostSurfaceVisible === visible/);
assert.match(host, /this\.lastTitle === event\.title/);
assert.match(host, /if \(!this\.isLoading\) \{\s*this\.isLoading = true;/);
assert.match(host, /if \(this\.lastProgress !== 0\) \{\s*this\.lastProgress = 0;/);
assert.doesNotMatch(host, /bypassVsyncCondition/);

for (const helper of ['setProgress', 'setLoadError', 'setPageTitle', 'setCurrentUrl', 'setCanGoBack']) {
  assert.match(oauth, new RegExp(`private ${helper}\\(`));
}
assert.match(oauth, /if \(!this\.disposed && shouldUpdateProgressBar/);
assert.match(oauth, /if \(!this\.disposed\) \{\s*this\.setPageTitle/);
assert.match(oauth, /this\.frameBooster\.dispose\(\)/);

assert.match(download, /MAX_ACTIVE_SAVES: number = 8/);
assert.match(download, /activeSavePaths\.size >= WebDownloadCoordinator\.MAX_ACTIVE_SAVES/);
assert.match(download, /activeSavePaths\.delete\(tempPath\)/);
assert.match(download, /this\.cancelQuietly\(\)/);

console.log('PASS Cycle 10 WebHost/OAuth/Download hygiene guards');
