/**
 * The temporary "Backlog drain" goal: progress on the tracker issue whose Markdown checkboxes list the items.
 * It ends by itself: no collection and no view after HIDE_AFTER (Europe/Paris), so nothing permanent is left behind.
 */
export const BACKLOG_ISSUE = 6279;
/** The drain's last day (the "days left" countdown ends at the end of it). */
export const BACKLOG_LAST_DAY = "2026-12-22";
/** The widget is shown through this Paris day and gone the day after. */
export const BACKLOG_HIDE_AFTER = "2026-12-23";

/** `done`/`total` are null when the issue could not be read: the goal row then shows the link only. */
export interface BacklogDrainFact {
  number: number;
  url: string;
  title: string | null;
  done: number | null;
  total: number | null;
}

export interface FlowBacklog {
  number: number;
  url: string;
  title: string | null;
  done: number | null;
  total: number | null;
  left: number | null;
  /** Paris days left through the end of the last day, today included; 0 once it is over. */
  daysLeft: number;
  endsOn: string;
}

const parisDay = (ms: number): string =>
  new Intl.DateTimeFormat("en-CA", { timeZone: "Europe/Paris", year: "numeric", month: "2-digit", day: "2-digit" }).format(ms);

/** Count Markdown task-list items (`- [ ]`, `* [x]`), ignoring fenced code blocks. */
export function countCheckboxes(body: string): { done: number; total: number } {
  let done = 0;
  let total = 0;
  let fence: string | null = null;
  for (const line of body.split(/\r?\n/)) {
    const marker = /^\s*(```+|~~~+)/.exec(line)?.[1];
    if (marker) {
      if (fence === null) fence = marker[0]!;
      else if (marker[0] === fence) fence = null;
      continue;
    }
    if (fence !== null) continue;
    const item = /^\s*(?:[-*+]|\d+[.)])\s+\[([ xX])\]\s/.exec(line);
    if (!item) continue;
    total++;
    if (item[1] !== " ") done++;
  }
  return { done, total };
}

export type BacklogRunner = (args: string[]) => Promise<unknown>;

/** Read the tracker issue through the collector's `gh` path; a failed read keeps the link-only row. */
export async function collectBacklogDrain(repo: string, now: number, run: BacklogRunner): Promise<BacklogDrainFact | null> {
  if (parisDay(now) > BACKLOG_HIDE_AFTER) return null;
  const url = `https://github.com/${repo}/issues/${BACKLOG_ISSUE}`;
  try {
    const issue = (await run(["issue", "view", String(BACKLOG_ISSUE), "-R", repo, "--json", "title,body,url"])) as { title?: string; body?: string; url?: string };
    const { done, total } = countCheckboxes(issue.body ?? "");
    return { number: BACKLOG_ISSUE, url: issue.url ?? url, title: issue.title ?? null, done, total };
  } catch {
    return { number: BACKLOG_ISSUE, url, title: null, done: null, total: null };
  }
}

/** The goal row for the page: counts, what is left and the days to the end of 22 Dec; null once it is over. */
export function backlogView(fact: BacklogDrainFact | null | undefined, now: number): FlowBacklog | null {
  if (!fact || parisDay(now) > BACKLOG_HIDE_AFTER) return null;
  const today = parisDay(now);
  const daysLeft = today > BACKLOG_LAST_DAY
    ? 0
    : Math.round((Date.parse(`${BACKLOG_LAST_DAY}T00:00:00Z`) - Date.parse(`${today}T00:00:00Z`)) / 86_400_000) + 1;
  const known = fact.done !== null && fact.total !== null;
  return {
    number: fact.number,
    url: fact.url,
    title: fact.title,
    done: fact.done,
    total: fact.total,
    left: known ? fact.total! - fact.done! : null,
    daysLeft,
    endsOn: BACKLOG_LAST_DAY,
  };
}
