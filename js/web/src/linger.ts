export interface CapturedPosition<T> {
  index: number;
  value: T;
}

/**
 * Restore removals whose indices were captured one after another.
 *
 * Every later index is relative to a list already missing the earlier
 * removals. Replaying them newest-first is the inverse operation and
 * reconstructs the original layout.
 */
export function restoreCapturedPositions<T>(
  items: T[],
  capturedInOrder: readonly CapturedPosition<T>[],
): void {
  for (let i = capturedInOrder.length - 1; i >= 0; i--) {
    const captured = capturedInOrder[i];
    items.splice(Math.min(Math.max(captured.index, 0), items.length), 0, captured.value);
  }
}

/**
 * The linger group: the unbroken chain of recent closes walking back
 * from the latest event, where an event is a close or a link (an
 * un-check, which resets the beat without lingering anything itself).
 * Each event within `windowMs` of the next one joins; the group holds
 * until `windowMs` past the latest event. A link after the chain has
 * already run out starts nothing: the closes before it are too far
 * behind to join.
 */
export function lingerGroup(
  closes: readonly { id: string; at: number }[],
  links: readonly number[],
  windowMs: number,
): { ids: Set<string>; expiry: number } {
  const ids = new Set<string>();
  const events: Array<{ id: string | null; at: number }> = [
    ...closes.map((c) => ({ id: c.id, at: c.at })),
    ...links.map((at) => ({ id: null, at })),
  ].sort((a, b) => b.at - a.at);
  if (events.length === 0) return { ids, expiry: -Infinity };
  let prev = events[0]!.at;
  for (const e of events) {
    if (prev - e.at >= windowMs) break;
    if (e.id !== null) ids.add(e.id);
    prev = e.at;
  }
  if (ids.size === 0) return { ids, expiry: -Infinity };
  return { ids, expiry: events[0]!.at + windowMs };
}
