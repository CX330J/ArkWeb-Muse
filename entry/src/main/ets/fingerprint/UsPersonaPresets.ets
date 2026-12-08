/**
 * UsPersonaPresets.ets — Phase 1B immutable reference data for the
 * Mobile-US-Chrome-only fingerprint system.
 *
 * CRITICAL USER REQUIREMENT: every Muse account profile is strictly a
 * Mobile US Chrome browser on the phone. The presets below are 10 mutually
 * consistent, realistic US-carrier Android personas: model ↔ Android build
 * ↔ Chrome version ↔ CSS viewport ↔ DPR ↔ CPU cores ↔ RAM ↔ GPU vendor/
 * renderer all agree, and every UA is a genuine Chrome Mobile Android UA
 * (never `wv`, never `ArkWeb`, never `OpenHarmony`).
 *
 * All offsets are STANDARD-TIME offsets in minutes as returned by
 * `Date.prototype.getTimezoneOffset` semantics (positive = west of UTC):
 *   New_York 300 (UTC-5), Chicago 360 (UTC-6), Denver 420 (UTC-7),
 *   Phoenix 420 (UTC-7, no DST), Los_Angeles 480 (UTC-8),
 *   Anchorage 540 (UTC-9), Honolulu 600 (UTC-10, no DST).
 */

import {
  MobileDevicePreset,
  UsTimezoneId
} from '../contracts/ProfileContracts';

/** Display metadata for one US timezone. */
export interface UsTimezoneInfo {
  id: UsTimezoneId;
  /** IANA identifier (same as `id`, kept for explicit display use). */
  iana: string;
  /** Standard-time getTimezoneOffset() minutes (positive = UTC-west). */
  standardOffsetMinutes: number;
  /** Abbreviation of the standard-time zone name. */
  abbreviation: string;
  /** Long standard-time name as printed by Date.toString(). */
  stdName: string;
  /** Long daylight-time name as printed by Date.toString() (empty if none). */
  dstName: string;
  /** Chinese display label for UI. */
  displayLabel: string;
  /** Whether this zone observes US daylight saving time. */
  observesDst: boolean;
}

/** All 7 supported US timezones with their standard offsets and labels. */
export const US_TIMEZONE_OFFSETS: Array<UsTimezoneInfo> = [
  {
    id: 'America/New_York',
    iana: 'America/New_York',
    standardOffsetMinutes: 300,
    abbreviation: 'EST',
    stdName: 'Eastern Standard Time',
    dstName: 'Eastern Daylight Time',
    displayLabel: '纽约 (UTC-5)',
    observesDst: true
  },
  {
    id: 'America/Chicago',
    iana: 'America/Chicago',
    standardOffsetMinutes: 360,
    abbreviation: 'CST',
    stdName: 'Central Standard Time',
    dstName: 'Central Daylight Time',
    displayLabel: '芝加哥 (UTC-6)',
    observesDst: true
  },
  {
    id: 'America/Denver',
    iana: 'America/Denver',
    standardOffsetMinutes: 420,
    abbreviation: 'MST',
    stdName: 'Mountain Standard Time',
    dstName: 'Mountain Daylight Time',
    displayLabel: '丹佛 (UTC-7)',
    observesDst: true
  },
  {
    id: 'America/Phoenix',
    iana: 'America/Phoenix',
    standardOffsetMinutes: 420,
    abbreviation: 'MST',
    stdName: 'Mountain Standard Time',
    dstName: '',
    displayLabel: '凤凰城 (UTC-7, 无夏令时)',
    observesDst: false
  },
  {
    id: 'America/Los_Angeles',
    iana: 'America/Los_Angeles',
    standardOffsetMinutes: 480,
    abbreviation: 'PST',
    stdName: 'Pacific Standard Time',
    dstName: 'Pacific Daylight Time',
    displayLabel: '洛杉矶 (UTC-8)',
    observesDst: true
  },
  {
    id: 'America/Anchorage',
    iana: 'America/Anchorage',
    standardOffsetMinutes: 540,
    abbreviation: 'AKST',
    stdName: 'Alaska Standard Time',
    dstName: 'Alaska Daylight Time',
    displayLabel: '安克雷奇 (UTC-9)',
    observesDst: true
  },
  {
    id: 'Pacific/Honolulu',
    iana: 'Pacific/Honolulu',
    standardOffsetMinutes: 600,
    abbreviation: 'HST',
    stdName: 'Hawaii-Aleutian Standard Time',
    dstName: '',
    displayLabel: '檀香山 (UTC-10, 无夏令时)',
    observesDst: false
  }
];

