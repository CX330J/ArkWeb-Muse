let modeFlight: Promise<void> = Promise.resolve();

/** Local cloud choices share one queue so two settings cannot both take ownership. */
export function changeNotificationMode<T>(operation: () => Promise<T>): Promise<T> {
  const result: Promise<T> = modeFlight.then(operation);
  modeFlight = result.then((): void => {}, (): void => {});
  return result;
}
