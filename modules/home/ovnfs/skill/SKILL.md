---
name: ovnfs
description: Isolated copy-on-write checkouts of any folder or git repository with the ovnfs CLI. Use when you need a second copy of a folder, for example a risky experiment, another branch or commit, checking a patch against a clean HEAD, reviewing a PR beside the user's work, or one workspace per parallel agent. Use it instead of `git worktree add`, `git clone` or `cp -r`. Covers `ovnfs new`, `run`, `diff`, `land`, `apply`, `pull`, `snap`, `fork`, `rm`, daemon-side `grep`/`glob`, and path classes and rules.
---
<!--
Upstream: https://github.com/stencil-hq/ovnfs/blob/9b0366c3140936cf89c3404055ea0909c37e9f9e/skills/ovnfs/SKILL.md (v0.13.2)
License: MIT; see LICENSE.
Local changes: publish by branch and PR; require explicit authorization for source
writes and prohibit them into protected, shared, or served checkouts; replace the
landing recipes with a short command reference; clarify virtual local files,
managed user configuration, Git metadata writes, and daemon startup; gate
the branch setup on checkout creation; use a non-secret rules example; lead
with checkout reuse, disposable runs, ownership and safe cleanup; note why
`ovnfs run` and `ovnfs rm` matter when PR flows bypass `stale_purge` and
`--rev` allocates a fresh base per checkout; replace bulk pruning instructions
with read-only idle review; track the v0.13.2 upstream reference (unchanged
from v0.13.1).
-->

# ovnfs

When you need a second copy, use ovnfs instead of `git worktree add`,
`git clone` or `cp -r` unless the user asks for one of those.

1. **Reuse** the isolated checkout assigned to this task if its source,
   revision and local changes suit the work. Don't open another by default.
2. **Prefer `ovnfs run`** when one disposable command suffices and only its
   output and exit status need to survive. For example, check the committed
   revision with `ovnfs run --rev HEAD -- make test`. Assume checkout files
   may be lost even on failure or interruption. Never use a disposable run
   for work that needs to survive as unsaved edits or unpublished commits.
   Because each `--rev` checkout allocates a fresh base, disposable runs avoid
   leaving persistent bases behind in the daemon.
