export type FastProgress = { merged: number | null; total: number };

// Only the first structured line defines the cohort. Never send surrounding manifest text to gh.
function fastIssues(manifest: string): Set<number> {
  const line = /^fast-issues:([^\r\n]*)/m.exec(manifest)?.[1];
  const issues = new Set<number>();
  if (!line) return issues;
  for (const token of line.split(",")) {
    const value = token.trim();
    if (/^[1-9]\d*$/.test(value) && Number(value) <= 2_147_483_647) issues.add(Number(value)); // GraphQL Int
  }
  return issues;
}

// Ask only for the final state transition: a previous merge cannot survive a reopen/manual re-close.
function query(issues: Set<number>): string {
  const fields = Array.from(issues, (n) => `i${n}: issue(number: ${n}) { ...FastIssue }`);
  return `query FastProgress($owner: String!, $name: String!) {
    repository(owner: $owner, name: $name) { ${fields.join("\n")} }
  }
  fragment FastIssue on Issue {
    id number repository { nameWithOwner } state stateReason
    timelineItems(last: 1, itemTypes: [CLOSED_EVENT, REOPENED_EVENT]) {
      nodes {
        __typename
        ... on ClosedEvent {
          closer {
            __typename
            ... on PullRequest { ...Merge }
            ... on Commit {
              repository { nameWithOwner }
              associatedPullRequests(first: 3) {
                pageInfo { hasNextPage }
                nodes {
                  ...Merge
                  closingIssuesReferences(first: 100, excludeUserLinked: true) {
                    pageInfo { hasNextPage }
                    nodes { id }
                  }
                }
              }
            }
          }
        }
      }
    }
  }
  fragment Merge on PullRequest { merged baseRefName repository { nameWithOwner } }`;
}

type Repository = { nameWithOwner: string };
type Pull = { merged: boolean; baseRefName: string; repository: Repository };
type Links<T> = { nodes: (T | null)[] | null; pageInfo: { hasNextPage: boolean } } | null;
type Closer =
  | ({ __typename: "PullRequest" } & Pull)
  | { __typename: "ProjectV2" }
  | { __typename: "Commit"; repository: Repository; associatedPullRequests: Links<Pull & { closingIssuesReferences: Links<{ id: string }> }> };
type Issue = {
  id: string; number: number; repository: Repository; state: string; stateReason: string | null;
  timelineItems: { nodes: ({ __typename: string; closer?: Closer | null } | null)[] | null };
};
type Response = { data?: { repository?: Record<string, Issue | null> | null }; errors?: unknown[] };

// A positive link is conclusive; a truncated or unreadable list cannot prove absence.
function anyLink<T>(links: Links<T>, matches: (node: T) => boolean | null): boolean | null {
  if (!Array.isArray(links?.nodes)) return null;
  let absent = links.pageInfo?.hasNextPage === false ? false : null;
  for (const node of links.nodes) {
    const match = node && matches(node);
    if (match) return true;
    if (match == null) absent = null;
  }
  return absent;
}

function mergedToMain(pr: Pull, repo: string): boolean | null {
  if (typeof pr.merged !== "boolean" || !pr.baseRefName || !pr.repository?.nameWithOwner) return null;
  return pr.merged && pr.baseRefName === "main" && pr.repository.nameWithOwner.toLowerCase() === repo;
}

function closedByMerge(issue: Issue | null, number: number, repo: string): boolean | null {
  if (issue?.number !== number || issue.repository?.nameWithOwner?.toLowerCase() !== repo) return null;
  if (issue.state === "OPEN") return false;
  if (issue.state !== "CLOSED") return null;
  if (issue.stateReason === "DUPLICATE" || issue.stateReason === "NOT_PLANNED") return false;
  if (issue.stateReason !== "COMPLETED") return null;

  const events = issue.timelineItems?.nodes;
  if (events?.length !== 1 || events[0]?.__typename !== "ClosedEvent") return null;
  const closer = events[0].closer;
  if (closer === null || closer?.__typename === "ProjectV2") return false;
  if (closer?.__typename === "PullRequest") return mergedToMain(closer, repo);
  if (closer?.__typename !== "Commit" || !closer.repository?.nameWithOwner || !issue.id) return null;
  if (closer.repository.nameWithOwner.toLowerCase() !== repo) return false;

  // Association alone is not closure. The introducing PR must itself close this exact issue node.
  return anyLink(closer.associatedPullRequests, (pr) => {
    const merged = mergedToMain(pr, repo);
    if (!merged) return merged;
    return anyLink(pr.closingIssuesReferences, (ref) => ref.id ? ref.id === issue.id : null);
  });
}

export async function collectFastProgress(repo: string, manifest: string, run: (args: string[]) => Promise<unknown>): Promise<FastProgress | null> {
  const issues = fastIssues(manifest);
  const total = issues.size;
  if (!total) return null;
  const [owner, name] = repo.split("/");
  let response: Response;
  try {
    response = await run(["api", "graphql", "-f", `query=${query(issues)}`, "-f", `owner=${owner}`, "-f", `name=${name}`]) as Response;
  } catch {
    return { merged: null, total };
  }
  const facts = response?.data?.repository;
  if (!facts || response.errors?.length) return { merged: null, total };
  let merged = 0;
  const target = repo.toLowerCase();
  for (const number of issues) {
    const result = closedByMerge(facts[`i${number}`], number, target);
    if (result === null) return { merged: null, total };
    if (result) merged++;
  }
  return { merged, total };
}
