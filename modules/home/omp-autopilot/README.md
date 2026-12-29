# autopilot

An OMP plugin that notices waiting agents and acts on the operator's autonomy
dial. Design and reasons: [#1248](https://github.com/atyrode/dotfiles/issues/1248).

## Use

| Command | Effect, for every chat on the machine | For this chat only |
| --- | --- | --- |
| `/away` | Agents go on alone and ask only if stuck or for something urgent. | `/away chat` |
| `/here` | Agents ask as soon as something needs an answer. | `/here chat` |
| `/quick` | Fast: short rounds, work shown early. | `/quick chat` |

`all` behind a word (`/away all`) means the same as the word alone.

| Command | Effect |
| --- | --- |
| `/waiting` | Lists the agents that wait, for how long and on what. |
| `/threads` | Checks that no request was lost since the last check; `/threads all` from the start of the chat; `/threads since 2026-12-23T06:14Z` from then. |

Only these commands, the footer button and the Tern button change the dial. A
message, a form answer or a picture sent while away leaves it at away, and the
agent is told so. What agents do in each state is personal policy
([Questions to the operator](../agents/AGENTS.md)).

## The line in the footer

In Tern, a line under the input box holds a button with this chat's state and
how the agents are doing, for example `Away · 9 working · 17 waiting`. The button
opens a menu: the three states for this chat, and for every chat of the machine.
It works with a pointer and, in Tern's phone layout, with a finger.

- `· only this chat` after the state means that it differs from the machine's.
- `working` and `waiting` come from OMP's own list of agents and the tools they
  run, so agents started before the plugin count too. An agent waits when it
  runs `wait`, has paused for its background work, or has a form open.
  `unknown` counts agents that run elsewhere. Finished and parked agents are not
  counted.
- `1 question for you` counts the open forms and approvals. While away, an open
  form waits for him, and the line says that the others are `still working`.

In other terminals the same words are the status text, without a button.

## One state for the machine, one for a chat

The machine has one state, the file
`${XDG_STATE_HOME:-~/.local/state}/myparcelle/orchestration/presence.json`. The
Tern widget and myParcelle's release timer read it. A new chat starts with it.
A choice for one chat (`chat` behind the word, or **This chat** in the menu) is
kept in that chat's session, so a resumed chat still has it, and the release
timer never sees it.

The latest choice wins for the chats it covers: a chat's own choice holds only
while the file is the one it was made against. Any change for every chat, also
to the state the file already had, writes the file again and ends every chat's
own choice.

Each machine keeps its own file, and is available until the dial is first set
there. To share one state between machines, a change
would have to be written on each of them, with its time, and a machine that was
off would have to take the newest one when it returns: a small service that
every machine can reach, or a file passed over the tunnel Tern already uses.

## The regular check

When an agent has waited too long, the main agent gets one message with the
facts and the question of what can start now. An agent with no job and no open
question is named as waiting for nothing: nothing would end its wait, as after
a `wait` begun in the same step as its command. Two agents that wait for each
other need no check: OMP ends such a wait itself and says so.

| | Away | Available | Fast |
| --- | --- | --- | --- |
| At most one message every | 15 min | 15 min | 5 min |
| A wait is named after | 10 min | 10 min | 5 min |
| Idle main session | starts a turn | silent | silent |

Each wait is named once, and there are at most 30 messages a day. After an
interrupt the check stays silent until the operator writes a message; OMP's own
ways to resume do not count. In Away a message starts a model turn over the
whole conversation, which has a cost.

## The check that no request was lost

The main agent gets a list of what the operator wrote or answered since the last
check, each with what it then really wrote to him, and lines from agents'
reports that may leave a point for him. It names where each is tracked, its
state and who holds it, and tells him only what was lost and what waits for him.

- It comes when a chat changes to away, after a compaction, and on `/threads`.
  The first two come at most once an hour; one that has to wait comes later.
- After `/away` or the footer button it starts at once in the chat where he chose
  it. In other chats, and after a compaction, it joins the next turn.
- The first check of a chat is a single list with the newest items of the last
  two days. It says how many older ones it leaves out (at least that many, as it
  does not read old results of `wait`); `/threads all` has them.
- His words are given whole. What does not fit comes in a next list, and the
  list says what is missing. A check counts as done when the agent ends it with
  "Checked 12 items"; one that was interrupted or not finished comes again.
- The list stays in the chat, hidden. Trackers get the technical fact only.
- The points in agents' reports are found by wording, so some can be missed.
  Requests made in another chat are not included.

## The account of a chat

Tern shows the quota of the account that the chat on screen uses, which OMP does
not publish. For that the plugin keeps one file per pane,
`${XDG_STATE_HOME:-~/.local/state}/omp-quota/panes/<TERN_PANE>.json`, holding
`{"provider":"…","credentialId":…,"pid":…}` and nothing else: the stored account
that signed the latest answer, with the number that `omp usage --json` gives it,
and the chat's process. There is no file before the first answer of a
conversation or after the chat closes. A chat that is killed or crashes leaves
it, so a reader ignores a file whose process is gone. Helpers, `omp -p` and
requests beside the chat, such as titles or the advisor, do not count. Nor does
what a collab guest sees: only answers to turns that this chat prepared count,
so after a resume the note comes with the first answer to a prompt, not with
`/retry`.

## Agents that start agents

`task.maxRecursionDepth: 2` lets subagents start agents. The plugin allows it
only to a [`lead`](agents/lead.md), with four helpers at once. Other subagents
are not offered the `task` tool, and are refused when they start one from `eval`.
Never apply that setting without the plugin.

## Commands run behind the chat

Within three seconds, every command that OMP or its agents started gets a lower
processor priority (`nice` 10), with everything it starts. Linux only. Measured
on two cores with seven busy commands and a busy OMP: a key press took 90 to
96 ms to show at equal priority, 8 to 13 ms with this, and 13 to 15 ms without
the commands. Processes that OMP keeps running, such as language servers, stay
lowered. Disk priority does not change: `nice` has no effect there without an
I/O scheduler that reads it.

## Parts

| File | Task |
| --- | --- |
| `src/autopilot.ts` | Entry point: the line, `/waiting` and the regular check |
| `src/decide.ts` | The check itself, a pure function |
| `src/agents.ts` | What each agent waits on, reported by its own session, also from worker threads |
| `src/roster.ts` | Who works and who waits, from OMP's own list of agents |
| `src/dial.ts` | The dial: the machine's file, a chat's own choice, commands and notices |
| `src/footer.ts` | The button and the line under the input box in Tern |
| `src/line.ts` | What they say and offer, pure functions |
| `src/still-away.ts` | Tells the agent that a message does not end away |
| `src/delivery.ts` | How a message reaches the main agent |
| `src/threads.ts` | The check that no request was lost: when it comes and when it is done |
| `src/collect.ts` | What that check lists, pure functions |
| `src/priority.ts` | Lower priority for commands |
| `src/spawns.ts` | Limits on agents that start agents |
| `src/account.ts` | Which account the chat on screen uses, noted for Tern |

One process with several main sessions, as in `omp acp`, is not supported: they
would see each other's agents.

## Install and remove

Home Manager links this directory to `~/.local/share/atyrode/omp-plugins/autopilot`, and
the `extensions` entry in the
[declared settings](../../../pkgs/omp-configured/config/plain-seed.yml) loads
it. Remove that entry, and `maxRecursionDepth` with it, to remove the plugin. To
switch it off on one machine, also in open sessions:

```sh
omp config reset task.maxRecursionDepth && omp config reset extensions
```

Open sessions load the plugin when the setting changes. They keep the version
they loaded until they are closed and resumed.

## Test

```sh
bun test modules/home/omp-autopilot                     # the pure functions
nix build .#checks.x86_64-linux.omp-autopilot           # in a real OMP
```
