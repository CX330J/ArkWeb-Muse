/**
 * GitHubUpdateChecker.test.ets — pins for the GitHub Release update checker.
 *
 * Covers:
 *  - the locked `UpdateContracts` surface (enum values + default state);
 *  - `normalizeVersionTag` / `compareSemver` (v-prefix, missing components,
 *    prerelease precedence, build metadata, garbage input, antisymmetry);
 *  - `shouldAutoCheckUpdate` cooldown boundaries, invalid clocks/persisted
 *    values and the backwards-clock self-heal;
 *  - `shouldShowUpdateBadge` dismissal semantics;
 *  - `formatReleaseNotesPreview` CRLF/blank-line cleanup, ellipsis caps,
 *    surrogate-pair safety and invalid limits;
 *  - `parseGitHubReleasePayload` full/older/equal releases, draft rejection,
 *    malformed JSON, `.hap` asset preference, URL allowlisting, title and
 *    size fallbacks, and the pinned network constants;
 *  - `parseGitHubReleasesAtom` (zero-rate-limit fallback): link/id tag
 *    extraction, HTML-entity + `<br>`/`<li>` note conversion, canonical
 *    `.hap` URL, empty-feed UP_TO_DATE and non-feed ERROR paths;
 *  - `parseReleaseManifestJson` (Tiers 1–2 CDN manifest): tag/version
 *    handling, derived-tag fallback, URL allowlisting, `.hap` gating and the
 *    error/up-to-date fail-safe paths;
 *  - `parseGitHubWebLatestJson` (Tier 4 web JSON): tag-only payloads, the
 *    canonical release/`.hap` URL convention and malformed-body handling;
 *  - the four-tier constants (`GITHUB_MANIFEST_JSDELIVR_URL`,
 *    `GITHUB_MANIFEST_FASTLY_URL`, `GITHUB_WEB_LATEST_URL`).
 *
 * Pure logic only: no device, no network (the fetcher itself is only pinned
 * as callable — its transport branches are verified on device).
 */

import { describe, it, expect } from '@ohos/hypium';
import {
  AppUpdateReleaseInfo,
  AppUpdateState,
  buildDefaultAppUpdateState,
  UpdateCheckStatus
} from '../main/ets/contracts/UpdateContracts';
import {
  compareSemver,
  fetchLatestGitHubRelease,
  formatReleaseNotesPreview,
  GITHUB_LATEST_RELEASE_API,
  GITHUB_MANIFEST_FASTLY_URL,
  GITHUB_MANIFEST_JSDELIVR_URL,
  GITHUB_RELEASES_ATOM_URL,
  GITHUB_RELEASES_PAGE_URL,
  GITHUB_UPDATE_REPO,
  GITHUB_WEB_LATEST_URL,
  normalizeVersionTag,
  parseGitHubReleasePayload,
  parseGitHubReleasesAtom,
  parseGitHubWebLatestJson,
  parseReleaseManifestJson,
  shouldAutoCheckUpdate,
  shouldShowUpdateBadge,
  UPDATE_CHECK_COOLDOWN_MS,
  UPDATE_CHECK_TIMEOUT_MS
} from '../main/ets/core/update/GitHubUpdateChecker';

/** Ellipsis appended by formatReleaseNotesPreview. */
const ELLIPSIS: string = String.fromCodePoint(0x2026);

/** One full GitHub-shaped release payload with a non-hap + hap asset. */
const FULL_RELEASE_JSON: string = '{'
  + '"tag_name":"v1.0.1",'
  + '"name":"Muse 1.0.1",'
  + '"body":"## 更新内容\\n- 修复问题\\r\\n\\r\\n\\r\\n- 优化性能",'
  + '"published_at":"2026-12-01T08:00:00Z",'
  + '"html_url":"https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.1",'
  + '"draft":false,'
  + '"assets":['
  + '{"name":"notes.txt",'
  + '"browser_download_url":"https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/notes.txt",'
  + '"size":10},'
  + '{"name":"ArkWeb-Muse-1.0.1.hap",'
  + '"browser_download_url":"https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/ArkWeb-Muse-1.0.1.hap",'
  + '"size":12345678}'
  + ']}';

/**
 * One realistic `releases.atom` feed: a link-tagged first entry with escaped
 * HTML notes (double-escaped quotes, `<br/>`, `<li>` bullets) plus a second
 * entry that must be ignored.
 */
const FULL_ATOM_FEED: string = '<?xml version="1.0" encoding="UTF-8"?>'
  + '<feed xmlns="http://www.w3.org/2005/Atom">'
  + '<id>tag:github.com,2008:https://github.com/CX330J/ArkWeb-Muse/releases</id>'
  + '<title>Release notes from ArkWeb-Muse</title>'
  + '<entry>'
  + '<id>tag:github.com,2008:Repository/999999999/v1.0.3</id>'
  + '<updated>2026-12-09T10:30:00Z</updated>'
  + '<link rel="alternate" type="text/html" '
  + 'href="https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.3"/>'
  + '<title>Muse &amp; 1.0.3</title>'
  + '<content type="html">&lt;p&gt;修复 &amp;quot;更新检查&amp;quot;&lt;br/&gt;第二行&lt;/p&gt;'
  + '&lt;ul&gt;&lt;li&gt;条目 A&lt;/li&gt;&lt;li&gt;条目 B&lt;/li&gt;&lt;/ul&gt;</content>'
  + '</entry>'
  + '<entry>'
  + '<id>tag:github.com,2008:Repository/999999999/v1.0.2</id>'
  + '<title>Older release</title>'
  + '</entry>'
  + '</feed>';

/** Atom feed whose first entry carries NO tag link (id fallback only). */
function atomFeedWithIdOnly(tag: string): string {
  return '<feed><entry><id>tag:github.com,2008:Repository/1/' + tag + '</id>'
    + '<title>Release ' + tag + '</title>'
    + '<updated>2026-12-01T00:00:00Z</updated>'
    + '<content type="html">&lt;p&gt;notes&lt;/p&gt;</content>'
    + '</entry></feed>';
}

