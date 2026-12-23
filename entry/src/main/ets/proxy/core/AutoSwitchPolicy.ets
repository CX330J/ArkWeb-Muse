/** Shared user-configured threshold for every healthy automatic upgrade path. */
export const AUTO_SWITCH_DEFAULT_MIN_GAIN_MS: number = 30;
export const AUTO_SWITCH_MIN_GAIN_MS: number = 5;
export const AUTO_SWITCH_MAX_GAIN_MS: number = 500;

export function clampAutoSwitchMinGain(value: number): number {
  if (!Number.isFinite(value)) { return AUTO_SWITCH_DEFAULT_MIN_GAIN_MS; }
  return Math.max(AUTO_SWITCH_MIN_GAIN_MS, Math.min(AUTO_SWITCH_MAX_GAIN_MS, Math.round(value)));
}

/** Gain is always measured as incumbent fresh median minus candidate fresh median. */
export function autoSwitchGainEligible(activeMedianMs: number, candidateMedianMs: number,
  configuredMinGainMs: number): boolean {
  if (!Number.isFinite(activeMedianMs) || !Number.isFinite(candidateMedianMs) ||
    activeMedianMs <= 0 || candidateMedianMs <= 0) { return false; }
  return activeMedianMs - candidateMedianMs >= clampAutoSwitchMinGain(configuredMinGainMs);
}

export interface FreshUpgradeConfirmation {
  activeMedianMs: number;
  candidateMedianMs: number;
  successes: number;
  gainConfirmations: number;
  url: string;
  networkEpoch: number;
  checkedAt: number;
}

export function freshMedian(values: Array<number>): number {
  const valid: Array<number> = values.filter((value: number): boolean => Number.isFinite(value) && value > 0);
  if (valid.length === 0) { return -1; }
  valid.sort((a: number, b: number): number => a - b);
  const mid: number = Math.floor(valid.length / 2);
  return valid.length % 2 === 0 ? (valid[mid - 1] + valid[mid]) / 2 : valid[mid];
}

async function boundedFreshProbe(name: string, url: string, remainingMs: number,
  probe: (name: string, url: string, remainingMs: number) => Promise<number>): Promise<number> {
  let timer: number = -1;
  const timeout: Promise<number> = new Promise<number>((resolve: (value: number) => void): void => {
    timer = setTimeout((): void => resolve(-1), Math.max(1, remainingMs));
  });
  try {
    return await Promise.race([probe(name, url, remainingMs).catch((_err: Error): number => -1), timeout]);
  } finally { clearTimeout(timer); }
}

/** Fresh same-URL pairs; fallback starts a new comparison cohort. */
export async function confirmFreshUpgrade(active: string, candidate: string, urls: Array<string>,
  configuredMinGainMs: number, networkEpoch: number, deadlineAt: number,
  probe: (name: string, url: string, remainingMs: number) => Promise<number>,
  current: () => boolean, requiredConfirmations: number = 2): Promise<FreshUpgradeConfirmation | null> {
  const required: number = Math.max(1, Math.min(3, Math.floor(requiredConfirmations)));
  const fallbackReserve: number = urls.length > 1 ? Math.min(2000, (deadlineAt - Date.now()) * 0.4) : 0;
  for (const url of urls) {
    const phaseEnd: number = url === urls[urls.length - 1] ? deadlineAt : deadlineAt - fallbackReserve;
    const activeSamples: Array<number> = [];
    const candidateSamples: Array<number> = [];
    let gains: number = 0;
    for (let round = 0; round < 3; round++) {
      const remaining: number = phaseEnd - Date.now();
      if (!current()) { return null; }
      if (remaining <= 0) { break; }
      const pair: Array<number> = await Promise.all([
        boundedFreshProbe(active, url, remaining, probe), boundedFreshProbe(candidate, url, remaining, probe)
      ]);
      if (!current() || Date.now() >= deadlineAt || pair[0] === -2 || pair[1] === -2) { return null; }
      if (pair[0] > 0 && pair[1] > 0) {
        activeSamples.push(pair[0]);
        candidateSamples.push(pair[1]);
        if (autoSwitchGainEligible(pair[0], pair[1], configuredMinGainMs)) { gains++; }
      }
      if (activeSamples.length >= required && gains >= required) { break; }
      if (activeSamples.length + (2 - round) < required) { break; }
    }
    if (activeSamples.length >= required && gains >= required) {
      const result: FreshUpgradeConfirmation = {
        activeMedianMs: freshMedian(activeSamples), candidateMedianMs: freshMedian(candidateSamples),
        successes: activeSamples.length, gainConfirmations: gains, url: url,
        networkEpoch: networkEpoch, checkedAt: Date.now()
      };
      return result;
    }
  }
  return null;
}
