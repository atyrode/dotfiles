"use strict";

function awaySummaryHTML() {
  return S.presence?.mode === "away" ? '<button class="btn sm" data-open="away">Review activity</button>' : "";
}

function awayActivity(items, since, now) {
  const today = parisDate(now);
  const open = [], merged = [];
  const rank = { blocked: 0, review: 1, draft: 2 };
  for (const it of items) {
    if (it.kind !== "pr") continue;
    const at = Date.parse(it.updatedAt);
    if (!(since < at && at <= now)) continue;
    if (it.state !== "merged") open.push({ number: it.number, at, rank: rank[prBucket(it)] });
    else if (parisDate(at) === today) merged.push({ number: it.number, at });
  }
  open.sort((a, b) => a.rank - b.rank || b.at - a.at);
  merged.sort((a, b) => b.at - a.at);
  return { open, merged, partial: parisDate(since) !== today };
}

function awayView() {
  if (S.presence?.mode !== "away") return null;
  const title = "Review activity";
  const actions = (activeAsks().length ? '<button class="btn sm" data-open="asks">Questions waiting</button>' : "")
    + (S.held?.length ? '<button class="btn sm" data-open="held">Held sessions</button>' : "");
  const live = actions ? section("Right now", `<div class="actions">${actions}</div>`) : "";
  const since = Date.parse(S.presence.since), now = Date.now();
  if (!(since <= now)) return { title, sub: "Away start time unavailable", body: live };

  const { open, merged, partial } = awayActivity(S.items ?? [], since, now);
  const rows = (items) => items.map(({ number }) => itemRow(number)).join("");
  const start = partial ? `${parisDate(since)} ${clock(since)}` : clock(since);
  return {
    title,
    sub: `Away since ${esc(start)} Paris time${partial ? " · Merge history covers today only" : ""}`,
    body: live + section("Open PRs updated while away · current status", rows(open))
      + section(partial ? "Merged today" : "Merged while away", rows(merged))
      + (!open.length && !merged.length ? '<p class="prose muted">No matching PR activity in this snapshot.</p>' : ""),
  };
}
