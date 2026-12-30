---
name: update-check
description: Report new OMP, Codex and ovnfs updates and any new idle-checkout advisory once. Run at the start of substantial work in a session that talks to the operator, at most once per session.
---

# Update check

```console
$ bash ~/.agents/skills/update-check/check.sh
```

It compares the dotfiles `main` pins for OMP, Codex, and ovnfs with the latest published releases. It also checks that this machine runs the pinned OMP and Codex, and reports an open dotfiles pin-refresh PR. It changes no pin, package or machine and takes a few seconds.

The same command reads an optional local observation of checkouts with no writes for at least 24 hours. It never calls ovnfs. A missing, untrusted, invalid or more than seven-hour-old observation contributes nothing. The count can change without another notice: only an observed zero followed by another nonzero count starts a new episode.

Each candidate is claimed and printed at most once per machine, across sessions. The command records what it prints in a private ledger under `${XDG_STATE_HOME:-~/.local/state}/atyrode/update-check/`, claiming each set of candidates and each candidate with one atomic create, so a session that starts later or at the same moment prints nothing for it. The claim is made before the lines are printed, so it proves neither that the notice reached the operator nor that any question was answered: if the session that claimed them ends first, nobody repeats them until the candidate changes. The ledger never records an answer. Updates come back only for a newer release, a different pin, a different version on this machine, another pending PR, or a changed merge state of the pending PR.

Run it only in the session that talks to the operator, never in a worker another agent delegated: the delegating agent owns that conversation.

- `updates: nothing to do` or `updates: nothing new …`: continue without mentioning it.
- A failure (offline, `gh` unauthenticated, an API error, an unusable ledger): continue without troubleshooting it or checking separately for idle checkouts. Nothing was recorded, so a later session can report the candidates.
- `checkouts: …`: information only. Relay the count and the manual review command `ovnfs ls --idle 24h` once, alongside any updates. Do not list names or paths, request a decision or treat this as a blocker. If this is the only line, do not ask a question or offer an update. Inactivity is not permission to remove anything. Never run `ovnfs prune`.
- Update lines: ask once with the available question tool, quoting those lines. Offer the actions one decision per kind (see below), never as a package, so approving a bump does not approve an activation. Do not run the command again to retry.
  - The operator is away: write the printed update lines into the session's own notes or tracker, because the command will not print them again on this machine. Put the question with the question tool once the operator is available, and continue other work meanwhile.
  - This harness has no question tool: end the reply with the question alone on a clearly marked last line.
- `check.sh --all` lists every current candidate without reading or writing the ledger. Use it to answer the operator who asks what is pending, never to decide whether to ask.

Approval is the operator's answer to that question in the current conversation, for the lines it quoted. Silence, an unanswered or declined question, a ledger entry, an open PR or an earlier session's answer is not approval. Do not bump, merge or activate anything before it, and do not ask again for the same candidates.

Each kind of update line lands differently once the operator approves:

| Line | Route |
| --- | --- |
| `omp`, `codex`, `ovnfs` | Update only the approved names: in an isolated checkout of atyrode/dotfiles `main`, run `ci/update-pins.sh <approved names>`. The updater resolves the latest release again, so compare each `name old -> new` line it prints with the approved line before committing or pushing anything: if a version differs, discard that change and ask the operator again with the versions it produced. Then land the PR through its required checks. Never dispatch the `update-pins` workflow for a partial approval: it refreshes every pin (and merges the result), including candidates the operator declined or was never asked about. |
| `… on this machine …` | The machine is not running the generation dotfiles `main` pins. Activation is a separately authorized `atyrode apply`, never part of a bump, and needs its own approval even after a bump is approved. |
| `pending …` | A bump is already proposed. Report its merge state instead of opening another. |
