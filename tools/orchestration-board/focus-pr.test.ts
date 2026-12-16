import { expect, test } from "bun:test";
import { focusPR } from "./focus-pr.ts";

const pr = (number: number) => ({ kind: "pr", number, state: "draft" } as const);
const issue = (number: number) => ({ kind: "issue", number, state: "open" } as const);
const waits = (fromNumber: number, toNumber: number | null) => ({ fromNumber, toNumber });

test("ranks direct impact above a larger downstream chain", () => {
  const items = [pr(1), pr(2), issue(3), issue(4), issue(5), pr(6), issue(7), pr(8)];
  const chain = [waits(2, 1), waits(3, 2), waits(4, 2), waits(5, 2)];
  expect(focusPR(items, chain)).toEqual({ number: 1, count: 1 });
  expect(focusPR(items, [...chain, waits(7, 6), waits(8, 6)])).toEqual({ number: 6, count: 2 });
});

test("counts each waiter once and skips merged waiters and resolved dependencies", () => {
  const items = [pr(1), issue(2), { ...pr(3), state: "merged" } as const];
  const edges = [waits(2, 1), waits(2, 1), waits(2, 3), waits(1, 3), waits(3, 1)];
  expect(focusPR(items, edges)).toEqual({ number: 1, count: 1 });
  expect(focusPR(items, [waits(2, 3)])).toBeNull();
});

test("unknown or additional blockers prevent credit even when the known edge repeats", () => {
  const items = [pr(1), issue(2), pr(3)];
  for (const other of [null, 99, 3]) {
    expect(focusPR(items, [waits(2, 1), waits(2, other), waits(2, 1)])).toBeNull();
  }
  for (const other of [null, 99]) {
    expect(focusPR(items, [waits(1, other), waits(2, 1)])).toBeNull();
  }
});

test("ignores missing waiters and never targets a missing item or issue", () => {
  const items = [pr(1), issue(2)];
  expect(focusPR(items, [waits(99, 1)])).toBeNull();
  expect(focusPR(items, [waits(1, 2)])).toBeNull();
  expect(focusPR(items, [waits(2, 98)])).toBeNull();
});

test("cycles and self-dependencies have no first step even with outside waiters", () => {
  const items = [pr(1), pr(2), pr(3), issue(4), issue(5)];
  const edges = [waits(1, 2), waits(2, 1), waits(3, 3), waits(4, 1), waits(5, 3)];
  expect(focusPR(items, edges)).toBeNull();
});

test("ties go to the lowest PR number regardless of snapshot order", () => {
  const items = [pr(10), pr(2), issue(3), issue(4)];
  const edges = [waits(3, 10), waits(4, 2)];
  expect(focusPR(items, edges)).toEqual({ number: 2, count: 1 });
  expect(focusPR(items.reverse(), edges.reverse())).toEqual({ number: 2, count: 1 });
});
