import { expect, test } from "bun:test";
import { backlogView, collectBacklogDrain, countCheckboxes } from "./backlog-drain.ts";

test("counts checked and unchecked task items and ignores code fences and plain brackets", () => {
  const body = [
    "Intro [x] not an item",
    "- [x] #1 done",
    "- [ ] #2 open",
    "  * [X] #3 nested, capital X",
    "1. [ ] #4 numbered",
    "```",
    "- [ ] inside a fence",
    "```",
    "- [] not a checkbox",
  ].join("\n");
  expect(countCheckboxes(body)).toEqual({ done: 2, total: 4 });
});

test("the view carries the end instant (end of 22 Dec, Paris) and disappears after 23 Dec", async () => {
  const fact = { number: 6279, url: "u", title: "t", done: 3, total: 10 };
  const at = (iso: string) => Date.parse(iso);
  expect(backlogView(fact, at("2026-12-17T10:00:00Z"))).toMatchObject({ left: 7, endsAt: "2026-12-22T23:00:00.000Z" });
  expect(Date.parse("2026-12-22T23:00:00.000Z")).toBe(Date.parse("2026-12-23T00:00:00+01:00"));
  expect(backlogView(fact, at("2026-12-23T12:00:00Z"))).not.toBeNull(); // the 23rd still shows it, overdue
  expect(backlogView(fact, at("2026-12-23T23:30:00Z"))).toBeNull(); // the 24th in Paris
  expect(await collectBacklogDrain("o/r", at("2026-12-24T09:00:00Z"), async () => { throw new Error("must not read"); })).toBeNull();
});

test("a failed read keeps the link-only row", async () => {
  const fact = await collectBacklogDrain("o/r", Date.parse("2026-12-17T10:00:00Z"), async () => { throw new Error("gh failed"); });
  expect(fact).toMatchObject({ number: 6279, done: null, total: null });
  expect(backlogView(fact, Date.parse("2026-12-17T10:00:00Z"))).toMatchObject({ left: null });
});

test("an issue without a single checkbox has no count", async () => {
  const fact = await collectBacklogDrain("o/r", Date.parse("2026-12-17T10:00:00Z"), async () => ({ title: "t", body: "| Item | Verdict |\n|---|---|\n| #1 | valid |", url: "u" }));
  expect(fact).toMatchObject({ done: null, total: null });
});
