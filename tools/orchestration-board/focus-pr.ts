import type { Dependency, Item } from "./collect.ts";

type FocusItem = Pick<Item, "number" | "kind" | "state">;
type FocusDependency = Pick<Dependency, "fromNumber" | "toNumber">;

/** Rank by last listed dependencies a merge would clear, not by merge readiness. */
export function focusPR(
  items: readonly FocusItem[],
  dependencies: readonly FocusDependency[],
): { number: number; count: number } | null {
  if (!dependencies.length) return null;
  const byNumber = new Map<number, FocusItem>();
  for (const item of items) byNumber.set(item.number, item);

  // One entry per waiter. Null means an unknown dependency or multiple distinct blockers.
  const waits = new Map<number, number | null>();
  for (const { fromNumber: from, toNumber: to } of dependencies) {
    const waiter = byNumber.get(from);
    if (!waiter || waiter.state === "merged") continue;
    if (to !== null && byNumber.get(to)?.state === "merged") continue;
    const previous = waits.get(from);
    if (previous === undefined) waits.set(from, to);
    else if (previous !== to) waits.set(from, null);
  }

  const scores = new Map<number, number>();
  for (const target of waits.values()) {
    // A PR with its own unresolved dependency cannot be the first step, including in a cycle.
    if (target === null || waits.has(target) || byNumber.get(target)?.kind !== "pr") continue;
    scores.set(target, (scores.get(target) ?? 0) + 1);
  }

  let best: { number: number; count: number } | null = null;
  for (const [number, count] of scores) {
    if (!best || count > best.count || (count === best.count && number < best.number)) {
      best = { number, count };
    }
  }
  return best;
}
