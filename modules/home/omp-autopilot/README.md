# autopilot

An OMP plugin that notices waiting agents and acts on the operator's autonomy
dial. Design and reasons: [#1248](https://github.com/atyrode/dotfiles/issues/1248).

## Use

| Command | Effect |
| --- | --- |
| `/away` | Agents go on alone and ask only if stuck or for something urgent. |
| `/here` | Agents ask as soon as something needs an answer. |
| `/quick` | Fast: short rounds, work shown early. |
| `/waiting` | Lists the agents that wait, for how long and on what. |

The status line shows the dial and how many agents run in this chat, for example
`away · 18 agents`. `/waiting` says what they do. Agents started before the
plugin was loaded are counted, but do not report what they do; `/waiting` names
them. What agents do in each state is personal
policy ([Questions to the operator](../agents/AGENTS.md)).

## The regular check

When an agent has waited too long, the main agent gets one message with the
facts and the question of what can start now. Two agents that wait for each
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

## Agents that start agents

`task.maxRecursionDepth: 2` lets subagents start agents. The plugin allows it
only to a [`lead`](agents/lead.md), with four helpers at once. Never apply that
setting without the plugin.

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
| `src/autopilot.ts` | Entry point: status, `/waiting` and the regular check |
| `src/decide.ts` | The check itself, a pure function |
| `src/agents.ts` | Who works and who waits, also on worker threads |
| `src/dial.ts` | The dial: its file, commands and notices |
| `src/delivery.ts` | How a message reaches the main agent |
| `src/priority.ts` | Lower priority for commands |
| `src/spawns.ts` | Limits on agents that start agents |

The dial is one file per machine,
`${XDG_STATE_HOME:-~/.local/state}/myparcelle/orchestration/presence.json`. The
Tern widget and myParcelle's release timer read it too.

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
bun test modules/home/omp-autopilot                     # the decision
nix build .#checks.x86_64-linux.omp-autopilot           # in a real OMP
```
