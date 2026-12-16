import type { Board, LaneCard, ReleaseChecklistStatus } from "./derive.ts";

/** Sparse structural view of a derived board sufficient for building the headline summary. */
export interface SummaryBoard {
  counts?: Pick<Board["counts"], "needsYou">;
  releaseChecklist?: Pick<ReleaseChecklistStatus, "reported" | "status" | "remainingCount" | "blockers">;
  release?: { blocker: { label: string; lane: string | null } | null };
  lanes?: Pick<LaneCard, "state" | "stale">[];
}

const MAX_PHRASE_WORDS = 6;

/** Strip issue refs, empty parens and surrounding punctuation, cap at 6 words, and lowercase an ordinary initial word. */
function plainPhrase(text: string): string {
  const withoutRefs = text
    .replace(/#\d+\b/g, " ")
    .replace(/\(\s*[,;/&\s–—-]*\)/g, " ")
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^[,;:.!?–—-]+\s*/, "")
    .replace(/\s*[,;:.!?–—-]+$/, "")
    .trim();

  if (!withoutRefs) return "an unnamed step";

  const words = withoutRefs.split(/\s+/);
  const capped = words.length > MAX_PHRASE_WORDS
    ? words.slice(0, MAX_PHRASE_WORDS).join(" ").replace(/[,;:.!?–—(-]+$/, "").trim()
    : withoutRefs;

  if (!capped) return "an unnamed step";

  const phrased = words.length > MAX_PHRASE_WORDS ? `${capped}…` : capped;
  const firstWord = phrased.split(/\s+/)[0];
  const keepCase = !/^\p{Lu}/u.test(firstWord) || /\p{Lu}/u.test(firstWord.slice(1));
  return keepCase ? phrased : phrased.charAt(0).toLowerCase() + phrased.slice(1);
}

function formatBlocker(step: { text: string; owner: string | null }): string {
  const phrase = plainPhrase(step.text);
  const owner = step.owner?.trim();
  return owner ? `${phrase} (${owner.toUpperCase()})` : phrase;
}

function needsYouClause(counts: SummaryBoard["counts"]): string | null {
  if (!counts || typeof counts.needsYou !== "number" || !Number.isFinite(counts.needsYou)) return null;
  if (counts.needsYou === 1) return "1 thing needs you";
  if (counts.needsYou > 1) return `${counts.needsYou} things need you`;
  return "Nothing needs you";
}

function releaseClause(board: SummaryBoard): { clause: string; dropNeedsYou?: boolean } | null {
  const rc = board.releaseChecklist;
  if (rc?.reported) {
    switch (rc.status) {
      case "blocked": {
        const blockers = rc.blockers;
        if (blockers.length === 1) return { clause: `release blocked on ${formatBlocker(blockers[0])}` };
        if (blockers.length === 2) {
          return { clause: `release blocked on ${formatBlocker(blockers[0])} and ${formatBlocker(blockers[1])}` };
        }
        return {
          clause: `release blocked on ${formatBlocker(blockers[0])}, ${formatBlocker(blockers[1])} and ${blockers.length - 2} more`,
        };
      }
      case "ready-for-go":
        return { clause: "release ready for your go", dropNeedsYou: true };
      case "in-progress": {
        const remaining = Number.isFinite(rc.remainingCount) ? rc.remainingCount : 0;
        return { clause: `release in progress, ${remaining} ${remaining === 1 ? "step" : "steps"} left` };
      }
      case "done":
      case "not-reported":
        return null;
    }
  }

  const fallback = board.release?.blocker;
  if (!fallback) return null;
  const label = fallback.label.trim();
  if (!label) return null;
  const lane = fallback.lane?.trim();
  return {
    clause: lane ? `release blocked on ${label} (${lane.toUpperCase()})` : `release blocked on ${label}`,
  };
}

function sessionsClause(lanes: SummaryBoard["lanes"]): string | null {
  if (!lanes || lanes.length === 0) return null;
  let working = 0;
  let parked = 0;
  let stale = 0;
  for (const lane of lanes) {
    if (lane.state === "working") working++;
    else if (lane.state === "idle" || lane.state === "no session") parked++;
    if (lane.stale === true) stale++;
  }
  if (working === 0 && parked === 0 && stale === 0) return null;

  const parts: string[] = [
    working === 0 ? "No sessions working" : working === 1 ? "1 session working" : `${working} sessions working`,
  ];
  if (parked > 0) parts.push(`${parked} parked`);
  if (stale > 0) parts.push(`${stale} stale`);
  return `${parts.join(", ")}.`;
}

function capitalize(text: string): string {
  return text.charAt(0).toUpperCase() + text.slice(1);
}

/** Build a plain-language, at-most-two-sentence headline from derived board state. */
export function summarize(board: SummaryBoard | null | undefined): string {
  if (!board) return "";

  const needs = needsYouClause(board.counts);
  const release = releaseClause(board);
  let sentence1 = "";

  if (release?.dropNeedsYou) {
    if (needs && needs !== "Nothing needs you") {
      sentence1 = `${capitalize(`${needs}; ${release.clause}`)}.`;
    } else {
      sentence1 = "Release is ready for your go.";
    }
  } else {
    const parts = [needs, release?.clause].filter((p): p is string => Boolean(p));
    if (parts.length > 0) sentence1 = `${capitalize(parts.join("; "))}.`;
  }

  const sentence2 = sessionsClause(board.lanes) ?? "";
  if (sentence1 && sentence2) return `${sentence1} ${sentence2}`;
  return sentence1 || sentence2;
}
