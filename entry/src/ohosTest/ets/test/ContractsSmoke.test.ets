/**
 * ContractsSmoke.test.ets — local unit tests proving the shared contracts
 * compile under strict ArkTS and their value-space invariants hold.
 */
import { describe, it, expect } from '@ohos/hypium';
import { LogLevel, OperationResult } from '../../../main/ets/contracts/CoreContracts';
import {
  MobileUsFingerprint,
  MuseAccountProfile,
  SwitchProgressStage
} from '../../../main/ets/contracts/ProfileContracts';
import {
  ProxyMode,
  ProxyRuntimeState,
  RegionTier,
  ScoreWeights
} from '../../../main/ets/contracts/ProxyContracts';
import { WebNavCommand } from '../../../main/ets/contracts/WebContracts';

function makeFingerprint(): MobileUsFingerprint {
  const fp: MobileUsFingerprint = {
    presetId: 'pixel_us_01',
    deviceLabel: 'Pixel 8 (US)',
    deviceModel: 'Pixel 8',
    androidVersion: '14',
    buildId: 'UD1A.230803.024',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.81',
    isMobile: true,
    userAgent: 'Mozilla/5.0 (Linux; Android 14; Pixel 8) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36',
    brands: [
      { brand: 'Chromium', majorVersion: '131', fullVersion: '131.0.6778.81' },
      { brand: 'Google Chrome', majorVersion: '131', fullVersion: '131.0.6778.81' }
    ],
    platform: 'Android',
    platformVersion: '14.0.0',
    screenWidth: 1080,
    screenHeight: 2400,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Qualcomm',
    webglRenderer: 'Adreno (TM) 740',
    timezone: 'America/New_York',
    timezoneOffsetMinutes: -300,
    locale: 'en-US',
    languages: ['en-US', 'en'],
    acceptLanguage: 'en-US,en;q=0.9',
    seed: 123456789,
    fingerprintHash: 'deadbeef',
    canvasNoiseEnabled: true,
    webglNoiseEnabled: true,
    audioNoiseEnabled: true,
    clientRectsNoiseEnabled: true,
    webrtcProtectionEnabled: true,
    hideWebViewArtifacts: true
  };
  return fp;
}

export default function contractsSmokeTest() {
  describe('contractsSmoke', () => {
    it('coreEnumValues', 0, () => {
      expect(LogLevel.DEBUG).assertEqual(0);
      expect(LogLevel.ERROR).assertEqual(3);
    });

    it('profileFingerprintIsMobileUs', 0, () => {
      const fp: MobileUsFingerprint = makeFingerprint();
      // CRITICAL REQUIREMENT: every profile is strictly a mobile US browser.
      expect(fp.isMobile).assertTrue();
      expect(fp.timezone).assertEqual('America/New_York');
      expect(fp.brands.length).assertEqual(2);
      expect(fp.screenWidth).assertEqual(1080);
    });

    it('profileProgressStageValues', 0, () => {
      expect(SwitchProgressStage.IDLE).assertEqual('idle');
      expect(SwitchProgressStage.DONE).assertEqual('done');
      expect(SwitchProgressStage.FAILED).assertEqual('failed');
    });

    it('proxyEnumValues', 0, () => {
      expect(ProxyRuntimeState.IDLE).assertEqual('idle');
      expect(ProxyMode.CHAINED).assertEqual('chained');
      expect(RegionTier.UNITED_STATES).assertEqual(0);
      expect(RegionTier.BLOCKED).assertEqual(5);
    });

    it('scoreWeightsShape', 0, () => {
      const w: ScoreWeights = {
        ai: 10, ipure: 20, quality: 15, ipcece: 10, social: 10,
        streaming: 10, gaming: 5, ecommerce: 10, email: 10
      };
      expect(w.ai + w.ipure + w.quality + w.ipcece + w.social + w.streaming + w.gaming + w.ecommerce + w.email)
        .assertEqual(100);
    });

    it('operationResultGenerics', 0, () => {
      const okResult: OperationResult<string> = { ok: true, data: 'muse' };
      const errResult: OperationResult<number> = { ok: false, error: 'boom' };
      expect(okResult.ok).assertTrue();
      expect(okResult.data).assertEqual('muse');
      expect(errResult.ok).assertFalse();
      expect(errResult.error).assertEqual('boom');
    });

    it('webNavCommandValues', 0, () => {
      expect(WebNavCommand.RELOAD).assertEqual('reload');
      expect(WebNavCommand.OPEN_FP_TEST).assertEqual('open_fp_test');
    });

    it('profileCardShape', 0, () => {
      const profile: MuseAccountProfile = {
        id: 'p-1',
        name: 'Main',
        badgeText: 'M1',
        accentColor: '#4F6EF7',
        createdAt: 1765000000000,
        lastUsedAt: 1765000000000,
        cookieCount: 0,
        lastUrl: 'https://muse.ai',
        fingerprint: makeFingerprint(),
        isIncognito: false
      };
      expect(profile.fingerprint.isMobile).assertTrue();
      expect(profile.id).assertEqual('p-1');
    });
  });
}