/** Minimal valid release payload for version-ordering tests. */
function minimalReleaseJson(tag: string): string {
  return '{"tag_name":"' + tag + '",'
    + '"html_url":"https://github.com/CX330J/ArkWeb-Muse/releases/tag/' + tag + '"}';
}

/** Asset payload helper: one release with the given raw assets JSON array. */
function releaseWithAssetsJson(tag: string, assetsJson: string): string {
  return '{"tag_name":"' + tag + '",'
    + '"html_url":"https://github.com/CX330J/ArkWeb-Muse/releases/tag/' + tag + '",'
    + '"assets":' + assetsJson + '}';
}

/** One full repo-root `release.json` manifest payload (Tiers 1–2). */
const FULL_MANIFEST_JSON: string = '{'
  + '"tagName":"v1.0.1",'
  + '"version":"1.0.1",'
  + '"title":"ArkWeb-Muse v1.0.1",'
  + '"notes":"【新增】\\n- 更新提示\\n\\n【修复】\\n- 修复问题",'
  + '"publishedAt":"2026-12-10T00:00:00Z",'
  + '"htmlUrl":"https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.1",'
  + '"hapAssetName":"ArkWeb-Muse-v1.0.1-unsigned.hap",'
  + '"hapDownloadUrl":"https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/'
  + 'ArkWeb-Muse-v1.0.1-unsigned.hap",'
  + '"hapSizeBytes":59708923'
  + '}';

/** Realistic slim GitHub web-frontend JSON (`releases/latest` + JSON). */
const WEB_LATEST_JSON: string = '{'
  + '"id":475527016,'
  + '"tag_name":"v1.0.1",'
  + '"update_url":"/CX330J/ArkWeb-Muse/releases/tag/v1.0.1",'
  + '"update_authenticity_token":"redacted",'
  + '"edit_url":"/CX330J/ArkWeb-Muse/releases/edit/v1.0.1"'
  + '}';

/** Minimal manifest fixture (tag + version only) for ordering/fail-safe tests. */
function minimalManifestJson(tag: string, version: string): string {
  return '{"tagName":"' + tag + '","version":"' + version + '"}';
}

/** Typed release fixture for badge-state tests. */
function releaseOf(tagName: string): AppUpdateReleaseInfo {
  const release: AppUpdateReleaseInfo = {
    tagName: tagName,
    version: normalizeVersionTag(tagName),
    title: 'title',
    notes: '',
    publishedAt: '',
    htmlUrl: GITHUB_RELEASES_PAGE_URL,
    hapAssetName: '',
    hapDownloadUrl: '',
    hapSizeBytes: 0
  };
  return release;
}

/** Typed AppUpdateState fixture for badge tests. */
function stateWith(hasUpdate: boolean, release: AppUpdateReleaseInfo | null,
  dismissedTag: string): AppUpdateState {
  const state: AppUpdateState = buildDefaultAppUpdateState('1.0.0');
  state.status = hasUpdate ? UpdateCheckStatus.AVAILABLE : UpdateCheckStatus.UP_TO_DATE;
  state.hasUpdate = hasUpdate;
  state.release = release;
  state.dismissedTag = dismissedTag;
  return state;
}

/** Deterministic long string without relying on String.prototype.repeat. */
function repeatChar(ch: string, count: number): string {
  let out: string = '';
  for (let i = 0; i < count; i++) {
    out += ch;
  }
  return out;
}

