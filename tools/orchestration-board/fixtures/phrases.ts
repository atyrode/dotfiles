/**
 * Phrase bank for the synthetic board state: plausible product and CI work, none of it taken from a real board.
 * Every generator draws from a seeded generator, so the same input always yields the same text.
 */
export type Rng = () => number;

export function seeded(seed: string): Rng {
  let h = 2166136261;
  for (let i = 0; i < seed.length; i++) h = Math.imul(h ^ seed.charCodeAt(i), 16777619);
  let a = h >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const pick = <T>(rng: Rng, list: readonly T[]): T => list[Math.floor(rng() * list.length)]!;
const cap = (s: string) => s.charAt(0).toUpperCase() + s.slice(1);
const bare = (s: string) => s.replace(/^the /, "");

const UI = [
  "the map legend", "the parcel search box", "the address autocomplete", "the cookie banner", "the project summary card",
  "the PDF export", "the building preview", "the roof shading", "the sign-in form", "the saved searches list",
  "the notification badge", "the account menu", "the dark theme tokens", "the print stylesheet", "the cadastre layer",
  "the dormer renderer", "the chimney model", "the photo upload", "the onboarding checklist", "the plot outline",
  "the measurement tool", "the share dialog", "the pricing table", "the invoice page", "the settings drawer",
  "the date picker", "the filter chips", "the empty state", "the toast messages", "the loading skeleton",
  "the 3D camera controls", "the terrain tiles", "the zoom buttons", "the street-view link", "the email digest",
  "the admin user list", "the export queue", "the geocoder fallback", "the favicon set", "the help centre links",
] as const;
const INFRA = [
  "the Playwright shards", "the Docker layer cache", "the deploy preview", "the image resizer job", "the nightly build",
  "the flaky checkout test", "the lint step", "the type-check cache", "the release workflow", "the dependency audit",
  "the runner pool", "the staging deploy", "the artifact upload", "the e2e retry policy", "the cold-start probe",
  "the health check", "the migration dry run", "the cache key", "the matrix build", "the visual baseline",
] as const;
const OBJECTS = [...UI, ...INFRA] as const;
const CONTEXTS = [
  "on phones", "in dark mode", "after a failed upload", "when the network drops", "on Safari", "for long street names",
  "in the admin list", "before the freeze", "with keyboard navigation", "on slow connections", "with the new tokens",
  "in CI", "for empty results", "on small tablets", "after sign-out", "in the print view", "with reduced motion",
  "for French addresses", "on the first load", "after a refresh",
] as const;
const FIX = ["Fix", "Restore", "Guard", "Retry", "Stop", "Repair", "Handle"] as const;
const ADD = ["Add", "Show", "Support", "Expose", "Introduce", "Enable"] as const;
const CHANGE = ["Tighten", "Rework", "Simplify", "Align", "Polish", "Speed up", "Split", "Rename", "Cover", "Document", "Remove"] as const;
const INFRA_VERBS = ["Cache", "Migrate", "Bump", "Stabilise", "Speed up", "Split"] as const;
const VERBS = { fix: FIX, feat: ADD, other: CHANGE } as const;
const SCOPES = ["map", "ci", "search", "admin", "ui", "release", "docs", "deps", "roof", "tabs", "upload", "auth", "export", "a11y", "perf", "e2e"] as const;
const SUFFIX = ["check", "proof", "fix", "cleanup", "audit", "pass", "budget", "retry", "review", "baseline"] as const;
const GERUNDS = ["Rebasing", "Reviewing", "Rerunning", "Drafting", "Triaging", "Measuring", "Fixing", "Splitting", "Checking", "Updating", "Bisecting", "Profiling", "Polishing", "Comparing"] as const;
const LANES = ["RELEASE", "CICD", "DESIGN", "TRIAGE", "FIXES", "TABS", "ROOF", "RELY", "HIST"] as const;
const WAIT_ON = [
  "the release checks", "a review from DESIGN", "the staging deploy", "a green CI run", "the visual baseline update",
  "your call on the copy", "the runner pool to free up", "the cache to warm up", "FIXES to land the follow-up", "the freeze to lift",
] as const;
const TOPICS = [
  "next release", "map polish", "CI capacity", "motion tokens", "crash alerts", "release and backlog", "bug triage", "roof preview",
  "mobile navigation", "image pipeline", "search tuning", "accessibility pass", "docs refresh", "perf budget", "print layout",
] as const;
const STEPS = [
  "Release candidate qualified", "Visual baselines refreshed", "Smoke tests green on staging", "Release notes approved",
  "Migration dry run passed", "Rollback plan written", "Roof previews captured", "Search benchmark recorded", "Changelog published",
  "Deploy window confirmed", "Mobile checks signed off", "Accessibility audit closed",
] as const;
const EVENTS = [
  "Release candidate qualified on staging", "Nightly build recovered after a cache reset", "Hosted CI overflow switched off",
  "Visual baselines refreshed for the new tokens", "Runner pool resized to four workers", "Deploy preview rebuilt from the latest main",
  "Release notes drafted for the next train", "Flaky checkout test quarantined", "Freeze lifted after the benchmark run",
  "Search benchmark published", "Rollback rehearsal completed", "Staging database refreshed",
] as const;
const SENTENCES = [
  "The checks passed twice in a row on the preview build.", "No data migration is needed.",
  "The previous attempt was reverted because it broke the print layout.", "It only touches shared tokens, so a visual check is enough.",
  "The change is behind a flag and off by default.", "Mobile and desktop captures are attached to the pull request.",
  "A follow-up will cover the tablet breakpoint.", "The French copy still needs a final read.",
  "Nothing else in the lane depends on it.", "Waiting for the staging build to finish before merging.",
  "The old behaviour stays available until the next release.", "Reviewers asked for a smaller diff, so it was split in two.",
  "The benchmark shows no regression on slow connections.", "It was reproduced locally and on the preview deployment.",
  "The runner pool is the only remaining bottleneck.", "The error budget for the week is almost untouched.",
  "A rollback is one revert away if the numbers look wrong.", "The screenshots differ only by a pixel of anti-aliasing.",
] as const;
const CHARTER_EXTRA = [
  "Escalates to the operator only for decisions that change what users see.", "Keeps a short note of what it is waiting on.",
  "Hands finished work to the next lane through a pull request.", "Reports at least once per hour while it is working.",
  "Never merges without a green run on the current head.", "Pauses when the freeze is on and resumes when it lifts.",
] as const;
const ETAS = [
  "after the release checks", "after the visual baselines are refreshed", "once the staging deploy is green", "after the freeze lifts",
  "once the benchmark run is measured", "after the review comments are addressed",
] as const;
const AREAS = [
  "the release train", "qualification runs", "the deploy checklist", "CI capacity", "the flaky test list", "visual baselines",
  "the design tokens", "bug triage", "the feedback inbox", "map rendering", "roof and dormer models", "navigation and history",
  "crash alerts", "the image pipeline", "search relevance",
] as const;
const NOT_OWNED = [
  "feature code", "design decisions", "release approvals", "production access", "pricing and copy", "the data model", "map tiles", "billing",
] as const;
const TABS = [
  "coordination", "release train", "pipeline", "design system", "inbox triage", "bug fixes", "navigation rework", "building models", "stability",
  "maintenance", "mobile shell", "docs site", "admin tools", "image pipeline", "search tuning", "perf budget", "playground", "notes",
] as const;
const SESSIONS = ["web-app", "infra-notes", "design-kit", "ops-tools", "docs-site", "playground", "mobile-shell", "self"] as const;
const SHORT_Q = ["Which setting?", "How to retry", "Who approves", "Keep or drop?", "Ship it now?", "Which copy?", "Merge now?", "Who owns it?"] as const;

export { LANES, TABS, SESSIONS, SCOPES };
export const nth = {
  tab: (i: number) => (i < TABS.length ? TABS[i]! : `${TABS[i % TABS.length]} ${Math.floor(i / TABS.length) + 1}`),
  session: (i: number) => (i < SESSIONS.length ? SESSIONS[i]! : `${SESSIONS[i % SESSIONS.length]}-${Math.floor(i / SESSIONS.length) + 1}`),
};
export const scope = (rng: Rng) => pick(rng, SCOPES);

function title(rng: Rng, type: keyof typeof VERBS = "other"): string {
  const object = pick(rng, OBJECTS);
  const context = rng() < 0.55 ? ` ${pick(rng, CONTEXTS)}` : "";
  const infra = type === "other" && (INFRA as readonly string[]).includes(object) && rng() < 0.6;
  return `${pick(rng, infra ? INFRA_VERBS : VERBS[type])} ${object}${context}`;
}
const lower = (s: string) => s.charAt(0).toLowerCase() + s.slice(1);
function longTitle(rng: Rng, type: keyof typeof VERBS, target: number): string {
  let text = title(rng, type);
  while (text.length < target - 18) text += `, ${lower(title(rng, "other"))}`;
  return text;
}
function shortPhrase(rng: Rng): string {
  const object = bare(pick(rng, OBJECTS));
  return rng() < 0.5 ? `${cap(object)} ${pick(rng, CONTEXTS)}` : `${cap(object)} ${pick(rng, SUFFIX)}`;
}
function sentences(rng: Rng, first: string, target: number): string {
  const parts = [first];
  let length = first.length;
  while (length < target * 0.9 && parts.length < 14) {
    const next = pick(rng, SENTENCES);
    if (parts.includes(next)) continue;
    parts.push(next);
    length += next.length + 1;
  }
  while (parts.length > 1 && parts.join(" ").length > target * 1.2) parts.pop();
  return parts.join(" ");
}
function question(rng: Rng, target: number): string {
  if (target <= 20) return pick(rng, SHORT_Q);
  const object = pick(rng, OBJECTS);
  const context = pick(rng, CONTEXTS);
  const openers = [
    `Should ${object} ship in this release or wait for the next one?`,
    `Which behaviour do you want for ${object} ${context}: keep it, or follow the new design?`,
    `Can I merge the ${bare(object)} change now, or do you want to review it visually first?`,
    `Do you approve the new wording for ${object}?`,
    `Is it acceptable to turn off ${object} until the freeze ends?`,
    `Which of the open options should we pick for ${object}?`,
  ];
  const text = pick(rng, openers);
  return target < 60 ? text : sentences(rng, text, target);
}
function now(rng: Rng): string {
  const object = pick(rng, OBJECTS);
  const form = rng();
  if (form < 0.3) return `Waiting on ${pick(rng, WAIT_ON)}`;
  const tail = rng() < 0.5 ? ` ${pick(rng, ["before the next freeze", "until checks are green", "after the review comments", "with the design lane", "on the staging build"])}` : "";
  return `${pick(rng, GERUNDS)} ${object}${tail}`;
}
function charter(rng: Rng, target: number): string {
  const areas = new Set<string>();
  const count = target > 120 ? 4 : target > 60 ? 3 : 2;
  while (areas.size < count) areas.add(pick(rng, AREAS));
  const list = [...areas];
  const first = `Owns ${list.slice(0, -1).join(", ")} and ${list.at(-1)}.`;
  const parts = [first];
  while (parts.join(" ").length < target * 0.8 && parts.length < 6) {
    const next = pick(rng, CHARTER_EXTRA);
    if (!parts.includes(next)) parts.push(next);
  }
  if (parts.length > 1 && parts.join(" ").length > target * 1.2) parts.pop();
  return parts.join(" ");
}
function notOwned(rng: Rng): string {
  const items = new Set<string>();
  while (items.size < 2) items.add(pick(rng, NOT_OWNED));
  return `Does not own ${[...items].join(" or ")}.`;
}
/** What a lane waits on, as a fragment: the page prefixes it with "Waiting on". */
function waiting(rng: Rng, target: number): string {
  const first = pick(rng, WAIT_ON);
  return target > 50 ? `${first}, then ${lower(title(rng, "other"))}` : first;
}
function promise(rng: Rng, target: number): string {
  return sentences(rng, `${title(rng, "other")}.`, target);
}

export type Kind =
  | "title" | "short" | "now" | "question" | "charter" | "notOwned" | "handoff" | "waiting" | "topic" | "step" | "event"
  | "promise" | "goal" | "eta" | "tabTitle" | "next" | "reason" | "text";

/** One candidate for `kind`, aiming near `target` characters. `type` is the conventional-commit type of a title. */
export function candidate(kind: Kind, rng: Rng, target: number, type: keyof typeof VERBS = "other"): string {
  switch (kind) {
    case "title": return target > 70 ? longTitle(rng, type, target) : title(rng, type);
    case "short": return shortPhrase(rng);
    case "now": return now(rng);
    case "question": return question(rng, target);
    case "charter": return charter(rng, target);
    case "notOwned": return notOwned(rng);
    case "handoff": return sentences(rng, `Hand over ${pick(rng, OBJECTS)} to ${pick(rng, LANES)} once the checks are green.`, target);
    case "waiting": return waiting(rng, target);
    case "topic": return pick(rng, TOPICS);
    case "step": return rng() < 0.4 ? pick(rng, STEPS) : `${cap(bare(pick(rng, OBJECTS)))} ${pick(rng, ["checked", "approved", "landed", "green", "captured", "signed off"])}`;
    case "event": return target > 70 ? `${pick(rng, EVENTS)}; ${lower(title(rng, "other"))}` : pick(rng, EVENTS);
    case "promise": return promise(rng, target);
    case "goal": return longTitle(rng, "other", target);
    case "eta": {
      const first = pick(rng, ETAS);
      const second = pick(rng, ETAS.filter((eta) => eta !== first));
      return target > 50 ? `${first} and ${second.replace(/^(after|once) /, "")}` : first;
    }
    case "tabTitle": return title(rng, "other");
    case "next": return sentences(rng, `${pick(rng, GERUNDS)} ${pick(rng, OBJECTS)} next.`, target);
    case "reason": return `Waiting on ${pick(rng, WAIT_ON)}`;
    case "text": return target > 70 ? sentences(rng, `${title(rng, "other")}.`, target) : title(rng, "other");
  }
}
