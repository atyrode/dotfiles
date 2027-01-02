# Agent tools

OMP, agents, rules and generic skills are part of the Home Manager profile.
`atyrode apply` activates them.

## Ownership

Dotfiles owns deployment and the operator's authored configuration:

- the pinned OMP package and generated Zsh completion;
- the declared plain-OMP settings reconciled by `atyrode apply`;
- the OMP passthrough, upstream bundled agents, and shared generic skills;
- personal policy from `modules/home/agents/AGENTS.md`, rendered by
  `atyrode context render` into `$XDG_CONFIG_HOME/agents/AGENTS.md` (default
  `~/.config/agents/AGENTS.md`) with minimal generation provenance, not a
  machine inventory; Home Manager links the default OMP user path and optional
  Claude/Codex/Antigravity adapters to it (see [Instruction architecture](#instruction-architecture));
- Claude Code's declared permission rules in `~/.claude/settings.json` (merged
  by key during activation via `pkgs/apply-settings/apply_settings.py`,
  preserving user- and CLI-owned keys);
- the pinned Antigravity CLI (`agy`) package and its declared baseline in
  `~/.gemini/antigravity-cli/settings.json` (merged by key during activation,
  preserving CLI-owned keys such as `trustedWorkspaces`, `model`, and `gcp`);
  and
- mise itself, with no globally declared mise tools.

OMP owns execution: role resolution, retries, live credential selection,
compaction, terminal protocols, and mutable runtime data such as authentication,
sessions, caches, onboarding state and machine-local UI state. Dotfiles supplies
defaults and personal instructions, not a replacement runtime. Secrets never
belong in this repository or the Nix store.


Home Manager does not rewrite or back up an existing unmanaged file that
collides with a managed link. If `checkLinkTargets` names a collision, preserve
wanted content outside the managed namespace, move or remove the collision,
and rerun `atyrode apply`. The [one-time Codex config seed](codex-state.md#the-seed)
is separate from link installation.

Agents remain built into OMP, preserving their native source identity and
inheritance. Plain `omp` loads extensions and configuration through native OMP
discovery; the wrapper does not inject a platform package.

Reusable package derivations live in `pkgs/`, Home Manager deployment lives in
`modules/home/agent-tools/contract.nix`, and the package overlay is assembled by
`lib/packages.nix`. On Linux, the OMP package patches only the ELF interpreter
(`PT_INTERP`), preserving the appended Bun payload and the binary's self-reexec
path for subprocess workers; it does not run the binary through a loader command.

## Isolated checkouts

[ovnfs](https://github.com/stencil-hq/ovnfs) gives agents copy-on-write
checkouts with private Git state. When OMP finds `ovnfs` on `PATH`, it
directs agents to use ovnfs instead of Git worktrees and gives isolated
subagents their own checkouts.

Dotfiles pins ovnfs and deploys a reviewed adaptation of its upstream skill
on dev-01, wsl, and macbook. Home Manager sets `git_hooks: true` in
`~/.o2/ovnfs.yml` so Git commands run inside checkouts use the repository's hooks.
Checkouts appear under `~/checkouts` using FUSE on NixOS and NFS on macOS.
Tern owns the ovnfs installation on native Windows; dotfiles manages only
the Linux side of WSL. Update the Nix pin, not the managed binary with
`ovnfs update`.

On dev-01 and WSL, the system `ovnfs.service` runs as the primary user with
fresh group membership. Existing shells and Tern panes can use its socket
without a new login or a service restart. It uses the default state directory
(`~/.local/state/ovnfs`) and mount (`~/checkouts`); leave those defaults in
agent shells.

Use `ovnfs status` to check availability without starting a daemon and
`systemctl status ovnfs.service` to diagnose the system unit. Use the unit,
not `ovnfs start` or `ovnfs restart`, to manage it on these hosts. ovnfs
v0.13.1 has no setting to disable client autostart, so the package patches in `OVNFS_NO_AUTOSTART=1` and the `ovnfs` that Home
Manager installs is a wrapper (`pkgs/ovnfs-guard`) that, where the unit file
exists, waits up to three minutes for a unit that is still loading its state
(about half a minute for 200 checkouts) and otherwise exits 69 naming the
unit's state, instead of starting a private daemon (it also sets `OVNFS_NO_AUTOSTART=1`, so a daemon that exits after its probe is not replaced by a private one); it refuses `serve`
and `restart`. `ovnfs start` succeeds only when the daemon that answers is the
unit's own (its PID is the unit's `MainPID`): the wrapper prints that daemon's
status, which is what the client's `start` prints for a daemon already up, and
never runs the client's `start`, which spawns a daemon whatever
`OVNFS_NO_AUTOSTART` says. OMP needs this: it runs `ovnfs --json start` before
every isolated subagent, to find the admin socket it then opens and removes
checkouts on. With the unit down, `start` is refused like `serve`. An explicit `OVNFS_STATE`/`OVNFS_MOUNT` (or `--state`,
`--mount`) is a deliberate private daemon and passes through. Only a binary
called by store path, or a shell that has not yet picked up the wrapper, can
still start one; let any hand-started daemon on the default paths exit before
first activation.

The same wrapper keeps ovnfs from changing the operator's shared
`/home/alex/myParcelle` checkout on dev-01 and WSL (the path exists only
there). With a private daemon (`--state`, `--mount`) too, it exits 77 for:

- `ovnfs apply` and `ovnfs land` of a checkout opened on that folder, below it
  or above it, and their raw forms `ovnfs ctl apply|land`, whatever the flags;
- `ovnfs config set|unset` of a key that is not a daemon setting (`rules`,
  `cache.*`, `env.*`, or any key under `--local`) and `ovnfs config edit`,
  without `--global`, run inside the folder: they edit its `.o2/ovnfs.yml`.
  Daemon settings such as `git_hooks` go to `~/.o2/ovnfs.yml` and pass.

It asks the daemon which folder a checkout was opened on, and refuses when it
cannot tell. On every host, `apply`, `land`, `ctl` and `config` with a flag it
does not know are refused before any lookup, including the `--flag=true`
spelling of known boolean flags (use `--flag`). Publish by pushing a branch
from the checkout; the folder takes its commits from `origin/main`, on `dev-01`
[by itself](#session-rules-synchronization-rules-sync). `pull`,
`diff`, `snap` and the other commands pass.

It is a guard against accidents in the shell client, not a security boundary.
Some ovnfs paths still write the folder's Git metadata: `new`, `rm` and `prune`
register and unregister the checkout's Git remote (`.git/ovnfs-remotes`, an
include in `.git/config`, tracking refs), and a hook installer run inside a
checkout (`pre-commit install`, with `git_hooks: true`) writes the folder's
`.git/hooks`. The store binary, a raw call to the daemon's admin socket and any
other process of the same user can write the folder too, and OMP applies an
isolated subagent's patch with Git to the folder its session runs in.

The unit restarts always, not only on failure: earlyoom's SIGTERM makes the
daemon unmount and exit 0, which `Restart=on-failure` treated as success
(9 Dec 2026, dev-01: no agent had checkouts until someone noticed). Ten
starts in ten minutes stop the loop. earlyoom never chooses `ovnfs`
(`modules/shared/earlyoom-policy.nix`), and the unit has `OOMScoreAdjust=-500`.
The dev-01 watcher (`scripts/watcher.ts` in myParcelle) alerts when the unit is
not active or the mount is gone.

Reuse a task's existing isolated checkout. For a single disposable command,
prefer `ovnfs run -- COMMAND`: the output and exit status survive, but the
checkout does not, even on failure. Never leave unpublished work there.
Use `atyrode ovnfs checkout` (see [atyrode](atyrode.md#sessions-and-ovnfs-checkout-cleanup))
when edits, a branch or evidence of a repository must survive commands,
interruptions or review, and `ovnfs new` for anything else. Record the owner and name. Each open checkout costs
daemon memory; only the opening session removes it, after it has finished,
verified publication and cleanliness, and checked that no one still needs it.
Follow the repository's handoff and removal checks.

`ovnfs ls --idle 24h` identifies candidates for review, not abandoned work.
An idle checkout can have readers; even an empty source diff does not prove
commits are published. Agents must not bulk-prune or remove another session's
checkout. Keep uncertain work for owner review. Unlike ordinary `ovnfs rm`,
`prune` does not protect commits missing from the source repository.

If the unit reports that the socket is already listening:

1. Pause agent checkout commands so clients cannot start another daemon.
   As the primary user on the default state path, compare the PID in
   `ovnfs status` with `systemctl show -p MainPID --value ovnfs.service`.
   A different PID (or a unit PID of `0`) means the socket's daemon is
   unmanaged by this unit.
2. Stop the system unit to pause its retries. Save pending work and leave
   the unmanaged daemon's checkouts in all shells and tools. Recheck
   `ovnfs status`; let the unmanaged daemon idle-exit, or run `ovnfs stop`
   once as the primary user after it is drained. If it reports a busy
   mount, find and close the remaining users of the mount before trying
   again: a second stop can forcibly detach it.
3. Once `ovnfs status` reports it is not running, start `ovnfs.service`
   with `sudo systemctl start ovnfs.service`. Confirm the PIDs now match
   before resuming checkout commands.

A switch keeps the running daemon when its package or unit changes
(`restartIfChanged = false`), so the change takes effect at the unit's next
start. Before restarting the unit, or rolling back to a generation without
that setting, leave active checkouts. The unit signals only its own daemon. If the first
SIGTERM cannot unmount because the mount is busy, a second SIGTERM lets
ovnfs force the unmount and finish flushing. systemd kills a daemon that
still does not exit by the deadline; the next start detaches a stale mount.

## Instruction architecture

Keep three readers separate:

| Reader | Authored owner | Delivery |
| --- | --- | --- |
| Personal defaults and bounded personal authority | [`modules/home/agents/AGENTS.md`](../modules/home/agents/AGENTS.md) | Packaged into `atyrode`; activation and `atyrode apply` render the personal document and provenance for automatic harness loading |
| Repository contributors | Root `AGENTS.md`: local purpose, commands, boundaries, task routes and delivery | Repository revision, with one generated common block |
| Reusable repository engineering | [`modules/home/agents/engineering.md`](../modules/home/agents/engineering.md) | Renderer inserts exact bytes into repository roots and the neutral template, not personal context |

The template source is
[`modules/home/agents/templates/repo-AGENTS.md`](../modules/home/agents/templates/repo-AGENTS.md),
deployed by the agents module at
`$XDG_CONFIG_HOME/agents/templates/repo-AGENTS.md`. Fill applicable local
prompts and delete irrelevant ones. It requires neither Codex nor OMP and
does not enroll the recipient in automation or grant authority.

For a default OMP session, the normal sequence is automatic: `atyrode apply`
activates the managed environment, the activation hook renders personal policy,
Home Manager supplies the OMP user-file link, and OMP loads that file plus the
applicable repository instructions when a session starts. An agent does not
prepare its instructions by running `context render`, and the operator does not
need to paste them. Apply also performs a final render using the activated
generation's CLI. Rendering and loading are separate operations. OMP keeps the
personal policy it loaded at startup; Codex can reload the global file in an
existing session.

Personal guidance contains durable preferences and safety/authority boundaries,
not a fleet handbook or a second copy of repository engineering. Machine state
is evidence, not permission. `atyrode context render` performs no host,
authentication or network inventory probes. When machine facts matter, an agent
can run `atyrode context show` or `atyrode context show --json` directly, without
asking the operator to fetch them. Neither command needs a previous render or
reads an inventory from the generated file: each gathers current diagnostics,
including bounded GitHub authentication status (10 seconds) and up to two
Clever status probes (15 seconds each).
They can contact services and expose account/secret-path metadata, never secret
values; do not copy their output wholesale into public artifacts or instructions.
An undeclared checkout remains unknown/null rather than inferred from a
conventional directory. [Agent context](atyrode.md#agent-context) owns the
command contract; the provisioning probe compares policy/revision, not age alone.
OMP's own workstation/environment block is separate and unchanged; moving the
fleet/authentication inventory out of this file does not remove OMP's
basic platform information.

The [operator's question rule](../modules/home/agents/AGENTS.md#questions-to-the-operator)
routes operator questions, decisions and action requests through the harness's
question tool (OMP: `ask`). If no question tool exists, put the question alone
on a clearly marked last line.

The personal policy also declares the operator's IANA timezone once, as its
`Operator timezone:` line; the `omp-context` check rejects a missing, repeated
or unknown zone. It changes how agents phrase times, not any clock: system
clocks, services, timers, CI runners, logs and the shells agents run commands
in stay UTC on the fleet's Linux machines, including WSL. Shells deliberately
get no `TZ` override, so command output and stored timestamps never mix zones;
agents convert when they talk to the operator.

Home Manager links `~/.omp/agent/AGENTS.md`, `~/.claude/CLAUDE.md`,
`~/.codex/AGENTS.md` and `~/.gemini/AGENTS.md` to the rendered file. These are
cross-tool adapters, not separate independently injected OMP copies. The OMP
link covers its default agent directory; named profiles or custom
`PI_CODING_AGENT_DIR` roots are not covered merely because the default link
exists. Codex configuration/authentication seeding remains separate and
optional; see [Codex state](codex-state.md).

OMP subagents receive no `AGENTS.md`, neither the personal one nor a
repository's. Home Manager therefore also links
[`modules/home/agents/RULES.md`](../modules/home/agents/RULES.md) to
`~/.omp/agent/RULES.md`, which OMP adds to every session's system prompt,
subagents included. Keep it to the few rules a helper must never miss, because
every request carries it.

Durable Claude permission rules belong in the Nix-managed user settings
[`modules/home/claude/default.nix`](../modules/home/claude/default.nix), merged
by key into `~/.claude/settings.json` during activation via
`pkgs/apply-settings/apply_settings.py` (with a reference copy at
`~/.local/share/atyrode/claude-settings.json`).
Project-local exceptions belong in that project's appropriate local settings,
not in a generated global file or committed as machine-specific policy.

### Guidance and loader limits

[OpenAI's AGENTS.md guide](https://learn.chatgpt.com/docs/agent-configuration/agents-md)
describes Codex's startup chain, one file per directory, override/fallback
selection and configurable combined-size limit.
[Anthropic's memory guidance](https://code.claude.com/docs/en/memory#write-effective-instructions)
recommends concise, concrete persistent instructions and moving multi-step or
conditional guidance to skills/rules; its imports still consume startup context.
These are useful authoring guidance, not descriptions of OMP. Selecting an
OpenAI or Anthropic model does not select that vendor's instruction loader.

The loading checks exercise the repository's current OMP package pin. The
discovery reference below documents version 18.1.14, commit
[`daf07999c2fee9b22edc7bf8fea1fb6272e0df5e`](https://github.com/can1357/oh-my-pi/commit/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e).
These source links are historical; the maintained checks below exercise the
current pin. Recheck upstream source when changing discovery behavior:

- Native user `AGENTS.md` follows the active profile or explicit agent directory.
  Starting in OMP 19.3, other tools' user configurations are no longer loaded.
  OMP offers a one-time migration for previously inherited settings. The Claude,
  Codex and Antigravity user adapters still serve those tools directly.
- Context deduplication can omit a farther file whose entire normalized paragraph
  sequence occurs contiguously in a closer file. It does not remove arbitrary
  overlapping spans or paraphrases from retained documents. Keep personal and
  shared repository policy separate rather than relying on deduplication.
- Standalone project `AGENTS.md`/`CLAUDE.md` discovery walks ancestors, retaining
  multiple depths root-first. Native discovery selects the nearest non-empty
  `.omp` directory and only its non-empty `AGENTS.md`; a missing file there
  does not resume the search farther up. Same-depth provider priority can
  shadow a standalone file. Project `.claude/CLAUDE.md` remains cwd-only;
  OMP does not load project `.codex/AGENTS.md`.
- Loaded context bodies are fully injected, not lazy. Deeper files beneath cwd
  are discovery pointers requiring an explicit read. `@path` expands inline,
  relative to its importer, up to five recursive levels; it is not a deferred
  link. Use ordinary Markdown task links and explicit read conditions.
- Described rulebook rules without `alwaysApply` or accepted TTSR conditions
  expose discovery metadata and `rule://` content. Their globs are advisory,
  not automatic body loading. `RULES.md` and `alwaysApply` rules inject bodies;
  TTSR is conditional intervention, not general-purpose background loading.
- `SYSTEM.md` changes the bundled prompt template, retaining generated context
  while replacing default role/tool/workflow guidance; it is not a lightweight
  routing mechanism. The pinned native loader searches the nearest non-empty
  ancestor `.omp` for it, despite documentation describing cwd-only discovery.
  `APPEND_SYSTEM.md` adds startup content, not laziness.

Owning pinned sources:
[native discovery](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/discovery/builtin.ts),
[user-path resolution](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/discovery/helpers.ts),
[Claude adapter](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/discovery/claude.ts),
[Codex adapter](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/discovery/codex.ts),
[context capability](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/capability/context-file.ts),
[capability resolution](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/capability/index.ts),
[imports](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/discovery/at-imports.ts),
[prompt composition](https://github.com/can1357/oh-my-pi/blob/daf07999c2fee9b22edc7bf8fea1fb6272e0df5e/packages/coding-agent/src/system-prompt.ts).
No normal-context byte/token cap is established by these OMP sources; do not
apply Codex's cap to OMP. Verify the selected profile and native configuration
when diagnosing a particular session.

### Maintained loading checks

`nix build --no-link .#checks.x86_64-linux.omp-context` exercises the packaged
`atyrode context render`, the evaluated Home Manager render hook and its actual
adapter sources, relocated into disposable homes. It checks first activation
and replacement of stale policy, source content/provenance and permissions, then
inspects real OMP prompts through the deployed links. The same check runs on
the native CI platforms, including portable Linux configuration.

[`ci/check-agent-context.py`](../ci/check-agent-context.py) drives real OMP's
ready/negotiation/`get_state` protocol without a model turn. It checks complete
rendered documents, accounting for OMP's trailing-whitespace, table-padding and
blank-line formatting without discarding directive text or meaningful indentation.
Negative cases reject changed directives and code indentation. The check covers
complete documents and ordering; root versus nested cwd; default, named and
explicitly selected agent directories; foreign user exclusion and project Claude
loading; portable and outside-repository contexts; and loaded snapshots versus a
changed file in a new process.

The existing `agent-policy` action also runs this acceptance against the
repository's **current candidate** `AGENTS.md`. Runtime, common source and
personal source come from one action
snapshot; there is no second OMP pin or frozen copy of another repository's
instructions. Consumer fixtures use the authored personal document; the native
check separately proves its actual rendering and deployment.

Only instruction documents enter the fixture: caller credentials, local
configuration and project extensions are excluded. Therefore this proves the
maintained default loading contract, not every machine-local override, import
layout or model's compliance with the instructions. The command regressions in
`atyrode-apply` separately prove that text/JSON diagnostics work with absent,
stale or corrupt startup files without changing them.

### Session rules synchronization (rules-sync)

Home Manager installs `~/.omp/agent/extensions/rules-sync.js` for all
`agent-tools` homes (including `dev-01`, `wsl`, `macbook`, and portable
profiles). It runs only in `"main"` sessions and tracks SHA-256 fingerprints of
both the personal policy (`<agentDir>/AGENTS.md`) and the project policy
(`<repoRoot>/AGENTS.md`, or the verified upstream copy in `myParcelle` on
`dev-01`) in session history via `pi.appendEntry("rules-sync-state", ...)`.
It never inspects `AgentRegistry`, `getSystemPrompt()`, or internal prompt
source ranges.

- **Initial snapshot and delta delivery:** On a new session, local on-disk
  personal and project `AGENTS.md` files establish the baseline hashes. If
  either file changes mid-session (or if `myParcelle` upstream `AGENTS.md`
  already differs from a stale launch checkout), `before_agent_start` returns a
  persisted, hidden (`display: false`) `rules-sync-update` tail message once
  with the factual hash transition and full text, keeping the prompt prefix
  cache intact and emitting zero follow-up messages on subsequent turns.
  Bare `agent.continue()` continuations that skip `before_agent_start` receive
  the same update through `context` without double-delivery.
- **Legacy resume and compaction survival:** Existing sessions without a
  `rules-sync-state` entry migrate cleanly by delivering current rules once and
  recording their hashes. After compaction (`session_compact`, or a newer
  compaction entry on the branch), any rule whose hash still differs from the
  session's initial snapshot is reset for one-shot re-delivery on the next turn;
  unchanged rules remain silent.
- **Size ceiling and UI-only warnings:** Updates exceeding 48 KiB are skipped
  and reported via `ctx.ui.setStatus("rules-sync", ...)` instead of breaking a
  turn. Missing, invalid, overdue, failed, or mismatched `myParcelle` observer
  states—and branches whose committed `HEAD:AGENTS.md` is not an ancestor of
  observed upstream `revision`—never inject `"unknown"` notices into the model
  prompt; they surface strictly in the operator status bar and clear once
  healthy.

On `dev-01`, the operator's user timer `atyrode-myparcelle-fetch.timer` uses the
same 15-minute interval as the quota-guard sync. It checks the configured origin
and fetches canonical main into its own bare repository at
`${XDG_STATE_HOME:-$HOME/.local/state}/atyrode/myparcelle-freshness.git`.
The observer refuses storage inside a worktree or Git directory, including
through a symlink. Its private directory is not a boundary against another
process deliberately modifying it as the same user.

It then fast-forwards `~/myParcelle`, the folder agent sessions start in, to the
commit it observed, taking the objects from its own repository and advancing
`refs/remotes/origin/main` with it. It writes there only when the folder is on
`main`, `main` has no commit that `origin/main` lacks, no tracked file is
changed, and no lock, merge, rebase, cherry-pick, revert or bisect holds the
repository; git itself refuses a fast-forward that would overwrite an untracked
or ignored file, or a tracked one changed before its own check. A change made
during the move itself, to a file the move rewrites, can be lost. In every other
case it leaves `main` and every file as they are and says why in `held`; only a
fast-forward that git itself refuses has already advanced `origin/main`. It runs
no install, automatic maintenance or prune, so ignored files such as
`node_modules` stay as they were and may lag behind `bun.lock`.

`rules-sync.js` tells each main session that runs in the folder when it has not
followed for an hour, once per cause: a cause in `held`, dated by `heldSince`
until it changes, or a run that keeps failing (fetch, origin, service, overdue
timer), counted from the last run that observed the folder
(`freshness.json.ok`); where no past time is readable there, from when the
session first saw the failure. A held folder is put back by whoever changed it,
nobody else. Sessions elsewhere are not told, and nothing is sent outside OMP.

To stop the moves at once, stop `atyrode-myparcelle-fetch.timer`; to take the
behavior back, revert the change and apply, after which the timer only observes
and sessions started from then on have neither the notice nor the
[folder guard](#launch-folder-guard). With the timer stopped,
`git -C ~/myParcelle reset --keep <commit>` puts the folder on an earlier commit
(the receipt's `movedFrom` and the reflog name it) and refuses to overwrite a
local change.

Open ovnfs checkouts of the folder keep their tracked and untracked files
across such a move. Ignored files are not captured: a checkout reads the
folder's `.env*` live and loses a cache file the folder rewrites
([ovnfs classes](https://github.com/stencil-hq/ovnfs/blob/main/docs/configuration.md#classes)),
which is why the timer must never install or build there.

`systemctl --user status atyrode-myparcelle-fetch.service` shows the behind
count, whether committed `AGENTS.md` differs, the move or why there was none,
or why the check was unable to run. The current-boot receipt at
`$XDG_RUNTIME_DIR/atyrode-myparcelle/freshness.json` is invalidated as each
check begins. `rules-sync.js` also requires a completed, successful run from
the user service manager so a previous receipt left readable after a failed or
interrupted check is never treated as authoritative. Linked worktrees and ovnfs
checkouts from the observed repository share the observation (verifying the
source repository for ovnfs rather than the checkout's private Git directory);
independent clones and non-`dev-01` homes read `<repoRoot>/AGENTS.md` directly.

### Autopilot

[`modules/home/omp-autopilot/`](../modules/home/omp-autopilot/README.md) is an
OMP plugin. It adds the operator's autonomy dial (`/away`, `/here` and `/quick`,
which count for every chat of the machine, or with `chat` behind them for one,
and a button under the input box), says how many agents work and wait, names
agents that wait too long, checks that no request was lost, notes for Tern which
account the chat on screen uses, and provides the `lead` agent type. Its README
has the behaviour, limits, files and tests.
What agents do in each state is personal policy
([Questions to the operator](../modules/home/agents/AGENTS.md)).

- **Installation.** Home Manager links the package to
  `~/.local/share/atyrode/omp-plugins/autopilot`, and the declared `extensions`
  setting names that path. A package in `~/.omp/agent/extensions/` would load its
  extension, but not its `agents/` and `skills/`. Without the setting, for
  example after `--settings keep`, the plugin is not loaded.
- **Open sessions.** OMP loads a new extension file into sessions that are
  already open when the `extensions` or `disabledExtensions` setting changes. It
  never replaces a module a session has loaded: a new version of a loaded file
  needs the session closed and resumed.
- **The dial** of the machine is one file,
  `${XDG_STATE_HOME:-~/.local/state}/myparcelle/orchestration/presence.json`,
  holding `{"mode":"available"|"away","since":"<ISO time>"}`, plus
  `"pace":"fast"` while available and fast. It is replaced atomically.
  myParcelle's release timer on `dev-01` reads `mode` and ignores the pace. A
  machine where nobody set the dial yet has no file and is available. A damaged
  file is `unknown`: agents act as if he is available, and the next change for
  every chat repairs it. `chat` behind a command gives one chat a state of its
  own until that next change; the release timer does not see it
  ([how](../modules/home/omp-autopilot/README.md#one-state-for-the-machine-one-for-a-chat)).
- **In Tern,** the `away-switch/switch` widget
  ([source](../modules/home/tern/away-switch/host.luau)) shows the dial and
  sets it for every chat: click the widget, then **Set all** beside a
  choice. It is a plugin of
  `dev-01`'s session daemon, so every desktop window attached to `dev-01` can
  show it, on Windows and macOS too. Place it with **Edit widgets…** in the
  command palette, or accept the declared Tern settings on that machine. Tern's
  phone layout has no widget bar: the plugin's button in the chat works there. A
  change made with the widget starts no turn in an idle conversation.

## Instruction authoring and distribution

Edit local repository guidance outside the marked common envelope. For a shared
rule, edit `modules/home/agents/engineering.md` and regenerate in a deliberately
selected dotfiles worktree:

```sh
python3 ci/agent-policy.py render --source modules/home/agents/engineering.md --root . --layout dotfiles
python3 ci/agent-policy.py check --source modules/home/agents/engineering.md --root . --layout dotfiles
```

The `dotfiles` layout is exactly root `AGENTS.md` plus
`modules/home/agents/templates/repo-AGENTS.md`. Publish those outputs with the
source change; the static personal policy is not a renderer target.
The source is UTF-8/LF with exactly one final newline and no envelope sentinels.
The digest identifies exact payload bytes, not unrelated source commits.
Never hand-edit managed bytes or their Prettier guards. For a new document,
`block` emits the complete envelope to insert after its introduction; `render`
refuses missing/corrupt envelopes and preserves bytes outside them.

For a deliberately adopted, unenrolled repository, run from a reviewed dotfiles
worktree, substituting the recipient path:

```sh
python3 ci/agent-policy.py block --source modules/home/agents/engineering.md
python3 ci/agent-policy.py render --source modules/home/agents/engineering.md --root <repository> --layout repository
python3 ci/agent-policy.py check --source modules/home/agents/engineering.md --root <repository> --layout repository
```

The `repository` layout updates only root `AGENTS.md`.
[`ci/agent-policy.py`](../ci/agent-policy.py) owns the byte/path contract;
the [read-only workflow](../.github/workflows/agent-policy.yml), local composite
action and offline Nix `agent-policy` check enforce it. CI catches byte drift,
not every semantic contradiction. Review local and shared text together.

### Publication is not activation

A source PR publishes policy and generated repository outputs. Separately
authorized Home Manager activation
deploys the personal policy/template through the packaged CLI and agents
module; normal `atyrode apply` consumes a published revision without requiring
a checkout. Authoring operations require an explicit `--repo PATH`, never a
particular machine or directory name. Rendering does not activate a generation.
Neither a source merge nor a bot merge authorizes apply, fleet deployment,
secret migration, provider/archive mutation or any other live operation.
Publication alone does not affect a running session. After activation, loading
depends on the harness as described in [Instruction architecture](#instruction-architecture).

## Standalone Linux development image

`packages.<linux-system>.development-image` packages the existing portable
`development-*` Home Manager environment for Linux amd64 and arm64. It includes
the configured zsh, OMP and the rest of that profile, rather than
a separate container tool list. Build and exercise it locally with:

```sh
nix build .#development-image --print-build-logs
docker load --input result
image="$(nix eval --raw .#development-image.imageName):$(nix eval --raw .#development-image.imageTag)"
docker run --rm -it "$image"
nix shell --inputs-from . nixpkgs#tmux nixpkgs#python3 \
  --command python3 ci/verify-development-image.py "$image"
```

The smoke checks the genuine credential-free OMP terminal state, the runtime
contract and the offline build users. It neither creates credentials nor
launches model inference.

The default command is the real login zsh, running as `developer` (UID/GID
1000) in `/workspace`. Supplying another command retains home activation and
the same user. A project may be bind-mounted at `/workspace` when its
permissions allow UID 1000 access. Do not mount an operator home, credentials,
host Nix store or Docker socket as part of the default environment.

Every start runs Home Manager activation, including its generation management,
managed-file conflict checks, Codex seeding, migrations and context rendering.
After Home Manager succeeds, the image attempts to reconcile declared OMP
settings noninteractively before launching the supplied command. A settings
error is reported but does not prevent launching that command. Activation
does not prefetch [speech models](#speech-models). Ollama, resource-guard and
ssh-agent services are disabled; no systemd manager or model supervisor is
started.
Provider authentication is not bundled. Native tools remain
responsible for their sign-in flow and current model availability.

The image supplies the daemon boundary declared in
[`fleet/system-boundary.json`](../fleet/system-boundary.json): root owns the
store and Nix daemon, while the developer is an untrusted client. The daemon
does not inherit the developer's Nix configuration or cache paths, and builds
run under separate `nixbld` users. Builds use `sandbox = false` inside the OCI
boundary; this is not a sandbox for hostile builds. The Linux bootstrap's
existing `--no-daemon` installation is a different runtime contract and is
neither invoked nor changed by this image.

Home and mutable Nix state belong to the container writable layer. They
survive stop/start of that container, not deletion or recreation. Home Manager
refuses unmanaged files that conflict with its links. Startup also refuses a
home not owned by UID 1000 rather than recursively changing a possible host
mount. Application exit status is preserved; unexpected daemon loss ends the
session instead of leaving a shell with broken Nix access.

CI verifies real offline containers and terminal interaction on both native
architectures. Before driving a multibyte cursor edit, it waits for Zsh's line
editor to enable bracketed paste; echoed text alone does not prove the editor
is reading keys. Green main publishes those tested archives, without rebuilding,
to immutable revision tags under `ghcr.io/atyrode/development` and a
multi-platform index. The publication job's summary and
`development-image-reference` artifact give the immutable digest for consumers.
Retries reuse matching platform and index digests and refuse mismatches.
Publication requires anonymous pulls and standalone startup; initial GHCR
package visibility may need to be set to public in GitHub package Settings.
It does not activate fleet hosts or redeploy consumers.

## OMP commands

The operator command is `omp`. Use `omp --help` and `omp <command> --help`
for the pinned upstream command surface.
[Upstream documentation](https://github.com/can1357/oh-my-pi/tree/main/docs)
may describe behavior newer than the repository pin.

The launcher executes upstream OMP with the operator's writable configuration;
it injects no extension, defaults, or policy overlay. It supplies language
servers and puts the [`gh` and `git` shims](../pkgs/omp-configured/README.md#gh-for-agents)
on the PATH for OMP and its children, not the login shell. It blocks
`omp update` so it cannot shadow the Nix-pinned binary and forwards every other
argument unchanged.

`nix build --no-link .#checks.x86_64-linux.omp-wrapper` checks the plain
wrapper's argument forwarding without provider credentials.
`omp-stack` checks the packaged version, completion and language-server
dependencies, real RPC/ACP startup, and native project and skill discovery.

`nix build --no-link .#checks.x86_64-linux.omp-interactive` covers the actual
terminal composer: paste a PNG and observe an image attachment through raw OMP
and the wrapper, each with bare and `--no-session` launches. It uses disposable homes
with `startup.setupWizard: false`; otherwise first-run onboarding intercepts
input before the composer is available. This checks attachment handling, not
model image understanding, and does not activate a machine.

The declared settings use `task.isolation.enabled` and `isolation.backend`.
Enablement permits per-spawn requests; it does not isolate every task.
Dotfiles does not declare the retired `task.isolation.mode` or
`providers.memoryModel`; OMP migrates those keys itself.

The declared settings disable `startup.checkUpdate`: Nix owns
upgrades and repository pin-update automation still reports release drift.
This removes the interactive upstream release reminder (and its startup network
check), not the pinned-version check or the repository's latest-release warning.

OMP 18.18.7 splits `codexResets.autoRedeem` into `autoRedeem5h` and
`autoRedeemWeekly`. Dotfiles declares both as `"no"` to prevent automatic
credit spending. OMP owns upstream migration of legacy keys; reconciliation
writes the declared keys and does not remove the unowned `autoRedeem` key.

### Agent role identity and fallback

Dotfiles configures only OMP's shared roles. The declarations for their
models, effort and fallback chains are in
[`plain-seed.yml`](../pkgs/omp-configured/config/plain-seed.yml).

The bundled agents retain their upstream prompts, tools and routing:

| Bundled agent | Native model declaration | Native effort declaration |
| --- | --- | --- |
| `task` | `@task` | auto |
| `scout` | `@smol` | medium |
| `sonic` | `@smol` | medium |
| `reviewer` | `@slow` | inherited |
| `security-reviewer` | none; native inheritance | inherited |

OMP 18.22.1 removed `yield` from agents without an output schema; those
agents return their final message instead. Schema-bearing specialists retain
their structured `yield` contract.

There is no bundled `librarian`. Agent names are not additional model roles:
do not create `scout`, `sonic`, `reviewer`, `security-reviewer` or `librarian`
role rows, custom replacement agents, or per-agent model overrides to route
them. Dotfiles does not declare or own `task.agentModelOverrides`.
OMP 18.20.3 [removed `seance`, `/seance`, and the task tool's `sourceSession`
parameter](https://github.com/can1357/oh-my-pi/blob/v18.22.0/packages/coding-agent/CHANGELOG.md#18203---2026-11-16);
there is no replacement or replay shim.

An existing explicit writable override can still take precedence; source
publication and apply do not remove it. See [Declared plain-OMP settings](#declared-plain-omp-settings).

Role-keyed fallback chains follow native shared-role identity rather than an
agent-name alias policy. Usage-aware fallback keeps a 5% reserve as a preference
for when to switch models: the declared policy confirms switching, but
with no matching alternative or no interactive confirmer the outcome can
differ. It does not grant access to a new account or spend either reset-credit
window. A fallback entry is not evidence that a provider is currently served or
above reserve.

The personal policy's **OMP delegation** section builds on this identity. The
delegating agent picks the bundled agent by job and tools and lets it inherit
the native role model and effort; an exact per-call model or effort is a
justified exception. A per-call model needs `task.perCallModel` and a
configured grant from the operator's routing, not interactive approval: a listed
allowlist entry alone grants nothing. It never
replaces an operator override, and it opts the worker out of the role's retry
fallback, so it fails rather than moving to another model. The policy does not
rely on a machine's live reserve setting and never changes it: the reserve is a
switching preference, not a spending gate, and a paid route still needs the
operator's approval.

The same section makes supervised Antigravity (`agy`) a standing option for
eligible independent tasks, unless the operator opts out; the
[`antigravity-cli-subagent`](../modules/home/agents/skills/antigravity-cli-subagent/SKILL.md)
skill's trigger matches. Each `agy` job still runs under one named OMP worker
whose name states the inner model, and capacity is checked before a
substantial batch. Private data, sensitive systems, operations and the final
review stay on OMP workers, and OMP runway is conserved for supervision and
verification. With no eligible OMP supervisor the work stops and is reported,
without a shim. The route never changes logins or accounts, and a limit stops
the worker rather than rotating anything.

Historical OMP 18.1.14 role-identity failures cannot establish current
behavior. When changing routing or the OMP pin, use disposable
credential-free state and a deterministic local provider: spawn real bundled
task/scout/sonic/reviewer children, fail shared leads, and inspect child calls
and outputs for the intended role, effort and role-specific fallback. Check
security-reviewer native inheritance without adding aliases. No paid provider
call or host activation is required.
The settings reconciliation check covers writing declared settings without
removing undeclared keys; it does not clean up retired routing overrides.
`omp-native-routing` runs the offline experiment against the pinned bundle,
including strict native specialist output schemas.

`atyrode runtime run local-qwen` emits only native shared `modelRoles`, all
pointing to the selected local Qwen model, including advisor if later enabled.
Widget and vision declare that local selector at low and memory at medium,
each with its own empty fallback chain; global model fallback remains disabled.
Its isolated profile disables model fallback and advisor by default, retains
the local compaction reserve, and does not forward cloud broker credentials.
It never needs named-agent roles or per-agent overrides to select local work.

### Speech models

Speech uses OMP's native first-use model downloads. Dotfiles no longer
prefetches speech models at activation or manages a separate speech cache;
existing downloaded caches remain untouched. A first use on an uncached
machine can require a download. Publishing this change does not activate any
host or download/remove its models.

## Security boundaries

Plain `omp` uses mutable operator configuration, not an enforced policy or
an untrusted launch mode. See [Agent security](agent-security.md) for what
plain OMP can access and how to handle untrusted repositories.

Tool credentials stay owned by their tools. Fleet secrets travel through
sops-nix ([secrets.md](secrets.md)) since ADR 0008 superseded
[ADR-0005](adr/0005-no-declarative-secret-manager.md).

Trusted authentication uses the canonical OMP broker backed by the `default`
profile on the machine [`fleet/auth-broker.json`](../fleet/auth-broker.json)
names. [`modules/shared/omp-auth-broker.nix`](../modules/shared/omp-auth-broker.nix)
owns the loopback service and other machines' SSH forwarding target. On those
machines `omp-settings` also declares `auth.broker.url` in
`~/.omp/agent/config.yml`, so terminal OMP and Tern both use the broker; other
homes get no broker URL.
[Secrets](secrets.md#declaring-a-secret) owns bearer-token generation, placement,
audiences and rotation. Until the token is placed the service does not start;
`atyrode doctor provisioning` reports the owed generation.
`atyrode auth broker status` reports mode, host, service and placement without
printing the token. The broker and its clients retain their tool-owned state.

Add Anthropic/OpenAI OAuth accounts with the broker's supported flow:
`omp auth-broker login <provider> --via=alex@<broker host>`.
Add API-key providers without exposing the key in argv:

```sh
atyrode auth broker add-api-key deepseek
```

Both paths mutate the canonical broker, so authorized connected clients see
the new account on their next refresh; no credential file is copied between
machines.
Token rotation follows [the secret owner](secrets.md#declaring-a-secret), not
an independent agent-tool ceremony.

### Secret guard

The OMP bash tool keeps every expanded word, assignment and sourced file of a
command in the session file (`details.trace`), and tool output reaches the
model provider. Home Manager installs two files on every managed machine:

- `~/.omp/agent/extensions/secret-guard.js`
  ([source](../modules/home/agent-tools/secret-guard.js)) refuses, before it
  runs, a tool call that would put a secret in argv, the trace or the output:
  a secret-named variable expanded by the tool's shell or assigned a literal,
  `source`, `$(cat …)` or a reader on a secret file, `clever env` beyond
  names, `clever profile`/`curl`, `gh auth token`, `printenv` or a bare `env`,
  `systemctl cat`/full `show` of `myparcelle-dev`, a credential in `curl`
  arguments, or a credential literal. A command that only lists the environment
  (`env` with only `-0`, `-v` or `-u <name>`, `printenv` with options only, a
  bare `set`, `export`, `declare` or `typeset`) is refused on a later line, by a
  `bin` path and in code quoted for `sh -c`, `su -c`, `eval` or `ssh`. So is a
  read of `/proc/<pid>/environ` by `cat`, `strings`, a dump program, or a
  redirection into anything but `grep`, `rg` or `wc`, when it is not piped on,
  or only into `tr`, `sort`, `uniq`, `cat`, `head`, `tail`, `nl`, `tee`, `xargs`,
  `less`, `more`, `strings` or a dump program.
  The `read`, `grep` and `ast_grep` tools refuse `/proc/<pid>/environ` as a
  path. The refusal names the safe form: only a child process reads the secret,
  from its file or stdin. After a call it masks credential shapes in the result
  and drops a bash trace that still binds or carries one, so the session file
  keeps neither. OMP's extension tool wrapper applies a `tool_result` patch to
  the result it returns, before the result is saved or sent, and only when the
  patch carries `content`; the guard always includes it.

  Two things are left alone. After a secret's name or an authorization header,
  the result keeps a value that is only a reference (`$NAME`, `${NAME:-}`,
  `${{ … }}`, `process.env.NAME`, `env.NAME`), followed at most by punctuation
  and a content type; a word, a property, a call or a number is masked. The
  bare `printenv`/`env` rule does not read the quoted arguments of `grep`,
  `rg` and `git grep`, unless the command holds a here-document, `$'…'`, `$_`,
  a substitution inside double quotes, a redefinition, an option that runs a
  program or a `/proc/` path, or still names `env`, `printenv` or a bare
  `set`/`export`/`declare` outside those arguments.
- `~/.omp/agent/secrets.yml` ([source](../modules/home/agent-tools/secrets.yml))
  adds the shapes OMP's provider-side masking does not know (PostHog keys,
  Discord webhooks, connection-URL passwords, `NAME_SECRET=value` lines, the
  last two skipping references).

The guard reads command text, not what a started script does, and covers OMP
only. It lowers accidents; it does not replace the written rule.

### Launch folder guard

On `dev-01`, Home Manager installs
`~/.omp/agent/extensions/launch-folder-guard.js`
([source](../modules/home/agent-tools/launch-folder-guard.js)). It refuses a
`write`, `edit`, `ast_edit` or applying `lsp` call that names a path below
`~/myParcelle`, the folder agent sessions start in, and an `ast_edit` that starts
above it and so reaches into it; also from an `eval` cell's `tool.write` and from
a subagent. The refusal names the way instead: an own checkout, addressed by full
path. The folder follows `origin/main` by itself
([the timer](#session-rules-synchronization-rules-sync)), and one changed
tracked file would stop it.

It reads the paths a tool call names, so much still writes there: a `bash`
command (redirection, `sed -i`, `cp`), an `eval` cell's own file calls, its
`write()` helper included, the changes an isolated `task` applies to its
parent, other harnesses (Claude Code, Codex, Antigravity) and the operator's
own programs. A session already running takes the extension at its next start.

## State ownership

| State | Owner |
| --- | --- |
| `~/.omp/agent/` and named profile roots | OMP/operator mutable configuration, authentication, sessions, and UI state. Home Manager supplies the default profile's `AGENTS.md` link, the [secret guard](#secret-guard) extension and `secrets.yml`, the [rules synchronization extension](#session-rules-synchronization-rules-sync) and, on `dev-01`, the [launch folder guard](#launch-folder-guard). |
| `~/.omp/auth-broker.token` | Home Manager link to the `omp-auth-broker` clan var sops-nix places; the shared bearer token the broker checks and every client sends, mode `0600` |
| `$XDG_CACHE_HOME/atyrode/omp-auth-broker/` | Broker client snapshot cache |
| `~/.omp/agent/managed-skills` | OMP; project-specific auto-learned mutable skills |

## Declared plain-OMP settings

[`plain-seed.yml`](../pkgs/omp-configured/config/plain-seed.yml) declares
trusted-machine guardrails, shared-role routing and interface preferences, and
[`models-seed.yml`](../pkgs/omp-configured/config/models-seed.yml) declares
the custom providers that routing names. Neither is a managed launch layer.
After the switch, `atyrode apply` reconciles the declared keys in
`~/.omp/agent/config.yml` and `~/.omp/agent/models.yml` (or the `.yaml`
spelling when only that file exists) under one plan and confirmation; changes
to `models.yml` are listed with a `models.yml:` prefix. It uses settings from
the selected closure. Home Manager does not write them, and named OMP profiles
are outside this operation.

Declared keys are set to the repository values, whether missing or locally
changed. Mappings are overlaid by key; lists are replaced as a whole.
Undeclared keys are not removed, including keys dropped from a prior declaration.

A role value is an ordered preference list. OMP resolves it when the role is
used, to the first listed model the signed-in accounts can use, so a plan
change on an account needs no edit here.
Fallback chains are the opposite: OMP warns at startup about every chain key or
entry that names a model the account's plan does not include, so chains name
only baseline models every login can serve, Anthropic subscription models and
Codex Luna.

The primary agent uses Opus at medium effort. Review and planning prefer Astra at
xhigh and use Opus at High effort where Astra is not served, which is also their
chain. Workers and the advisor use Sonnet 5.6 at High effort; the advisor does not
block the primary agent while catching up. Small helpers (`scout` and `sonic`,
role `smol`) use Sonnet 5.6 at medium effort. Helpers think at these efforts even
when a chat at a lower one starts them (`task.capEffortAtParent: false`).

The primary agent, workers and small helpers have no chain, so none of them goes
on with Luna, and OMP does not ask them at the reserve. With
`retry.waitForUsageReset` they use Claude to its limit, wait for the first account
that resets and go on by themselves. Nothing is held back meanwhile, and the wait
has no limit of its own: with a single account it can last until the weekly reset.
The turn stops only when neither the refusal nor the account's usage report gives
a reset time.

The missing chain counts for every failure, not only at a usage limit: in an
outage, an overload or a safety refusal, and without a Claude login, nothing
configured takes over for these roles. The same holds for a model picked by hand
that relied on the primary agent's chain.

A passing failure such as an overload or a network error is tried again up to 64
times (`retry.maxRetries`), which is about an hour of a Claude outage while each
request is refused at once. A server that is slow to answer, or never does,
stretches that to many hours or days; `Esc` ends the tries.

The advisor, tiny, commit, widget, memory, vision and judge keep Luna as their
chain. The configured role values and fallback targets name subscription models
only, never Fable or an API-credit provider; this is configuration, not a runtime
exclusion (see [Deliberate Fable use](#deliberate-fable-use)). Model-specific chains take
precedence over the role chain wherever the model is active and carry the active
thinking level to the fallback model.

The declaration also enables the Git guard to protect uncommitted work in
shared main checkouts. Recalled memories are included only when the `judge` role
(Sonnet 5.6) finds them relevant (`mnemopi.recallRelevance: on`); if that check
fails, the session starts without them. It keeps the language-server check after
a subagent's write off (`task.enableLsp`): for a script file, that check can
start a TypeScript server of about 3 GB in the folder the session was started
in, even when the file lies in another checkout. The `lsp` tool stays usable.

Use `atyrode apply --dry-run` to compare declared settings with live values
without writing. An unattended apply that no agent started overwrites
differences; an agent's apply must pass `--settings declared` to do so, or
`--settings keep` to leave them in place and list them. See
[After activation](atyrode.md#after-activation) for both explicit settings modes.

Existing `task.agentModelOverrides` and custom role rows remain operator-owned.
Reconciliation sets declared shared-role values and `defaultThinkingLevel`
(`medium`); it does not rewrite per-agent effort declarations.

Before explicitly removing old live routing, compare each override and custom
agent file with the intended native shared role, effort and fallback chain.
Review wanted local behavior instead of converting old agent aliases into new
custom roles or resetting unrelated preferences. Removing custom files and
writable overrides is a separate local migration, not an effect of publication,
catalog regeneration, or settings reconciliation.

Inspect the supported whole-setting records before an approved cleanup:

```sh
omp config get modelRoles --json
omp config get retry.fallbackChains --json
omp config get task.agentModelOverrides --json
```

After confirming the intended shared roles and fallbacks, an authorized
native-routing cutover clears only the retired override record with
`omp config reset task.agentModelOverrides`. Review custom definitions under
`~/.omp/agent/agents/` (or the corresponding profile root) and migrate their
callers before retiring them; do not publish a private file inventory.

### Deliberate Fable use

Fable is chosen, not configured as a route. The `plan` role and every
configured fallback target name subscription models only. This is not a
runtime guarantee: when configured resolution fails, OMP can use another
available model, which could be an API Fable if it is the only one, and `/plan`
keeps the current model when no listed planning model is available. Before an
implicit plan after a failed resolution, check the active model and route; do
not proceed on Fable or a route that spends separate API credits without the
operator's prior approval. A runtime exclusion would need its own enforcement
mechanism. This is agent policy, not a runtime guard.

A deliberate choice, by hand or per call, stays available through three
selectors. Fable, subscription or API, and any route that spends separate API
credits need the operator's prior approval:

| Selector | If it fails |
| --- | --- |
| `anthropic-api/claude-fable-5-2` | Opus, Luna |
| `anthropic-api-2/claude-fable-5-2` | Opus, Luna |
| `anthropic/claude-fable-5-2` (subscription) | Opus, Luna |

No configured chain walk from a chosen Fable returns to Fable or to the other
API key. The per-call allowlist still lists these selectors, but listing grants
nothing: a per-call model also needs an independent grant, and the `plan` role
no longer supplies one for the API Fable selectors, so a per-call Fable now
needs an independently granted matching parent model. A per-call model opts the
worker out of its role's fallback, so nothing takes over when it fails; at a usage
limit it waits for the reset like the others.

`anthropic-api` and `anthropic-api-2` hold one account's API key each. They are
separate provider ids because OMP never uses an API key stored under
`anthropic` while subscription logins exist, and does not rotate between API
keys of one provider when one runs out of credit. Each key lives in the shared
broker under its provider id; no file holds it. Store each key once, before or
after the apply:

```sh
atyrode auth broker add-api-key anthropic-api    # prompts, input hidden
atyrode auth broker add-api-key anthropic-api-2  # the second account
```

A key that is missing, rejected or out of credit fails at once, without a
retry, and the model's chain takes over. The failed model is set aside for five
minutes, OMP's cooldown for an error without a reset time; under
`fallbackRevertPolicy: cooldown-expiry` the next turn after that tries it
again, which costs one immediate refusal per exhausted key.

Spend on these providers is bounded by each key's own Console limits, not by
OMP or its usage reserve.

## Session archive

Home Manager configures a restic archive of available OMP, Codex and Claude
session sources under the registry's stable host identity, into one shared
Cellar-backed repository. restic is the whole mechanism: no service or catalog
sits between the session files and the repository, so recovery needs only
restic and the repository password. Actual archival requires the placed
environment and a successful push; installing a timer is not evidence of
either. The archive is append-only: nothing runs `restic forget` or `prune`,
and the repository is created once by the operator (`restic init`), never by a
timer.

[`modules/shared/omp-session-archive.nix`](../modules/shared/omp-session-archive.nix)
owns provisioning; [Secrets](secrets.md#declaring-a-secret) owns the shared
`omp-session-archive` var and its `babel-custody` inputs. Home Manager links the
placed mode-600 environment file at `~/.config/omp-session-archive/restic.env`;
the file names the repository, the repository password file and the object-store
credential, and no credential is ever an argument.

An `omp-session-archive` systemd user timer (launchd agent on macOS) pushes
the archive hourly. Run `atyrode archive push` for one foreground push.
Both archive, when they exist,
`~/.omp/agent/sessions`, `~/.omp/agent/blobs`, `~/.claude/projects`,
`~/.codex/sessions` and Codex's `history.jsonl` and `session_index.jsonl`,
tagged `omp-sessions`, skipping cache directories; auth files and databases
under those homes are not archived. The timer's start condition is
`~/.config/omp-session-archive/restic.env`, so it arms only on a configured
machine. systemd reads that condition when the timer starts, and the unit does
not change when the file appears, so `atyrode apply` starts the timer after
every activation; `systemctl --user start omp-session-archive.timer` arms one by
hand. To see why a timer is not armed, `systemctl --user status
omp-session-archive.timer` reports it inactive and names the unmet condition,
and `journalctl --user -u omp-session-archive.timer` keeps the same line.

macOS has no equivalent condition, so the push itself checks for `restic.env`.
Without that file, `atyrode archive push` prints a note and exits 0, just like
the scheduled push. When the machine is configured, a failed push returns
restic's nonzero exit status (including if the repository does not exist).
After a successful push, the archive records one ISO-8601 UTC line in
`~/.local/state/omp-session-archive/last-success`. `atyrode apply` reads that
stamp to warn when the archive
is unconfigured, has never succeeded here, or has not succeeded within 48 hours.

To inspect the archive, source the environment file and use restic directly:
`restic snapshots --tag omp-sessions`, `restic check` for integrity, and
`restic restore` for recovery. The previous Babel-written archive remains in its
own repository path in the same bucket; reading it needs the restic password and
payload key ring still held, encrypted and never deployed, in the `babel-custody` var.

These commands have different effects: listing/status inspect state, integrity
verification accesses the configured repository, and push writes the live
archive. Documentation of a command is not permission to run live archive
writes, destructive recovery, key rotation or activation.

## Skills

Generic cross-project skills belong in `modules/home/agents/skills/`. Home
Manager links this tree recursively under `~/.agents/skills`, which OMP and
Codex discover natively. Claude Code uses `~/.claude/skills`, so Home Manager
links the same tree there, not another authored copy. Unrelated local skills
remain tool-owned; colliding managed paths stop activation rather than being
overwritten.
Custom harness configuration roots and disabled discovery need separate review.

Historical discovery references (the [maintained OMP check](#omp-commands) uses the current pin):
[OMP 18.2.3 Agent Dirs](https://github.com/can1357/oh-my-pi/blob/v18.2.3/packages/coding-agent/src/discovery/agents.ts)
scans `.agent/skills` and `.agents/skills` at home and along project ancestors;
[Codex 0.153.4 host roots](https://github.com/openai/codex/blob/rust-v0.153.4/codex-rs/ext/skills/src/host_roots.rs)
adds `~/.agents/skills` at user scope; Claude Code 2.1.245's packaged loader
resolves its user configuration directory's `skills` child, matching its
[documented personal skills route](https://code.claude.com/docs/en/skills#where-skills-live).

Project-specific skills and other project instructions belong in the owning
repository:

```text
project/
└── .agents/
    └── skills/
        └── project-workflow/
            └── SKILL.md
```

Project-specific auto-learned skills under
`~/.omp/agent/managed-skills` remain OMP-owned mutable state. Move each useful
one into its owning repository after removing machine-specific assumptions.
Generic skills such as `ts-react-dead-code-sweep` live under
`modules/home/agents/skills/`.

### Installed skills

`docs-links` resolves every path below, so a renamed or deleted skill fails CI
instead of leaving a stale list.

| Skill | Tree | Origin |
|---|---|---|
| [`ask-images-check`](../modules/home/agents/skills/ask-images-check/SKILL.md) | generic | repository-authored |
| [`antigravity-cli-subagent`](../modules/home/agents/skills/antigravity-cli-subagent/SKILL.md) | generic | repository-authored |
| [`ci-cd-audit`](../modules/home/agents/skills/ci-cd-audit/SKILL.md) | generic | repository-authored |
| [`ts-react-dead-code-sweep`](../modules/home/agents/skills/ts-react-dead-code-sweep/SKILL.md) | generic | repository-authored |
| [`tui-visual-verification`](../modules/home/agents/skills/tui-visual-verification/SKILL.md) | generic | repository-authored |
| [`tyrode-notify`](../modules/home/agents/skills/tyrode-notify/SKILL.md) | generic | repository-authored |
| [`update-check`](../modules/home/agents/skills/update-check/SKILL.md) | generic | repository-authored |
| [`ovnfs`](../modules/home/ovnfs/skill/SKILL.md) | generic, fixed agent hosts | adapted from the upstream MIT-licensed skill |

`ts-react-dead-code-sweep` has no surface in this repository — it is a
cross-project skill, deployed to the global `~/.agents/skills` so it is
available whenever these machines work on a TypeScript project.

### Vendoring a third-party skill

Public skill text becomes trusted agent instructions when it lands in
`~/.agents/skills`. A vendored skill therefore carries a provenance marker
directly below its frontmatter naming the upstream repository, exact commit,
license, and every local change. Refresh by reviewing the upstream diff, never
by copying blindly.

### Turning a skill off

OMP owns skill selection. `skills.ignoredSkills` mutes matching skills,
`skills.includeSkills` makes an allowlist, `skills.enabled` is the global
switch, and `--skills=<comma-separated globs>` narrows one launch.
`--no-skills` disables them for one launch.

Use the writable OMP configuration for machine-local choices and
`pkgs/omp-configured/config/plain-seed.yml` for repository defaults.
A skill that should never fire unprompted should set `disable-model-invocation: true`,
leaving `/skill:<name>` as its explicit entry point.

## Updating

The `update-pins` workflow refreshes repository-owned package pins every six
hours. `ci/update-pins.sh` updates versions and hashes, and the workflow
approves the bot pull request's parked `ci-gate` and `agent-policy` runs.
Open-source repository-owned pins (such as `ovnfs`) auto-merge once those
required checks are green. Closed-binary package pins (`pkgs/omp/`,
`pkgs/codex/`, `pkgs/agy/`) still open or update a pull request and wait on
required CI, but are never auto-merged and remain open for manual review and
merge. Pass package names to narrow a manual refresh; for example,
`ci/update-pins.sh omp` changes only OMP. The scheduled job does not refresh
WSL CI service-image digests. The explicit `ci/update-pins.sh warm` target
refreshes the Docker Hub digests in `modules/nixos/myparcelle-ci-images.nix`
without changing their tags (see docs/wsl-ci.md § Warm set). A red run remains
open for curation when upstream bundled content changes. Commits pushed onto
that open PR survive later refreshes that compute the same pins; a newer
upstream release replaces the branch with a fresh bump.

A manual OMP bump is `ci/update-pins.sh omp`, or the same file edited by hand
to a specific release: the four asset hashes and the version are the whole
pin. Bumps consume upstream `can1357/oh-my-pi` releases directly; there is no
fork. `ci/update-pins.sh agy` refreshes `pkgs/agy/default.nix` from the
official Antigravity CLI release manifests for `x86_64-linux`, `aarch64-linux`,
and `aarch64-darwin` (`x86_64-darwin` was dropped in `#1240`).
`ci/update-pins.sh ovnfs` refreshes its release and both the source archive
and Go dependency hashes. It does not update the installed skill. Review
changes to the upstream skill separately, and keep the local branch-and-PR
workflow and source-write restrictions when adopting them.

A release can add, remove or change the default of a setting without saying so
here. A `ci/update-pins.sh` run that moves the OMP pin, by hand or in the
workflow, therefore runs `omp config list --json` on the old and the new release
in an empty HOME and adds to its summary, and so to the pin pull request, the
new settings with their default, the removed settings and the changed defaults,
marking those `plain-seed.yml` declares. When the report cannot be produced, the
summary says so and the bump goes on.
`ci/omp-settings-report.sh <old-omp> <new-omp>` repeats it for any two
binaries. The report only informs. A pin that no longer applies a declared
setting fails `omp-seed-readback`, and one that no longer lists a model a role
or fallback chain names fails `omp-models-seed`.

Claude Code comes directly from the locked `nixpkgs` input (allowed in
`allowedUnfreePackages` in [`lib/packages.nix`](../lib/packages.nix) and
installed by [`modules/home/profiles/agent-tools.nix`](../modules/home/profiles/agent-tools.nix)),
with no separate repository-owned release manifest; it updates when
`flake.lock` advances `nixpkgs`.

When the pin PR has been open for more than a day, the workflow's
`report-stalled` job opens the issue "Pin refresh PR is not landing". The issue
names the required checks that are missing or not green on the PR head, any
parked `action_required` runs, conflicts with `main`, and a disabled
auto-merge. Each refresh rewrites the issue, and it closes once no pin PR has
been open that long.

The generic [`update-check`](../modules/home/agents/skills/update-check/SKILL.md)
skill checks the OMP, Codex and ovnfs pins against the latest releases,
checks this machine's OMP and Codex versions, and reports a pending pin PR.
Only the agent talking to the operator runs it, at most once per substantial
session. Ask before changing pins. While the operator is away, the lines go into
the session's notes and the question follows once they are available; without a
question tool, the question stands alone on the last line of the reply.

Where ovnfs is installed, a six-hour background check counts checkouts with
no writes for 24 hours. It records only a timestamp, count and the start of
the current nonempty period in the private file
`${XDG_STATE_HOME:-~/.local/state}/atyrode/ovnfs/idle.json`. The skill reads
this local summary, never scans checkouts at startup, and reports it once
per nonempty period. A valid zero count rearms the notice. Missing, invalid
or older-than-seven-hour observations are not evidence of an empty list.
This is an advisory, not a request to update a tool or permission to delete
work. The separate `atyrode apply` reminder remains in interactive shells
until the published configuration is applied.

The command claims and prints each candidate at most once per machine, not once
per session: it claims what it prints in a private ledger under
`${XDG_STATE_HOME:-~/.local/state}/atyrode/update-check/`, one atomically
created entry per candidate set and per candidate, so a later or concurrent
session stays silent about it. The claim is made before the lines are printed,
so it does not prove the operator was asked: a session that ends after claiming
leaves the candidates quiet until they change, and no delivery acknowledgement
is kept. Entries are never rewritten; the history is trimmed to the newest
entries, keeping every current one. A candidate is new again when its release,
the pin it is measured against, the version on this machine, the pending pull
request or that request's merge state changes. The ledger never records an
answer and is neither approval nor activation authority: approval is the
operator's answer in the conversation, and `atyrode apply` stays a separate
grant. An approval that covers some candidates is carried out with
`ci/update-pins.sh <names>`, never by dispatching `update-pins`, which refreshes
every pin; the updater resolves the latest release again, so the versions it
writes are compared with the approved ones before anything is published, and a
different version needs fresh approval. `check.sh --all` lists every candidate
without touching the ledger.

Plain `omp` uses the built-in agents directly, without extension copies that
would shadow native identity. `omp-agent-references` rejects source per-agent
overrides and non-native shared role rows, and checks that role-keyed fallback
chains have declared shared selectors.