export default function gitHubUpdateCheckerTest() {
  describe('updateContracts', () => {
    it('statusEnumValuesAreStable', 0, () => {
      expect(UpdateCheckStatus.IDLE).assertEqual('idle');
      expect(UpdateCheckStatus.CHECKING).assertEqual('checking');
      expect(UpdateCheckStatus.UP_TO_DATE).assertEqual('up_to_date');
      expect(UpdateCheckStatus.AVAILABLE).assertEqual('available');
      expect(UpdateCheckStatus.ERROR).assertEqual('error');
    });

    it('defaultStateIsIdleAndEmpty', 0, () => {
      const state: AppUpdateState = buildDefaultAppUpdateState('1.2.3');
      expect(state.status).assertEqual(UpdateCheckStatus.IDLE);
      expect(state.currentVersion).assertEqual('1.2.3');
      expect(state.hasUpdate).assertFalse();
      expect(state.dismissedTag).assertEqual('');
      expect(state.lastCheckedAt).assertEqual(0);
      expect(state.errorMessage).assertEqual('');
      expect(state.release === null).assertTrue();
    });
  });

  describe('normalizeVersionTag', () => {
    it('stripsWhitespaceAndOneLeadingV', 0, () => {
      expect(normalizeVersionTag('v1.0.1')).assertEqual('1.0.1');
      expect(normalizeVersionTag('V2.0.0')).assertEqual('2.0.0');
      expect(normalizeVersionTag('  v1.2.3  ')).assertEqual('1.2.3');
      expect(normalizeVersionTag('\tv1.0.0\n')).assertEqual('1.0.0');
      // Only ONE prefix character is stripped.
      expect(normalizeVersionTag('vv1.0.0')).assertEqual('v1.0.0');
    });

    it('keepsPlainVersionsAndEmptyInput', 0, () => {
      expect(normalizeVersionTag('1.0.0')).assertEqual('1.0.0');
      expect(normalizeVersionTag('1.2.0-beta.1')).assertEqual('1.2.0-beta.1');
      expect(normalizeVersionTag('')).assertEqual('');
      expect(normalizeVersionTag('   ')).assertEqual('');
      expect(normalizeVersionTag('v')).assertEqual('');
    });
  });

  describe('compareSemver', () => {
    it('ordersNumericCores', 0, () => {
      expect(compareSemver('1.0.1', '1.0.0') > 0).assertTrue();
      expect(compareSemver('1.0.0', '1.0.1') < 0).assertTrue();
      expect(compareSemver('1.0.0', '1.0.0')).assertEqual(0);
      expect(compareSemver('1.10.0', '1.9.9') > 0).assertTrue();
      expect(compareSemver('2.0.0', '1.99.99') > 0).assertTrue();
      expect(compareSemver('0.9.9', '1.0.0') < 0).assertTrue();
    });

    it('acceptsVPrefixAndWhitespace', 0, () => {
      expect(compareSemver('v1.0.1', '1.0.0') > 0).assertTrue();
      expect(compareSemver('V1.0.0', 'v1.0.0')).assertEqual(0);
      expect(compareSemver(' v1.2.0 ', '1.2.0')).assertEqual(0);
    });

    it('treatsMissingComponentsAsZero', 0, () => {
      expect(compareSemver('1.2', '1.2.0')).assertEqual(0);
      expect(compareSemver('1', '1.0.0')).assertEqual(0);
      expect(compareSemver('1.2.1', '1.2')).assertEqual(1);
      expect(compareSemver('1.2.0.1', '1.2.0')).assertEqual(1);
    });

    it('ordersPrereleasesPerSemver', 0, () => {
      expect(compareSemver('1.2.0-beta.1', '1.2.0') < 0).assertTrue();
      expect(compareSemver('1.2.0', '1.2.0-beta.1') > 0).assertTrue();
      expect(compareSemver('1.2.0-beta.2', '1.2.0-beta.1') > 0).assertTrue();
      // Numeric identifiers compare numerically, not lexically.
      expect(compareSemver('1.2.0-beta.10', '1.2.0-beta.2') > 0).assertTrue();
      expect(compareSemver('1.2.0-alpha', '1.2.0-beta') < 0).assertTrue();
      // Numeric identifiers rank below alphanumeric ones.
      expect(compareSemver('1.2.0-1', '1.2.0-alpha') < 0).assertTrue();
      // A shorter identifier list ranks lower when the prefix matches.
      expect(compareSemver('1.2.0-beta', '1.2.0-beta.1') < 0).assertTrue();
      expect(compareSemver('1.2.0-beta.1', '1.2.0-beta.1')).assertEqual(0);
      expect(compareSemver('v1.2.0-rc.1', '1.2.0')).assertEqual(-1);
    });

    it('ignoresBuildMetadata', 0, () => {
      expect(compareSemver('1.2.3+build.5', '1.2.3')).assertEqual(0);
      expect(compareSemver('1.2.3-beta.1+exp.sha.5114f85', '1.2.3-beta.1'))
        .assertEqual(0);
    });

    it('handlesGarbageWithoutThrowing', 0, () => {
      expect(compareSemver('garbage', '1.0.0') < 0).assertTrue();
      expect(compareSemver('garbage', 'nonsense')).assertEqual(0);
      expect(compareSemver('', '0.0.0')).assertEqual(0);
      expect(compareSemver('...', '0.0.0')).assertEqual(0);
      expect(compareSemver('1.x.0', '1.0.0')).assertEqual(0);
    });

    it('isAntisymmetricAcrossRepresentativePairs', 0, () => {
      const pairs: Array<string> = [
        '1.0.0', '1.0.1', '1.2', '1.2.0-beta.1', 'v2.3.4', 'garbage', ''
      ];
      for (let i = 0; i < pairs.length; i++) {
        for (let j = 0; j < pairs.length; j++) {
          const forward: number = compareSemver(pairs[i], pairs[j]);
          const backward: number = compareSemver(pairs[j], pairs[i]);
          expect(forward === -backward).assertTrue();
        }
      }
    });
  });

  describe('shouldAutoCheckUpdate', () => {
    it('neverCheckedAlwaysAllows', 0, () => {
      const now: number = 1700000000000;
      expect(shouldAutoCheckUpdate(0, now)).assertTrue();
      expect(shouldAutoCheckUpdate(-1, now)).assertTrue();
      expect(shouldAutoCheckUpdate(Number.NaN, now)).assertTrue();
      expect(shouldAutoCheckUpdate(Number.POSITIVE_INFINITY, now)).assertTrue();
    });

    it('respectsCooldownBoundary', 0, () => {
      const now: number = 1700000000000;
      expect(shouldAutoCheckUpdate(now - 1, now)).assertFalse();
      expect(shouldAutoCheckUpdate(now - UPDATE_CHECK_COOLDOWN_MS + 1, now))
        .assertFalse();
      expect(shouldAutoCheckUpdate(now - UPDATE_CHECK_COOLDOWN_MS, now)).assertTrue();
      expect(shouldAutoCheckUpdate(now - UPDATE_CHECK_COOLDOWN_MS - 1, now))
        .assertTrue();
      // Once per day: 12 h and 23 h elapsed are still inside the 24 h window.
      expect(shouldAutoCheckUpdate(now - 12 * 60 * 60 * 1000, now)).assertFalse();
      expect(shouldAutoCheckUpdate(now - 23 * 60 * 60 * 1000, now)).assertFalse();
      expect(shouldAutoCheckUpdate(now - 25 * 60 * 60 * 1000, now)).assertTrue();
    });

    it('backwardsClockSelfHeals', 0, () => {
      const now: number = 1700000000000;
      expect(shouldAutoCheckUpdate(now + 5000, now)).assertTrue();
      expect(shouldAutoCheckUpdate(now + UPDATE_CHECK_COOLDOWN_MS * 10, now))
        .assertTrue();
    });

    it('invalidNowNeverActs', 0, () => {
      expect(shouldAutoCheckUpdate(1, Number.NaN)).assertFalse();
      expect(shouldAutoCheckUpdate(1, Number.POSITIVE_INFINITY)).assertFalse();
      expect(shouldAutoCheckUpdate(1, Number.NEGATIVE_INFINITY)).assertFalse();
    });

    it('honoursCustomAndInvalidCooldowns', 0, () => {
      const now: number = 1700000000000;
      expect(shouldAutoCheckUpdate(now - 500, now, 1000)).assertFalse();
      expect(shouldAutoCheckUpdate(now - 1000, now, 1000)).assertTrue();
      expect(shouldAutoCheckUpdate(now - 1, now, 0)).assertTrue();
      // Invalid/negative cooldowns fall back to the 24-hour default.
      expect(shouldAutoCheckUpdate(now - 500, now, Number.NaN)).assertFalse();
      expect(shouldAutoCheckUpdate(now - 500, now, -5)).assertFalse();
      expect(shouldAutoCheckUpdate(now - UPDATE_CHECK_COOLDOWN_MS, now, -5))
        .assertTrue();
    });
  });

  describe('shouldShowUpdateBadge', () => {
    it('requiresUpdateReleaseAndUndismissedTag', 0, () => {
      const release: AppUpdateReleaseInfo = releaseOf('v1.0.1');
      expect(shouldShowUpdateBadge(stateWith(true, release, ''))).assertTrue();
      expect(shouldShowUpdateBadge(stateWith(true, release, 'v1.0.1'))).assertFalse();
      expect(shouldShowUpdateBadge(stateWith(true, release, 'v1.0.0'))).assertTrue();
    });

    it('hiddenWithoutUpdateOrRelease', 0, () => {
      const release: AppUpdateReleaseInfo = releaseOf('v1.0.1');
      expect(shouldShowUpdateBadge(stateWith(false, release, ''))).assertFalse();
      expect(shouldShowUpdateBadge(stateWith(true, null, ''))).assertFalse();
      expect(shouldShowUpdateBadge(buildDefaultAppUpdateState('1.0.0'))).assertFalse();
    });
  });

  describe('formatReleaseNotesPreview', () => {
    it('normalizesCrlfAndTrims', 0, () => {
      expect(formatReleaseNotesPreview('a\r\nb\rc')).assertEqual('a\nb\nc');
      expect(formatReleaseNotesPreview('\n\n  hello  \n\n')).assertEqual('hello');
      expect(formatReleaseNotesPreview('')).assertEqual('');
      expect(formatReleaseNotesPreview('   \n\t  ')).assertEqual('');
    });

    it('collapsesExcessiveBlankLines', 0, () => {
      expect(formatReleaseNotesPreview('a\n\n\n\nb')).assertEqual('a\n\nb');
      expect(formatReleaseNotesPreview('a\r\n\r\n\r\n\r\nb')).assertEqual('a\n\nb');
      // A single blank line is preserved.
      expect(formatReleaseNotesPreview('a\n\nb')).assertEqual('a\n\nb');
    });

    it('leavesShortNotesUnchanged', 0, () => {
      expect(formatReleaseNotesPreview('short notes')).assertEqual('short notes');
      const exact: string = repeatChar('y', 20);
      expect(formatReleaseNotesPreview(exact, 20)).assertEqual(exact);
    });

    it('capsWithEllipsisAtDefaultLimit', 0, () => {
      const long: string = repeatChar('x', 1000);
      const preview: string = formatReleaseNotesPreview(long);
      expect(preview.length).assertEqual(280);
      expect(preview.endsWith(ELLIPSIS)).assertTrue();
      expect(preview.substring(0, 279)).assertEqual(repeatChar('x', 279));
    });

    it('capsWithEllipsisAtCustomLimit', 0, () => {
      const long: string = repeatChar('x', 1000);
      const preview: string = formatReleaseNotesPreview(long, 20);
      expect(preview.length).assertEqual(20);
      expect(preview.endsWith(ELLIPSIS)).assertTrue();
      expect(formatReleaseNotesPreview(repeatChar('y', 21), 20).length)
        .assertEqual(20);
    });

    it('neverSplitsSurrogatePairs', 0, () => {
      const emoji: string = String.fromCodePoint(0x1F600);
      // 'abc' + emoji occupies indices 0..4; a 4-char cut would split it.
      const preview: string = formatReleaseNotesPreview('abc' + emoji + 'z', 5);
      expect(preview).assertEqual('abc' + ELLIPSIS);
      expect(preview.charCodeAt(preview.length - 1)).assertEqual(0x2026);
    });

    it('handlesTinyAndInvalidLimits', 0, () => {
      const long: string = repeatChar('x', 1000);
      expect(formatReleaseNotesPreview(long, 1)).assertEqual(ELLIPSIS);
      expect(formatReleaseNotesPreview(long, 0).length).assertEqual(280);
      expect(formatReleaseNotesPreview(long, -3).length).assertEqual(280);
      expect(formatReleaseNotesPreview(long, Number.NaN).length).assertEqual(280);
    });
  });

  describe('parseGitHubReleasePayload', () => {
    it('parsesFullReleaseAndPrefersHapAsset', 0, () => {
      const state: AppUpdateState = parseGitHubReleasePayload(FULL_RELEASE_JSON, '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.hasUpdate).assertTrue();
      expect(state.currentVersion).assertEqual('1.0.0');
      expect(state.errorMessage).assertEqual('');
      // Parsing is pure: the fetcher stamps lastCheckedAt afterwards.
      expect(state.lastCheckedAt).assertEqual(0);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v1.0.1');
        expect(state.release.version).assertEqual('1.0.1');
        expect(state.release.title).assertEqual('Muse 1.0.1');
        expect(state.release.notes.indexOf('## 更新内容') === 0).assertTrue();
        expect(state.release.notes.indexOf('修复问题') > -1).assertTrue();
        expect(state.release.publishedAt).assertEqual('2026-12-01T08:00:00Z');
        expect(state.release.htmlUrl)
          .assertEqual('https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.1');
        // The non-hap asset is skipped.
        expect(state.release.hapAssetName).assertEqual('ArkWeb-Muse-1.0.1.hap');
        expect(state.release.hapDownloadUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/ArkWeb-Muse-1.0.1.hap');
        expect(state.release.hapSizeBytes).assertEqual(12345678);
      }
    });

    it('olderOrEqualReleaseIsUpToDate', 0, () => {
      const older: AppUpdateState =
        parseGitHubReleasePayload(minimalReleaseJson('v0.9.0'), '1.0.0');
      expect(older.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(older.hasUpdate).assertFalse();
      expect(older.release === null).assertFalse();
      if (older.release !== null) {
        expect(older.release.version).assertEqual('0.9.0');
      }

      const equal: AppUpdateState =
        parseGitHubReleasePayload(minimalReleaseJson('v1.0.0'), '1.0.0');
      expect(equal.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(equal.hasUpdate).assertFalse();
    });

    it('comparesAgainstVPrefixedCurrentVersion', 0, () => {
      const state: AppUpdateState = parseGitHubReleasePayload(FULL_RELEASE_JSON, 'v1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.hasUpdate).assertTrue();
    });

    it('prereleaseTagIsNotNewerThanRelease', 0, () => {
      const state: AppUpdateState =
        parseGitHubReleasePayload(minimalReleaseJson('v1.2.0-beta.1'), '1.2.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();

      const newer: AppUpdateState =
        parseGitHubReleasePayload(minimalReleaseJson('v1.2.0-beta.2'), '1.2.0-beta.1');
      expect(newer.status).assertEqual(UpdateCheckStatus.AVAILABLE);
    });

    it('ignoresDraftReleases', 0, () => {
      const state: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v9.9.9","draft":true,'
          + '"html_url":"https://github.com/CX330J/ArkWeb-Muse/releases"}', '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();
      expect(state.release === null).assertTrue();
    });

    it('missingOrMistypedTagFailsSafe', 0, () => {
      const missing: AppUpdateState =
        parseGitHubReleasePayload('{"name":"no tag"}', '1.0.0');
      expect(missing.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(missing.release === null).assertTrue();

      const blank: AppUpdateState =
        parseGitHubReleasePayload('{"tag_name":"   "}', '1.0.0');
      expect(blank.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(blank.release === null).assertTrue();

      const mistyped: AppUpdateState =
        parseGitHubReleasePayload('{"tag_name":123}', '1.0.0');
      expect(mistyped.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(mistyped.release === null).assertTrue();
    });

    it('malformedJsonReturnsErrorWithoutThrowing', 0, () => {
      const payloads: Array<string> = [
        '', '   ', '{not json', 'null', '[]', '42', '"release"', 'true'
      ];
      for (let i = 0; i < payloads.length; i++) {
        const state: AppUpdateState =
          parseGitHubReleasePayload(payloads[i], '1.0.0');
        expect(state.status).assertEqual(UpdateCheckStatus.ERROR);
        expect(state.errorMessage.length > 0).assertTrue();
        expect(state.hasUpdate).assertFalse();
        expect(state.release === null).assertTrue();
      }
    });

    it('releaseWithoutUsableHapAssetStillParses', 0, () => {
      const noAssets: AppUpdateState =
        parseGitHubReleasePayload(minimalReleaseJson('v1.1.0'), '1.0.0');
      expect(noAssets.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      if (noAssets.release !== null) {
        expect(noAssets.release.hapAssetName).assertEqual('');
        expect(noAssets.release.hapDownloadUrl).assertEqual('');
        expect(noAssets.release.hapSizeBytes).assertEqual(0);
      }

      const nonArrayAssets: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0","assets":{}}', '1.0.0');
      expect(nonArrayAssets.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      if (nonArrayAssets.release !== null) {
        expect(nonArrayAssets.release.hapDownloadUrl).assertEqual('');
      }

      const nullAssets: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0","assets":null}', '1.0.0');
      expect(nullAssets.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      if (nullAssets.release !== null) {
        expect(nullAssets.release.hapAssetName).assertEqual('');
      }
    });

    it('skipsNonHapAndUnsafeAssetsAndPicksFirstSafeHap', 0, () => {
      const assets: string = '['
        + '{"name":"notes.txt","browser_download_url":"https://github.com/a/notes.txt","size":1},'
        + '{"name":"evil.hap","browser_download_url":"https://evil.example/evil.hap","size":2},'
        + '{"name":"insecure.hap","browser_download_url":"http://github.com/a/insecure.hap","size":3},'
        + '{"name":"no-url.hap","size":4},'
        + 'null,'
        + '42,'
        + '{"name":"good.hap",'
        + '"browser_download_url":"https://objects.githubusercontent.com/github-production-release-asset/good.hap",'
        + '"size":5},'
        + '{"name":"later.hap","browser_download_url":"https://github.com/a/later.hap","size":6}'
        + ']';
      const state: AppUpdateState =
        parseGitHubReleasePayload(releaseWithAssetsJson('v1.1.0', assets), '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      if (state.release !== null) {
        expect(state.release.hapAssetName).assertEqual('good.hap');
        expect(state.release.hapDownloadUrl).assertEqual(
          'https://objects.githubusercontent.com/github-production-release-asset/good.hap');
        expect(state.release.hapSizeBytes).assertEqual(5);
      }
    });

    it('acceptsUppercaseHapExtension', 0, () => {
      const assets: string = '[{"name":"APP.HAP",'
        + '"browser_download_url":"https://github.com/a/APP.HAP","size":7}]';
      const state: AppUpdateState =
        parseGitHubReleasePayload(releaseWithAssetsJson('v1.1.0', assets), '1.0.0');
      if (state.release !== null) {
        expect(state.release.hapAssetName).assertEqual('APP.HAP');
        expect(state.release.hapDownloadUrl).assertEqual('https://github.com/a/APP.HAP');
      }
    });

    it('sanitizesReleasePageUrl', 0, () => {
      const insecure: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0","html_url":"http://github.com/a"}', '1.0.0');
      if (insecure.release !== null) {
        expect(insecure.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
      }

      const lookalike: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0","html_url":"https://github.com.evil.com/a"}', '1.0.0');
      if (lookalike.release !== null) {
        expect(lookalike.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
      }

      const foreign: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0","html_url":"https://gitlab.com/a"}', '1.0.0');
      if (foreign.release !== null) {
        expect(foreign.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
      }

      const objects: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":"v1.1.0",'
          + '"html_url":"https://objects.githubusercontent.com/github-production-release-asset/x"}',
        '1.0.0');
      if (objects.release !== null) {
        expect(objects.release.htmlUrl).assertEqual(
          'https://objects.githubusercontent.com/github-production-release-asset/x');
      }
    });

    it('fallsBackToTagForTitleAndToleratesMissingFields', 0, () => {
      const state: AppUpdateState = parseGitHubReleasePayload(
        '{"tag_name":" v1.1.0 ","name":"   "}', '1.0.0');
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v1.1.0');
        expect(state.release.version).assertEqual('1.1.0');
        expect(state.release.title).assertEqual('v1.1.0');
        expect(state.release.notes).assertEqual('');
        expect(state.release.publishedAt).assertEqual('');
      }
    });

    it('sanitizesAssetSize', 0, () => {
      const negative: AppUpdateState = parseGitHubReleasePayload(
        releaseWithAssetsJson('v1.1.0', '[{"name":"a.hap",'
          + '"browser_download_url":"https://github.com/a/a.hap","size":-5}]'), '1.0.0');
      if (negative.release !== null) {
        expect(negative.release.hapSizeBytes).assertEqual(0);
      }

      const stringSize: AppUpdateState = parseGitHubReleasePayload(
        releaseWithAssetsJson('v1.1.0', '[{"name":"a.hap",'
          + '"browser_download_url":"https://github.com/a/a.hap","size":"12"}]'), '1.0.0');
      if (stringSize.release !== null) {
        expect(stringSize.release.hapSizeBytes).assertEqual(0);
      }

      const fractional: AppUpdateState = parseGitHubReleasePayload(
        releaseWithAssetsJson('v1.1.0', '[{"name":"a.hap",'
          + '"browser_download_url":"https://github.com/a/a.hap","size":12.9}]'), '1.0.0');
      if (fractional.release !== null) {
        expect(fractional.release.hapSizeBytes).assertEqual(12);
      }

      const missing: AppUpdateState = parseGitHubReleasePayload(
        releaseWithAssetsJson('v1.1.0', '[{"name":"a.hap",'
          + '"browser_download_url":"https://github.com/a/a.hap"}]'), '1.0.0');
      if (missing.release !== null) {
        expect(missing.release.hapSizeBytes).assertEqual(0);
      }
    });
  });

  describe('parseGitHubReleasesAtom', () => {
    it('parsesFirstEntryFromLinkAndDecodesHtmlNotes', 0, () => {
      const state: AppUpdateState = parseGitHubReleasesAtom(FULL_ATOM_FEED, '1.0.2');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.hasUpdate).assertTrue();
      expect(state.currentVersion).assertEqual('1.0.2');
      expect(state.errorMessage).assertEqual('');
      // Parsing is pure: the fetcher stamps lastCheckedAt afterwards.
      expect(state.lastCheckedAt).assertEqual(0);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v1.0.3');
        expect(state.release.version).assertEqual('1.0.3');
        // XML entities in the title are decoded.
        expect(state.release.title).assertEqual('Muse & 1.0.3');
        expect(state.release.publishedAt).assertEqual('2026-12-09T10:30:00Z');
        expect(state.release.htmlUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.3');
        // Canonical unsigned-hap naming convention (the feed lists no assets).
        expect(state.release.hapAssetName).assertEqual('ArkWeb-Muse-v1.0.3-unsigned.hap');
        expect(state.release.hapDownloadUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.3/'
            + 'ArkWeb-Muse-v1.0.3-unsigned.hap');
        expect(state.release.hapSizeBytes).assertEqual(0);
        // `<br/>` / `</p>` / `</li>` -> newlines, `<li>` -> `- `, tags and
        // double-escaped quotes decoded.
        expect(state.release.notes)
          .assertEqual('修复 "更新检查"\n第二行\n- 条目 A\n- 条目 B');
      }
    });

    it('fallsBackToEntryIdWhenNoTagLinkExists', 0, () => {
      const state: AppUpdateState =
        parseGitHubReleasesAtom(atomFeedWithIdOnly('v2.0.0'), '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v2.0.0');
        expect(state.release.version).assertEqual('2.0.0');
        expect(state.release.htmlUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/tag/v2.0.0');
      }
    });

    it('olderOrEqualAtomEntryIsUpToDate', 0, () => {
      const older: AppUpdateState =
        parseGitHubReleasesAtom(atomFeedWithIdOnly('v0.9.0'), '1.0.0');
      expect(older.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(older.hasUpdate).assertFalse();
      expect(older.release === null).assertFalse();

      const equal: AppUpdateState =
        parseGitHubReleasesAtom(atomFeedWithIdOnly('v1.0.0'), '1.0.0');
      expect(equal.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(equal.hasUpdate).assertFalse();
    });

    it('emptyFeedIsUpToDateWithoutRelease', 0, () => {
      const state: AppUpdateState = parseGitHubReleasesAtom(
        '<feed xmlns="http://www.w3.org/2005/Atom"><title>none</title></feed>',
        '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();
      expect(state.release === null).assertTrue();
      expect(state.errorMessage).assertEqual('');
    });

    it('nonFeedAndEmptyBodiesReturnErrorWithoutThrowing', 0, () => {
      const payloads: Array<string> = [
        '', '   ', 'not xml at all', '{"tag_name":"v9.9.9"}', '<html><body>403</body></html>'
      ];
      for (let i = 0; i < payloads.length; i++) {
        const state: AppUpdateState =
          parseGitHubReleasesAtom(payloads[i], '1.0.0');
        expect(state.status).assertEqual(UpdateCheckStatus.ERROR);
        expect(state.errorMessage.length > 0).assertTrue();
        expect(state.hasUpdate).assertFalse();
        expect(state.release === null).assertTrue();
      }
    });

    it('entryWithoutUsableTagFailsSafe', 0, () => {
      const state: AppUpdateState = parseGitHubReleasesAtom(
        '<feed><entry><title>no id or tag link</title></entry></feed>', '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();
      expect(state.release === null).assertTrue();
    });
  });

  describe('parseReleaseManifestJson', () => {
    it('parsesFullManifestIntoAvailableState', 0, () => {
      const state: AppUpdateState = parseReleaseManifestJson(FULL_MANIFEST_JSON, '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.hasUpdate).assertTrue();
      expect(state.currentVersion).assertEqual('1.0.0');
      expect(state.errorMessage).assertEqual('');
      // Parsing is pure: the fetcher stamps lastCheckedAt afterwards.
      expect(state.lastCheckedAt).assertEqual(0);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v1.0.1');
        expect(state.release.version).assertEqual('1.0.1');
        expect(state.release.title).assertEqual('ArkWeb-Muse v1.0.1');
        expect(state.release.notes).assertEqual('【新增】\n- 更新提示\n\n【修复】\n- 修复问题');
        expect(state.release.publishedAt).assertEqual('2026-12-10T00:00:00Z');
        expect(state.release.htmlUrl)
          .assertEqual('https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.1');
        expect(state.release.hapAssetName).assertEqual('ArkWeb-Muse-v1.0.1-unsigned.hap');
        expect(state.release.hapDownloadUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/'
            + 'ArkWeb-Muse-v1.0.1-unsigned.hap');
        expect(state.release.hapSizeBytes).assertEqual(59708923);
      }
    });

    it('olderOrEqualManifestIsUpToDate', 0, () => {
      const older: AppUpdateState =
        parseReleaseManifestJson(minimalManifestJson('v0.9.0', '0.9.0'), '1.0.0');
      expect(older.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(older.hasUpdate).assertFalse();
      expect(older.release === null).assertFalse();
      if (older.release !== null) {
        expect(older.release.version).assertEqual('0.9.0');
      }

      const equal: AppUpdateState =
        parseReleaseManifestJson(minimalManifestJson('v1.0.0', '1.0.0'), '1.0.0');
      expect(equal.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(equal.hasUpdate).assertFalse();
    });

    it('derivesTagFromVersionWhenTagMissing', 0, () => {
      const state: AppUpdateState =
        parseReleaseManifestJson('{"version":"v2.1.0"}', '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v2.1.0');
        expect(state.release.version).assertEqual('2.1.0');
        // Title falls back to the derived tag.
        expect(state.release.title).assertEqual('v2.1.0');
      }
    });

    it('prefersExplicitVersionOverTag', 0, () => {
      const state: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v9.9.9","version":"1.0.5"}', '1.0.0');
      expect(state.hasUpdate).assertTrue();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v9.9.9');
        expect(state.release.version).assertEqual('1.0.5');
      }
    });

    it('missingTagAndVersionFailsSafe', 0, () => {
      const state: AppUpdateState =
        parseReleaseManifestJson('{"title":"nothing"}', '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();
      expect(state.release === null).assertTrue();

      const blank: AppUpdateState =
        parseReleaseManifestJson('{"tagName":"   ","version":"  "}', '1.0.0');
      expect(blank.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(blank.release === null).assertTrue();
    });

    it('malformedJsonReturnsErrorWithoutThrowing', 0, () => {
      const payloads: Array<string> = [
        '', '   ', '{not json', 'null', '[]', '42', '"release"', 'true'
      ];
      for (let i = 0; i < payloads.length; i++) {
        const state: AppUpdateState =
          parseReleaseManifestJson(payloads[i], '1.0.0');
        expect(state.status).assertEqual(UpdateCheckStatus.ERROR);
        expect(state.errorMessage.length > 0).assertTrue();
        expect(state.hasUpdate).assertFalse();
        expect(state.release === null).assertTrue();
      }
    });

    it('allowlistsReleaseAndAssetUrls', 0, () => {
      const unsafe: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"htmlUrl":"https://evil.example/x",'
          + '"hapAssetName":"x.hap",'
          + '"hapDownloadUrl":"https://evil.example/x.hap",'
          + '"hapSizeBytes":99}', '1.0.0');
      expect(unsafe.release === null).assertFalse();
      if (unsafe.release !== null) {
        // Release page falls back to the known-good releases page.
        expect(unsafe.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
        // An unsafe asset URL is discarded entirely (name + size too).
        expect(unsafe.release.hapDownloadUrl).assertEqual('');
        expect(unsafe.release.hapAssetName).assertEqual('');
        expect(unsafe.release.hapSizeBytes).assertEqual(0);
      }

      const insecure: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"hapDownloadUrl":"http://github.com/a/a.hap"}', '1.0.0');
      if (insecure.release !== null) {
        expect(insecure.release.hapDownloadUrl).assertEqual('');
      }

      const lookalike: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"htmlUrl":"https://github.com.evil.com/a"}', '1.0.0');
      if (lookalike.release !== null) {
        expect(lookalike.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
      }
    });

    it('sanitizesHapSize', 0, () => {
      const negative: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"hapDownloadUrl":"https://github.com/a/a.hap","hapSizeBytes":-5}', '1.0.0');
      if (negative.release !== null) {
        expect(negative.release.hapSizeBytes).assertEqual(0);
      }

      const fractional: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"hapDownloadUrl":"https://github.com/a/a.hap","hapSizeBytes":12.9}', '1.0.0');
      if (fractional.release !== null) {
        expect(fractional.release.hapSizeBytes).assertEqual(12);
      }

      const missing: AppUpdateState = parseReleaseManifestJson(
        '{"tagName":"v1.1.0",'
          + '"hapDownloadUrl":"https://github.com/a/a.hap"}', '1.0.0');
      if (missing.release !== null) {
        expect(missing.release.hapSizeBytes).assertEqual(0);
      }
    });

    it('toleratesMissingOptionalFields', 0, () => {
      const state: AppUpdateState =
        parseReleaseManifestJson(minimalManifestJson('v1.1.0', '1.1.0'), '1.0.0');
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.notes).assertEqual('');
        expect(state.release.publishedAt).assertEqual('');
        expect(state.release.htmlUrl).assertEqual(GITHUB_RELEASES_PAGE_URL);
        expect(state.release.hapAssetName).assertEqual('');
        expect(state.release.hapDownloadUrl).assertEqual('');
        expect(state.release.hapSizeBytes).assertEqual(0);
      }
    });
  });

  describe('parseGitHubWebLatestJson', () => {
    it('parsesTagOnlyPayloadWithCanonicalUrls', 0, () => {
      const state: AppUpdateState = parseGitHubWebLatestJson(WEB_LATEST_JSON, '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.AVAILABLE);
      expect(state.hasUpdate).assertTrue();
      expect(state.currentVersion).assertEqual('1.0.0');
      expect(state.errorMessage).assertEqual('');
      // Parsing is pure: the fetcher stamps lastCheckedAt afterwards.
      expect(state.lastCheckedAt).assertEqual(0);
      expect(state.release === null).assertFalse();
      if (state.release !== null) {
        expect(state.release.tagName).assertEqual('v1.0.1');
        expect(state.release.version).assertEqual('1.0.1');
        expect(state.release.title).assertEqual('v1.0.1');
        expect(state.release.notes).assertEqual('');
        expect(state.release.publishedAt).assertEqual('');
        expect(state.release.htmlUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/tag/v1.0.1');
        expect(state.release.hapAssetName).assertEqual(
          'ArkWeb-Muse-v1.0.1-unsigned.hap');
        expect(state.release.hapDownloadUrl).assertEqual(
          'https://github.com/CX330J/ArkWeb-Muse/releases/download/v1.0.1/'
            + 'ArkWeb-Muse-v1.0.1-unsigned.hap');
        expect(state.release.hapSizeBytes).assertEqual(0);
      }
    });

    it('olderOrEqualWebTagIsUpToDate', 0, () => {
      const older: AppUpdateState =
        parseGitHubWebLatestJson('{"tag_name":"v0.9.0"}', '1.0.0');
      expect(older.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(older.hasUpdate).assertFalse();
      expect(older.release === null).assertFalse();

      const equal: AppUpdateState =
        parseGitHubWebLatestJson('{"tag_name":"v1.0.0"}', '1.0.0');
      expect(equal.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(equal.hasUpdate).assertFalse();
    });

    it('usesNameAndBodyWhenPresent', 0, () => {
      const state: AppUpdateState = parseGitHubWebLatestJson(
        '{"tag_name":"v1.2.0","name":"Muse 1.2.0","body":"notes here",'
          + '"published_at":"2026-12-10T00:00:00Z"}', '1.0.0');
      if (state.release !== null) {
        expect(state.release.title).assertEqual('Muse 1.2.0');
        expect(state.release.notes).assertEqual('notes here');
        expect(state.release.publishedAt).assertEqual('2026-12-10T00:00:00Z');
      }
    });

    it('missingTagFailsSafe', 0, () => {
      const state: AppUpdateState = parseGitHubWebLatestJson(
        '{"update_url":"/CX330J/ArkWeb-Muse/releases/tag/v1.0.0"}', '1.0.0');
      expect(state.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(state.hasUpdate).assertFalse();
      expect(state.release === null).assertTrue();

      const mistyped: AppUpdateState =
        parseGitHubWebLatestJson('{"tag_name":123}', '1.0.0');
      expect(mistyped.status).assertEqual(UpdateCheckStatus.UP_TO_DATE);
      expect(mistyped.release === null).assertTrue();
    });

    it('malformedJsonReturnsErrorWithoutThrowing', 0, () => {
      const payloads: Array<string> = [
        '', '   ', '{not json', 'null', '[]', '42', '"x"', 'true',
        // An HTML login/rate-limit page is not JSON.
        '<html><body>429</body></html>'
      ];
      for (let i = 0; i < payloads.length; i++) {
        const state: AppUpdateState =
          parseGitHubWebLatestJson(payloads[i], '1.0.0');
        expect(state.status).assertEqual(UpdateCheckStatus.ERROR);
        expect(state.errorMessage.length > 0).assertTrue();
        expect(state.hasUpdate).assertFalse();
        expect(state.release === null).assertTrue();
      }
    });
  });

  describe('updateCheckerConstants', () => {
    it('pinsRepositoryEndpointsAndCadence', 0, () => {
      expect(GITHUB_UPDATE_REPO).assertEqual('CX330J/ArkWeb-Muse');
      expect(GITHUB_LATEST_RELEASE_API)
        .assertEqual('https://api.github.com/repos/CX330J/ArkWeb-Muse/releases/latest');
      expect(GITHUB_RELEASES_PAGE_URL)
        .assertEqual('https://github.com/CX330J/ArkWeb-Muse/releases');
      // Zero-rate-limit fallback feed served by github.com (not the API).
      expect(GITHUB_RELEASES_ATOM_URL)
        .assertEqual('https://github.com/CX330J/ArkWeb-Muse/releases.atom');
      // Four-tier chain: two CDN manifest edges + the web-frontend JSON tier.
      expect(GITHUB_MANIFEST_JSDELIVR_URL)
        .assertEqual('https://cdn.jsdelivr.net/gh/CX330J/ArkWeb-Muse@main/release.json');
      expect(GITHUB_MANIFEST_FASTLY_URL)
        .assertEqual('https://fastly.jsdelivr.net/gh/CX330J/ArkWeb-Muse@main/release.json');
      expect(GITHUB_WEB_LATEST_URL)
        .assertEqual('https://github.com/CX330J/ArkWeb-Muse/releases/latest');
      expect(UPDATE_CHECK_COOLDOWN_MS).assertEqual(86400000);
      expect(UPDATE_CHECK_TIMEOUT_MS).assertEqual(10000);
      expect(typeof fetchLatestGitHubRelease).assertEqual('function');
      expect(typeof parseGitHubReleasesAtom).assertEqual('function');
      expect(typeof parseReleaseManifestJson).assertEqual('function');
      expect(typeof parseGitHubWebLatestJson).assertEqual('function');
    });

    it('ordersEveryTierAsDistinctHttpsUrl', 0, () => {
      const urls: Array<string> = [
        GITHUB_MANIFEST_JSDELIVR_URL,
        GITHUB_MANIFEST_FASTLY_URL,
        GITHUB_RELEASES_ATOM_URL,
        GITHUB_WEB_LATEST_URL,
        GITHUB_LATEST_RELEASE_API
      ];
      for (let i = 0; i < urls.length; i++) {
        expect(urls[i].startsWith('https://')).assertTrue();
        for (let j = i + 1; j < urls.length; j++) {
          expect(urls[i] === urls[j]).assertFalse();
        }
      }
    });
  });
}
