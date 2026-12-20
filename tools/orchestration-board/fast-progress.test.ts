import { expect, test } from "bun:test";
import { collectFastProgress } from "./fast-progress.ts";

const repo = "team/example";
const repository = { nameWithOwner: "Team/Example" };
const other = { nameWithOwner: "other/example" };
const pull = { __typename: "PullRequest", merged: true, baseRefName: "main", repository };
const links = (nodes: unknown[], hasNextPage = false) => ({ nodes, pageInfo: { hasNextPage } });
const commit = (prs: unknown[], hasNextPage = false) => ({
  __typename: "Commit", repository, associatedPullRequests: links(prs, hasNextPage),
});
function closed(number: number, closer: unknown, stateReason = "COMPLETED") {
  return {
    id: `issue-${number}`, number, repository, state: "CLOSED", stateReason,
    timelineItems: { nodes: [{ __typename: "ClosedEvent", closer }] },
  };
}
const result = (repository: Record<string, unknown>) => ({ data: { repository } });
const collect = (issues: Record<string, unknown>) => collectFastProgress(
  repo, `fast-issues: ${Object.keys(issues).map((key) => key.slice(1)).join(", ")}`, async () => result(issues),
);

test("no cohort or only incidental numbers means no read and no progress row", async () => {
  let calls = 0;
  for (const manifest of ["", "now: fast-issues: 5, 6", "other-fast-issues: 9", "fast-issues:\n7, 9", "fast-issues: 0, -2, 1.5, 3e3, #4, 5x, 2147483648"]) {
    expect(await collectFastProgress(repo, manifest, async () => { calls++; })).toBeNull();
  }
  expect(calls).toBe(0);
});

test("one batched read counts distinct issues even when one PR closes the entire cohort", async () => {
  const ids = Array.from({ length: 84 }, (_, i) => 100 + i);
  const facts = Object.fromEntries(ids.map((id) => [`i${id}`, closed(id, pull)]));
  const manifest = `now: private text 51\r\nfast-issues: ${ids.join(", ")},100, 8oops, 0, -2\r\nfast-issues: 55`;
  const calls: string[][] = [];
  const progress = await collectFastProgress(repo, manifest, async (args) => { calls.push(args); return result(facts); });
  expect(progress).toEqual({ merged: 84, total: 84 });
  expect(calls).toHaveLength(1);
  expect(calls[0].slice(0, 2)).toEqual(["api", "graphql"]);
  expect(calls[0].join(" ")).not.toContain("private text");
  const query = calls[0].find((arg) => arg.startsWith("query="))!;
  expect(Array.from(query.matchAll(/issue\(number: (\d+)\)/g), (m) => Number(m[1]))).toEqual(ids);
});

test("known negatives, including a reopened issue with an old merge and a manual re-close, are a real zero", async () => {
  expect(await collect({
    i1: { ...closed(1, pull), state: "OPEN", stateReason: "REOPENED" },
    i2: closed(2, null),
    i3: closed(3, pull, "NOT_PLANNED"),
    i4: closed(4, pull, "DUPLICATE"),
    i5: closed(5, { ...pull, merged: false }),
    i6: closed(6, { ...pull, baseRefName: "release" }),
    i7: closed(7, { ...pull, repository: other }),
    i8: closed(8, { __typename: "ProjectV2" }),
    i9: { number: 9, repository, state: "OPEN", stateReason: null },
  })).toEqual({ merged: 0, total: 9 });
});

test("a closing commit requires a merged main PR with an exact closing link, not an association or reference", async () => {
  const linked = { ...pull, closingIssuesReferences: links([{ id: "issue-1" }, { id: "issue-2" }, { id: "issue-4" }]) };
  const closer = commit([linked]);
  expect(await collect({
    i1: closed(1, closer), i2: closed(2, closer), i3: closed(3, closer),
    i4: closed(4, { ...closer, repository: other }),
    i5: closed(5, commit([{ ...pull, closingIssuesReferences: links([]) }])),
    i6: closed(6, commit([])),
    i7: closed(7, commit([{ ...pull, repository: other, closingIssuesReferences: links([{ id: "issue-7" }]) }])),
  })).toEqual({ merged: 2, total: 7 });
});

test("an unreadable fact invalidates the aggregate, never a partial count or false zero", async () => {
  const good = closed(1, pull);
  const second = closed(2, pull);
  for (const unreadable of [
    null, good, { ...second, stateReason: null }, { ...second, repository: other },
    { ...second, timelineItems: { nodes: [] } },
    { ...second, timelineItems: { nodes: [{ __typename: "ReopenedEvent" }] } },
    { ...second, timelineItems: { nodes: [{ __typename: "ClosedEvent" }] } },
    closed(2, { __typename: "PullRequest", merged: true }),
    closed(2, commit([], true)),
    closed(2, commit([{ ...pull, closingIssuesReferences: links([{ id: "issue-1" }], true) }])),
    closed(2, commit([{ ...pull, closingIssuesReferences: null }])),
  ]) {
    expect(await collect({ i1: good, i2: unreadable })).toEqual({ merged: null, total: 2 });
  }
});

test("API failure, GraphQL partial errors and missing aliases retain only the denominator", async () => {
  const manifest = "fast-issues: 1, 2, 2";
  const unknown = { merged: null, total: 2 };
  expect(await collectFastProgress(repo, manifest, async () => { throw new Error("gh failed"); })).toEqual(unknown);
  for (const response of [null, result({ i1: closed(1, pull) }), {
    ...result({ i1: closed(1, pull), i2: closed(2, pull) }), errors: [{ message: "unreadable" }],
  }]) {
    expect(await collectFastProgress(repo, manifest, async () => response)).toEqual(unknown);
  }
});