3. **Keep a named checkout** for work spanning commands, a branch,
   review or later resumption: `atyrode ovnfs checkout` for a repository
   ([below](#working-in-a-named-checkout)), `ovnfs new --name NAME` for
   anything else. Record the owner, task and checkout name so
   interrupted work can be resumed. Keep it while anyone still needs it.
4. **Release your own checkout** with `ovnfs rm NAME` when the task ends,
   after confirming all intended work is published or otherwise preserved
   and nothing needed remains. Upstream `stale_purge` only fires after
   `ovnfs apply` or `ovnfs land`, not after GitHub PR flows, so finished
   checkouts otherwise linger indefinitely. If interrupted or unsure, leave it
   intact and report what remains. Never remove another owner's checkout.

## What isolation covers

An ovnfs checkout is a copy-on-write view of a folder, served from one mount
(`~/checkouts/<name>` on macOS and Linux, drive `O:` on Windows). Opening one
takes about a second at any size and copies nothing. Ordinary file edits stay
in the checkout. The checkout has a private Git directory, but ovnfs registers
its [checkout remote](https://github.com/stencil-hq/ovnfs/blob/v0.13.2/docs/checkouts.md#git-remotes)
in the source repository's Git metadata. With `git_hooks: true`, the
[hooks link](https://github.com/stencil-hq/ovnfs/blob/v0.13.2/docs/checkouts.md#git-hooks)
points into the source repository: **do not run hook installers inside a
checkout**. They can change the source hooks. In a jj repository the checkout
is also a jj workspace of that repository, named after the checkout:
use `jj` inside it directly, never `jj git init`.

`ovnfs run` starts the command in the checkout's matching subdirectory with
`OVNFS_CHECKOUT` set. By default it attempts cleanup when the command ends;
`--keep` requests retention and prints the name and path to stderr.

## Working in a named checkout

```sh
checkout=$(atyrode ovnfs checkout fix-auth --repo ~/src/app \
    --origin https://github.com/OWNER/app.git --branch fix-auth) &&
  cd "$checkout"
```

It fetches the default branch and opens the checkout there, on `--branch` or
detached, as a fork of the day's `tpl-*` template, so it costs the daemon no
memory record of its own. For another commit, `git switch` inside the checkout.
Never work in, fork by hand or remove a `tpl-*` checkout.

Where `atyrode` answers `unknown subcommand: checkout` or is absent (a machine
that has not applied it yet), and only there:
`checkout=$(ovnfs new --rev origin/main --name fix-auth)` from the source
folder after `git fetch`, then `git switch -c fix-auth` inside it.

Only continue once setup succeeds. Edit, test, and commit inside that checkout,
then inspect and push the branch for review:

```sh
ovnfs diff fix-auth -p              # source changes since the checkout opened
git push -u origin fix-auth         # publish the branch for review
```

- Names: lowercase `[a-z0-9][a-z0-9._-]*`, up to 64 characters. Without
  `--name`, the checkout is named after the folder (`app`, then `app-2`, ...).
- `ovnfs ls` lists checkouts and snapshots of removed checkouts (TOUCHED is
  the last write through a checkout or to its git state; SESSION, the omp
  session that opened it); `ovnfs ls .` lists
  only checkouts of the current folder (a folder needs `.`, `..` or a slash);
  `ovnfs ls NAME` lists one checkout's snapshots.
- `ovnfs source [NAME]` prints the folder a checkout (default: the one you
  are in) was opened on, for scripts and hooks; `--json` gives
  `{checkout, source}`; a checkout attached from another machine has none.
- `ovnfs ls --idle 24h` lists checkouts with no writes for a day, for manual
  review only. Neither inactivity nor an empty diff (`--no-diff`) proves
  abandonment or authorizes deletion. Never run `ovnfs prune`: it does not
  check for unpublished commits.
- `ovnfs status` reports on a running daemon; it does not start one and
  exits 1 if none is running. On dev-01 and WSL, diagnose the system-managed
  daemon with `systemctl status ovnfs.service`; do not start, stop, or
  restart it with the ovnfs CLI. On other hosts, use `ovnfs start` to start it
  explicitly, `ovnfs stop` to stop it, or `ovnfs restart` to replace it with
  the current binary while retaining an NFS or SMB mount. For a manually
  launched daemon, the log is `serve.log` in the state directory. `ovnfs stats`
  totals what it spent the last hour on (`--since 10m`, `--since 2d`): CPU,
  background jobs, file calls per checkout.
- On dev-01 and WSL the installed `ovnfs` waits for a daemon that is still
  loading and otherwise exits 69 with `ovnfs.service is <state>`: the managed
  daemon is down. Do not run `ovnfs serve` or `start`, and do not retry in a
  loop; tell the operator and keep working outside ovnfs meanwhile.

## Choosing what the checkout starts from

| Want | Command |
| --- | --- |
| The folder as it is now (uncommitted edits, untracked files, `node_modules`, build dirs) | `ovnfs new` |
| A commit or branch, without the folder's in-flight edits (e.g. to check your patch) | `ovnfs new --rev REV` |
| Only what is staged, without unstaged edits | `ovnfs new --rev HEAD --take :` |
| Old code with one path from another revision (e.g. a PR's test) | `ovnfs new --rev BASE --take pr-head:path/to/test` |
| An earlier snapshot | `ovnfs new --from SNAP` |

- `--rev` with a branch name attaches HEAD to that branch; a commit, tag or
  `HEAD` detaches it. Ignored files and build dirs stay available, so you
  don't need to reinstall dependencies.
- `--take SRC:PATH` can be repeated, and later ones win. SRC is `.` for the
  folder's working tree, empty for the index, or a revision. An empty PATH
  means the whole tree. Taken content becomes part of the base, so `diff` and
  `apply` never treat it as your change.
- `--rev` and `--take` cannot be combined with `--from`.

## Publishing and bringing work back

Push the checkout's branch and open a PR through the repository's normal
review flow. Follow its hook, branch, and delivery policies. `ovnfs push`
transfers data to attached machines; it is not `git push`.

Never run `ovnfs land` or `ovnfs apply` against a protected, shared, or
served checkout, including with `--rebase`, `--markers`, or `--branch`.
These commands can change the source repository's files, refs, or index
through the daemon; Git shell guards do not mediate those writes. Use them
only when the user explicitly asks you to write to the exact private source
folder and the repository permits it. Confirm the destination with
`ovnfs source NAME` before writing.

- `ovnfs land NAME` brings commits to the source folder's checked-out branch.
  `ovnfs apply NAME` writes uncommitted changes there instead; `--branch`
  writes the commits to a source repository branch and may change its index.
- `ovnfs pull NAME` merges newer source files into the ovnfs checkout, not into
  the source folder. It refuses checkouts opened with `--rev` or `--take`.
- `ovnfs rm` also removes unused snapshots; use `--sticky-snapshots` to
  retain them. If removal fails, report it. If unpublished commits block
  removal, preserve them for normal review; never land or discard work to
  make cleanup succeed.

## Snapshots, forks and rollback

```sh
ovnfs snap fix-auth -m before-refactor   # freeze the current state in O(1); --wait blocks until hashed
ovnfs fork fix-auth --name fix-auth-alt  # snapshot, then open a second checkout that diverges from it
ovnfs new --from s7 --name retry         # roll back = open a new checkout from a snapshot
ovnfs diff fix-auth s7                   # changes since a snapshot
ovnfs drop s7                            # release a snapshot
```

Snapshot IDs (`s7`) come from `ovnfs ls NAME`. Nothing rewrites a live
checkout or folder in place.

## Searching a checkout

`ovnfs grep` and `ovnfs glob` run inside the daemon and read the checkout
directly, without walking NFS/FUSE/SMB. On large trees, prefer them over
`rg`/`find` through the mount.

```sh
ovnfs grep 'func\s+New' fix-auth --glob '*.go' -C 2
ovnfs grep needle fix-auth --path src --mode filesWithMatches
ovnfs glob '*_test.go' fix-auth --limit 100
ovnfs --json glob '*.go' fix-auth --mtime  # newest first, with metadata
```

The target can be a checkout name, its mounted path, a directory below that
path, or any folder (defaults to `.`). Ignore files are honored, and `.git`
is pruned. To discover repository markers without searching their contents,
use `ovnfs glob '**/.git' fix-auth --git-markers --hidden --no-ignore`.
Omit `--type` to find both directories and gitfiles.

## What a checkout contains: path classes

| Class | In the checkout | Seen by `diff`/`apply`/snapshots |
| --- | --- | --- |
| `source` | as captured at open | yes |
| `cache` (ignored dirs, `node_modules`, ...) | the folder's own files as of the checkout's open: one the folder rewrites or removes later disappears from the checkout (rebuild or reinstall it there), none changes, nothing newer appears; writes go to the checkout only | no |
| `local` (ignored files, secrets, files over 100 MB) | reads the folder's live file until written by default; writes go to the checkout only | no |
| `hidden` (`.DS_Store`, Python environments, ...) | absent | no |

- Build outputs and dependency installs inside a checkout never reach the
  folder, and `apply` never carries them back. To keep a generated file, make
  it `source`. A checkout that built or installed keeps its own copy of every
  path it wrote or deleted, so it no longer sees the folder's later builds or
  installs there.
- A checkout starts without the folder's Python environments (`.venv`, any
  directory holding `pyvenv.cfg`, `.tox`, `.nox`): their scripts and editable
  installs would run the folder's code. Create its own with `uv sync` (`uv run`
  does it on first use).
- Files the user adds to the folder after you open the checkout do not
  appear in it. Open a new checkout to see them.
- `ovnfs explain PATH` names the rule that decided a path's class, with its
  file and line.
- Override classes per folder in `.o2/ovnfs.yml` at the source root, per user
  in `~/.o2/ovnfs.yml`, or per checkout with `--rule 'CLASS PREDICATE'`. The
  first matching rule wins:

  ```yaml
  rules: |
    source  examples/generated.json   # carry one ignored, non-secret file
    local   data/**      # keep a dataset out of snapshots
  ```

  `ovnfs config set --append rules 'source examples/generated.json'` adds a rule line to
  the folder's file without editing YAML. Dotfiles manages `~/.o2/ovnfs.yml`;
  use `ovnfs config list` to inspect settings, not `config set --global`
  to edit the managed file.

## Scripting and multiple agents

- Give each agent or job a unique name, such as a role prefix plus a random
  suffix (`agent-auth-3f9c1a`). Opening an existing name with `--name` fails
  with `exists: checkout NAME already exists`. Choose a different name;
  never remove the conflicting checkout.
- `rm` on a missing checkout fails with `not_found`; treat that as already
  removed.
- `--json` (before the verb or among its arguments) prints the raw reply. For
  example, `ovnfs --json new` returns `{"checkout":{"name","path","base","git",...},"capture":{...},"warnings":[]}`.
  `ovnfs start --json` makes sure the daemon runs and prints its admin socket,
  for embedding.
- Output is coloured on a terminal only: a captured or piped stream is plain
  text. `--color auto|always|never` overrides it. Parse `--json`, never the
  human tables, which pad and colour by terminal width.
- To tell whether you are in a checkout, run `git config --get ovnfs.checkout`
  inside it (it prints the name; the folder's repository never gets this key),
  or check `$OVNFS_CHECKOUT` under `ovnfs run`. `git config --get ovnfs.source`
  prints the SOURCE folder `ovnfs ls` shows for it (none for a remote capture).
- In a folder other agents share (the user's main checkout), don't run git
  commands that discard work or move HEAD: `stash`, `reset --hard`,
  `switch`/`checkout BRANCH`, or `restore`/`checkout -- PATHS`. Do that in a
  checkout of your own, where it affects only you.

## Pitfalls

- ovnfs isolates files, not processes. It is not a sandbox: absolute paths
  and symlinks still reach the host.
- Run `ovnfs new` from the user's folder, not from inside the mount. In a
  checkout's root, `new` forks that checkout (with a warning). It refuses
  folders below a checkout's root and folders holding the mount, and refuses
  `--rev`, `--take` or `--rule` on a checkout.
- Keep the daemon's state directory on the same volume as your repositories.
  Otherwise `new` warns, files are copied instead of cloned, and `cache`
  directories start empty in checkouts.
- Linux needs `fusermount3` (package `fuse3`). Windows uses SMB or WinFsp, and
  the mount must be a free drive letter.
- More: [checkouts](https://github.com/stencil-hq/ovnfs/blob/main/docs/checkouts.md),
  [configuration](https://github.com/stencil-hq/ovnfs/blob/main/docs/configuration.md),
  [remote checkouts](https://github.com/stencil-hq/ovnfs/blob/main/docs/remote.md) (`attach`, `pull`, `push`, `share`),
  [limitations](https://github.com/stencil-hq/ovnfs/blob/main/docs/limitations.md).