/** Primary rotation timezones used for auto-assigning new accounts. */
export const PRIMARY_US_TIMEZONES: Array<UsTimezoneId> = [
  'America/New_York',
  'America/Los_Angeles',
  'America/Chicago',
  'America/Denver',
  'America/Phoenix'
];

/** Look up timezone metadata; falls back to New_York on unknown ids. */
export function getUsTimezoneInfo(id: UsTimezoneId): UsTimezoneInfo {
  for (let i = 0; i < US_TIMEZONE_OFFSETS.length; i++) {
    if (US_TIMEZONE_OFFSETS[i].id === id) {
      return US_TIMEZONE_OFFSETS[i];
    }
  }
  return US_TIMEZONE_OFFSETS[0];
}

/** Standard-time offset minutes for a timezone id (fallback 300). */
export function getUsTimezoneOffsetMinutes(id: UsTimezoneId): number {
  return getUsTimezoneInfo(id).standardOffsetMinutes;
}

/**
 * 10 distinct, realistic US-carrier mobile Android Chrome personas.
 * Every field pair (model/build/Chrome/screen/DPR/cores/RAM/GPU) is
 * mutually consistent; the values follow public device specifications.
 */
export const US_MOBILE_DEVICE_PRESETS: Array<MobileDevicePreset> = [
  {
    id: 'pixel_9_pro',
    displayName: 'Google Pixel 9 Pro',
    brand: 'Google',
    deviceModel: 'Pixel 9 Pro',
    androidVersion: '15',
    buildId: 'AP3A.241105.008',
    chromeMajor: 134,
    chromeFullVersion: '134.0.6998.135',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 3.0,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (ARM)',
    webglRenderer: 'ANGLE (ARM, Mali-G715, OpenGL ES 3.2)'
  },
  {
    id: 'galaxy_s25_ultra',
    displayName: 'Samsung Galaxy S25 Ultra',
    brand: 'Samsung',
    deviceModel: 'SM-S938U',
    androidVersion: '15',
    buildId: 'AP3A.240905.015',
    chromeMajor: 135,
    chromeFullVersion: '135.0.7049.79',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 3.5,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 830, OpenGL ES 3.2)'
  },
  {
    id: 'galaxy_s24',
    displayName: 'Samsung Galaxy S24',
    brand: 'Samsung',
    deviceModel: 'SM-S921U',
    androidVersion: '14',
    buildId: 'UP1A.231005.007',
    chromeMajor: 133,
    chromeFullVersion: '133.0.6943.137',
    screenWidth: 360,
    screenHeight: 780,
    devicePixelRatio: 3.0,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 750, OpenGL ES 3.2)'
  },
  {
    id: 'pixel_8a',
    displayName: 'Google Pixel 8a',
    brand: 'Google',
    deviceModel: 'Pixel 8a',
    androidVersion: '14',
    buildId: 'UQ1A.240205.004',
    chromeMajor: 132,
    chromeFullVersion: '132.0.6834.163',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (ARM)',
    webglRenderer: 'ANGLE (ARM, Mali-G715, OpenGL ES 3.2)'
  },
  {
    id: 'oneplus_13_us',
    displayName: 'OnePlus 13 (US)',
    brand: 'OnePlus',
    deviceModel: 'CPH2655',
    androidVersion: '15',
    buildId: 'UKQ1.231108.001',
    chromeMajor: 134,
    chromeFullVersion: '134.0.6998.108',
    screenWidth: 412,
    screenHeight: 919,
    devicePixelRatio: 3.5,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 830, OpenGL ES 3.2)'
  },
  {
    id: 'galaxy_s23_fe',
    displayName: 'Samsung Galaxy S23 FE',
    brand: 'Samsung',
    deviceModel: 'SM-S711U',
    androidVersion: '14',
    buildId: 'UP1A.231005.007',
    chromeMajor: 133,
    chromeFullVersion: '133.0.6943.98',
    screenWidth: 384,
    screenHeight: 832,
    devicePixelRatio: 2.8125,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 730, OpenGL ES 3.2)'
  },
  {
    id: 'pixel_9',
    displayName: 'Google Pixel 9',
    brand: 'Google',
    deviceModel: 'Pixel 9',
    androidVersion: '15',
    buildId: 'AP3A.241005.015',
    chromeMajor: 135,
    chromeFullVersion: '135.0.7049.38',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (ARM)',
    webglRenderer: 'ANGLE (ARM, Mali-G715, OpenGL ES 3.2)'
  },
  {
    id: 'moto_edge_2025',
    displayName: 'Motorola Edge (US 2024)',
    brand: 'Motorola',
    deviceModel: 'moto edge 2024',
    androidVersion: '14',
    buildId: 'U2UM34.27-38',
    chromeMajor: 132,
    chromeFullVersion: '132.0.6834.122',
    screenWidth: 412,
    screenHeight: 915,
    devicePixelRatio: 2.625,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 710, OpenGL ES 3.2)'
  },
  {
    id: 'galaxy_z_flip6',
    displayName: 'Samsung Galaxy Z Flip6',
    brand: 'Samsung',
    deviceModel: 'SM-F741U',
    androidVersion: '14',
    buildId: 'UP1A.231005.007',
    chromeMajor: 134,
    chromeFullVersion: '134.0.6998.95',
    screenWidth: 360,
    screenHeight: 880,
    devicePixelRatio: 3.0,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (Qualcomm)',
    webglRenderer: 'ANGLE (Qualcomm, Adreno (TM) 750, OpenGL ES 3.2)'
  },
  {
    id: 'pixel_7_pro',
    displayName: 'Google Pixel 7 Pro',
    brand: 'Google',
    deviceModel: 'Pixel 7 Pro',
    androidVersion: '14',
    buildId: 'UQ1A.240105.004',
    chromeMajor: 131,
    chromeFullVersion: '131.0.6778.260',
    screenWidth: 412,
    screenHeight: 892,
    devicePixelRatio: 3.5,
    hardwareConcurrency: 8,
    deviceMemory: 8,
    maxTouchPoints: 5,
    webglVendor: 'Google Inc. (ARM)',
    webglRenderer: 'ANGLE (ARM, Mali-G710, OpenGL ES 3.2)'
  }
];

