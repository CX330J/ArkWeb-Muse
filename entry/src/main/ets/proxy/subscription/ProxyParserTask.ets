import { taskpool } from '@kit.ArkTS';
import {
  ParsedSubscriptionData, SubscriptionParseResult, parseSubscriptionYaml, parseSubscriptionTextFallback
} from './SubscriptionLoader';
import {
  PooledSubscriptionInput, mergeSubscriptionPools, serializeParsedSubscriptionCache,
  tryDeserializeParsedSubscriptionCache
} from './Subscriptions';

@Concurrent
export function parseYamlConcurrent(yaml: string): ParsedSubscriptionData {
  return parseSubscriptionYaml(yaml);
}

@Concurrent
export function parseFallbackConcurrent(text: string): SubscriptionParseResult {
  return parseSubscriptionTextFallback(text);
}

@Concurrent
export function deserializeCacheConcurrent(json: string, yaml: string): ParsedSubscriptionData | null {
  return tryDeserializeParsedSubscriptionCache(json, yaml);
}

@Concurrent
export function serializeCacheConcurrent(yaml: string, data: ParsedSubscriptionData): string {
  return serializeParsedSubscriptionCache(yaml, data);
}

@Concurrent
export function mergePoolsConcurrent(inputs: Array<PooledSubscriptionInput>): ParsedSubscriptionData {
  return mergeSubscriptionPools(inputs);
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

export async function deserializeLargeCache(json: string, yaml: string): Promise<ParsedSubscriptionData | null> {
  if (!hasTaskPool()) { return tryDeserializeParsedSubscriptionCache(json, yaml); }
  const task = new taskpool.GenericsTask<[string, string], ParsedSubscriptionData | null>(
    deserializeCacheConcurrent, json, yaml);
  return taskpool.execute<[string, string], ParsedSubscriptionData | null>(task, taskpool.Priority.HIGH);
}

export async function serializeLargeCache(yaml: string, data: ParsedSubscriptionData): Promise<string> {
  if (!hasTaskPool()) { return serializeParsedSubscriptionCache(yaml, data); }
  const task = new taskpool.GenericsTask<[string, ParsedSubscriptionData], string>(serializeCacheConcurrent, yaml, data);
  return taskpool.execute<[string, ParsedSubscriptionData], string>(task, taskpool.Priority.HIGH);
}

export async function mergeLargePool(inputs: Array<PooledSubscriptionInput>): Promise<ParsedSubscriptionData> {
  if (!hasTaskPool()) { return mergeSubscriptionPools(inputs); }
  const task = new taskpool.GenericsTask<[Array<PooledSubscriptionInput>], ParsedSubscriptionData>(
    mergePoolsConcurrent, inputs);
  return taskpool.execute<[Array<PooledSubscriptionInput>], ParsedSubscriptionData>(task, taskpool.Priority.HIGH);
}
