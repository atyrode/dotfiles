---
name: session-orchestration
description: "Coordinate multiple active sessions, handoffs, availability, releases, and verification."
---

# Session orchestration

Generic, cross-project skill owned by dotfiles for coordinators managing
multiple active sessions. Keep coordination state grounded in observed
evidence without claiming unverified approvals, inventing runtime capabilities,
or exposing private details.

## 1. Charter, visibility, and availability

- **Reconcile chartered vs. merely visible sessions:** Separate sessions
  explicitly chartered for the current objective from sessions that are merely
  visible (idle, historical, sibling, or unrelated). Visibility alone grants
  neither ownership nor authorization to steer, adopt, or count a session.
  Reconcile active sessions against the charter before acting or reporting.
- **Model availability as confirmed operator intent:** Treat operator
  availability as confirmed only through explicit operator input—never infer availability from elapsed time, idle
  signals, or passive presence. Likewise, never treat a model or tier merely
  being listed or reachable as permission to select, switch, or escalate to it;
  follow confirmed operator intent or declared policy.

## 2. Communication states, prompts, and transitions

Never collapse distinct delivery and execution states into "done" or "sent":

| State | Meaning | Coordinator rule |
| --- | --- | --- |
| **Saved** | Written locally (draft, checkpoint, or ledger) | Not sent; do not assume anyone else can see or act on it |
| **Delivered** | Transmitted to a session, inbox, or UI | Proves handoff to transport only, not reading or acceptance |
| **Acknowledged** | Recipient explicitly confirmed receipt and ownership | Required before treating a handoff or instruction as held |
| **Blocked** | Halted on a missing decision, input, or external fix | Name the blocker, owner, and unblocking step |

- **Cooperative pauses preserve unresolved prompts:** When a session yields or
  pauses at an unresolved interactive prompt or pending decision, preserve that
  decision state intact. Never send input, auto-confirm, dismiss, or overwrite
  the prompt to force progress.
- **Skip stale transitions:** Before applying a queued nudge, status update, or
  follow-up, re-read the target session's current state and revision. If it has
  moved past or superseded the condition, skip the stale transition instead of
  replaying outdated control actions.
- **Preserve gates and manual holds:** Keep required checks, review gates, and
  explicit manual holds intact. Passing one check never clears a separate
  approval boundary or operator hold.

## 3. Away-time execution and question consolidation

- **Continue independent work while away:** A blocked session or waiting
  operator decision does not freeze the rest of the charter. Continue advancing
  independent, already-authorized workstreams and prepare clean, non-mutating
  verification or drafts.
- **Queue and consolidate outstanding questions:** Avoid fragmented,
  per-session interruptions while the operator is away. Queue unresolved
  decisions across sessions, deduplicate overlapping questions, pair each with
  concise options and impact, and present one consolidated set once the
  operator is available or the batch reaches a terminal checkpoint.

## 4. Handoffs and blockers

- **Owner/ack handoffs:** State the receiving owner, scope, exact revision or
  checkpoint, verification evidence, and any open holds or risks. The outgoing
  owner keeps responsibility until the receiving owner sends an explicit
  acknowledgement.
- **Active vs. stale blockers:** Distinguish **active blockers** (verified as
  currently preventing progress, with an assigned owner and next safe action)
  from **stale blockers** (already resolved, overtaken by newer state, or tied
  to out-of-scope work). Re-verify before escalating or repeating a blocker.

## 5. Reporting, release verification, and capacity

- **Local-time merged counts vs. in-flight work:** Compute merged counts using
  the operator's declared local-time window, and report **merged** counts
  separately from **drafts**, **in-review** items, and **CI-running** or
  queued changes. Never count unlanded work as merged output.
- **Release verification:** Verify a release using direct links to the actual
  release or build **run** and the **exact-candidate changelog** (or exact tag
  and diff for the released candidate)—never substitute a workflow definition
  SHA or trigger commit as proof of what was built or shipped.
- **Privacy-safe capacity:** Track and report capacity using sanitized,
  privacy-safe bounds (coarse utilization, concurrency limits, or reset
  windows) without recording or exposing private identifiers, credentials,
  provider/billing facts, or raw session transcripts.

## 6. Screenshot- and outcome-driven verification loop

Drive coordination, UI, and workflow improvements from observed outcomes and
visual/screenshot evidence rather than assumptions:

1. **Observe:** Capture the actual state, output, or rendered screenshot.
2. **Diagnose:** Name the specific mismatch between observed and intended
   behavior.
3. **Change:** Make one minimal, scoped adjustment.
4. **Verify:** Re-capture the outcome or screenshot after the change and confirm
   the expected behavior before closing the improvement.