/** Look up a preset by id; returns null when unknown. */
export function getUsDevicePresetById(id: string): MobileDevicePreset | null {
  for (let i = 0; i < US_MOBILE_DEVICE_PRESETS.length; i++) {
    if (US_MOBILE_DEVICE_PRESETS[i].id === id) {
      return US_MOBILE_DEVICE_PRESETS[i];
    }
  }
  return null;
}

/**
 * Accent colors for account badges (8 colors, each >= 4.5:1 against #FFFFFF
 * so the white slot number / initial painted on the badge stays WCAG AA).
 * Deepened from the previous ramp: #0284C7→#0369A1 (5.93),
 * #059669→#047857 (5.48), #D97706→#B45309 (5.02), #0891B2→#0E7490 (5.36).
 */
export const PROFILE_ACCENT_PALETTE: Array<string> = [
  '#0369A1',
  '#7C3AED',
  '#047857',
  '#B45309',
  '#DC2626',
  '#0E7490',
  '#4F46E5',
  '#DB2777'
];

/** Pick an accent color by account slot index (wraps around). */
export function getAccentColorForSlot(slotIndex: number): string {
  const len: number = PROFILE_ACCENT_PALETTE.length;
  let idx: number = slotIndex % len;
  if (idx < 0) {
    idx = idx + len;
  }
  return PROFILE_ACCENT_PALETTE[idx];
}
