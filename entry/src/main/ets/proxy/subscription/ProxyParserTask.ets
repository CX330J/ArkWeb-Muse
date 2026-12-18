import { taskpool } from '@kit.ArkTS';
import {
  ParsedSubscriptionData, SubscriptionParseResult, parseSubscriptionYaml, parseSubscriptionTextFallback
} from './SubscriptionLoader';

@Concurrent
export function parseYamlConcurrent(yaml: string): ParsedSubscriptionData {
  return parseSubscriptionYaml(yaml);
}

@Concurrent
export function parseFallbackConcurrent(text: string): SubscriptionParseResult {
  return parseSubscriptionTextFallback(text);
}

function hasTaskPool(): boolean {
  try { return typeof taskpool.execute === 'function'; } catch (_) { return false; }
}

// Node fixtures provide the ArkTS kit without a TaskPool runtime. Execution
// errors on a device propagate rather than silently doing heavy UI-thread work.
export async function parseLargeYaml(yaml: string): Promise<ParsedSubscriptionData> {
  if (!hasTaskPool()) { return parseSubscriptionYaml(yaml); }
  const task = new taskpool.GenericsTask<[string], ParsedSubscriptionData>(parseYamlConcurrent, yaml);
  return taskpool.execute<[string], ParsedSubscriptionData>(task, taskpool.Priority.HIGH);
}

export async function parseLargeFallback(text: string): Promise<SubscriptionParseResult> {
  if (!hasTaskPool()) { return parseSubscriptionTextFallback(text); }
  const task = new taskpool.GenericsTask<[string], SubscriptionParseResult>(parseFallbackConcurrent, text);
  return taskpool.execute<[string], SubscriptionParseResult>(task, taskpool.Priority.HIGH);
}
